// 批次2（lib/ai 核心）修复回归：费用分桶/工作区摘除/dispose 防护/入队校验/
// background 收口/preview 门/删除幂等/白名单作用域隔离/审批超时可配/写链让位。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _NoopClient extends AgentClient {
  _NoopClient() : super();

  @override
  Stream<AgentStreamEvent> streamChatWithTools({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String? previousResponseId,
    String sessionId = '',
  }) async* {}
}

AgentRunner _runner(ChatStore chats) => AgentRunner(
      chats: chats,
      checkpoints: CheckpointStore(),
      client: _NoopClient(),
    );

PendingApproval _approval(String key) => PendingApproval(
      kind: 'command',
      title: '执行命令',
      detail: '\$ $key',
      trustKey: key,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('A3 日费用轮首快照按会话分桶', () {
    test('dayCostAtTurnStartOf 隔离读写，forget 后归零', () {
      final runner = _runner(ChatStore());
      runner.setDayCostAtTurnStart('s1', 9.0);
      runner.setDayCostAtTurnStart('s2', 1.0);
      expect(runner.dayCostAtTurnStartOf('s1'), 9.0);
      expect(runner.dayCostAtTurnStartOf('s2'), 1.0);
      runner.forgetDayCostState('s1');
      expect(runner.dayCostAtTurnStartOf('s1'), 0.0);
    });

    test('loadPricePer1KCached 连续调用同值（缓存命中不抛）', () async {
      final runner = _runner(ChatStore());
      final p1 = await runner.loadPricePer1KCached();
      final p2 = await runner.loadPricePer1KCached();
      expect(p1, p2);
    });
  });

  group('A4 切项目触发工作区缓存摘除钩子', () {
    test('loadForProject 换根时向上一根派发钩子', () async {
      final chats = ChatStore();
      final dropped = <String>[];
      chats.addWorkspaceDropHook((root) async {
        dropped.add(root);
      });
      final a = Directory.systemTemp.createTempSync('b2-a4-').path;
      final b = Directory.systemTemp.createTempSync('b2-a4b-').path;
      await chats.loadForProject(a);
      await chats.loadForProject(b);
      expect(dropped, [a]);
      await chats.loadForProject(null);
      expect(dropped, [a, b]);
    });
  });

  group('A5 disposeBackgroundTasks 后 execute 快速失败', () {
    test('拒绝执行且提示工具实例已释放', () async {
      final root = Directory.systemTemp.createTempSync('b2-a5-').path;
      final tools = AgentTools(rootPath: root);
      await File(p.join(root, 'a.txt')).writeAsString('x');
      await tools.disposeBackgroundTasks();
      final r = await tools.execute('read_file', {'path': 'a.txt'});
      expect(r.ok, isFalse);
      expect(r.output, contains('工具实例已释放'));
      expect(tools.toolsDisposed, isTrue);
    });
  });

  group('会话级 dispose 不误杀工具实例', () {
    test('会话清理后同工作区其他会话 read_file/write_file 正常', () async {
      final root = Directory.systemTemp.createTempSync('b1-session-dispose-').path;
      final tools = AgentTools(rootPath: root);
      await File(p.join(root, 'a.txt')).writeAsString('x');
      // 会话级清理：只摘该会话终端/后台任务，不得置位 disposed。
      await tools.disposeBackgroundTasks(sessionId: 'session-a');
      expect(tools.toolsDisposed, isFalse);
      final r = await tools.execute(
        'read_file',
        {'path': 'a.txt'},
        sessionId: 'session-b',
      );
      expect(r.ok, isTrue, reason: '会话级清理后 read_file 不应被判已释放');
      final w = await tools.execute(
        'write_file',
        {'path': 'b.txt', 'content': 'y'},
        sessionId: 'session-b',
      );
      expect(w.ok, isTrue, reason: '会话级清理后 write_file 不应被判已释放');
      // run_command 同实例新会话正常可用（B1 回归：会话取消链
      // cancelSessionCommands → disposeBackgroundTasks(sessionId) 不得
      // 置位 disposed 让该工作区所有工具恒返"工具实例已释放"）。
      final cmd = await tools.execute(
        'run_command',
        {'command': 'echo hi'},
        sessionId: 'session-b',
      );
      expect(cmd.ok, isTrue, reason: '会话级清理后 run_command 不应被判已释放：${cmd.output}');
      // 全局兜底路径仍置位快速失败。
      await tools.disposeBackgroundTasks();
      final r2 = await tools.execute('read_file', {'path': 'a.txt'});
      expect(r2.ok, isFalse);
      expect(r2.output, contains('工具实例已释放'));
    });
  });

  group('A1 媒体读有界化 + A7 静态服务拒符号链接', () {
    test('源码口径：_readMedia 走有界读且读后复检', () {
      final src = File(
        p.join('lib', 'ai', 'agent_tools_media.dart'),
      ).readAsStringSync();
      expect(src.contains('_readBounded(file, 8 * 1024 * 1024)'), isTrue);
      expect(src.contains('文件读取中增长超过 8MB，拒绝读取'), isTrue);
      expect(src.contains('await file.readAsBytes()'), isFalse);
    });

    test('源码口径：_serveStatic 对 link 目标 404', () {
      final src = File(
        p.join('lib', 'ai', 'mobile_bridge', 'mobile_bridge_server.dart'),
      ).readAsStringSync();
      final block = src.substring(
        src.indexOf('Future<void> _serveStatic'),
      );
      expect(
        block.contains('FileSystemEntity.typeSync(target, followLinks: false)'),
        isTrue,
        reason: 'isWithin 词法判定后必须补符号链接拒绝',
      );
    });
  });

  group('B18 queueMessage 对已删除会话丢弃', () {
    test('store 有列表时未知会话返回 0；空会话/存在会话正常', () async {
      final chats = ChatStore();
      final root = Directory.systemTemp.createTempSync('b2-q-').path;
      await chats.loadForProject(root);
      await chats.newChat(); // 常驻会话：保证 store 列表非空（校验才生效）
      await chats.newChat();
      final deletedId = chats.active?.id ?? '';
      await chats.deleteChat(deletedId);
      final runner = _runner(chats);
      expect(runner.queueMessage('hi', sessionId: deletedId), 0);
      expect(runner.queueMessage('hi'), 1);
      final liveId = chats.active?.id ?? '';
      expect(liveId.isNotEmpty, isTrue);
      expect(runner.queueMessage('hi', sessionId: liveId), 1);
    });
  });

  group('B19 background 半成品收口与 SSE 计数', () {
    test('responses 客户端不再发送 background 字段（源码口径）', () {
      final src = File(
        p.join('lib', 'ai', 'agent_client_responses.dart'),
      ).readAsStringSync();
      expect(src.contains("body['background']"), isFalse);
    });

    test('SSE 解析失败计数可查询', () {
      final before = AgentClient.sseParseFailureTotal;
      for (var i = 0; i < 52; i++) {
        AgentClient.logSseParseFailure('not-json-$i');
      }
      expect(AgentClient.sseParseFailureTotal, greaterThanOrEqualTo(before + 52));
    });
  });

  group('B12 写类 preview==null 不放行（源码口径）', () {
    test('exec_write 含拒绝分支', () {
      final src = File(
        p.join('lib', 'ai', 'tool_registry_exec_write.dart'),
      ).readAsStringSync();
      expect(
        src.contains('写类工具预览缺失（preview 为 null），已拒绝执行'),
        isTrue,
      );
    });
  });

  group('B11 delete 二次执行幂等', () {
    test('目标已不存在 → 幂等成功而非报错', () async {
      final root = Directory.systemTemp.createTempSync('b2-del-').path;
      final tools = AgentTools(rootPath: root);
      await File(p.join(root, 'g.txt')).writeAsString('x');
      final first = await tools.execute('delete_file', {'path': 'g.txt'});
      expect(first.ok, isTrue);
      final again = await tools.execute(
        'delete_file',
        {'path': 'g.txt', 'expectedTargetStat': 'file|10|1'},
      );
      expect(again.ok, isTrue);
      expect(again.output, contains('幂等'));
    });
  });

  group('B7 白名单按作用域互斥', () {
    test('切区后 A 区信任不泄漏到 B 区，回切仍可判', () async {
      final gate = ApprovalGate();
      gate.setWorkspace('/workspace/a');
      gate.beginRun(workspaceRoot: '/workspace/a');
      final f = gate.askApproval(_approval('k1'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await gate.trustPermanentlyAndApprove();
      expect(await f, isTrue);
      expect(await gate.isTrustedAsync('k1'), isTrue);
      gate.setWorkspace('/workspace/b');
      expect(await gate.isTrustedAsync('k1'), isFalse);
      // 回切 A：缓存或重读都应仍判信任（不得因缓存丢条目）。
      gate.setWorkspace('/workspace/a');
      expect(await gate.isTrustedAsync('k1'), isTrue);
    });
  });

  group('B18 审批超时时长可配', () {
    test('秒级钩子钳 60~3600，默认回 5 分钟', () {
      ApprovalGate.approvalTimeoutSecondsForTest = 30;
      expect(
        ApprovalGate.effectiveApprovalTimeout(),
        const Duration(seconds: 60),
      );
      ApprovalGate.approvalTimeoutSecondsForTest = 900;
      expect(
        ApprovalGate.effectiveApprovalTimeout(),
        const Duration(seconds: 900),
      );
      ApprovalGate.approvalTimeoutSecondsForTest = null;
      expect(
        ApprovalGate.effectiveApprovalTimeout(),
        ApprovalGate.approvalTimeout,
      );
    });

    test('prefs approvalTimeoutSeconds 默认 300、写读钳制', () async {
      await SettingsStore.init();
      final store = SettingsStore.instance;
      expect(store.approvalTimeoutSeconds, 300);
      await store.setApprovalTimeoutSeconds(99999);
      expect(store.approvalTimeoutSeconds, 3600);
      await store.setApprovalTimeoutSeconds(1);
      expect(store.approvalTimeoutSeconds, 60);
    });
  });

  group('B5/B6 落盘链健壮性（源码口径）', () {
    test('写链超时置墓碑且迟到任务 rename 前自检', () {
      final src = File(
        p.join('lib', 'ai', 'chat_store_models.dart'),
      ).readAsStringSync();
      expect(src.contains('_chainResetAt'), isTrue);
      expect(src.contains('_abandonSupersededWrite'), isTrue);
    });

    test('journal 回退写走 tmp+rename 而非直写', () {
      final src = File(
        p.join('lib', 'ai', 'chat_store_turn.dart'),
      ).readAsStringSync();
      final idx = src.indexOf('writeTurnJournal');
      expect(idx, greaterThanOrEqualTo(0));
      expect(src.contains('journal-tmp'), isTrue);
    });
  });

  group('A2 整轮异常分级（源码口径）', () {
    test('非网络类异常带栈入日志且落盘文本脱敏', () {
      final src = File(
        p.join('lib', 'ai', 'agent_runner_turn.dart'),
      ).readAsStringSync();
      expect(src.contains('整轮异常（非网络类，疑似实现缺陷）'), isTrue);
      expect(src.contains('AppLogger.redactSensitiveText'), isTrue);
    });
  });
}
