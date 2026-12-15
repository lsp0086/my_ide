// Aider 式 watch mode 回归（B1）：AI!/AI? 注释保存触发入站请求、AI? 仅
// 提问（Plan 只读语义）、开关关闭零触发、同一注释去重、纯分发函数解析。
// 测试不写轮次标签（迭代规则），按能力命名。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/watch_mode.dart';
import 'package:my_ide/settings/secret_vault.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory root;
  final triggers = <WatchAiTrigger>[];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('agent-watch-mode-');
    triggers.clear();
    SecretVault.setTestSupportDir(root.path);
    SecretVault.setTestKeychain(available: false);
  });

  tearDown(() async {
    SecretVault.setTestSupportDir(null);
    SecretVault.setTestKeychain(available: null);
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  WatchModeService makeService() => WatchModeService(
        rootPath: root.path,
        onTrigger: triggers.add,
        debounce: const Duration(milliseconds: 10),
      );

  group('AI! 注释保存触发入站请求（含文件上下文）', () {
    test('写 // AI! 修复此函数 保存 → 触发一次，上下文含文件路径与该行', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'lib', 'util.dart'));
      await f.parent.create(recursive: true);
      await f.writeAsString(
        'int add(int a, int b) => a + b;\n// AI! 修复此函数\nreturn a + b;\n',
      );
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1, reason: 'AI! 保存触发一次入站请求');
      final t = triggers.single;
      expect(t.mode, 'AI!');
      expect(t.task, '修复此函数');
      expect(t.filePath, p.join('lib', 'util.dart'));
      expect(t.line, 2);
      // 触发即走会话管线（edit 语义 → Agent 可写模式）。
      expect(t.sessionModeIntent, 'edit');
      final text = t.queuedText();
      // 上下文含文件路径 + 行号定位 + 指令行本身 + 附近代码行。
      expect(text, contains('${p.join('lib', 'util.dart')}:2'));
      expect(text, contains('修复此函数'));
      expect(text, contains('int add(int a, int b) => a + b;'),
          reason: '上下文含注释行附近代码');
      // 入站文本按远控入站同口径包 UNTRUSTED_DATA 围栏。
      expect(text, contains('[UNTRUSTED_DATA source="watch:'));
      expect(text, contains('[/UNTRUSTED_DATA]'));
      // AI! 执行语义。
      expect(text, contains('执行任务'));
      svc.dispose();
    });

    test('接线：onTrigger 经 _sendMessage 全链路入会话（源码断言）', () {
      final src = File('lib/ui/ide_shell_chat.dart').readAsStringSync();
      expect(src.contains('WatchModeService('), isTrue);
      // 空闲走发送全链路（新建/复用会话，provider/model/落盘同源）。
      expect(src.contains('unawaited(_sendMessage());'), isTrue);
      // 在途走入队追问。
      expect(src.contains('runner.queueMessage(t.queuedText()'), isTrue);
    });
  });

  group('AI? 仅提问模式（不执行写工具）', () {
    test('写 // AI? 问题 保存 → ask 语义：入站文本仅答疑、无执行指令', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'util.py'));
      await f.writeAsString('# AI? 这个函数干嘛的\ndef f(): pass\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1);
      final t = triggers.single;
      expect(t.mode, 'AI?');
      expect(t.task, '这个函数干嘛的');
      // ask 语义：接线按 Plan（只读）模式跑，写类工具被现有门禁拒绝。
      expect(t.sessionModeIntent, 'ask');
      final text = t.queuedText();
      expect(text, contains('仅答疑'));
      expect(text, contains('不改动文件'));
      expect(text, isNot(contains('执行任务')), reason: '无写盘指令');
      expect(text, contains('util.py:1'));
      svc.dispose();
    });

    test('接线：ask→Plan / edit→Agent 会话模式映射（源码断言）', () {
      final src = File('lib/ui/ide_shell_chat.dart').readAsStringSync();
      // 第6轮教训：dart format 会把三元拆行——只认结构不认格式。
      expect(
        RegExp(r"t\.sessionModeIntent == 'ask'\s*\?\s*AgentMode\.plan\s*:\s*AgentMode\.agent")
            .hasMatch(src),
        isTrue,
        reason: 'AI? 复用现有 Plan 门禁（读可用/写拒绝）',
      );
    });
  });

  group('watchMode 关闭 → 零触发', () {
    test('设置键 agent.watchMode 默认关；shouldStartWatcher 关闭即不挂监听', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SettingsStore.init();
      expect(store.agentWatchMode, isFalse, reason: '默认关闭');
      await store.setAgentWatchMode(true);
      expect(store.agentWatchMode, isTrue);
      await store.setAgentWatchMode(false);
      expect(store.agentWatchMode, isFalse);

      // 门禁纯函数：关闭或未开项目均不挂 watcher（零触发）。
      expect(
        WatchAiComment.shouldStartWatcher(enabled: false, rootPath: '/r'),
        isFalse,
      );
      expect(
        WatchAiComment.shouldStartWatcher(enabled: true, rootPath: null),
        isFalse,
      );
      expect(
        WatchAiComment.shouldStartWatcher(enabled: true, rootPath: '/r'),
        isTrue,
      );
    });

    test('接线：开关读取 agentWatchMode 并经门禁函数再挂 watcher（源码断言）', () {
      final src = File('lib/ui/ide_shell_chat.dart').readAsStringSync();
      expect(src.contains('settings.agentWatchMode'), isTrue);
      expect(src.contains('WatchAiComment.shouldStartWatcher('), isTrue);
    });
  });

  group('同一注释去重不重复触发', () {
    test('同一文件同一注释重复保存只触发一次；注释行删除后不再触发', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'main.dart'));
      const withTrigger = 'void main() {}\n// AI! 修复此函数\n';
      // 第一次保存：触发。
      await f.writeAsString(withTrigger);
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1);
      // 触发后注释被移除（防重复触发的源头）。
      expect(await f.readAsString(), 'void main() {}\n');
      // 同一编辑 burst 的重复事件：指纹去重，不重复触发。
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1, reason: '同指纹不重复触发');
      // 恢复同内容再保存：仍同指纹，不重复触发。
      await f.writeAsString(withTrigger);
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1, reason: '同一注释（文件+行号+任务）只触发一次');
      // 注释行删除（普通内容保存）：不再触发。
      await f.writeAsString('void main() {}\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1, reason: '注释行删除后不再触发');
      // 改注释内容 = 新指纹，再触发。
      await f.writeAsString('void main() {}\n// AI! 顺便补测试\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 2, reason: '新指令视为新触发');
      svc.dispose();
    });
  });

  group('纯分发函数解析（多行/中英/同行双标记）', () {
    test('多行文件取首个命中行，行号 1 基', () {
      final d = WatchAiComment.dispatch(
        ['int a = 1;', '// AI! 修复此函数', 'int b = 2;'],
        path: 'a.dart',
      );
      expect(d.trigger, 'edit');
      expect(d.prompt, '修复此函数');
      expect(d.lineNo, 2);
      expect(d.path, 'a.dart');
    });

    test('中文与英文注释、多种注释前缀', () {
      final zh = WatchAiComment.dispatch(['# AI? 这个函数干嘛的']);
      expect(zh.trigger, 'ask');
      expect(zh.prompt, '这个函数干嘛的');

      final en = WatchAiComment.dispatch(['// AI! fix this function']);
      expect(en.trigger, 'edit');
      expect(en.prompt, 'fix this function');

      final sql = WatchAiComment.dispatch(['-- AI! add index on users(id)']);
      expect(sql.trigger, 'edit');
      expect(sql.prompt, 'add index on users(id)');
    });

    test('同一行同时含 AI! 与 AI? 按 AI!（写）优先', () {
      // AI! 在前：直接命中 AI!。
      final bangFirst = WatchAiComment.dispatch(['// AI! 修复 AI? 是啥']);
      expect(bangFirst.trigger, 'edit');
      expect(bangFirst.prompt, '修复 AI? 是啥');
      // AI? 在前：仍按 AI!（写）优先。
      final qFirst = WatchAiComment.dispatch(['// AI? 这个函数干嘛的 AI! 修一下']);
      expect(qFirst.trigger, 'edit', reason: '同行双标记按 AI! 优先');
      expect(qFirst.prompt, '修一下');
    });

    test('无触发/空指令/行中 AI 字样返回 trigger null', () {
      expect(WatchAiComment.dispatch(['普通代码']).trigger, isNull);
      expect(WatchAiComment.dispatch(['// AI!']).trigger, isNull,
          reason: '空 AI! 不触发（防误伤）');
      expect(WatchAiComment.dispatch(['final ai = AIModel(); // AI 助手']).trigger,
          isNull, reason: '行中注释与无标记 AI 不触发');
      expect(WatchAiComment.dispatch(['// AI? AI!']).trigger, isNull,
          reason: '双标记剔除后无指令不触发');
    });

    test('scan 与 dispatch 同源：scan 附带附近代码上下文', () {
      final scan = WatchAiComment.scan('a\nb\n// AI! 修它\nc\nd\n');
      expect(scan, isNotNull);
      expect(scan!.mode, 'AI!');
      expect(scan.line, 3);
      expect(scan.context, contains('b'));
      expect(scan.context, contains('c'));
      expect(scan.context, isNot(contains('修它')), reason: '上下文不含触发行自身');
    });
  });
}
