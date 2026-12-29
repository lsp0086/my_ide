// 有界读/枚举收口回归：搜索回读、todos/memory/compactor/plans/review/chat_store/
// hooks 等读盘统一走有界助手，list_directory 不全量物化；readTodos 超 1MB 拒读。
// 行为可测项走真实断言，源码结构断言锁定修复点防回退。按功能域从自检回归集归位；
// EmbeddingCache 4MB 门禁已在 bounded_io_residual_test.dart A12 等价覆盖，不重复搬运。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';

String src(String path) => File(path).readAsStringSync();

void main() {
  group('readTodos 纯内存（不读写盘）', () {
    test('预置超大 todos 文件也不读；todo_write 后内存可读回', () async {
      final root = await Directory.systemTemp.createTemp('todos-big-');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      final dir = Directory('${root.path}/.my_ide/todos');
      await dir.create(recursive: true);
      // 纯内存口径：盘上残留的 todos 文件（哪怕 1MB+）不再被读取。
      final big = 'x' * (1024 * 1024 + 100);
      await File('${dir.path}/sid-bigbounded.json').writeAsString(
        '[{"id":"a","content":"$big","status":"pending"}]',
      );
      expect(
        await readTodos(root.path, sessionId: 'sid-bigbounded'),
        isEmpty,
        reason: '清单纯内存，盘上文件不参与读取',
      );
      // 对照：todo_write 写内存后同会话可读回。
      final tools = AgentTools(rootPath: root.path);
      final r = await tools.execute('todo_write', {
        'todos': [
          {'id': 'a', 'content': 'hi', 'status': 'pending'},
        ],
      }, sessionId: 'sid-smallok');
      expect(r.ok, isTrue, reason: r.output);
      final small = await readTodos(root.path, sessionId: 'sid-smallok');
      expect(small, hasLength(1), reason: '内存写入后可读回');
      expect(small.single.content, 'hi');
      // 不因 todo_write 产生任何磁盘清单文件。
      expect(
        await File('${dir.path}/sid-smallok.json').exists(),
        isFalse,
      );
    });
  });

  group('有界读收口（源码锁定）', () {
    test('search 三处有界读收口（_readBoundedText/_readBoundedBytes）', () {
      final s = src('lib/ai/agent_tools_search.dart');
      expect(s.contains('_readBoundedText(f, 1024 * 1024)'), isTrue,
          reason: 'search_text 上下文回读须有界');
      expect(s.contains('_readBoundedText(f, 2 * 1024 * 1024)'), isTrue,
          reason: 'get_diagnostics 须有界');
      expect(s.contains('_readBoundedBytes(entity, 64 * 1024)'), isTrue,
          reason: 'semantic_search 采集须有界');
      expect(RegExp(r'await f\.readAsLines\(\)').hasMatch(s), isFalse);
      expect(RegExp(r'await f\.readAsString\(\)').hasMatch(s), isFalse,
          reason: 'diagnostics 直读须已移除');
      expect(RegExp(r'await entity\.readAsBytes\(\)').hasMatch(s), isFalse);
    });

    test('todos 纯内存不读盘 / memory·plans·review·chat_store 有界收口', () {
      // 用户口径：对话顶部那份 todolist 只内存记录，不显式列入文件——
      // agent_tools_todos 里不应再出现任何落盘/读盘路径。
      final todos = src('lib/ai/agent_tools_todos.dart');
      expect(todos.contains("'.my_ide'"), isFalse,
          reason: '清单纯内存，不再有落盘路径');
      expect(todos.contains('readAsString'), isFalse,
          reason: '清单纯内存，不再读盘');
      final mem = src('lib/ai/memory_store.dart');
      expect('CheckpointStore.readFileBounded'.allMatches(mem).length,
          greaterThanOrEqualTo(2), reason: 'memory 两处读盘须有界');
      // compactor 的待办注入块改读内存桶，不再读 .my_ide/todos。
      final comp = src('lib/ai/context_compactor.dart');
      expect(comp.contains("'todos'"), isTrue,
          reason: '待办块仍在（围栏 source=todos）');
      expect(comp.contains('.my_ide'), isFalse,
          reason: '压缩器不再读 todos 盘文件');
      final plans = src('lib/ai/agent_runner_plans.dart');
      expect('CheckpointStore.readFileBounded'.allMatches(plans).length,
          greaterThanOrEqualTo(1), reason: '计划工件读盘仍须有界');
      final review = src('lib/ai/agent_runner_review.dart');
      expect(review.contains('CheckpointStore.readFileBounded'), isTrue);
      final cs = src('lib/ai/chat_store.dart');
      expect(cs.contains('CheckpointStore.readFileBounded(file, 8 * 1024 * 1024)'),
          isTrue);
      final csm = src('lib/ai/chat_store_models.dart');
      expect(csm.contains('CheckpointStore.readFileBounded'), isTrue,
          reason: 'readJsonFile 须有界（TOCTOU 收口）');
    });

    test('子代理研究留痕 UI 回读有界', () {
      final store = src('lib/ai/subagent_research_store.dart');
      expect(store.contains('final text = await _readBoundedForUi(f);'), isTrue,
          reason: '_loadSessionOnce 须与 UI 同口径有界');
    });

    test('hooks 有界读收口（readFileBounded，无 readAsString）', () {
      final s = src('lib/ai/agent_runner_hooks.dart');
      expect(s.contains('CheckpointStore.readFileBounded(f, 1024 * 1024)'),
          isTrue);
      expect(s.contains('f.readAsString()'), isFalse,
          reason: 'length 预检+无界整读须删除');
    });

    test('压缩备份快照有界读', () {
      final s = src('lib/ai/chat_store_turn.dart');
      expect(
          s.contains('CheckpointStore.readFileBounded(f, 8 * 1024 * 1024)'),
          isTrue,
          reason: 'undoLastCompaction 快照须 8MB 有界读');
    });

    test('list_directory 有界枚举（不全量物化）', () {
      final s = src('lib/ai/agent_tools_search.dart');
      expect(s.contains('const scanCap = 2000;'), isTrue);
      expect(s.contains('dir.list(followLinks: false).toList()'), isFalse,
          reason: '全量物化须删除');
    });
  });
}
