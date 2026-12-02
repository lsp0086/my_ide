// A4-8 / A4-9 回归：
// - A4-8 规则 frontmatter 块式多行 globs 丢失：逐行解析下 YAML 块式
//   `globs:\n - src/**` 的 value 行为空 → globs 丢失 → 规则退化为每轮
//   全量常驻注入。修复后 value 为空的 globs/glob/paths 键后续 ` - x` /
//   `- x` 行归并进该键列表，遇非列表行即结束；单行 `globs: a,b` 与
//   标量行为不变。
// - A4-9 _jsonUnescape 代理对拆散：\uD83D\uDE00 此前逐个解码成孤立
//   代理出乱码。修复后连续两个 \uXXXX 构成合法代理对（高代理 D800-
//   DBFF + 低代理 DC00-DFFF）合并解码为一个 rune；不成对保持原样。
//   经公开入口 loadHooks（hooks.json 转义值）驱动验证。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/rules_hooks.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late Directory home;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('rules_a48_root');
    home = await Directory.systemTemp.createTemp('rules_a48_home');
    rulesHomeOverrideForTest = home.path;
  });

  tearDown(() async {
    rulesHomeOverrideForTest = null;
    await root.delete(recursive: true);
    await home.delete(recursive: true);
  });

  group('A4-8 frontmatter 块式 globs', () {
    Future<void> writeRule(String content) async {
      final dir = Directory(p.join(root.path, '.my_ide', 'rules'));
      await dir.create(recursive: true);
      await File(p.join(dir.path, 'api.md')).writeAsString(content);
    }

    test('块式多行 globs 命中改动文件才注入；不再退化为常驻', () async {
      await writeRule('---\ndescription: API 规范\nglobs:\n'
          '  - src/api/**\n'
          '  - docs/*.md\n'
          '---\nAPI 域规则内容');

      final hit = await loadRules(
        root.path,
        changedFiles: ['src/api/client.dart'],
      );
      expect(hit, contains('API 域规则内容'),
          reason: 'A4-8：块式 globs 被收集，命中改动文件注入');

      final miss = await loadRules(
        root.path,
        changedFiles: ['lib/main.dart'],
      );
      expect(miss, isNot(contains('API 域规则内容')),
          reason: 'A4-8：globs 不再丢失，未命中不常驻注入');
    });

    test('单行 `globs: a,b` 与无前导空格的 `- x` 列表行为不变', () async {
      final dir = Directory(p.join(root.path, '.my_ide', 'rules'));
      await dir.create(recursive: true);
      await File(p.join(dir.path, 'a.md')).writeAsString(
        '---\nglobs: src/**,docs/**\n---\n单行GLOBS规则',
      );
      await File(p.join(dir.path, 'b.md')).writeAsString(
        '---\nglobs:\n- web/**\n---\n无缩进列表规则',
      );
      final hit = await loadRules(
        root.path,
        changedFiles: ['src/x.dart', 'web/y.js'],
      );
      expect(hit, contains('单行GLOBS规则'), reason: '单行标量行为不变');
      expect(hit, contains('无缩进列表规则'), reason: 'A4-8：`- x` 无缩进列表同样归并');
      final miss = await loadRules(
        root.path,
        changedFiles: ['readme.txt'],
      );
      expect(miss, isNot(contains('单行GLOBS规则')));
      expect(miss, isNot(contains('无缩进列表规则')));
    });

    test('非列表行终止块式收集：后续键正常解析', () async {
      final dir = Directory(p.join(root.path, '.my_ide', 'rules'));
      await dir.create(recursive: true);
      // alwaysApply: true 在块式列表之后——终止收集且自身生效（未命中
      // globs 也常驻注入）。
      await File(p.join(dir.path, 'c.md')).writeAsString(
        '---\nglobs:\n  - src/api/**\nalwaysApply: true\n---\n终止边界规则',
      );
      final miss = await loadRules(
        root.path,
        changedFiles: ['lib/other.dart'],
      );
      expect(miss, contains('终止边界规则'),
          reason: 'alwaysApply 行终止列表且被正常解析（常驻注入）');
    });
  });

  group('A4-9 _jsonUnescape 代理对（经 loadHooks 驱动）', () {
    Future<TurnHooks> writeHooks(String raw) async {
      final dir = Directory(p.join(root.path, '.my_ide'));
      await dir.create(recursive: true);
      await File(p.join(dir.path, 'hooks.json')).writeAsString(raw);
      return loadHooks(root.path);
    }

    test('合法代理对合并解码为一个 rune（emoji 不再乱码）', () async {
      final hooks = await writeHooks(
        '{"onTurnStart":"pair:\\uD83D\\uDE00","onFileWrite":"cn:\\u4e2d"}',
      );
      expect(hooks.onTurnStart, 'pair:😀',
          reason: 'A4-9：\\uD83D\\uDE00 合并为 U+1F600');
      expect(hooks.onFileWrite, 'cn:中',
          reason: 'A4-9：非代理区 \\uXXXX 单转义行为不变');
    });

    test('不成对代理保持原样（孤立高/低代理不合并）', () async {
      final hooks = await writeHooks(
        '{"onTurnStart":"high:\\uD83D tail","onFileWrite":"low:\\uDE00"}',
      );
      // 高代理后非 \uDC00-DFFF：逐个解码原样保留。
      expect(hooks.onTurnStart, 'high:\uD83D tail');
      expect(hooks.onFileWrite, 'low:\uDE00');
    });

    test('既有反转义口径不回归（引号/斜杠/换行）', () async {
      final hooks = await writeHooks(
        '{"onTurnStart":"a\\"b\\\\c\\/d\\ne"}',
      );
      expect(hooks.onTurnStart, 'a"b\\c/d\ne');
    });
  });
}
