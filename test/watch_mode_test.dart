// B2 Watch 模式回归：AI!/AI? 注释触发入队、触发注释移除、无注释不触发、
// 防重复触发、路径过滤。测试不写轮次标签（迭代规则），按能力命名。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/watch_mode.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  final triggers = <WatchAiTrigger>[];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('watch-mode-');
    triggers.clear();
  });

  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  WatchModeService makeService() => WatchModeService(
        rootPath: root.path,
        onTrigger: triggers.add,
        debounce: const Duration(milliseconds: 10),
      );

  group('WatchAiComment 扫描纯函数', () {
    test('AI! 与 AI? 双前缀识别与文本提取', () {
      final a = WatchAiComment.scan('int x = 1;\n// AI! 修复这个循环\nprint(x);');
      expect(a, isNotNull);
      expect(a!.mode, 'AI!');
      expect(a.task, '修复这个循环');
      expect(a.line, 2);
      expect(a.cleaned, 'int x = 1;\nprint(x);', reason: '触发注释行被移除');

      final q = WatchAiComment.scan('# AI? 这段函数做什么？\ndef f(): pass');
      expect(q, isNotNull);
      expect(q!.mode, 'AI?');
      expect(q.task, '这段函数做什么？');
      expect(q.cleaned, 'def f(): pass');
    });

    test('空指令不触发；无注释不触发；非注释行 AI 字样不触发', () {
      expect(WatchAiComment.scan('// AI!\nint y;'), isNull,
          reason: '空 AI! 不触发（防误伤）');
      expect(WatchAiComment.scan('int z = 0;'), isNull);
      expect(WatchAiComment.scan('final ai = AIModel(); // AI 助手'), isNull,
          reason: '注释内 AI 字样无 !/? 触发标记不触发');
      expect(WatchAiComment.scan('// AI! x'.replaceAll(' x', '')), isNull);
    });

    test('路径过滤：区外/.my_ide/.git/隐藏文件不扫', () {
      expect(WatchAiComment.isScannablePath('/r', '/r/a.txt'), isTrue);
      expect(WatchAiComment.isScannablePath('/r', '/r/.my_ide/x.json'), isFalse);
      expect(WatchAiComment.isScannablePath('/r', '/r/.git/config'), isFalse);
      expect(WatchAiComment.isScannablePath('/r', '/r/.env'), isFalse);
      expect(WatchAiComment.isScannablePath('/r', '/outside/a.txt'), isFalse);
    });
  });

  group('WatchModeService 触发链路', () {
    test('写入含 AI! 注释文件：触发入队 + 注释被移除 + 不重复触发', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'main.dart'));
      await f.writeAsString('void main() {}\n// AI! 给函数加注释\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1, reason: 'AI! 触发入队一次');
      expect(triggers.first.mode, 'AI!');
      expect(triggers.first.task, '给函数加注释');
      expect(triggers.first.filePath, 'main.dart');
      expect(await f.readAsString(), 'void main() {}\n',
          reason: '触发注释被自动移除');
      // 同一编辑 burst 的重复事件不重复入队（指纹去重）。
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1, reason: '同指纹不重复触发');
      svc.dispose();
    });

    test('AI? 走答疑：触发文本语义为仅答疑', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'util.py'));
      await f.writeAsString('# AI? 这个正则匹配什么？\nimport re\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1);
      expect(triggers.first.mode, 'AI?');
      expect(triggers.first.queuedText(), contains('仅答疑'));
      expect(triggers.first.queuedText(), contains('util.py:1'));
      expect(await f.readAsString(), 'import re\n', reason: '答疑注释同样被移除');
      svc.dispose();
    });

    test('无注释/区外/忽略路径/超限文件不触发', () async {
      final svc = makeService();
      final plain = File(p.join(root.path, 'plain.txt'));
      await plain.writeAsString('普通内容，无 AI 注释');
      svc.handleEventForTest(plain.path);
      final ignored = File(p.join(root.path, '.my_ide', 'chat.json'));
      await ignored.parent.create(recursive: true);
      await ignored.writeAsString('// AI! 不应触发\n');
      svc.handleEventForTest(ignored.path);
      final outside = File(p.join(root.parent.path, 'out.txt'));
      await outside.writeAsString('// AI! 区外\n');
      svc.handleEventForTest(outside.path);
      final big = File(p.join(root.path, 'big.dart'));
      // 超限判别阈值即产品 maxFileBytes=1<<20（1MB）——注意运算优先级：
      // `1 << 20 + 10` 等于 `1 << 30`（约 1GB），会把用例写成 1GB 大文件，
      // Windows CI 上直接超 30s 用例超时。必须显式括号。
      await big.writeAsString('// AI! 超限\n${'x' * ((1 << 20) + 10)}');
      svc.handleEventForTest(big.path);
      await svc.processPendingForTest();
      expect(triggers, isEmpty, reason: '无注释/忽略路径/区外/超限均不触发');
      svc.dispose();
    });

    test('入会话文本：AI! 执行语义与定位', () {
      final t = WatchAiTrigger(
        mode: 'AI!',
        task: '实现搜索',
        filePath: 'lib/a.dart',
        line: 3,
      );
      expect(t.queuedText(), contains('执行任务'));
      expect(t.queuedText(), contains('lib/a.dart:3'));
      expect(t.queuedText(), contains('实现搜索'));
    });
  });

  group('A4 回写安全：原子替换/TOCTOU/指纹上界', () {
    test('回写走 tmp+rename：注释移除成功且无 .aiwatch.tmp 残留', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'a.dart'));
      await f.writeAsString('x = 1\n// AI! 加注释\ny = 2\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1);
      expect(await f.readAsString(), 'x = 1\ny = 2\n');
      expect(
        root.listSync().whereType<File>().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
        reason: '原子替换不得残留 tmp 文件',
      );
      svc.dispose();
    });

    test('源码口径：写前重读漂移复检 + 指纹 512 FIFO 上界', () {
      final src = File('lib/ai/watch_mode.dart').readAsStringSync();
      expect(src.contains('TOCTOU 复检 + 原子回写'), isTrue);
      expect(src.contains('_fingerprintCap = 512'), isTrue);
      expect(src.contains('_firedFingerprints.first'), isTrue,
          reason: 'FIFO 淘汰最旧指纹');
    });

    test('指纹超 512 后最旧被淘汰：同指纹可再次触发', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'b.dart'));
      // 造 513 个不同指纹（同 行:不同任务文本），随后首个指纹应已被淘汰。
      for (var i = 0; i < 513; i++) {
        await f.writeAsString('// AI! 任务$i\n');
        svc.handleEventForTest(f.path);
        await svc.processPendingForTest();
      }
      expect(triggers.length, 513);
      // 首个指纹已被 FIFO 淘汰：重新写回同任务可再次触发。
      await f.writeAsString('// AI! 任务0\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 514, reason: '超出 512 上界后最旧指纹被淘汰');
      svc.dispose();
    });
  });
}
