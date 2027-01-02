import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';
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

AiModelOption _model() => AiModelOption(id: 'test-model', contextLength: 16000);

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

  test('系统注入条目留标记：轮末按“非用户请求”起跑', () async {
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

    // SYS-NUDGE：写后自动校验回注这类 Runner 自生成追问必须标记；
    // 完成证据闸门据此不把其中 `flutter analyze` 当用户本轮要求。
    const nudge = '【自动校验】lint 命令失败：flutter analyze\n请修复上述失败项。';
    runner.queueMessage(nudge, sessionId: '', systemInjected: true);
    runner.queueMessage('用户自己问的', sessionId: '');
    expect(runner.isSystemInjectedQueueText(nudge), isTrue);
    expect(runner.isSystemInjectedQueueText('用户自己问的'), isFalse);
    // 标记不改变可见队列语义：两条都照常在排队条里。
    expect(runner.queuedMessagesOf(''), hasLength(2));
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

  test('按文本取消：快照过期时不会误删另一条', () async {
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

    runner.queueMessage('A', sessionId: 's');
    runner.queueMessage('B', sessionId: 's');
    // UI 上一帧快照：[A, B]，用户点的是 B（下标 1）。
    // 其间轮末 drain 取走队首 A，队列变 [B]。
    runner.dequeueMessage('s', 0);
    expect(runner.queuedMessagesOf('s'), ['B']);

    // 若按下标 1 删会越界或删错；按文本身份删则精确命中 B。
    expect(runner.dequeueMessageByText('s', 'B'), isTrue);
    expect(runner.queuedMessagesOf('s'), isEmpty);
    // 已不存在的文本：安全返回 false。
    expect(runner.dequeueMessageByText('s', 'B'), isFalse);
    expect(runner.dequeueMessageByText('no-such', 'A'), isFalse);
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
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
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
      imageDataUrls: const [
        'data:image/png;base64,AA==',
        'data:image/png;base64,BB==',
      ],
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

  test('多条排队追问合并成一条时保留条目编号（模型不丢前几条）', () async {
    final dir = await Directory.systemTemp.createTemp('queue-merge-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final chats = ChatStore();
    final cps = CheckpointStore();
    final client = _GatedClient();
    final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
    addTearDown(() async {
      runner.dispose();
      cps.dispose();
      chats.dispose();
    });
    await chats.loadForProject(dir.path);
    await chats.newChat();
    final sid = chats.active!.id;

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
    runner.queueMessage('先补一句：只改 A 文件', sessionId: sid);
    runner.queueMessage('另外别忘了跑 analyze', sessionId: sid);
    client.doneGate.complete();
    await fut;

    // 第二轮请求的最后一条 user 消息 = 合并后的追问批，逐条编号。
    final second = client.requests[1];
    final lastUser = second.lastWhere((m) => m['role'] == 'user');
    final text = '${lastUser['content']}';
    expect(text, contains('（1）先补一句：只改 A 文件'));
    expect(text, contains('（2）另外别忘了跑 analyze'));
  });

  test('同文本连发两次都入队（重入按时间窗判，不再按队列文本判）', () async {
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

    // 同一个发送动作被快捷键双绑/回调重入连调两次（几乎同时）→ 只留一条。
    runner.queueMessage('继续', sessionId: '');
    runner.queueMessage('继续', sessionId: '');
    expect(runner.queuedMessagesOf(''), hasLength(1));

    // 用户过一会儿再点一次「继续」是两条真实追问，必须都留下——
    // 此前按「队列里已有同文本」去重，第二条被吞，观感就是"只能排一条"。
    await Future<void>.delayed(const Duration(milliseconds: 220));
    runner.queueMessage('继续', sessionId: '');
    expect(runner.queuedMessagesOf(''), ['继续', '继续']);
  });

  testWidgets('排多了默认收起：一行摘要，点展开才列全部（限高滚动）', (tester) async {
    tester.view.physicalSize = const Size(900, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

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
    // 30 条排队：整列展开约 600px，矮面板必然挤爆消息区。
    for (var i = 0; i < 30; i++) {
      runner.queueMessage('排队追问第 ${i + 1} 条', sessionId: 'sid-q');
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: ThemeScope(
          controller: ThemeController(),
          child: Scaffold(
            body: Column(
              children: [
                const Expanded(child: SizedBox.expand()),
                QueuedMessagesStrip(runner: runner, sessionId: 'sid-q'),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 收起态：不渲染整列（只一行摘要），整体高度远小于展开时的 96 限高。
    expect(find.byKey(const ValueKey('queuedMessagesList')), findsNothing);
    expect(find.textContaining('排队中 30 条'), findsOneWidget);
    expect(find.text('另有 29 条'), findsOneWidget);
    expect(find.textContaining('排队追问第 1 条'), findsOneWidget);
    expect(
      tester.getSize(find.byType(QueuedMessagesStrip)).height,
      lessThan(90),
    );
    expect(tester.takeException(), isNull, reason: '矮面板下不得溢出');

    // 展开：列出全部条目，列表限高 96 滚动，不挤压消息区。
    await tester.tap(find.text('展开'));
    await tester.pump();
    final list = find.byKey(const ValueKey('queuedMessagesList'));
    expect(list, findsOneWidget);
    expect(tester.getSize(list).height, lessThanOrEqualTo(96));
    expect(find.text('收起'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 再收起回到一行摘要。
    await tester.tap(find.text('收起'));
    await tester.pump();
    expect(find.byKey(const ValueKey('queuedMessagesList')), findsNothing);
    expect(find.text('另有 29 条'), findsOneWidget);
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
