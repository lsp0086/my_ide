import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/workspace_search.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('nested-gitignore-');
  });

  tearDown(() async {
    WorkspaceSearch.clearRecentCache();
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<void> put(String rel, [String content = 'needle']) async {
    final file = File(p.join(root.path, rel));
    await file.parent.create(recursive: true);
    await file.writeAsString('$content\n');
  }

  Future<Set<String>> searchPaths() async {
    final groups = await WorkspaceSearch.search(
      rootPath: root.path,
      query: 'needle',
    );
    return {
      for (final group in groups)
        for (final _ in group.hits) group.relativePath.replaceAll('\\', '/'),
    };
  }

  test('嵌套规则按所属目录生效，否定规则可找回深层同名文件', () async {
    await put('.gitignore', 'root-ignored.txt');
    await put('root-visible.txt');
    await put('root-ignored.txt');
    await put('nested/.gitignore', '*.txt\n!keep.txt');
    await put('nested/drop.txt');
    await put('nested/keep.txt');
    await put('nested/deep/keep.txt');
    await put('nested/deep/drop.txt');

    final paths = await searchPaths();

    expect(
      paths,
      containsAll(<String>[
        'root-visible.txt',
        'nested/keep.txt',
        'nested/deep/keep.txt',
      ]),
    );
    expect(paths, isNot(contains('root-ignored.txt')));
    expect(paths, isNot(contains('nested/drop.txt')));
    expect(paths, isNot(contains('nested/deep/drop.txt')));
  });

  test('嵌套否定覆盖根忽略，其它同目录文件仍被根规则忽略', () async {
    await put('.gitignore', '*.txt');
    await put('root.txt');
    await put('sub/.gitignore', '!keep.txt');
    await put('sub/keep.txt');
    await put('sub/drop.txt');

    final paths = await searchPaths();

    expect(paths, contains('sub/keep.txt'));
    expect(paths, isNot(contains('root.txt')));
    expect(paths, isNot(contains('sub/drop.txt')));
  });

  test('前导斜杠锚定所属目录，目录规则不误伤其它分支', () async {
    await put('sub/.gitignore', '/only.txt\ncache/');
    await put('sub/only.txt');
    await put('sub/deep/only.txt');
    await put('other/only.txt');
    await put('sub/cache/drop.txt');
    await put('cache/visible.txt');

    final paths = await searchPaths();

    expect(
      paths,
      containsAll(<String>[
        'sub/deep/only.txt',
        'other/only.txt',
        'cache/visible.txt',
      ]),
    );
    expect(paths, isNot(contains('sub/only.txt')));
    expect(paths, isNot(contains('sub/cache/drop.txt')));
  });
}
