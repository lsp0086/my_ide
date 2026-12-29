import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/rules_hooks.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('my_ide_task_sections');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('同名任务清单标题定位返回全部位置', () {
    const body = '# 任务清单\n\n顶部段\n\n# 最终检查项\n'
        '\n# 执行流程\n流程\n\n# 任务清单\n\n文末段\n';
    final indexes = topLevelSectionHeadingIndexes(body, '任务清单');
    expect(indexes, hasLength(2));
    expect(body.split('\n')[indexes.first], '# 任务清单');
    expect(body.split('\n')[indexes.last], '# 任务清单');
  });

  test('规则注入合并重复任务清单段，不再被末尾空段覆盖', () async {
    final dir = Directory(p.join(root.path, 'my_ide_readme'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, '任务清单.md')).writeAsString('''
# 任务清单

顶部仍有 marker 镜像的任务 TOP-MARKER-TASK

# 最终检查项

- [ ] 检查项

# 执行流程

结果写回任务清单。

# 任务清单

文末活动段 BOTTOM-ACTIVE-TASK
''');

    final rules = await loadRules(root.path);

    expect(rules, contains('TOP-MARKER-TASK'));
    expect(rules, contains('BOTTOM-ACTIVE-TASK'));
    expect(rules, contains('# 最终检查项'));
    expect(rules, contains('检查项'));
  });

  test('todo_write 纯内存：不改任务清单文档、不落任何文件', () async {
    final dir = Directory(p.join(root.path, 'my_ide_readme'));
    await dir.create(recursive: true);
    final doc = File(p.join(dir.path, '任务清单.md'));
    final before = """
# 任务清单

顶部旧段

# 执行流程

流程

# 任务清单
""";
    await doc.writeAsString(before);

    final tools = AgentTools(rootPath: root.path);
    final result = await tools.execute('todo_write', {
      'todos': [
        {'id': 't1', 'content': '只在内存里的待办', 'status': 'pending'},
      ],
    }, sessionId: 'sid-memory-only');

    expect(result.ok, isTrue, reason: result.output);
    // 用户口径：对话顶部那份 todolist 自己内存记录就行，不显式列入文件。
    expect(await doc.readAsString(), before);
    expect(
      await File(p.join(root.path, '.my_ide', 'todos.json')).exists(),
      isFalse,
    );
    final sidDir = Directory(p.join(root.path, '.my_ide', 'todos'));
    expect(await sidDir.exists(), isFalse);
    // 内存里确实有这条清单（UI 顶部卡片/下一轮注入都读它）。
    final entries = await readTodos(root.path, sessionId: 'sid-memory-only');
    expect(entries.map((e) => e.content), contains('只在内存里的待办'));
  });
}
