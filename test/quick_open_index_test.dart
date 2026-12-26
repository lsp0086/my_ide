import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/quick_open_index.dart';
import 'package:path/path.dart' as p;

void main() {
  group('quickOpenScore', () {
    test('子序列命中：文件名段加分高于路径段', () {
      final inName = quickOpenScore('lib/ui/main.dart', 'main');
      final inPath = quickOpenScore('main/ui/x.dart', 'main');
      expect(inName, greaterThan(0));
      expect(inPath, greaterThan(0));
      expect(inName, greaterThan(inPath), reason: '文件名命中应优先');
    });

    test('不匹配返回 -1；大小写不敏感；连续命中加分', () {
      expect(quickOpenScore('lib/a.dart', 'zzz'), -1);
      expect(quickOpenScore('lib/A.dart', 'a'), greaterThanOrEqualTo(0));
      final contiguous = quickOpenScore('lib/quick_open.dart', 'quickopen');
      final scattered = quickOpenScore('q/u/i/c/k/o/p/e/n.dart', 'quickopen');
      expect(contiguous, greaterThan(scattered));
    });

    test('空 query 得 0', () {
      expect(quickOpenScore('lib/a.dart', '  '), 0);
    });
  });

  group('matchQuickOpenFiles', () {
    final files = ['lib/main.dart', 'lib/ui/palette.dart', 'README.md'];

    test('空 query：最近打开排在前面，其余按路径序，去重', () {
      final hits = matchQuickOpenFiles(
        files,
        '',
        recent: ['README.md', 'README.md', 'lib/main.dart'],
      );
      expect(hits.map((h) => h.path).toList(), [
        'README.md',
        'lib/main.dart',
        'lib/ui/palette.dart',
      ]);
    });

    test('非空 query：按分数降序且只含命中项', () {
      final hits = matchQuickOpenFiles(files, 'palette');
      expect(hits, isNotEmpty);
      expect(hits.first.path, 'lib/ui/palette.dart');
      expect(matchQuickOpenFiles(files, 'zzz'), isEmpty);
    });

    test('limit 生效', () {
      expect(matchQuickOpenFiles(files, '', limit: 2).length, 2);
      expect(matchQuickOpenFiles(files, '', limit: 0), isEmpty);
    });
  });

  group('listQuickOpenFiles', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('myide_qo_');
      Future<void> w(String rel, [String body = 'x']) async {
        final f = File('${root.path}/$rel');
        await f.parent.create(recursive: true);
        await f.writeAsString(body);
      }

      await w('lib/main.dart');
      await w('lib/ui/a.dart');
      await w('README.md');
      await w('node_modules/dep/index.js');
      await w('build/out.txt');
      await w('.git/config');
      await w('.dart_tool/x.json');
      await w('.github/workflows/ci.yml');
      await w('.env');
      await w('.DS_Store');
    });

    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('跳过依赖/构建/.git，保留 .github，过滤敏感文件', () async {
      final files = await listQuickOpenFiles(root.path);
      expect(files, contains('lib/main.dart'));
      expect(files, contains('lib/ui/a.dart'));
      expect(files, contains('README.md'));
      expect(files, contains('.github/workflows/ci.yml'));
      expect(files.any((f) => f.startsWith('node_modules/')), isFalse);
      expect(files.any((f) => f.startsWith('build/')), isFalse);
      expect(files.any((f) => f.startsWith('.git/')), isFalse);
      expect(files.any((f) => f.startsWith('.dart_tool/')), isFalse);
      expect(files, isNot(contains('.env')), reason: '敏感文件不暴露文件名');
      // 系统垃圾文件不入列。
      expect(files, isNot(contains('.DS_Store')));
      // 隐藏文件可搜但排在普通文件之后（空查询第一屏是正常文件）。
      final firstHidden = files.indexWhere(
        (f) => p.basename(f).startsWith('.'),
      );
      if (firstHidden >= 0) {
        expect(
          files.skip(firstHidden).every((f) => p.basename(f).startsWith('.')),
          isTrue,
          reason: '隐藏文件必须集中排在尾部',
        );
      }
      // 同段内按路径排序（稳定，界面不跳）。
      final visible = files.where((f) => !p.basename(f).startsWith('.'));
      expect(visible.toList(), [...visible]..sort());
    });

    test('max 上限生效；不存在的 root 返回空', () async {
      final files = await listQuickOpenFiles(root.path, max: 2);
      expect(files.length, 2);
      expect(await listQuickOpenFiles('${root.path}/no_such_dir'), isEmpty);
    });
  });
}
