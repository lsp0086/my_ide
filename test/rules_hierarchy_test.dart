import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/rules_hooks.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late Directory home;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('rules_root');
    home = await Directory.systemTemp.createTemp('rules_home');
    // 全局级指向临时 home，测试环境确定（不读真机 ~/.my_ide）。
    rulesHomeOverrideForTest = home.path;
  });

  tearDown(() async {
    rulesHomeOverrideForTest = null;
    await root.delete(recursive: true);
    await home.delete(recursive: true);
  });

  group('B7 规则目录分层+paths 过滤', () {
    test('三级合并：全局→项目→子目录按序注入', () async {
      final global = Directory(p.join(home.path, '.my_ide'));
      await global.create(recursive: true);
      await File(p.join(global.path, 'AGENTS.md'))
          .writeAsString('全局规则-GLOBAL');
      await File(p.join(root.path, 'AGENTS.md')).writeAsString('项目规则-ROOT');
      final src = Directory(p.join(root.path, 'src'));
      await src.create();
      await File(p.join(src.path, 'AGENTS.md')).writeAsString('子目录规则-SUB');

      final out = await loadRules(
        root.path,
        changedFiles: ['src/a.dart'],
      );
      final gi = out.indexOf('全局规则-GLOBAL');
      final ri = out.indexOf('项目规则-ROOT');
      final si = out.indexOf('子目录规则-SUB');
      expect(gi, greaterThanOrEqualTo(0), reason: '全局级应注入');
      expect(ri, greaterThan(gi), reason: '项目级在全局级之后');
      expect(si, greaterThan(ri), reason: '子目录级在项目级之后');
      expect(out, contains('【子目录规则'));
    });

    test('子目录祖先链：改其子树文件才注入；他目录改动不注入', () async {
      final src = Directory(p.join(root.path, 'src'));
      await src.create();
      await File(p.join(src.path, 'AGENTS.md')).writeAsString('src域规则');
      await File(p.join(root.path, 'AGENTS.md')).writeAsString('根规则');

      final hit = await loadRules(root.path, changedFiles: ['src/a.dart']);
      expect(hit, contains('src域规则'));

      final miss = await loadRules(root.path, changedFiles: ['lib/b.dart']);
      expect(miss, contains('根规则'));
      expect(miss, isNot(contains('src域规则')));
    });

    test('子目录显式 paths: 命中即跨目录注入；不命中不注入', () async {
      final docs = Directory(p.join(root.path, 'docs'));
      await docs.create();
      await File(p.join(docs.path, 'AGENTS.md')).writeAsString(
        '---\ndescription: 文档规范\npaths: docs/**\n---\ndocs域规则-BY-PATHS',
      );
      await File(p.join(root.path, 'AGENTS.md')).writeAsString('根规则');

      // 改 docs 子树文件：祖先链与 paths 双命中 → 注入。
      final hitDocs = await loadRules(
        root.path,
        changedFiles: ['docs/guide.md'],
      );
      expect(hitDocs, contains('docs域规则-BY-PATHS'));

      // 改非 docs 文件：不在祖先链；显式 paths 未命中 → 不注入（显式
      // 声明优先，不因其它目录规则文件被扫到而误挂）。
      final missOther = await loadRules(
        root.path,
        changedFiles: ['lib/a.dart'],
      );
      expect(missOther, contains('根规则'));
      expect(missOther, isNot(contains('docs域规则-BY-PATHS')));
    });

    test('与旧单文件共存：无改动文件上下文时根/全局照常注入，子目录不注入', () async {
      final global = Directory(p.join(home.path, '.my_ide'));
      await global.create(recursive: true);
      await File(p.join(global.path, 'AGENTS.md')).writeAsString('全局-KEEP');
      await File(p.join(root.path, 'AGENTS.md')).writeAsString('根-KEEP');
      final src = Directory(p.join(root.path, 'src'));
      await src.create();
      await File(p.join(src.path, 'AGENTS.md')).writeAsString('子目录-SKIP');

      // 旧调用口径：不带 changedFiles。
      final out = await loadRules(root.path);
      expect(out, contains('全局-KEEP'));
      expect(out, contains('根-KEEP'));
      expect(out, isNot(contains('子目录-SKIP')));
    });

    test('项目根显式 paths: 未命中时不注入且不误回退 CLAUDE.md', () async {
      await File(
        p.join(root.path, 'AGENTS.md'),
      ).writeAsString('---\npaths: src/**\n---\nsrc限定根规则');
      await File(p.join(root.path, 'CLAUDE.md')).writeAsString('旧回退文件');

      final miss = await loadRules(root.path, changedFiles: ['lib/a.dart']);
      expect(miss, isNot(contains('src限定根规则')));
      expect(miss, isNot(contains('旧回退文件')));

      final hit = await loadRules(root.path, changedFiles: ['src/x.dart']);
      expect(hit, contains('src限定根规则'));
      expect(hit, isNot(contains('旧回退文件')));
    });

    test('子目录 AGENTS.md 为符号链接时拒读（fail-closed）', () async {
      final src = Directory(p.join(root.path, 'src'));
      await src.create();
      final outside = await Directory.systemTemp.createTemp('rules_outside');
      try {
        await File(p.join(outside.path, 'secret.md')).writeAsString('区外内容');
        await Link(
          p.join(src.path, 'AGENTS.md'),
        ).create(p.join(outside.path, 'secret.md'));
        await File(p.join(root.path, 'AGENTS.md')).writeAsString('根规则');

        final out = await loadRules(root.path, changedFiles: ['src/a.dart']);
        expect(out, contains('根规则'));
        expect(out, isNot(contains('区外内容')));
      } finally {
        await outside.delete(recursive: true);
      }
    });

    test('重目录与隐藏目录不扫描：node_modules 下的 AGENTS.md 不注入', () async {
      final nm = Directory(p.join(root.path, 'node_modules', 'pkg'));
      await nm.create(recursive: true);
      await File(p.join(nm.path, 'AGENTS.md')).writeAsString('依赖域规则');
      await File(p.join(root.path, 'AGENTS.md')).writeAsString('根规则');

      final out = await loadRules(
        root.path,
        changedFiles: ['node_modules/pkg/index.js'],
      );
      expect(out, contains('根规则'));
      expect(out, isNot(contains('依赖域规则')));
    });
  });
}
