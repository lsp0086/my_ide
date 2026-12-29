part of 'agent_tools.dart';

/// 每次对话任务清单（参考 Trae 任务清单/Claude Code TodoWrite）：
/// 待办按"会话"隔离——每次对话各自一份清单，用途仅为指导 Agent
/// 分步实现功能，不承担跨对话的项目级备忘（那由用户自行管理）。
///
/// 存储口径（纯内存，不落盘）：进程内静态桶——
/// - 有 sessionId（正常对话链路）：桶键 `s:<sessionId>`；
/// - 无 sessionId（子 Agent 内部调用/测试直构）：回落桶键 `r:<root>`。
/// 用户口径：会话顶部那份 AI todolist 自己内存记录就行，不显式列入任何
/// 文件（此前会把清单镜像进 任务清单.md 的 `# 任务清单` 段并落
/// `.my_ide/todos*.json`，两处都已移除）。
///
/// 变更信号：[todoRevision] 为进程级 ChangeNotifier——每次写入 bump 一次，
/// 聊天面板的「任务清单」卡片据此刷新（UI 只读展示，不提供编辑入口：
/// 清单由 Agent 经 todo_write 维护）。

/// UI/跨模块只读快照项（内部 _TodoItem 的公开投影）。
class TodoEntry {
  /// 状态归一（与 AgentToolsTodos._normalizeTodoStatus 同口径）：
  /// doing/in_progress → in_progress，done/completed → completed，
  /// 其余 → pending。
  static String normalizeStatus(String raw) {
    final s = raw.trim().toLowerCase();
    if (s == 'doing' || s == 'in_progress' || s == 'in-progress') {
      return 'in_progress';
    }
    if (s == 'done' || s == 'completed' || s == 'complete') {
      return 'completed';
    }
    return 'pending';
  }
  const TodoEntry({required this.id, required this.content, required this.status});

  final String id;
  final String content;

  /// pending / in_progress / completed（与 _normalizeTodoStatus 同口径）。
  final String status;

  bool get isCompleted => status == 'completed';
  bool get isInProgress => status == 'in_progress';

  Map<String, dynamic> toJson() => {
    'id': id,
    'content': content,
    'status': status,
  };

  static TodoEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final content = '${raw['content'] ?? ''}'.trim();
    if (content.isEmpty) return null;
    return TodoEntry(
      id: '${raw['id'] ?? ''}',
      content: content,
      status: normalizeStatus('${raw['status'] ?? 'pending'}'),
    );
  }
}

/// 会话桶文件名安全收敛：仅保留 [A-Za-z0-9_-]，其余折叠为 '_'，
/// 防 sessionId 携带路径分隔符/越界字符落盘逃逸。
/// 超长 id 截断 + md5 稳定后缀（同 id 恒定同文件名，不同 id 不碰撞）。
String todoSessionFileName(String sessionId) {
  final buf = StringBuffer();
  for (final r in sessionId.runes) {
    final c = String.fromCharCode(r);
    final ok = (r >= 0x30 && r <= 0x39) ||
        (r >= 0x41 && r <= 0x5A) ||
        (r >= 0x61 && r <= 0x7A) ||
        c == '_' ||
        c == '-';
    buf.write(ok ? c : '_');
  }
  var name = buf.toString();
  if (name.isEmpty) name = 'session';
  if (name.length > 80) {
    final digest = md5
        .convert(utf8.encode(sessionId))
        .toString()
        .substring(0, 8);
    name = '${name.substring(0, 64)}-$digest';
  }
  return '$name.json';
}

/// 进程级待办变更信号：每次写入 bump 一次（UI 订阅刷新当前会话清单）。
/// 包一层子类——ChangeNotifier.notifyListeners 为 protected，扩展静态
/// 字段直调会触发 invalid_use_of_protected_member。
class TodoRevisionSignal extends ChangeNotifier {
  int _count = 0;

  /// 累计 bump 次数（测试/调试观测）。
  int get count => _count;

  void bump() {
    _count++;
    notifyListeners();
  }
}

extension AgentToolsTodos on AgentTools {
  /// 进程级待办变更信号（写入成功即 bump）。
  static final TodoRevisionSignal todoRevision = TodoRevisionSignal();

  static void _bumpTodoRevision() => todoRevision.bump();

  /// 桶键：会话优先，无会话回落 root（历史行为）。
  static String _todoStoreKey(String rootPath, String sessionId) =>
      sessionId.isNotEmpty ? 's:$sessionId' : 'r:${p.absolute(rootPath)}';

  /// 桶对应的内存列表（不存在即建）。
  static List<_TodoItem> _todoBucket(String storeKey) {
    final session = storeKey.startsWith('s:');
    final map = session ? AgentTools._todosBySession : AgentTools._todosByRoot;
    return map.putIfAbsent(storeKey, () => <_TodoItem>[]);
  }

  /// 待办清单：纯内存，全量替换；不传 todos 返回当前清单。
  /// 不写任何文件（用户口径：对话顶部的 todolist 只内存记录）。
  /// [sessionId] 非空=每次对话各自清单（Trae/Space 口径）；为空回落
  /// 工作区级清单（子 Agent 内部调用与历史行为）。进程重启即清空。
  Future<AgentToolResult> _todoWrite(
    Map<String, dynamic> args, {
    String sessionId = '',
  }) async {
    final storeKey = _todoStoreKey(_todoRootKey(), sessionId);
    return _serializeTodoWrite(storeKey, () => _todoWriteInner(args, sessionId));
  }

  Future<AgentToolResult> _todoWriteInner(
    Map<String, dynamic> args,
    String sessionId,
  ) async {
    final storeKey = _todoStoreKey(rootPath, sessionId);
    // 纯内存清单：只操作进程内会话桶，不读写任何磁盘文件（用户口径：
    // 对话顶部那份 AI todolist 自己内存记录就行，不显式列入文件）。
    // 直接引用桶本身（不是副本），下面的 clear/addAll 即写回内存。
    final todos = _todoBucket(storeKey);
    final raw = args['todos'];
    if (raw == null) {
      if (todos.isEmpty) return AgentToolResult(ok: true, output: '待办清单为空');
      return AgentToolResult(ok: true, output: _todosText(todos));
    }
    if (raw is! List) {
      return AgentToolResult(ok: false, output: 'todos 必须是数组');
    }
    if (raw.length > 50) {
      return AgentToolResult(ok: false, output: 'todos 最多 50 项');
    }
    final next = <_TodoItem>[];
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      if (item is! Map) {
        return AgentToolResult(ok: false, output: 'todos[$i] 必须是对象');
      }
      final content = '${item['content'] ?? ''}'.trim();
      if (content.isEmpty) {
        return AgentToolResult(ok: false, output: 'todos[$i] 缺少 content');
      }
      next.add(
        _TodoItem(
          id: '${item['id'] ?? 'todo-$i'}',
          content: content.length > 200 ? content.substring(0, 200) : content,
          status: _normalizeTodoStatus('${item['status'] ?? 'pending'}'),
        ),
      );
    }
    todos
      ..clear()
      ..addAll(next);
    while (todos.length > 50) {
      todos.removeAt(0);
    }
    final text = _todosText(todos);
    // 变更信号：内存写入即 bump——UI 即时反映。
    _bumpTodoRevision();
    return AgentToolResult(ok: true, output: text);
  }

  String _normalizeTodoStatus(String raw) {
    final s = raw.trim().toLowerCase();
    if (s == 'doing' || s == 'in_progress' || s == 'in-progress') {
      return 'in_progress';
    }
    if (s == 'done' || s == 'completed' || s == 'complete') {
      return 'completed';
    }
    return 'pending';
  }

  String _todosText(List<_TodoItem> todos) {
    final buf = StringBuffer('待办清单（${todos.length} 项）：\n');
    for (var i = 0; i < todos.length; i++) {
      final t = todos[i];
      final mark = t.status == 'completed'
          ? '[x]'
          : t.status == 'in_progress'
          ? '[~]'
          : '[ ]';
      buf.writeln('$mark ${i + 1}. ${t.content}');
    }
    return buf.toString().trimRight();
  }

  String _todoRootKey() => p.normalize(p.absolute(rootPath));

}

/// UI/跨模块只读快照：当前会话（无会话回落工作区）的待办清单。
/// 纯内存（进程内会话桶），不读写磁盘；空桶即无清单，UI 不展示卡片。
/// 顶层函数——扩展静态成员不能经扩展类型名直调
/// （`AgentTools.readTodos` 无效），UI 直接顶层调用。
Future<List<TodoEntry>> readTodos(
  String rootPath, {
  String sessionId = '',
}) async {
  if (rootPath.isEmpty) return const [];
  final storeKey = AgentToolsTodos._todoStoreKey(rootPath, sessionId);
  final bucket = AgentToolsTodos._todoBucket(storeKey);
  if (bucket.isEmpty) return const [];
  return List<TodoEntry>.from(
    bucket.map(
      (t) => TodoEntry(id: t.id, content: t.content, status: t.status),
    ),
  );
}
