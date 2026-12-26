// Agent 轮次可靠性回归（本轮 Agent 核心缺陷修复 A1-2/3/4/5/6/8；
// A1-1/A1-7 由既有 agent_plan_act_mode_test 等覆盖，本文件不重复）：
// - A1-2（行为）：Responses 通道（POST /responses 的 SSE）abort 感知断流——
//   服务端静默/慢滴时取消均须快速收尾（_abortAwareBytes 桥接 +
//   流内逐事件取消检查），对齐 OpenAI 通道既有回归口径。
// - A1-3（行为）：run() 顶层兜底 catch——轮内持久化抛错不再穿透 run()，
//   广播 failed 终态（onTurnStatus：内部异常）并发出轮结束通知（ok:false）。
// - A1-4（行为+源码）：轮末 drain 硬命令消费循环——运行中排队 /compact
//   走 compactManual 硬路由，不把 '/compact' 字面量直送模型。
// - A1-5（行为+源码）：dropSessionState 补清会话 mode 桶（回落全局），
//   并清理 _contextBreakdownBySession/_sessionCostBySession 两桶。
// - A1-6（行为）：运行中 steer 注入图片 >4 张不静默丢弃——只注入前 4 张，
//   余量回填图片桶待下一轮转向续传，续传文案数量准确。
// - A1-8（源码）：runSessionId 空串死分支已删除，drain 读取按会话分桶队列。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/diagnostics/turn_notifier.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

/// A1-2：Responses 协议供应商（streamChatWithTools 路由到 _streamResponses）。
AiProviderConfig _responsesProvider() => AiProviderConfig(
      id: 'test-responses',
      name: 'Test Responses',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
      apiStyle: AiApiStyle.openaiResponses,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// A1-6：steer 图片注入要求视觉模型（includeImages 才取图）。
AiModelOption _visionModel() =>
    AiModelOption(id: 'test-vision-model', supportsVision: true);

Future<Directory> _tempDir(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

/// 按调用序回放脚本的假客户端：记录每次请求收到的 messages，done 事件
/// 自动补 terminated 标记（与真实协议形态一致，避免"切断自愈"多发续写）。
/// [holdFirstFrame] 非 null 时首个请求先挂起，测试放行后才产出事件——
/// 保证 A1-6 的运行中 steer 入队先于 step1 转向检查（时序确定性）。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;
  final List<List<Map<String, dynamic>>> requests = [];
  Completer<void>? holdFirstFrame;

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
    // 登记先于 hold：轮首 user 消息持久化在进入本方法前已完成，此处
    // 登记即可作为"轮已在途"的确定性信号（挂起期间测试侧可安全注入故障
    // /排队 steer），不再依赖 10ms 轮询与真实完成时序竞速。
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    if (requests.length == 1 && holdFirstFrame != null) {
      await holdFirstFrame!.future;
    }
    final idx = requests.length - 1;
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
              reasoning: event.reasoning,
              toolCall: event.toolCall,
              done: event.done,
              terminated: true,
              promptTokens: event.promptTokens,
              completionTokens: event.completionTokens,
              responseId: event.responseId,
              finishReason: event.finishReason,
            )
          : event;
    }
  }
}

/// A1-3：记录轮结束通知的 ok 取值（注入 no-op spawn，不弹真实桌面通知）。
class _RecordingNotifier extends TurnNotifier {
  _RecordingNotifier() : super(spawn: (_) async {});

  final List<bool> okCalls = [];

  @override
  Future<void> notifyTurnFinished({
    required String sessionId,
    required String title,
    required bool ok,
    String? reason,
  }) async {
    okCalls.add(ok);
    await super.notifyTurnFinished(
      sessionId: sessionId,
      title: title,
      ok: ok,
      reason: reason,
    );
  }
}

/// A1-3：持久化故障注入 store——[failNotify] 置真后 notifyListeners 抛错。
/// addMessageTo（ChatStoreTurn 扩展）内部经 this 虚分派调用 notifyListeners，
/// 因此轮末 assistant 落盘在 messages.add 后即抛 StateError（_save 未达）；
/// _runAgentTurn catch 内二次落盘再抛，穿透至 run() 顶层 catch（A1-3 路径）。
class _FlakyPersistStore extends ChatStore {
  bool failNotify = false;

  @override
  void notifyListeners() {
    if (failNotify) {
      throw StateError('A1-3 注入的持久化故障');
    }
    super.notifyListeners();
  }
}

void main() {
  setUpAll(() async {
    // run() 轮首会触碰 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('A1-2 Responses 通道 abort 感知断流', () {
    test('A1-2 Responses通道服务端静默时abort：取消后快速断开不挂满idle',
        () async {
      // 复现：Responses 流此前直连 response.stream（无 _abortAwareBytes 桥接
      // 也无流内取消检查），abort 只置标记不关连接——服务端静默时本流挂满
      // idle 超时（45s）才退出。现经 200ms 周期检查取消标记的门桥接。
      late StreamController<List<int>> silent;
      final client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          silent = StreamController<List<int>>();
          // 先产出一块 Responses 文本 delta 让下游进入 await for，随后彻底
          // 静默（不 close）。
          silent.add(utf8.encode(
            'data: {"type":"response.output_text.delta","delta":"首块"}\n\n',
          ));
          return http.StreamedResponse(silent.stream, 200);
        }),
      );
      addTearDown(client.dispose);
      addTearDown(() async {
        try {
          await silent.close();
        } catch (_) {}
      });

      final sw = Stopwatch()..start();
      final fut = client
          .streamChatWithTools(
            provider: _responsesProvider(),
            model: _model(),
            messages: const [
              {'role': 'user', 'content': 'hi'},
            ],
            sessionId: 'sess-a1-2-resp-silent',
          )
          .drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      client.abort(sessionId: 'sess-a1-2-resp-silent');
      await fut.timeout(
        const Duration(seconds: 5),
        onTimeout: () =>
            throw StateError('A1-2：取消后 Responses 流未收尾（挂满 idle）'),
      );
      sw.stop();
      // 200ms 门 + 调度余量；修复前此处为 45s 级。
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)),
          reason: 'A1-2：abort 后 Responses 通道在途连接必须被主动断开，'
              '静默流不得挂满 idle');
    });

    test('A1-2 Responses通道慢滴流中途abort：解析循环即时退出', () async {
      // 复现：流解析循环不检查 isAborted——服务端持续慢滴时已取消的流继续
      // 被消费（挂满 5min 总时限）。现逐事件检查取消标记即时退出。
      late StreamController<List<int>> dribble;
      var produced = 0;
      late Timer ticker;
      final client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          dribble = StreamController<List<int>>();
          ticker = Timer.periodic(const Duration(milliseconds: 25), (t) {
            if (dribble.isClosed) {
              t.cancel();
              return;
            }
            produced++;
            dribble.add(utf8.encode(
              'data: {"type":"response.output_text.delta","delta":"x"}\n\n',
            ));
          });
          return http.StreamedResponse(dribble.stream, 200);
        }),
      );
      addTearDown(client.dispose);
      // addTearDown 实参立即求值：惰性闭包读 late 局部变量（参考
      // agent_client_stream_hardening_test 同款写法）。
      addTearDown(() => ticker.cancel());
      addTearDown(() async {
        try {
          await dribble.close();
        } catch (_) {}
      });

      final sw = Stopwatch()..start();
      final fut = client
          .streamChatWithTools(
            provider: _responsesProvider(),
            model: _model(),
            messages: const [
              {'role': 'user', 'content': 'hi'},
            ],
            sessionId: 'sess-a1-2-resp-dribble',
          )
          .toList();
      // 消费若干块后取消（此刻服务端仍在持续产出）。
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final producedAtAbort = produced;
      client.abort(sessionId: 'sess-a1-2-resp-dribble');
      final events = await fut.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw StateError('A1-2：取消后解析循环未即时退出'),
      );
      sw.stop();
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)),
          reason: 'A1-2：Responses 慢滴流取消后解析循环即时退出');
      // 取消后服务端仍会继续产出（ticker 未停），但解析循环已退出。
      expect(produced, greaterThan(producedAtAbort),
          reason: '前置：abort 后服务端仍在产出（缺口形态成立）');
      expect(events.where((e) => e.done).length, lessThanOrEqualTo(1));
    });
  });

  group('A1-3 run() 顶层兜底 catch', () {
    test('A1-3 轮末持久化抛错：广播failed终态并发出轮结束通知，run不抛出',
        () async {
      // 复现：轮末 assistant 落盘（_persistAssistantMessage → addMessageTo）
      // 抛错此前穿透 run()（_runAgentTurn catch 内二次落盘再抛），顶层无
      // catch 时 onTurnStatus 终态与桌面通知被跳过，UI/WS 永远停在 running。
      // 现顶层 catch 统一广播 failed + 轮结束通知（ok:false）。
      final dir = await _tempDir('a1-3-persist-fail-');
      final chats = _FlakyPersistStore();
      final cps = CheckpointStore();
      final notifier = _RecordingNotifier();
      final statuses = <({String status, String? reason})>[];
      final client = _ScriptedClient([
        [AgentStreamEvent(content: '回答完成'), AgentStreamEvent(done: true)],
      ]);
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
        turnNotifier: notifier,
        onTurnStatus: (sid, status, {reason}) =>
            statuses.add((status: status, reason: reason)),
      );
      addTearDown(() async {
        chats.failNotify = false;
        runner.dispose();
        cps.dispose();
        chats.dispose();
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      client.holdFirstFrame = Completer<void>();
      final fut = runner.run(
        sessionId: sid,
        userText: '第一问',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      // 等首轮请求在途（帧0挂起中）：此刻轮首 user 消息已落盘（其
      // notifyListeners 已在故障开关置真前置跑完），随后的轮末 assistant
      // 落盘必抛。挂起期间注入故障，避免与真实完成时序竞速。
      for (var i = 0; i < 200 && client.requests.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      chats.failNotify = true;
      client.holdFirstFrame!.complete(); // 放行事件，轮内继续到轮末落盘
      // run() 顶层 catch 吞掉轮内异常：不抛出、正常返回。
      await fut;
      chats.failNotify = false;

      expect(statuses.map((s) => s.status), contains('running'),
          reason: 'A1-3：轮起状态照常广播');
      expect(statuses.last.status, 'failed',
          reason: 'A1-3：轮内异常必须收到 failed 终态（不再停在 running）');
      expect('${statuses.last.reason}', contains('内部异常'),
          reason: 'A1-3：failed 终态须带顶层兜底文案「内部异常：…」');
      expect(notifier.okCalls, [false],
          reason: 'A1-3：轮结束通知必须发出且 ok=false（成功通知被异常打断，'
              '由兜底路径补发失败通知）');
      // 持久化路径确为抛点：assistant 回复已 messages.add（notifyListeners
      // 抛错前完成），说明异常来自 addMessageTo 持久化链而非更早环节。
      expect(
        chats.sessionById(sid)!.messages
            .any((m) => m.role == 'assistant' && m.text.contains('回答完成')),
        isTrue,
        reason: 'A1-3：故障注入点为轮末 assistant 消息持久化（内存已入库）',
      );
    });
  });

  group('A1-4 轮末 drain 硬命令消费循环', () {
    test('A1-4 运行中排队的/compact走硬路由，不把字面量直送模型', () async {
      final dir = await _tempDir('a1-4-compact-queue-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final client = _ScriptedClient([
        [AgentStreamEvent(content: '好的，本轮完成'), AgentStreamEvent(done: true)],
      ]);
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
        turnNotifier: TurnNotifier(spawn: (_) async {}),
      );
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      // 预置历史（>compactKeepRecent=8），供 /compact 触发压缩有摘要边界。
      for (var i = 1; i <= 5; i++) {
        await chats.addMessageTo(
          sessionId: sid,
          msg: ChatMessage(role: 'user', text: '历史问题$i'),
        );
        await chats.addMessageTo(
          sessionId: sid,
          msg: ChatMessage(role: 'assistant', text: '历史回答$i'),
        );
      }
      // 运行前入队（与"在途时 queueMessage"同一轮末 drain 消费路径）。
      runner.queueMessage('/compact', sessionId: sid);

      await runner.run(
        sessionId: sid,
        userText: '开场白',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );

      // '/compact' 被硬路由消费：不产生第二次模型请求（不发字面量）。
      expect(client.requests, hasLength(1),
          reason: 'A1-4：排队 /compact 必须走硬路由，不产生携带它的模型请求');
      for (final req in client.requests) {
        final userJoined = req
            .where((m) => '${m['role']}' == 'user')
            .map((m) => '${m['content']}')
            .join('\n');
        expect(userJoined, isNot(contains('/compact')),
            reason: 'A1-4：任何模型请求的 user 消息不得包含 /compact 字面量');
      }
      expect(runner.pendingQueueOf(sid), isEmpty,
          reason: 'A1-4：排队 /compact 已被 drain 硬命令循环消费');
      // 源码断言（drain 硬命令循环形态）：连续硬命令消费循环存在，
      // /compact 走 compactManual、/review 走 _runReviewHardRoute。
      final src = File('lib/ai/agent_runner_run.dart').readAsStringSync();
      expect(src, contains('pendingMerged'),
          reason: 'A1-4：drain 须含连续硬命令消费循环（pendingMerged 变量）');
      expect(src, contains('compactManual'),
          reason: 'A1-4：排队 /compact 须路由到 compactManual');
      expect(src, contains('_runReviewHardRoute'),
          reason: 'A1-4：排队 /review 须路由到 _runReviewHardRoute');
    });
  });

  group('A1-5 dropSessionState 补清按会话桶', () {
    test('A1-5 删会话清mode桶回落全局并清理上下文分解与会话费用桶', () async {
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps);
      addTearDown(() {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      // 会话级切换：s1=Plan（桶值），s2 切 Agent 同时把全局改写为 agent，
      // s1 桶不受影响——modeOfSession('s1') 仍读桶值 plan。
      runner.setMode(AgentMode.plan, sessionId: 's1');
      runner.setMode(AgentMode.agent, sessionId: 's2');
      expect(runner.modeOfSession('s1'), AgentMode.plan,
          reason: 'A1-5：前置——s1 的 mode 存于会话桶');
      expect(runner.mode, AgentMode.agent, reason: 'A1-5：全局 mode 为 agent');

      await runner.dropSessionState('s1');

      expect(runner.modeOfSession('s1'), AgentMode.agent,
          reason: 'A1-5：删会话后 mode 桶被清，modeOfSession 回落全局（agent）');
      // 源码断言：A1-5 新增两桶清理（dropSessionState 位于
      // agent_runner.dart 库的 part 文件 agent_runner_lifecycle.dart）。
      final src =
          File('lib/ai/agent_runner_lifecycle.dart').readAsStringSync();
      expect(src, contains('_contextBreakdownBySession.remove(sessionId)'),
          reason: 'A1-5：dropSessionState 须清理上下文分解桶');
      expect(src, contains('_sessionCostBySession.remove(sessionId)'),
          reason: 'A1-5：dropSessionState 须清理会话费用桶');
    });
  });

  group('A1-6 排队追问图片随轮续传（无 4 张硬上限）', () {
    test('A1-6 6图排队追问：本轮不注入、轮末整批续传且余量桶清空', () async {
      final dir = await _tempDir('a1-6-steer-images-');
      File('${dir.path}/hello.txt').writeAsStringSync('STEER-FILE-MARKER');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'r1',
              name: 'read_file',
              arguments: {'path': 'hello.txt'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '收到'), AgentStreamEvent(done: true)],
        // 轮末排队轮：6 张图随这一轮整批续传（脚本必须给答复，否则空流
        // 会触发空回复重试，把请求数推到 4）。
        [AgentStreamEvent(content: '收到图片'), AgentStreamEvent(done: true)],
      ]);
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
        turnNotifier: TurnNotifier(spawn: (_) async {}),
      );
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      final urls = [
        for (var i = 1; i <= 6; i++) 'data:image/png;base64,QUJD$i',
      ];

      client.holdFirstFrame = Completer<void>();
      final fut = runner.run(
        sessionId: sid,
        userText: '先看文件',
        provider: _provider(),
        model: _visionModel(),
        rootPath: dir.path,
      );
      // 等首轮请求发出（帧0挂起中），运行中带 6 图追问 re-entry 入队。
      for (var i = 0; i < 200 && client.requests.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(client.requests, isNotEmpty, reason: 'A1-6：前置——首轮请求已发出');
      await runner.run(
        sessionId: sid,
        userText: '追加6图提问',
        provider: _provider(),
        model: _visionModel(),
        rootPath: dir.path,
        imageDataUrls: urls,
      );
      client.holdFirstFrame!.complete();

      await fut;

      expect(client.requests, hasLength(3),
          reason: 'A1-6：首轮两步 + 轮末排队轮一次（排队消息不中途注入）');
      // 排队口径：前两次请求（当前回合）不得出现这条追问。
      for (final req in client.requests.take(2)) {
        expect(
          req.where((m) => '${m['content']}'.contains('追加6图提问')),
          isEmpty,
          reason: 'A1-6：排队消息不得中途打断当前回合',
        );
      }
      // step1 之后的排队轮请求：转向 user 消息为多模态（text + image_url）。
      final steerMsgs = client.requests[2]
          .where((m) => '${m['role']}' == 'user' && m['content'] is List)
          .toList();
      expect(steerMsgs, hasLength(1),
          reason: 'A1-6：排队轮请求应含一条多模态 user 消息');
      final content = (steerMsgs.first['content'] as List)
          .whereType<Map>()
          .toList();
      final steerText = content
          .firstWhere((e) => e['type'] == 'text')['text'] as String;
      expect(steerText, contains('追加6图提问'));
      // 硬上限已移除：6 张全部随本轮图片续传，不再只发 4 张。
      expect(steerText, contains('（排队追问附 6 张图片，已随本轮图片续传'),
          reason: 'A1-6：文案须按实际续传数（6）改写');
      final injectedUrls = content
          .where((e) => e['type'] == 'image_url')
          .map((e) => '${(e['image_url'] as Map)['url']}')
          .toList();
      expect(injectedUrls, urls,
          reason: 'A1-6：6 张图片全部随轮续传，且保持顺序');
      // 图片桶随本轮取尽即清空：base64 不再滞留至删会话。
      expect(runner.pendingImagesOf(sid), isEmpty,
          reason: 'A1-3：轮末无排队消息可绑时余量桶必须清空（base64 不滞留）');
      // 对话留痕：排队消息按改写后文案落库。
      expect(
        chats.sessionById(sid)!.messages.any(
            (m) => m.role == 'user' && m.text.contains('已随本轮图片续传')),
        isTrue,
        reason: 'A1-6：排队消息落盘文案同样标记图片续传',
      );
    });
  });

  group('A1-8 runSessionId 空串死分支删除', () {
    test('A1-8 死分支模式已不存在且drain读取按会话分桶队列', () {
      // run 入口已拦空会话（sessionById('')==null 即返回），runSessionId
      // 恒非空——原 `runSessionId.isEmpty ? pendingQueue.isEmpty : ...`
      // 为不可达死分支，已删除。
      final src = File('lib/ai/agent_runner_run.dart').readAsStringSync();
      expect(src.contains('runSessionId.isEmpty ? pendingQueue.isEmpty'),
          isFalse,
          reason: 'A1-8：runSessionId 空串死分支必须已从 run 文件删除');
      expect(src.contains('_pendingQueuesBySession[runSessionId]'), isTrue,
          reason: 'A1-8：轮末 drain 读取按会话分桶队列（_pendingQueuesBySession）');
    });
  });

  group('A1-T turn 域监听器防御', () {
    test('turn 域 notifyListeners 全部经 _notifyListenersSafe 防御（源码口径）',
        () {
      // 复现：run.dart 与 subagents.dart 的 notifyListeners 均有 A25/A2
      // try/catch 防御，turn 域 5 处（steer 注入/E4 网关截断自愈/length 重试/
      // 溢出裁剪重试/404 清链重试）此前裸调——UI 监听器抛错即可把可恢复
      // 路径折叠成整轮失败（steer 注入点落轮级 catch→整轮"请求失败"；
      // 重试 catch 块内抛出直接穿出重试循环）。现统一走 _notifyListenersSafe。
      final src = File('lib/ai/agent_runner_turn.dart').readAsStringSync();
      expect(src.contains('void _notifyListenersSafe()'), isTrue,
          reason: 'turn 域须有统一防御入口（与 run.dart A25 同口径）');
      expect('notifyListeners();'.allMatches(src).length, 1,
          reason: '防御入口外不得再有裸 notifyListeners() 调用');
      expect(src.contains('_notifyListenersSafe();'), isTrue,
          reason: '5 处调用点应替换为 _notifyListenersSafe()');
    });

    test('run.dart /review 入口同样发桌面完成通知（源码口径）', () {
      // 复现：/review 入口硬路由只发 WS finished，未调 notifyTurnFinished，
      // 与 520/809/828 终态路径行为不一致（排队消费的 /review 走正常出口
      // 会发，入口直发不发）。
      final src = File('lib/ai/agent_runner_run.dart').readAsStringSync();
      final reviewIdx = src.indexOf("userText.trim() == '/review'");
      expect(reviewIdx, greaterThanOrEqualTo(0));
      final afterReview = src.substring(reviewIdx);
      expect(afterReview.contains('notifyTurnFinished'), isTrue,
          reason: 'A3：/review 入口硬路由完成路径须发桌面完成通知');
      // 通知先于 return（漏斗顺序：状态广播 → 桌面通知 → return）。
      final notifyIdx = afterReview.indexOf('notifyTurnFinished');
      final returnIdx = afterReview.indexOf('return;');
      expect(returnIdx, greaterThan(notifyIdx),
          reason: 'A3：通知须在硬路由分支 return 之前发出');
    });
  });

  group('A13 瞬态重试后网关截断自愈', () {
    test('重试后再遇截断仍触发自愈续写（sawTerminated 随重试复位）', () async {
      // 复现：首尝试 terminated 标记已到（无内容）后流中断（瞬态重试），
      // sawTerminated 恒 true——重试后网关截断（无 terminated 无
      // finish_reason）不再满足 `!sawTerminated`，半截回复被静默当正常
      // 完成。修复后每次尝试前复位 sawTerminated。
      final client = _TerminateDropThenTruncateClient();
      final dir = await _tempDir('a13-selfheal-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      await runner.run(
        sessionId: sid,
        userText: '问题',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      // 三次请求：①terminated+断流 ②瞬态重试（截断半截）③自愈续写。
      expect(client.requests, hasLength(3),
          reason: '重试后截断必须重新触发 E4 自愈第三次续写请求');
      expect(
        '${client.requests[2].last['content']}',
        contains('网关截断'),
        reason: '自愈请求须携带【系统提醒】续写提醒（sawTerminated 已复位）',
      );
    });
  });

  group('A1-LEN length 重试取消复查', () {
    test('流取消后 length 收尾：不再发请求且不追加消息对', () async {
      // 复现：length 简洁重试分支未复查取消态——流取消后 SSE 仍带
      // length 收尾时，旧代码追加 assistant+user 消息对并再请求一轮
      // （取消后继续烧请求、半截摘要被清空重来）。修复后与 E4 自愈
      // 分支同口径补取消判据：取消即终止重试直接收尾。
      final client = _CancelBeforeLengthClient();
      final dir = await _tempDir('a1-len-cancel-');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      // length 收尾事件已记录后才取消：复现"取消竞态下网关仍回 length"。
      client.onCancel = () => runner.requestCancel(sessionId: sid);
      await runner.run(
        sessionId: sid,
        userText: '写一篇长文',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(
        client.requests,
        hasLength(1),
        reason: 'A1-LEN：取消后 length 分支不得再发一轮请求',
      );
      final msgs = chats.sessionById(sid)!.messages;
      expect(
        msgs.where((m) => m.role == 'assistant'),
        hasLength(1),
        reason: '取消后不追加消息对：最终只落一条 assistant',
      );
      expect(
        msgs.last.text,
        '半截回复',
        reason: '半截内容作为最终回复原样落库（不被重试清空双份）',
      );
      expect(
        msgs.any((m) => m.text.contains('长度上限截断')),
        isFalse,
        reason: '取消后不得追加 length 提醒消息对',
      );
    });
  });
}

/// A1-LEN：length 收尾事件记录后、流关闭前取消会话——复现"流取消后
/// SSE 仍带 length 收尾"的竞态时序（取消检查在 length 记录之后才生效）。
class _CancelBeforeLengthClient extends AgentClient {
  _CancelBeforeLengthClient();

  void Function()? onCancel;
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
    yield AgentStreamEvent(content: '半截回复');
    // length 收尾先记录，再取消——取消竞态下网关仍回 length。
    yield AgentStreamEvent(finishReason: 'length');
    onCancel?.call();
  }
}

/// A13：首尝试 terminated 后流中断（瞬态重试），重试后网关截断
/// （无 terminated 无 finish_reason）——验证自愈仍触发。
class _TerminateDropThenTruncateClient extends AgentClient {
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
    final idx = requests.length - 1;
    if (idx == 0) {
      // 首尝试：协议 terminated 标记已到（无内容——contentBuf 保持空，
      // 瞬态重试条件成立），随后流中断。
      yield AgentStreamEvent(terminated: true);
      throw http.ClientException(
        'Connection closed while receiving data',
      );
    }
    // 重试：网关截断——半截内容、done 但无 terminated、无 finishReason。
    yield AgentStreamEvent(content: '半截回复', done: true);
  }
}
