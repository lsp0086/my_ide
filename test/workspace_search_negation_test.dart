import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/workspace_search.dart';
import 'package:path/path.dart' as p;

/// H18(d) 排除规则 `!` 例外：搜索的 .gitignore 语义按序求值、后命中
/// 优先，`!pattern` 命中即取消忽略（对齐 VS Code files.exclude 否定
/// 语义——命中例外模式的文件要显示回来）。
void main() {
  setUp(() {
    WorkspaceSearch.clearRecentCache();
  });

  Future<Directory> makeRoot(
    Map<String, String> files,
    String gitignore,
  ) async {
    final dir = await Directory.systemTemp.createTemp('h18_negation_');
    File(p.join(dir.path, '.gitignore')).writeAsStringSync(gitignore);
    files.forEach((rel, content) {
      final f = File(p.join(dir.path, rel));
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(content);
    });
    return dir;
  }

  Set<String> relsOf(List groups) =>
      groups.map((g) => g.relativePath as String).toSet();

  test('*.log + !keep.log：例外文件找回，其余 log 仍被排除', () async {
    final dir = await makeRoot(
      {
        'a.log': 'needle\n',
        'keep.log': 'needle\n',
        'b.txt': 'needle\n',
      },
      '*.log\n!keep.log\n',
    );
    addTearDown(() => dir.deleteSync(recursive: true));

    final groups = await WorkspaceSearch.search(
      rootPath: dir.path,
      query: 'needle',
    );
    final rels = relsOf(groups);
    expect(rels, contains('keep.log'), reason: '命中 `!` 例外模式的文件必须显示');
    expect(rels, isNot(contains('a.log')), reason: '非例外的 *.log 仍被排除');
    expect(rels, contains('b.txt'));
  });

  test('前缀规则 + !例外：logo.txt 显示、logx.txt 排除', () async {
    final dir = await makeRoot(
      {
        'logx.txt': 'needle\n',
        'logo.txt': 'needle\n',
      },
      'log*\n!logo.txt\n',
    );
    addTearDown(() => dir.deleteSync(recursive: true));

    final groups = await WorkspaceSearch.search(
      rootPath: dir.path,
      query: 'needle',
    );
    final rels = relsOf(groups);
    expect(rels, contains('logo.txt'));
    expect(rels, isNot(contains('logx.txt')));
  });

  test('例外写在忽略规则之前：后命中的忽略规则仍生效（按序求值）', () async {
    final dir = await makeRoot(
      {
        'x.tmp': 'needle\n',
        'y.tmp': 'needle\n',
      },
      '!x.tmp\n*.tmp\n',
    );
    addTearDown(() => dir.deleteSync(recursive: true));

    final groups = await WorkspaceSearch.search(
      rootPath: dir.path,
      query: 'needle',
    );
    final rels = relsOf(groups);
    // gitignore 语义：最后一条命中的规则决定忽略与否——`!x.tmp` 在前、
    // `*.tmp` 在后，x.tmp 仍被忽略；顺序反过来才显示。
    expect(rels, isNot(contains('x.tmp')));
    expect(rels, isNot(contains('y.tmp')));
  });

  test('目录规则后的文件例外（** 前缀展开）', () async {
    final dir = await makeRoot(
      {
        'logs/a.log': 'needle\n',
        'logs/keep.log': 'needle\n',
      },
      'logs\n!keep.log\n',
    );
    addTearDown(() => dir.deleteSync(recursive: true));

    // 目录 logs 整体忽略：目录内文件不参与例外（gitignore 语义——
    // 目录被排除后其内容不再遍历）。断言不误报例外文件。
    final groups = await WorkspaceSearch.search(
      rootPath: dir.path,
      query: 'needle',
    );
    expect(relsOf(groups), isEmpty);
  });
}
