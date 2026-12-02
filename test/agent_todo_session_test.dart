import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/context_compactor.dart';
import 'package:path/path.dart' as p;

/// TASK-LIST：每次对话各自一份任务清单（参考 Trae 任务清单）。
/// 覆盖：会话隔离、落盘路径、无会话回落根桶、UI 只读快照、
/// 轮次注入块按会话读（不串对话）、变更信号 bump。
void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('todo-session-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('同工作区两个会话的待办互相隔离', () async {
    final tools = AgentTools(rootPath: root.path);

    await tools.execute('todo_write', {
      'todos': [
        {'id': 'a1', 'content': '会话A的任务', 'status': 'pending'},
      ],
    }, sessionId: 'session-a');

    final b = await tools.execute('todo_write', {}, sessionId: 'session-b');
    expect(b.output, '待办清单为空');

    await tools.execute('todo_write', {
      'todos': [
        {'id': 'b1', 'content': '会话B的任务', 'status': 'in_progress'},
      ],
    }, sessionId: 'session-b');

    // 会话A 不受会话B 写入影响。
    final a = await tools.execute('todo_write', {}, sessionId: 'session-a');
    expect(a.output, contains('会话A的任务'));
    expect(a.output, isNot(contains('会话B的任务')));

    // 会话B 也不受会话A 影响。
    final b2 = await tools.execute('todo_write', {}, sessionId: 'session-b');
    expect(b2.output, contains('会话B的任务'));
    expect(b2.output, isNot(contains('会话A的任务')));
  });

  test('会话待办落盘 .my_ide/todos/<sid>.json，新实例可恢复', () async {
    final tools = AgentTools(rootPath: root.path);
    await tools.execute('todo_write', {
      'todos': [
        {'id': 't1', 'content': '持久化任务', 'status': 'doing'},
      ],
    }, sessionId: 'sid-1');

    final file = File(p.join(root.path, '.my_ide', 'todos', 'sid-1.json'));
    expect(await file.exists(), isTrue);
    final decoded = jsonDecode(await file.readAsString());
    expect(decoded, isA<List>());
    expect((decoded as List).first['content'], '持久化任务');

    // 新 AgentTools 实例（模拟 Runner 每轮 new）按会话读回。
    final restored = await AgentTools(
      rootPath: root.path,
    ).execute('todo_write', {}, sessionId: 'sid-1');
    expect(restored.output, contains('持久化任务'));
  });

  test('无 sessionId 回落工作区级 todos.json（历史行为不变）', () async {
    final tools = AgentTools(rootPath: root.path);
    await tools.execute('todo_write', {
      'todos': [
        {'id': 'r1', 'content': '根桶任务', 'status': 'pending'},
      ],
    });
    final file = File(p.join(root.path, '.my_ide', 'todos.json'));
    expect(await file.exists(), isTrue);
    // 会话桶不受根桶影响（无回落读取）。
    final s = await tools.execute('todo_write', {}, sessionId: 'sid-x');
    expect(s.output, '待办清单为空');
  });

  test('readTodos 顶层快照：会话桶/根桶/空根路径', () async {
    final tools = AgentTools(rootPath: root.path);
    await tools.execute('todo_write', {
      'todos': [
        {'id': 'u1', 'content': 'UI 快照任务', 'status': 'completed'},
      ],
    }, sessionId: 'sid-ui');

    final entries = await readTodos(root.path, sessionId: 'sid-ui');
    expect(entries.length, 1);
    expect(entries.single.content, 'UI 快照任务');
    expect(entries.single.isCompleted, isTrue);

    final other = await readTodos(root.path, sessionId: 'sid-ui2');
    expect(other, isEmpty);
    expect(await readTodos(''), isEmpty);
  });

  test('todoRevision 写入即 bump', () async {
    final before = AgentToolsTodos.todoRevision.count;
    final tools = AgentTools(rootPath: root.path);
    await tools.execute('todo_write', {
      'todos': [
        {'id': 'n1', 'content': '信号任务', 'status': 'pending'},
      ],
    }, sessionId: 'sid-signal');
    expect(AgentToolsTodos.todoRevision.count, greaterThan(before));
  });

  test('buildTodosStatusBlock 按会话读，会话空不回落根清单', () async {
    final tools = AgentTools(rootPath: root.path);
    // 根桶先写一份（历史工作区级清单）。
    await tools.execute('todo_write', {
      'todos': [
        {'id': 'root1', 'content': '根桶旧清单', 'status': 'pending'},
      ],
    });
    await tools.execute('todo_write', {
      'todos': [
        {'id': 's1', 'content': '会话注入清单', 'status': 'in_progress'},
      ],
    }, sessionId: 'sid-inject');

    final sessionBlock = await buildTodosStatusBlock(
      root.path,
      sessionId: 'sid-inject',
    );
    expect(sessionBlock, isNotNull);
    expect(sessionBlock, contains('会话注入清单'));
    expect(sessionBlock, isNot(contains('根桶旧清单')));

    // 会话无清单时返回 null——不回落根清单，避免跨对话串任务进度。
    final emptyBlock = await buildTodosStatusBlock(
      root.path,
      sessionId: 'sid-empty',
    );
    expect(emptyBlock, isNull);

    // 无 sessionId 仍读根桶（旧行为）。
    final rootBlock = await buildTodosStatusBlock(root.path);
    expect(rootBlock, contains('根桶旧清单'));
  });

  test('会话 id 安全收敛：文件名不含路径分隔符', () async {
    final tools = AgentTools(rootPath: root.path);
    await tools.execute('todo_write', {
      'todos': [
        {'id': 'x', 'content': '越界文件名测试', 'status': 'pending'},
      ],
    }, sessionId: '../../escape/../sid');
    // 落盘文件必须收敛在 .my_ide/todos/ 内。
    final dir = Directory(p.join(root.path, '.my_ide', 'todos'));
    final files = dir.listSync().whereType<File>().toList();
    expect(files.length, 1);
    expect(files.single.path.startsWith(dir.path), isTrue);
    expect(p.basename(files.single.path), isNot(contains('/')));
  });
}