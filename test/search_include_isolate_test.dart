import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:path/path.dart' as p;

/// B4/B12 回归：search_text 的 include 过滤下传 isolate 侧命中判定，
/// 解析失败显式带 includeError，不再静默返回未过滤全集。
void main() {
  late Directory workspace;
  late AgentTools tools;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('search-include-');
    tools = AgentTools(rootPath: workspace.path);
  });

  tearDown(() async {
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  test('B4：include 在 isolate 侧过滤，maxHits 截断不挤掉目标文件', () async {
    // 6 个 txt 命中排在 z.dart 之前（按路径排序），maxResults=3：
    // 此前主侧过滤在 isolate 截断之后，z.dart 零命中。
    for (var i = 0; i < 6; i++) {
      await File(p.join(workspace.path, 'a$i.txt'))
          .writeAsString('needle-$i');
    }
    await File(p.join(workspace.path, 'z.dart'))
        .writeAsString('needle-in-dart');
    final r = await tools.execute('search_text', {
      'query': 'needle',
      'include': '.dart',
      'maxResults': 3,
    });
    expect(r.ok, isTrue, reason: r.output);
    expect(r.output, contains('z.dart'),
        reason: '目标文件必须被 isolate 侧过滤保住（此前被 txt 命中占满 maxResults）');
    expect(r.output, isNot(contains('a0.txt')), reason: '非目标文件被过滤');
    expect(r.includeError, isNull);
  });

  test('B12：include 解析失败带 includeError 提示，不再静默返回未过滤全集',
      () async {
    await File(p.join(workspace.path, 'x.txt')).writeAsString('needle-x');
    await File(p.join(workspace.path, 'y.dart')).writeAsString('needle-y');
    // 未配对 [：此前 _globToRegExp 静默 catch 返回 null → 返回未过滤全集。
    final r = await tools.execute('search_text', {
      'query': 'needle',
      'include': '*.da[t',
    });
    expect(r.ok, isTrue, reason: r.output);
    expect(r.includeError, isNotNull, reason: '解析失败必须显式带 includeError');
    expect(r.includeError, contains('include'));
    expect(r.output, contains('include'), reason: '输出文本同步提示不再静默');
    // 未过滤结果仍返回（txt 与 dart 都在），但失败可见。
    expect(r.output, contains('x.txt'));
    expect(r.output, contains('y.dart'));
  });
}
