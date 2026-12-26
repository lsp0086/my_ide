// review 只读审查闭环 + Plan 计划工件 + 运行中转向 steer 回归。
// 校验标准（任务清单 G 节）：
// G1：/review 触发只读派生（子 Agent 请求真实到达且工具集只读/无写工具调用）、
//     结果进对话气泡、写路径零调用（工作区文件零改动、主循环零模型请求）。
// G2：Plan 模式跑一轮后 .my_ide/plans/ 出现计划文件且可回读（含待办映射）；
//     轮首提示注入最近计划摘要（第二次请求的 system 消息含摘要片段与围栏）。
// G3：运行中发消息在下一步工具调用前已入上下文（第二次模型请求 messages 含
//     steer 文本）且不新建会话（sessionId 不变）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart' show todoSessionFileName;
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/diagnostics/turn_notifier.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/ai/usage_ledger.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A3：记录轮结束通知 ok 取值（注入 no-op spawn，不弹真实桌面通知）。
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

AiProviderConfig _provider([int? port]) => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: port == null
          ? 'http://127.0.0.1'
          : 'http://127.0.0.1:$port/v1/chat/completions',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 按调用序回放脚本的假客户端：记录每次请求收到的 messages 与 sessionId，
/// done 事件自动补 terminated 标记（与真实协议形态一致，避免 runner 的
/// "切断自愈"把脚本完成当网关切断多发续写）。
/// [gatedRequestIndex]/[doneGate]：请求序号命中时 done 事件前挂起（G3
/// 在途注入竞态用：让首步流停在新模型请求中途，测试在在途期发转向输入）。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;
  final List<List<Map<String, dynamic>>> requests = [];
  final List<String> sessionIds = [];
  int? gatedRequestIndex;
  Completer<void>? doneGate;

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
    sessionIds.add(sessionId);
    final idx = requests.length - 1;
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      if (event.done && gatedRequestIndex == idx && doneGate != null) {
        await doneGate!.future;
      }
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

/// 本地回环端点：记录子 Agent 的每次请求体（messages/tools 供断言），
/// 统一回 SSE 文本（发现清单）。返回 (server, 请求体列表)。
Future<(HttpServer, List<Map<String, dynamic>>)> _startSubagentServer(
  String content,
) async {
  final subRequests = <Map<String, dynamic>>[];
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    try {
      final body = await utf8.decoder.bind(req).join();
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) subRequests.add(decoded);
      } catch (_) {}
    } catch (_) {}
    final sse = 'data: {"choices":[{"delta":{"content":${jsonEncode(content)}}}],'
            '"usage":{"prompt_tokens":100,"completion_tokens":20}}\n\n'
        'data: [DONE]\n\n';
    try {
      req.response.headers.contentType = ContentType('text', 'event-stream');
      req.response.statusCode = 200;
      req.response.add(utf8.encode(sse));
      await req.response.close();
    } catch (_) {}
  });
  return (server, subRequests);
}

Future<Directory> _tempDir(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

void main() {
  setUpAll(() async {
    // run() 轮首与子 Agent 路径会触碰 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('G1 /review 只读审查闭环', () {
    test('/review 触发只读子Agent审查：结果进气泡、工具集只读、写路径零调用',
        () async {
      final dir = await _tempDir('g1-review-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      // git 仓：init + 首提交 + 工作区改动 → git diff HEAD 非空（优先来源）。
      Future<void> git(List<String> args) async {
        final r = await Process.run('git', args, workingDirectory: dir.path);
        if (r.exitCode != 0) {
          fail('git ${args.join(" ")} 失败：${r.stderr}');
        }
      }

      await git(['init']);
      await git(['config', 'user.email', 't@example.com']);
      await git(['config', 'user.name', 'tester']);
      final a = File('${dir.path}/lib/a.dart')..createSync(recursive: true);
      a.writeAsStringSync('int add(int a, int b) => a + b;\n');
      await git(['add', '-A']);
      await git(['commit', '-m', 'init']);
      a.writeAsStringSync(
        'int add(int a, int b) => a + b;\nint div(int a, int b) => a ~/ b;\n',
      );
      final contentBeforeRun = a.readAsStringSync();

      const finding = '- lib/a.dart:2 — 未处理除零风险 — 建议 对除数判零后抛错';
      final (server, subRequests) = await _startSubagentServer(finding);
      addTearDown(() async => server.close(force: true));

      final client = _ScriptedClient(const []);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final notifier = _RecordingNotifier();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
        turnNotifier: notifier,
      );
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      await runner.run(
        sessionId: sid,
        userText: '/review',
        provider: _provider(server.port),
        model: _model(),
        rootPath: dir.path,
      );

      // 内置拦截：主循环零模型请求（不走 skill 发现/模型工具流）。
      expect(client.requests, isEmpty, reason: 'G1：/review 不得进主循环模型请求');
      // A3：入口直发 /review 同样发桌面完成通知（ok:true）——此前仅
      // WS finished，与 520/809/828 终态路径行为不一致。
      expect(notifier.okCalls, contains(true),
          reason: 'A3：/review 入口硬路由完成须发桌面完成通知');
      // 只读派生发生：审查子 Agent 请求真实到达本地端点。
      expect(subRequests, isNotEmpty, reason: 'G1：/review 必须派生只读子 Agent');
      // 工具集只读：schema 名单不得含写/执行/派生/外联类工具。
      final toolNames = <String>{
        for (final req in subRequests)
          for (final t in (req['tools'] as List? ?? const []))
            '${((t as Map)['function'] as Map)['name']}',
      };
      expect(toolNames, contains('read_file'),
          reason: 'G1：审查子 Agent 至少供给只读工具');
      const writeLike = {
        'write_file', 'edit_file', 'apply_patch', 'delete_file', 'make_dir',
        'move_file', 'copy_file', 'set_executable', 'run_command', 'todo_write',
        'spawn_subagent', 'fetch_url', 'terminal_create', 'terminal_write',
      };
      expect(toolNames.intersection(writeLike), isEmpty,
          reason: 'G1：审查子 Agent 工具集必须只读（无写工具）');
      // 审查任务上下文带 git diff HEAD 内容。
      expect(jsonEncode(subRequests.first['messages']), contains('div'),
          reason: 'G1：审查任务必须带当前轮 diff（git diff HEAD 优先）');
      // 结果以普通助手气泡回显。
      final msgs = chats.sessionById(sid)!.messages;
      expect(msgs.first.role, 'user');
      expect(msgs.first.text, '/review');
      expect(msgs.last.role, 'assistant');
      expect(msgs.last.text, contains('【代码审查'));
      expect(msgs.last.text, contains('未处理除零风险'),
          reason: 'G1：发现清单（文件:行 与建议）必须进对话气泡');
      // 写路径零调用：审查流程不改写工作区文件。
      expect(a.readAsStringSync(), contentBeforeRun,
          reason: 'G1：审查零写路径（工作区文件不被改写）');
    });

    test('/review 审查子Agent用量入 UsageLedger（不随轮清零漏计）', () async {
      // /review 硬路由不走 _runAgentTurn 的轮末 _recordTurnUsage：子代理
      // 结算进会话桶的 token 此前既不进账本也不进日费用，下一轮轮首清零
      // 即静默丢弃。修复后 /review 收尾同样并入账本。
      final dir = await _tempDir('g1-review-usage-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final a = File('${dir.path}/lib/a.dart')..createSync(recursive: true);
      a.writeAsStringSync('int add(int a, int b) => a + b;\n');

      const finding = '- lib/a.dart:1 — 示例发现 — 建议 保持现状';
      final (server, subRequests) = await _startSubagentServer(finding);
      addTearDown(() async => server.close(force: true));

      // 账本按日累计且 prefs 为测试级共享：先清空再做精确断言。
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(UsageLedger.prefsKey);

      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: _ScriptedClient(const []),
      );
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      // 预置触点文件（diff 来源回退口径：最近 assistant 的 files）。
      await chats.addMessageTo(
        sessionId: sid,
        msg: ChatMessage(role: 'assistant', text: '改过 a.dart', files: [
          'lib/a.dart',
        ]),
      );

      await runner.run(
        sessionId: sid,
        userText: '/review',
        provider: _provider(server.port),
        model: _model(),
        rootPath: dir.path,
      );

      expect(subRequests, isNotEmpty, reason: '审查子 Agent 必须已派生');
      // 子代理端点 usage 固定 100/20（_startSubagentServer 桩）。
      // 账本落盘 prefs（_days 私有），直接读 usageLedger JSON 断言。
      final raw = (await SharedPreferences.getInstance())
          .getString(UsageLedger.prefsKey);
      expect(raw, isNotNull, reason: '/review 后账本必须已落盘');
      final days = ((jsonDecode(raw!) as Map)['days'] ?? const {}) as Map;
      final entry = days[UsageLedger.dayKey()];
      expect(entry, isNotNull, reason: '/review 后当日账本必须有记录');
      expect((entry as Map)['promptTokens'], 100,
          reason: '审查子代理 prompt 用量必须入账本');
      expect(entry['completionTokens'], 20,
          reason: '审查子代理 completion 用量必须入账本');
    });
  });

  group('G2 计划工件落盘', () {
    test('Plan模式产出计划工件可回读且下轮轮首注入计划摘要', () async {
      final dir = await _tempDir('g2-plans-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      // 预置待办清单（todo_write 落盘格式）→ 计划工件须含映射节。
      // TASK-LIST：按会话隔离，落盘 .my_ide/todos/<sid>.json。
      final chats = ChatStore();
      final cps = CheckpointStore();
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      Directory('${dir.path}/.my_ide/todos').createSync(recursive: true);
      File(
        '${dir.path}/.my_ide/todos/${todoSessionFileName(sid)}',
      ).writeAsStringSync(
        jsonEncode([
          // 全部 completed：轮末「任务清单完成度守卫」会把仍有 pending 的
          // 完成轮改判为「清单未完成」并自动续轮（用户口径：清单没做完
          // 不算一轮做完），Plan 工件只在「完成」轮落盘——这里验的是
          // 计划工件的待办映射节，故清单本身须已收尾。
          {'id': 't1', 'content': '重构读取入口', 'status': 'completed'},
        ]),
      );

      final client = _ScriptedClient([
        [
          AgentStreamEvent(content: '第一步：读 a.dart 现状\n第二步：重构读取入口\n第三步：补测试'),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '按计划执行完成'), AgentStreamEvent(done: true)],
      ]);
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });

      // Plan 模式请求：产出计划。
      runner.setMode(AgentMode.plan);
      await runner.run(
        sessionId: sid,
        userText: '做个计划',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );

      // plans/ 目录出现计划文件且可回读（含计划原文与待办映射节）。
      final plansDir = Directory('${dir.path}/.my_ide/plans');
      expect(plansDir.existsSync(), isTrue, reason: 'G2：Plan 轮必须产出 plans 目录');
      final plans = plansDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.md'))
          .toList();
      expect(plans, hasLength(1), reason: 'G2：本轮恰落一份计划工件');
      final planText = plans.first.readAsStringSync();
      expect(planText, contains('第一步：读 a.dart 现状'),
          reason: 'G2：计划工件可回读模型产出原文');
      expect(planText, contains('待办映射'), reason: 'G2：有待办清单时须含映射节');
      expect(planText, contains('重构读取入口'));

      // Agent 模式请求：轮首注入最近计划摘要（围栏化 system 消息）。
      runner.setMode(AgentMode.agent);
      await runner.run(
        sessionId: sid,
        userText: '继续执行',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(client.requests, hasLength(2));
      final req2 = client.requests[1];
      final planMsgs = req2
          .where(
            (m) =>
                '${m['role']}' == 'system' &&
                '${m['content']}'.contains('source="plan"'),
          )
          .toList();
      expect(planMsgs, isNotEmpty,
          reason: 'G2：轮首提示必须注入最近计划摘要（UNTRUSTED 围栏）');
      expect('${planMsgs.first['content']}', contains('第一步：读 a.dart 现状'));
    });
  });

  group('G3 运行中排队追问（不再中途 steer）', () {
    test('运行中新输入排队、本轮不被打断、轮末作为新消息消费且不新建会话', () async {
      final dir = await _tempDir('g3-steer-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      File('${dir.path}/a.txt').writeAsStringSync('hello\n');
      final client = _ScriptedClient([
        [
          AgentStreamEvent(content: '先读文件'),
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'c1',
              name: 'read_file',
              arguments: {'path': 'a.txt'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '已按新指令调整'), AgentStreamEvent(done: true)],
        // 注入失效（缺陷形态）时才会到达的第 3 个请求。
        [AgentStreamEvent(content: '不应到此'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      // 首步流挂起在 done 事件前（模拟在途模型请求）。
      client.gatedRequestIndex = 0;
      client.doneGate = Completer<void>();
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
      expect(client.requests, isNotEmpty, reason: 'G3：首个模型请求已发出');

      // 运行中发新输入：不入新会话，入当前会话队列（steer 注入源）。
      await runner.run(
        sessionId: sid,
        userText: '转向：改为只关注错误处理',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(runner.pendingQueueOf(sid), isNotEmpty,
          reason: 'G3：运行中输入先入队（对齐 Trae/Codex，不中途打断本轮）');

      client.doneGate!.complete();
      await fut;

      // 排队口径（本轮实现）：在途轮内不注入——本轮两步请求都不含转向文本；
      // 本轮走完后由轮末 drain 作为一条新 user 消息起下一轮（第 3 次请求）。
      expect(client.requests.length, 3,
          reason: 'G3：首轮两步 + 轮末排队轮一次，不多发请求');
      final steerText = '转向：改为只关注错误处理';
      for (final req in client.requests.take(2)) {
        expect(
          req.where((m) => '${m['content']}'.contains(steerText)),
          isEmpty,
          reason: 'G3：排队消息不得在中途注入当前回合（Trae/Codex 口径）',
        );
      }
      final req3 = client.requests[2];
      final steerMsgs = req3
          .where((m) => '${m['content']}'.contains(steerText))
          .toList();
      expect(steerMsgs, isNotEmpty, reason: 'G3：轮末排队轮必须带上转向文本');
      expect('${steerMsgs.first['role']}', 'user');
      expect(
        '${steerMsgs.first['content']}',
        isNot(contains('【运行中转向】')),
        reason: 'G3：中途转向包装已随 steer 移除，排队消息按普通用户消息续轮',
      );
      // 不新建会话：三次请求同 sessionId。
      expect(client.sessionIds, [sid, sid, sid]);
      // 队列被 steer 消费：不残留、轮末不重复注入。
      expect(runner.pendingQueueOf(sid), isEmpty);
      // 转向消息随当前会话落盘（不入新会话）。
      final stored = chats
          .sessionById(sid)!
          .messages
          .where((m) => m.text.contains('转向：改为只关注错误处理'))
          .toList();
      expect(stored, isNotEmpty, reason: 'G3：转向消息归入当前会话历史');
      final last = chats.sessionById(sid)!.messages.last;
      expect(last.role, 'assistant');
    });
  });

  group('A1 末步正常终答不误标最大步数', () {
    test('末步无工具调用的完成轮：排队追问被消费且 Plan 工件落盘', () async {
      final dir = await _tempDir('a1-maxsteps-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      // 末步纯文本终答（无 tool_calls）：缺陷形态下步首无条件置位
      // reachedMaxSteps 会把 stopReason 改写"达到最大步数"，追问不消费、
      // Plan 工件不落盘。
      final client = _ScriptedClient([
        [
          AgentStreamEvent(content: '第一步：读现状\n第二步：重构\n第三步：补测试'),
          AgentStreamEvent(done: true),
        ],
        [
          AgentStreamEvent(content: '追问答复：第二步细化如下'),
          AgentStreamEvent(done: true),
        ],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      runner.setMode(AgentMode.plan);
      // 首步流挂起在 done 前（模拟在途模型请求），在途期注入排队追问。
      client.gatedRequestIndex = 0;
      client.doneGate = Completer<void>();
      final fut = runner.run(
        sessionId: sid,
        userText: '做个计划',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      for (var i = 0; i < 100 && client.requests.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(client.requests, isNotEmpty, reason: 'A1：首个模型请求已发出');

      await runner.run(
        sessionId: sid,
        userText: '追问：细化第二步',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      expect(runner.pendingQueueOf(sid), isNotEmpty, reason: 'A1：运行中追问先入队');

      client.doneGate!.complete();
      await fut;

      // 末步无工具调用 → stopReason 保持"完成" → 追问被 drain 成下一轮。
      expect(client.requests.length, 2,
          reason: 'A1：完成轮必须消费排队追问（滞留队列即缺陷仍在）');
      expect(runner.pendingQueueOf(sid), isEmpty, reason: 'A1：追问已消费不留队');
      final followup = client.requests[1].lastWhere(
        (m) => '${m['role']}' == 'user',
      );
      expect('${followup['content']}', contains('追问：细化第二步'),
          reason: 'A1：追问文本作为下一轮用户输入');
      // Plan 工件：仅 stopReason=='完成' 落盘（缺陷形态下不落盘）。
      final plansDir = Directory('${dir.path}/.my_ide/plans');
      expect(plansDir.existsSync(), isTrue, reason: 'A1：完成轮必须落盘 Plan 工件');
      final plans = plansDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.md'))
          .toList();
      expect(plans, isNotEmpty, reason: 'A1：plans/ 至少一份工件');
      // 两个完成轮各落一份工件，listSync 顺序不定：任一含 turn1 计划原文即可。
      final planTexts = [for (final f in plans) f.readAsStringSync()];
      expect(planTexts.any((t) => t.contains('第一步：读现状')), isTrue,
          reason: 'A1：工件含模型计划原文');
    });
  });

  group('A4 非视觉模型 steer 取尽文本清空图片桶', () {
    test('队列取尽且图片未随轮消费：图片桶同步清空不滞留', () async {
      final dir = await _tempDir('a4-steer-img-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      File('${dir.path}/a.txt').writeAsStringSync('hello\n');
      final client = _ScriptedClient([
        [
          AgentStreamEvent(content: '先读文件'),
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'c1',
              name: 'read_file',
              arguments: {'path': 'a.txt'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '已按新指令调整'), AgentStreamEvent(done: true)],
        // 缺陷形态下图片滞留不产生第 3 请求，仅作冗余兜底。
        [AgentStreamEvent(content: '不应到此'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      client.gatedRequestIndex = 0;
      client.doneGate = Completer<void>();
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
      expect(client.requests, isNotEmpty, reason: 'A4：首个模型请求已发出');

      // 运行中带图追问（_model() 未开 supportsVision → 非视觉模型）。
      await runner.run(
        sessionId: sid,
        userText: '转向：看这张图',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
        imageDataUrls: const ['data:image/png;base64,iVBORw0KGgo='],
        imageRefsForStorage: const ['asset:a4.png'],
      );
      expect(runner.pendingImagesOf(sid), isNotEmpty, reason: 'A4：带图追问图片先入桶');

      client.doneGate!.complete();
      await fut;

      // 排队口径（本轮实现）：在途轮不注入；本轮走完后轮末 drain 把文本
      // 作为新 user 消息起下一轮；非视觉模型不随轮发图，提示落到助手消息。
      expect(runner.pendingQueueOf(sid), isEmpty, reason: 'A4：文本队列已被轮末消费');
      expect(runner.pendingImagesOf(sid), isEmpty,
          reason: 'A4：取尽文本后图片桶必须同步清空（base64 不滞留内存）');
      expect(client.requests.length, 3,
          reason: 'A4：首轮两步 + 轮末排队轮一次');
      for (final req in client.requests.take(2)) {
        expect(
          req.where((m) => '${m['content']}'.contains('转向：看这张图')),
          isEmpty,
          reason: 'A4：排队消息不得中途注入当前回合',
        );
      }
      final queuedReq = client.requests[2];
      final queuedMsgs = queuedReq
          .where((m) => '${m['content']}'.contains('转向：看这张图'))
          .toList();
      expect(queuedMsgs, isNotEmpty, reason: 'A4：轮末排队轮必须带上追问文本');
      expect(queuedMsgs.first['content'], isA<String>(),
          reason: 'A4：非视觉模型纯文本（不附 image_url）');
      final queuedContent = queuedMsgs.first['content'] as String;
      expect(queuedContent, isNot(contains('已随本轮图片续传')),
          reason: 'A2：非视觉模型不得宣称图片已随本轮发出（幻影图片）');
      expect(queuedContent, contains('当前模型未开启图片理解，已忽略'),
          reason: 'A2：丢弃排队图片需与实际请求同口径告知');
      expect(
        chats.sessionById(sid)!.messages.any(
          (m) => m.role == 'assistant' && m.text.contains('未开启图片理解'),
        ),
        isTrue,
        reason: 'A4：非视觉丢图须在助手收尾提示里告知用户',
      );
    });
  });

  group('A13 轮末 drain 图片随取尽条目消费', () {
    test('队列未取尽不消费图片桶：前 5 条不带图，取尽轮才配对续传', () async {
      // 复现：轮末 drain 取前 5 条文本却 remove 整个图片桶——第 6 条起的
      // 图片错绑进前 5 条。修复：对齐 _takeSteerInjection 的 queueEmptied
      // 守卫，图片只随被取尽的那一 drain 消费。
      final dir = await _tempDir('a13-drain-img-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      File('${dir.path}/a.txt').writeAsStringSync('hello\n');
      const dataUrl = 'data:image/png;base64,iVBORw0KGgo=';
      // 视觉模型：图片随轮进入请求（非视觉模型在请求构造处丢图，无法断言）。
      AiModelOption visionModel() =>
          AiModelOption(id: 'test-model', supportsVision: true);
      final client = _ScriptedClient([
        [AgentStreamEvent(content: '初始回复'), AgentStreamEvent(done: true)],
        // req1：合并前 5 条追问的轮（不带图）。
        [AgentStreamEvent(content: '已看前五条'), AgentStreamEvent(done: true)],
        // req2：第 6 条追问 + 取尽时的图片桶（6 张）。
        [AgentStreamEvent(content: '已看第六条'), AgentStreamEvent(done: true)],
        [AgentStreamEvent(content: '不应到此'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      // 初始轮挂起在首个请求 done 前，在途期排队 6 条带图追问。
      client.gatedRequestIndex = 0;
      client.doneGate = Completer<void>();
      final fut = runner.run(
        sessionId: sid,
        userText: '初始任务',
        provider: _provider(),
        model: visionModel(),
        rootPath: dir.path,
      );
      for (var i = 0; i < 100 && client.requests.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(client.requests, isNotEmpty, reason: '初始请求已发出');
      for (var i = 1; i <= 6; i++) {
        await runner.run(
          sessionId: sid,
          userText: '追问$i',
          provider: _provider(),
          model: visionModel(),
          rootPath: dir.path,
          imageDataUrls: const [dataUrl],
        );
      }
      expect(runner.pendingImagesOf(sid).length, 6,
          reason: '前置：6 张排队图片已入桶');

      client.doneGate!.complete();
      await fut;

      // drain1 取走 5 条文本但队列未取尽 → 图片桶不消费、不错绑：
      // req1 的合并轮为纯文本（无 image_url 部分），桶保留待取尽轮。
      expect(runner.pendingQueueOf(sid), isEmpty,
          reason: '两条 drain 后文本队列应消费完');
      expect(runner.pendingImagesOf(sid), isEmpty,
          reason: '取尽轮消费后图片桶清空');
      final mergedTurn = client.requests[1].last;
      expect(mergedTurn['role'], 'user');
      expect(mergedTurn['content'], isA<String>(),
          reason: 'A13：队列未取尽的合并轮必须纯文本，不带错绑图片');
      expect('${mergedTurn['content']}', contains('追问5'));
      expect('${mergedTurn['content']}', contains('将在队列取尽后随该轮图片续传'),
          reason: 'A13：未取图时续传标记同步改写，不宣称已随本轮续传');
      // 取尽轮（第 6 条）配对消费整桶：6 个 image_url 部分。
      final lastTurn = client.requests[2].last;
      expect(lastTurn['content'], isA<List>(),
          reason: 'A13：取尽轮图片随文本同轮续传');
      final imgParts = (lastTurn['content'] as List)
          .whereType<Map>()
          .where((p) => '${p['type']}' == 'image_url')
          .toList();
      expect(imgParts, hasLength(6),
          reason: 'A13：6 张排队图片在取尽轮一起消费（不进前 5 条合并轮）');
    });
  });
}
