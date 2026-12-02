import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// T-QUEUE：排队对话 API（Trae 排队口径）——聊天面板排队条的底层操作。
/// 覆盖：入队快照、单条取消（含随附图片同步裁剪）、清空（含图片桶）、
/// 会话间互不牵连、空/越界取消的安全语义。

AiProviderConfig _provider() => AiProviderConfig(
  id: 'test-provider',
  name: 'Test',
  baseUrl: 'http://127.0.0.1',
  fullUrl: true,
);

AiModelOption _model() =>
    AiModelOption(id: 'test-model', contextLength: 16000);

void main() {
  late Directory root;

  setUpAll(() async {
    // run() 轮首 SkillManager.ensureLoaded 读 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  setUp(() async {
    root = await Directory.systemTemp.createTemp('queue-api-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('入队/快照/单条取消/清空', () async {
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(
      chats: chats,
      checkpoints: cps,
      client: AgentClient(),
    );
    addTearDown(() async {
      runner.dispose();
      cps.dispose();
      chats.dispose();
    });

    // store 为空（未 loadForProject）：不拦入队（合法排队）。
    expect(runner.queuedMessagesOf(''), isEmpty);
    runner.queueMessage('第一条追问', sessionId: '');
    runner.queueMessage('第二条追问', sessionId: '');
    runner.queueMessage('第三条追问', sessionId: '');
    expect(runner.queuedMessagesOf(''), hasLength(3));

    // 单条取消（中间条）：其余保持顺序。
    expect(runner.dequeueMessage('', 1), isTrue);
    final left = runner.queuedMessagesOf('');
    expect(left, hasLength(2));
    expect(left.first, '第一条追问');
    expect(left.last, '第三条追问');

    // 越界/空队安全语义。
    expect(runner.dequeueMessage('', 5), isFalse);
    expect(runner.dequeueMessage('no-such', 0), isFalse);

    // 清空：返回清空条数，之后快照为空。
    expect(runner.clearQueue(''), 2);
    expect(runner.queuedMessagesOf(''), isEmpty);
    // 再清为空队返回 0（不抛错）。
    expect(runner.clearQueue(''), 0);
  });

  test('排队按会话隔离：A 的取消不牵连 B', () async {
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(
      chats: chats,
      checkpoints: cps,
      client: AgentClient(),
    );
    addTearDown(() async {
      runner.dispose();
      cps.dispose();
      chats.dispose();
    });

    runner.queueMessage('A 的追问', sessionId: 'sid-a');
    runner.queueMessage('B 的追问 1', sessionId: 'sid-b');
    runner.queueMessage('B 的追问 2', sessionId: 'sid-b');

    expect(runner.clearQueue('sid-a'), 1);
    expect(runner.queuedMessagesOf('sid-a'), isEmpty);
    // B 不受 A 清空影响。
    expect(runner.queuedMessagesOf('sid-b'), hasLength(2));
    // 分桶取消 A 的越界索引安全。
    expect(runner.dequeueMessage('sid-b', 9), isFalse);
    expect(runner.queuedMessagesOf('sid-b'), hasLength(2));
  });

  test('取消带图排队条时同步裁掉随附图片桶（经 run 入队真实路径）', () async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final dir = await Directory.systemTemp.createTemp('queue-img-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final chats = ChatStore();
    final cps = CheckpointStore();
    final client = _GatedClient();
    final runner = AgentRunner(
      chats: chats,
      checkpoints: cps,
      client: client,
    );
    addTearDown(() async {
      runner.dispose();
      cps.dispose();
      chats.dispose();
    });
    await chats.loadForProject(dir.path);
    await chats.newChat();
    final sid = chats.active!.id;

    // 首轮挂在首个请求（doneGate 未放行），制造"会话在途"。
    final fut = runner.run(
      sessionId: sid,
      userText: '初始任务',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
    );
    for (var i = 0; i < 100 && client.requests.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(client.requests, isNotEmpty, reason: '首轮请求已发出（在途）');

    // 在途期带 2 图追问：run() 内部入队文本（带图片数标记）+ 图片桶。
    await runner.run(
      sessionId: sid,
      userText: '看这两张图',
      provider: _provider(),
      model: _model(),
      rootPath: dir.path,
      imageDataUrls: const ['data:image/png;base64,AA==', 'data:image/png;base64,BB=='],
      imageRefsForStorage: const ['asset:a.png', 'asset:b.png'],
    );
    expect(runner.queuedMessagesOf(sid), hasLength(1));
    expect(runner.pendingImagesOf(sid), hasLength(2));

    // 取消该排队条（带 2 图）→ 文本出队、图片桶同步裁空（不再滞留错绑）。
    expect(runner.dequeueMessage(sid, 0), isTrue);
    expect(runner.queuedMessagesOf(sid), isEmpty);
    expect(runner.pendingImagesOf(sid), isEmpty);

    client.doneGate.complete();
    await fut;
  });
}

/// 首个请求挂起在 doneGate 的假客户端（制造"会话在途"窗口）。
class _GatedClient extends AgentClient {
  final Completer<void> doneGate = Completer<void>();
  final List<List<Map<String, dynamic>>> requests = [];

  @override
  Stream<AgentStreamEvent> streamChatWithTools({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String? previousResponseId,
    String sessionId = '',
  }) async* {
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    await doneGate.future;
    yield AgentStreamEvent(content: '完成');
    yield AgentStreamEvent(done: true, terminated: true);
  }
}