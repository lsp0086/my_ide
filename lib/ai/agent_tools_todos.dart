part of 'agent_tools.dart';

/// 每次对话任务清单（参考 Trae 任务清单/Claude Code TodoWrite）：
/// 待办按"会话"隔离——每次对话各自一份清单，用途仅为指导 Agent
/// 分步实现功能，不承担跨对话的项目级备忘（那由用户自行管理）。
///
/// 存储口径：
/// - 有 sessionId（正常对话链路）：桶键 `s:<sessionId>`，落盘
///   `.my_ide/todos/<sessionId>.json`（文件名做安全字符收敛）；
/// - 无 sessionId（子 Agent 内部调用/测试直构）：回落桶键 `r:<root>`，
///   落盘 `.my_ide/todos.json`（历史行为不变，旧测试与无会话路径兼容）。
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

  /// 桶对应的磁盘文件（根桶保持旧路径 todos.json）。
  static File _todoFileFor(String rootPath, String storeKey) {
    if (!storeKey.startsWith('s:')) {
      return File(p.join(rootPath, '.my_ide', 'todos.json'));
    }
    final sessionId = storeKey.substring(2);
    return File(
      p.join(rootPath, '.my_ide', 'todos', todoSessionFileName(sessionId)),
    );
  }

  /// 待办清单：内存态，全量替换；不传 todos 返回当前清单。
  /// 同时落盘（读写容错），跨轮/重启可恢复。
  /// [sessionId] 非空=每次对话各自清单（Trae/Space 口径）；为空回落
  /// 工作区级清单（子 Agent 内部调用与历史行为）。
  /// 外部改盘合并：写前先按 mtime 探测盘上新值，调用方 stale 全量里
  /// 缺失的外部新增项会被并回（按 id 去重，调用方同 id 优先），
  /// 避免用户手改/多 Agent 窗口内的增量被 LWW 静默盖掉。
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
    // 写前重载盘上最新值：先记内存基线，再 load（mtime 变则重载为盘上快照）。
    final memBefore = List<_TodoItem>.from(_todoBucket(storeKey));
    final memBeforeIds = memBefore.map((t) => t.id).toSet();
    final todos = await _loadTodosFromDisk(storeKey);
    final diskSnapshot = List<_TodoItem>.from(todos);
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
    // 外部改盘合并：只并回"内存基线没有、盘上有"的真外部新增
    // （调用方同 id 优先，外部删除不复活）。内存已有项被调用方删掉
    // 视为有意删除，不复活；纯 LWW 会把窗口内用户手改/另一 Agent
    // 的增量静默盖掉。
    // T3 同 id 内容冲突：调用方 stale 全量里同 id 但内容/状态与盘上不同，
    // 说明窗口内外部改过该项，直接调用方优先会丢外部改动。此处保留外部新项
    // （盘上优先），调用方旧值不再覆盖，避免多窗口反复覆盖竞争。
    final callerIds = next.map((t) => t.id).toSet();
    final diskById = {for (final t in diskSnapshot) t.id: t};
    final memBeforeById = {for (final t in memBefore) t.id: t};
    final externallyAdded = diskSnapshot
        .where((t) => !callerIds.contains(t.id) && !memBeforeIds.contains(t.id))
        .toList();
    final merged = <_TodoItem>[];
    for (final item in next) {
      final disk = diskById[item.id];
      final mem = memBeforeById[item.id];
      if (disk != null &&
          mem != null &&
          (disk.content != mem.content || disk.status != mem.status) &&
          (item.content == mem.content && item.status == mem.status)) {
        // 调用方拿的是旧基线且未改该项，盘上已被外部更新：保留外部新项。
        merged.add(disk);
      } else if (disk != null &&
          mem != null &&
          (disk.content != mem.content || disk.status != mem.status) &&
          (item.content != mem.content || item.status != mem.status)) {
        // R4-T1：双方同改冲突——调用方与外部各改一次，直接选边会丢一端。
        // 现返回conflict由模型重读后重试，不静默盖掉任一端。
        return AgentToolResult(
          ok: false,
          output:
              '待办 ${item.id} 在外部已被修改（当前：${disk.content}/${disk.status}），'
              '请重新读取最新清单后重试，避免覆盖他人改动。',
        );
      } else {
        merged.add(item);
      }
    }
    todos
      ..clear()
      ..addAll(merged)
      ..addAll(externallyAdded);
    while (todos.length > 50) {
      todos.removeAt(0);
    }
    // B12：落盘失败时输出标注——此前 _saveTodosToDisk 仅 warn 后正常返回，
    // 调用方拿 ok:true 无从知晓内存/磁盘已分叉，重启即丢本轮改动。
    final saved = await _saveTodosToDisk(storeKey, todos);
    final text = _todosText(todos);
    // 变更信号：写入成功（含仅内存成功）都 bump——UI 即时反映。
    _bumpTodoRevision();
    // T-TODO-DOC：清单单一真源落文件——todo_write 每次成功写入后把清单
    // 镜像进项目任务清单文档的 `# 任务清单` 段（marker 包裹，只替换自己
    // 那一段）。用户口径：清单必须写进 任务清单.md，不能只在会话里；
    // 此前清单只在 .my_ide/todos/<sid>.json，模型写完 json 就当下班，
    // 文件里永远没有条目。
    await _mirrorTodosToChecklistDoc(rootPath, List<_TodoItem>.from(todos));
    if (!saved) {
      return AgentToolResult(
        ok: true,
        output:
            '$text\n（注意：待办已在内存中更新，但落盘失败——重启后可能丢失，'
            '请检查工作区 .my_ide/ 目录写权限）',
      );
    }
    return AgentToolResult(ok: true, output: text);
  }

  /// T-TODO-DOC：把清单镜像进项目任务清单文档的 `# 任务清单` 段。
  ///
  /// 这是「单一真源」的落地：清单同时存在于两个地方时，顶尖对话流也只
  /// 维护一份（Cline focus chain 的 todo.md、Claude Code 的 TodoWrite）。
  /// 这里用 marker 包裹自己那段，只替换 marker 区间：
  /// - 第一次写入时插到 `# 任务清单` 标题下方（没有该段则追加到文件尾部）；
  /// - 之后每次原地替换，绝不动模型/用户在文档里写的结果正文。
  /// 文档不存在（项目没有任务清单文档）时静默跳过。
  static const String todoDocMarkerBegin = '<!-- my_ide:todos:begin -->';
  static const String todoDocMarkerEnd = '<!-- my_ide:todos:end -->';
  // mirror 整文档读改写的大小上限：任务清单.md 为流程文档，正常远小于此；
  // 异常撑大时跳过自动镜像（todo json 真源不受影响），防无界整读 OOM。
  static const int _mirrorMaxDocBytes = 2 * 1024 * 1024;

  Future<void> _mirrorTodosToChecklistDoc(
    String rootPath,
    List<_TodoItem> todos,
  ) async {
    if (rootPath.isEmpty) return;
    try {
      final doc = await findTaskChecklistDoc(rootPath);
      if (doc == null) return;
      final file = File(doc);
      // 读前 stat：大小闸防无界整读；st0 同时作为提交期乐观复检基线，
      // 防“读全文→改 marker→整文档写回”期间覆盖用户/编辑器并发保存。
      final FileStat st0;
      try {
        st0 = await file.stat();
      } catch (_) {
        return;
      }
      if (st0.size > _mirrorMaxDocBytes) {
        AppLogger.instance.warn(
          'todo',
          '任务清单文档过大（${st0.size} 字节 > $_mirrorMaxDocBytes），跳过自动镜像：$doc',
        );
        return;
      }
      final body = await _readBoundedText(file, _mirrorMaxDocBytes);
      if (body == null) {
        AppLogger.instance.warn(
          'todo',
          '任务清单文档有界读取超限/失败，跳过镜像：$doc',
        );
        return;
      }
      final block = StringBuffer()
        ..writeln(todoDocMarkerBegin)
        ..writeln('_（本段由 todo_write 自动维护：条目状态即本轮进度）_');
      if (todos.isEmpty) {
        block.writeln('- （清单为空）');
      } else {
        for (var i = 0; i < todos.length; i++) {
          final t = todos[i];
          final mark = t.status == 'completed'
              ? 'x'
              : t.status == 'in_progress'
              ? '~'
              : ' ';
          block.writeln('- [$mark] ${i + 1}. ${t.content}');
        }
      }
      block.write(todoDocMarkerEnd);

      final begin = body.indexOf(todoDocMarkerBegin);
      final end = body.indexOf(todoDocMarkerEnd);
      String next;
      if (begin >= 0 && end > begin) {
        next =
            '${body.substring(0, begin)}${block.toString()}'
            '${body.substring(end + todoDocMarkerEnd.length)}';
      } else {
        final lines = body.split('\n');
        // 模板可能同时在文件开头和“# 执行流程”之后放置 # 任务清单。首次
        // 镜像（尚无 marker）写到最后一个同名活动段，与执行流程“结果跟到
        // 文末清单”的物理顺序一致；已有 marker 时上方原位替换，不迁移。
        final headingIndexes =
            topLevelSectionHeadingIndexes(body, '任务清单');
        final headingIndex =
            headingIndexes.isEmpty ? -1 : headingIndexes.last;
        if (headingIndex >= 0) {
          final head = lines.sublist(0, headingIndex + 1);
          final tail = lines.sublist(headingIndex + 1);
          next = <String>[...head, '', block.toString(), ...tail].join('\n');
        } else {
          final trimmed = body.trimRight();
          next =
              '${trimmed.isEmpty ? '' : '$trimmed\n\n'}'
              '# 任务清单\n\n${block.toString()}\n';
        }
      }
      if (next == body) return;
      // 提交期复检：读 body 后到写前，用户/编辑器可能已保存该文档。
      // stat 失败（无法确认状态）或 size/mtime 任一变化都放弃本次镜像，
      // 绝不基于旧 body 覆盖/重建外部改动；todo json 已是真源，下次
      // todo_write 会基于最新文档重新镜像该 marker 段。
      FileStat? st1;
      try {
        st1 = await file.stat();
      } catch (_) {
        st1 = null;
      }
      if (st1 == null ||
          st1.size != st0.size ||
          st1.modified.microsecondsSinceEpoch !=
              st0.modified.microsecondsSinceEpoch) {
        AppLogger.instance.warn(
          'todo',
          st1 == null
              ? '任务清单文档写前状态复检失败，放弃本次自动镜像：$doc'
              : '任务清单文档在镜像读改写期间被外部修改，放弃本次自动镜像以免覆盖：$doc',
        );
        return;
      }
      await file.writeAsString(next);
    } catch (e) {
      try {
        AppLogger.instance.warn('todo', '清单镜像到任务清单文档失败：$e');
      } catch (_) {}
    }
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

  /// 从盘恢复（读写容错，失败即用内存态）。会话桶读
  /// `.my_ide/todos/<sid>.json`，根桶读 `.my_ide/todos.json`。
  /// R-TODOASYNC：改异步 IO，避免慢盘（网络盘）上主 isolate 冻结。
  Future<List<_TodoItem>> _loadTodosFromDisk(String storeKey) async {
    final existing = _todoBucket(storeKey);
    String? stamp;
    final f = _todoFileFor(rootPath, storeKey);
    try {
      if (!await f.exists()) {
        AgentTools._todosLoadedRoots.add(storeKey);
        AgentTools._todosStamps[storeKey] = null;
        return existing;
      }
      final stat = await f.stat();
      stamp = '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
    } catch (_) {
      return existing;
    }
    // 已加载过且 size+mtime 未变：直接用内存态；否则重载。
    if (AgentTools._todosLoadedRoots.contains(storeKey) &&
        AgentTools._todosStamps[storeKey] == stamp) {
      return existing;
    }
    AgentTools._todosLoadedRoots.add(storeKey);
    AgentTools._todosStamps[storeKey] = stamp;
    try {
      if (!await f.exists()) return existing;
      // A2（2026-12-22）：本路径此前唯一无体积门禁——根桶 .my_ide/todos.json
      // 为静态路径可被恶意仓库预置，任何 todo_write 触发全量 readAsString+
      // jsonDecode。与 readTodos/context_compactor/plans 同口径 1MB 门禁，
      // 且有界读收口 TOCTOU（超限返回 null 按空处理）。
      final bounded = await _readBoundedText(f, 1024 * 1024);
      if (bounded == null) return existing;
      final decoded = jsonDecode(bounded);
      if (decoded is! List) return existing;
      final next = <_TodoItem>[];
      for (final e in decoded) {
        if (e is! Map) continue;
        final content = '${e['content'] ?? ''}'.trim();
        if (content.isEmpty) continue;
        next.add(
          _TodoItem(
            id: '${e['id'] ?? 'todo-${next.length}'}',
            content: content,
            status: _normalizeTodoStatus('${e['status'] ?? 'pending'}'),
          ),
        );
      }
      existing
        ..clear()
        ..addAll(next);
    } catch (_) {}
    return existing;
  }

  /// 落盘待办文件。B12：返回是否成功——调用方据此在输出中
  /// 标注"内存已更新、落盘失败"，不再静默吞错后仍返回 ok。
  Future<bool> _saveTodosToDisk(String storeKey, List<_TodoItem> todos) async {
    final target = _todoFileFor(rootPath, storeKey);
    final dir = target.parent;
    // 同微秒同进程互盖修复：pid+micros 再加 32bit 随机，避免并发两写同名截断。
    final tmp = File(
      '${target.path}.tmp-$pid-${DateTime.now().microsecondsSinceEpoch}-${AgentTools._rng.nextInt(1 << 32).toRadixString(36)}',
    );
    try {
      await dir.create(recursive: true);
      await tmp.writeAsString(
        jsonEncode([
          for (final t in todos)
            {'id': t.id, 'content': t.content, 'status': t.status},
        ]),
        flush: true,
      );
      // R3-A1：Windows三步原子——此前先删后改名，崩溃窗口丢todos。
      File? bak;
      if (Platform.isWindows && await target.exists()) {
        bak = File('${target.path}.myide-bak');
        try {
          if (await bak.exists()) await bak.delete();
        } catch (_) {}
        await target.rename(bak.path);
      } else if (!Platform.isWindows && await target.exists()) {
        // 非Windows rename即覆盖，无需bak。
      }
      try {
        await tmp.rename(target.path);
      } catch (e) {
        if (bak != null && await bak.exists()) {
          try {
            await bak.rename(target.path);
          } catch (_) {}
        }
        rethrow;
      }
      if (bak != null && await bak.exists()) {
        try {
          await bak.delete();
        } catch (_) {}
      }
      // 落盘后刷新判脏戳，避免下次读取误判外部改动重载丢内存态。
      try {
        final stat = await target.stat();
        AgentTools._todosStamps[storeKey] =
            '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
      } catch (_) {}
      return true;
    } catch (e) {
      // S1-8：todos 落盘失败不再静默——至少留 warn 可观测，
      // 继续吞掉不阻断 todo_write 工具返回。
      AppLogger.instance.warn('todos', 'todos 落盘失败：$e');
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      return false;
    }
  }
}

/// UI/跨模块只读快照：当前会话（无会话回落工作区）的待办清单。
/// 内存优先（已写入过的桶），未加载过则读盘一次；异常返回空列表
/// （UI 视为无清单，不展示卡片）。顶层函数——扩展静态成员不能经
/// 扩展类型名直调（`AgentTools.readTodos` 无效），UI 直接顶层调用。
Future<List<TodoEntry>> readTodos(
  String rootPath, {
  String sessionId = '',
}) async {
  if (rootPath.isEmpty) return const [];
  final storeKey = AgentToolsTodos._todoStoreKey(rootPath, sessionId);
  final bucket = AgentToolsTodos._todoBucket(storeKey);
  if (bucket.isNotEmpty) {
    return List<TodoEntry>.from(
      bucket.map(
        (t) => TodoEntry(id: t.id, content: t.content, status: t.status),
      ),
    );
  }
  final f = AgentToolsTodos._todoFileFor(rootPath, storeKey);
  try {
    if (!await f.exists()) return const [];
    // A3（2026-12-22 轮）：UI 读路径此前 length 预检后 readAsString 无界
    // 整读（_loadTodosFromDisk 同文件 :305 上轮已收口的同族漏网）。改
    // _readBoundedText 1MB 有界读，超限/读失败按空清单处理。
    final bounded = await _readBoundedText(f, 1024 * 1024);
    if (bounded == null) return const [];
    final decoded = jsonDecode(bounded);
    if (decoded is! List) return const [];
    final out = <TodoEntry>[];
    for (final e in decoded) {
      final entry = TodoEntry.fromJson(e);
      if (entry != null) out.add(entry);
    }
    return out;
  } catch (_) {
    return const [];
  }
}

/// C-CTX-4：跨会话清单读盘——项目任务清单文档 marker 段里的复选框即真源。
///
/// 为什么需要：todo_write 的落盘按会话分桶（`.my_ide/todos/<sessionId>.json`），
/// 换一个对话就看不到上一个对话遗留的清单；而"上一轮没做完视为该轮未完成"
/// 是按项目算的。文档 marker 段由 todo_write 每次自动镜像，跨会话稳定，
/// 故作为回落真源（会话桶有清单时仍以会话桶为准）。
/// 返回空列表表示文档不存在 / 没有 marker 段 / 解析不出条目。
Future<List<TodoEntry>> readTodosFromChecklistDoc(String rootPath) async {
  if (rootPath.isEmpty) return const [];
  try {
    final doc = await findTaskChecklistDoc(rootPath);
    if (doc == null) return const [];
    final body = await _readBoundedText(File(doc), 1024 * 1024);
    if (body == null) return const [];
    final begin = body.indexOf(AgentToolsTodos.todoDocMarkerBegin);
    final end = body.indexOf(AgentToolsTodos.todoDocMarkerEnd);
    if (begin < 0 || end <= begin) return const [];
    final region = body.substring(begin, end);
    final out = <TodoEntry>[];
    var index = 0;
    for (final line in region.split('\n')) {
      final t = line.trim();
      final m = RegExp(r'^-\s*\[(.)\]\s*(.+)$').firstMatch(t);
      if (m == null) continue;
      final mark = m.group(1) ?? ' ';
      // 镜像行带 `1. ` 序号前缀，解析时去掉，保持条目原文干净。
      final content = (m.group(2) ?? '').replaceFirst(RegExp(r'^\d+\.\s*'), '').trim();
      if (content.isEmpty || content == '（清单为空）') continue;
      out.add(
        TodoEntry(
          id: 'doc-${index++}',
          content: content,
          status: mark == 'x'
              ? 'completed'
              : mark == '~'
              ? 'in_progress'
              : 'pending',
        ),
      );
    }
    return out;
  } catch (_) {
    return const [];
  }
}