// B1 Aider 式 watch mode 回归：AI!/AI? 注释保存触发入站请求（含文件上下文
// 与 UNTRUSTED 围栏）、AI? 仅提问不写盘（入站文本带提问语义标记、无写盘
// 指令）、同一标记指纹去重（文件+行内容+行号，改行再触发）、注释前缀
// 不敏感（--/#/<!-- 等按文件类型均可）。测试不写轮次标签（迭代规则），
// 按能力命名。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/watch_mode.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  final triggers = <WatchAiTrigger>[];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('agent-watch-trigger-');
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

  group('B1 场景回归', () {
    test('场景一：AI! 保存→生成入站请求（UNTRUSTED 围栏 + 文件上下文）', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'lib', 'util.dart'));
      await f.parent.create(recursive: true);
      await f.writeAsString('int add(int a, int b) => a + b;\n// AI! 修复此函数\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1, reason: 'AI! 保存触发一次入站请求');
      final t = triggers.single;
      expect(t.mode, 'AI!');
      expect(t.filePath, p.join('lib', 'util.dart'));
      expect(t.line, 2);
      final text = t.queuedText();
      // 含文件上下文：相对路径 + 行号定位 + 标记行指令文本。
      expect(text, contains('${p.join('lib', 'util.dart')}:2'));
      expect(text, contains('修复此函数'));
      // 入站文本按远控入站同口径包 UNTRUSTED_DATA 围栏（注释内容不可信）。
      expect(
        text,
        contains('[UNTRUSTED_DATA source="watch:${p.join('lib', 'util.dart')}:2"]'),
      );
      expect(text, contains('[/UNTRUSTED_DATA]'));
      // AI! 语义：要求执行任务。
      expect(text, contains('执行任务'));
      svc.dispose();
    });

    test('场景二：AI? 仅提问不写盘——入站文本带提问语义标记、无写盘指令', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'util.py'));
      await f.writeAsString('# AI? 这个函数的时间复杂度是多少？\ndef f(): pass\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1);
      final t = triggers.single;
      expect(t.mode, 'AI?');
      final text = t.queuedText();
      // 提问语义标记：仅答疑。
      expect(text, contains('仅答疑'));
      // 无写盘指令：明确"不改动文件"，且不含执行任务语义。
      expect(text, contains('不改动文件'));
      expect(text, isNot(contains('执行任务')));
      // 文件上下文仍在。
      expect(text, contains('util.py:1'));
      expect(text, contains('这个函数的时间复杂度是多少？'));
      svc.dispose();
    });

    test('场景三：同一标记不重复触发（指纹=文件+行内容+行号），改行再触发', () async {
      final svc = makeService();
      final f = File(p.join(root.path, 'query.sql'));
      const content = 'SELECT id FROM users;\n-- AI! 给查询加覆盖索引\n';
      // SQL 注释前缀 `--`：注释前缀不敏感同样命中。
      await f.writeAsString(content);
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1, reason: '-- AI!（SQL 前缀）同样触发：前缀不敏感');
      // 同一标记再次保存（恢复同内容后重扫）：同指纹不重复触发。
      await f.writeAsString(content);
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1, reason: '同指纹（文件+行内容+行号）不重复触发');
      // 改行（行内容变化 = 新指纹）：再触发。
      await f.writeAsString('SELECT id FROM users;\n-- AI! 改用覆盖索引并回表\n');
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 2, reason: '行内容变化即新指纹，改行再触发');
      expect(triggers.last.task, '改用覆盖索引并回表');
      svc.dispose();
    });
  });

  group('B1 注释前缀不敏感（按文件类型）', () {
    test('lua/ini/html/matex 等前缀均能命中，非注释行不命中', () {
      expect(WatchAiComment.scan('-- AI! lua 任务'), isNotNull);
      expect(WatchAiComment.scan('; AI! lisp 任务'), isNotNull);
      expect(WatchAiComment.scan('% AI! matlab 任务'), isNotNull);
      expect(WatchAiComment.scan("  ' AI! vb 任务"), isNotNull);
      expect(WatchAiComment.scan('<!-- AI! html 任务 -->'), isNotNull);
      expect(WatchAiComment.scan('### AI! shell 任务'), isNotNull);
      expect(WatchAiComment.scan('/* AI! css 任务 */'), isNotNull);
      // 非行首注释（行中 AI!）与无前缀裸 AI! 不触发（防误伤）。
      expect(WatchAiComment.scan('int x = f(); // AI! 行中注释'), isNull);
      expect(WatchAiComment.scan('AI! 裸文本'), isNull);
      expect(WatchAiComment.scan('普通 AI 助手注释'), isNull);
    });
  });
}
