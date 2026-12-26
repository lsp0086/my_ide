import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:path/path.dart' as p;

/// read_file 取全文能力：默认不再只回 200 行；无缩进文件（Markdown/纯文本）
/// 的 anchor 锚定退化成窗口而不是单行——否则模型只能改用 cat 跑 shell。
void main() {
  late Directory root;
  late AgentTools tools;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('myide_readfull_');
    tools = AgentTools(rootPath: root.path);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<void> writeLines(
    String name,
    int count,
    String Function(int) fmt,
  ) async {
    final buf = StringBuffer();
    for (var i = 0; i < count; i++) {
      buf.writeln(fmt(i));
    }
    await File(p.join(root.path, name)).writeAsString(buf.toString());
  }

  test('不传 limit 时一次返回 300 行全文（默认 2000 行）', () async {
    await writeLines('notes.md', 300, (i) => '- 第 $i 行');
    final r = await tools.execute('read_file', {'path': 'notes.md'});
    expect(r.ok, isTrue, reason: r.output);
    // 尾换行会多出 1 行空行，只断言真实内容与起始行号，不锁死总行数文案。
    expect(r.output, contains('显示 0-'));
    expect(r.output, contains('- 第 0 行'));
    expect(r.output, contains('- 第 299 行'), reason: '默认不应只回前 200 行');
    expect(r.output, isNot(contains('显示 0-199：')));
  });

  test('Markdown（无缩进）传 anchor 退化为附近窗口，而不是只回一行', () async {
    await writeLines('toc.md', 400, (i) => '- 条目 $i');
    final only = await tools.execute('read_file', {
      'path': 'toc.md',
      'anchor': 200,
    });
    expect(only.ok, isTrue, reason: only.output);
    expect(
      only.output,
      contains('没有可锚定的缩进块'),
      reason: '要显式告诉模型这是退化窗口，避免它以为文件只有一行',
    );
    expect(only.output, contains('条目 200'));
    expect(only.output, contains('条目 190'), reason: '窗口应包含锚点前的行');
    expect(only.output, contains('条目 210'), reason: '窗口应包含锚点后的行');
  });

  test('有缩进结构时 anchor 仍按块锚定（不误退化为窗口）', () async {
    await File(p.join(root.path, 'block.dart')).writeAsString('''
void a() {
  print(1);
}

class B {
  void b() {
    print(2);
  }
}
''');
    final r = await tools.execute('read_file', {
      'path': 'block.dart',
      'anchor': 6,
    });
    expect(r.ok, isTrue, reason: r.output);
    expect(r.output, contains('缩进锚定块'));
    expect(r.output, contains('void b() {'));
  });

  test('小文件（单行）不触发窗口退化', () async {
    await File(p.join(root.path, 'one.txt')).writeAsString('只有一行');
    final r = await tools.execute('read_file', {'path': 'one.txt'});
    expect(r.ok, isTrue, reason: r.output);
    expect(r.output, contains('只有一行'));
  });

  test('长行大文件受单次输出字符预算约束，超限截断并给 offset 续读', () async {
    // 1500 行 × 200 字符 ≈ 30 万字符，远超预算 40000。
    await writeLines('wide.log', 1500, (i) => 'L$i ${'x' * 190}');
    final r = await tools.execute('read_file', {'path': 'wide.log'});
    expect(r.ok, isTrue, reason: r.output);
    expect(
      r.output,
      contains('超出单次输出 40000 字符预算'),
      reason: '输出体量必须单次受控，否则一步就把上下文打满',
    );
    expect(r.output, contains('用 offset='), reason: '要给可执行的续读指令');
    // 头部提示之外的正文不得超过预算（留一点头部余量）。
    expect(r.output.length, lessThan(42000));
    // 首行必须在（不是空输出），且续读起点行号合理。
    expect(r.output, contains('L0 '));
  });

  test('anchor 与 offset 同传时 offset 生效（续读不被退化窗口劫持）', () async {
    await writeLines('toc2.md', 400, (i) => '- 条目 $i');
    final r = await tools.execute('read_file', {
      'path': 'toc2.md',
      'anchor': 0,
      'offset': 100,
      'limit': 30,
    });
    expect(r.ok, isTrue, reason: r.output);
    expect(
      r.output,
      contains('显示 100-129'),
      reason: 'anchor=0 不能把续读拉回文件开头，否则「用 offset 续读」的指引自相矛盾',
    );
    expect(r.output, contains('条目 100'));
    expect(r.output, contains('条目 129'));
    expect(r.output, isNot(contains('条目 0\n')), reason: '不应再返回开头窗口');
    expect(r.output, contains('按 offset 切片'), reason: '要说明本次忽略 anchor');
  });

  test('退化窗口的续读提示写明「不要再带 anchor」', () async {
    await writeLines('toc3.md', 400, (i) => '- 条目 $i');
    final r = await tools.execute('read_file', {
      'path': 'toc3.md',
      'anchor': 200,
    });
    expect(r.ok, isTrue, reason: r.output);
    expect(r.output, contains('续读时不要再带 anchor'));
  });
}
