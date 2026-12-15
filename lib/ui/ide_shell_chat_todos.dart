part of 'ide_shell.dart';

/// 会话任务清单共享模型：输入区卡片与流式摘要读同一份快照，避免双重
/// 订阅/读盘。慢读取按代际丢弃，防止切会话后旧结果覆盖新会话。
typedef ConversationTodosLoader =
    Future<List<TodoEntry>> Function(String rootPath, String sessionId);

class ConversationTasksModel extends ChangeNotifier {
  ConversationTasksModel({ConversationTodosLoader? loader})
    : _loader = loader ?? _readSessionTodos {
    AgentToolsTodos.todoRevision.addListener(_onTodoChanged);
  }

  final ConversationTodosLoader _loader;
  String _rootPath = '';
  String _sessionId = '';
  List<TodoEntry> _todos = const [];
  bool _loaded = false;
  bool _pendingRefresh = false;
  bool _disposed = false;
  int _generation = 0;

  static Future<List<TodoEntry>> _readSessionTodos(
    String rootPath,
    String sessionId,
  ) => readTodos(rootPath, sessionId: sessionId);

  List<TodoEntry> get todos => _todos;
  bool get loaded => _loaded;
  int get doneCount => _todos.where((t) => t.isCompleted).length;

  TodoEntry? get currentTask {
    for (final todo in _todos) {
      if (todo.isInProgress) return todo;
    }
    return null;
  }

  Future<void> sync({required String sessionId, required String rootPath}) {
    if (_sessionId == sessionId && _rootPath == rootPath) {
      return Future<void>.value();
    }
    _sessionId = sessionId;
    _rootPath = rootPath;
    return _reload();
  }

  Future<void> syncSession(String sessionId) =>
      sync(sessionId: sessionId, rootPath: _rootPath);

  Future<void> reload() => _reload();

  Future<void> _reload() async {
    final generation = ++_generation;
    if (_sessionId.isEmpty || _rootPath.isEmpty) {
      _todos = const [];
      _loaded = true;
      if (!_disposed) notifyListeners();
      return;
    }
    List<TodoEntry> next;
    try {
      next = await _loader(_rootPath, _sessionId);
    } catch (_) {
      next = const [];
    }
    if (_disposed || generation != _generation) return;
    _todos = next;
    _loaded = true;
    notifyListeners();
  }

  void _onTodoChanged() {
    if (_disposed) return;
    // todoRevision 可能在构建帧内派发，顺延帧末并合并连续变更。
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      if (_pendingRefresh) return;
      _pendingRefresh = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _pendingRefresh = false;
        if (!_disposed) unawaited(_reload());
      });
      return;
    }
    unawaited(_reload());
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    AgentToolsTodos.todoRevision.removeListener(_onTodoChanged);
    super.dispose();
  }
}

/// 对话流内的当前任务摘要：只在存在进行中任务时占位。
class ConversationCurrentTaskSummary extends StatelessWidget {
  const ConversationCurrentTaskSummary({super.key, required this.model});

  final ConversationTasksModel model;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: model,
      builder: (context, _) {
        final current = model.currentTask;
        if (current == null) return const SizedBox.shrink();
        final colors = IdeColors.of(context);
        // T6：对齐 Trae「正在规划下一步」灰字行——去卡片面，透明轻行。
        return Padding(
          key: const ValueKey('conversationCurrentTaskSummary'),
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            children: [
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                  strokeWidth: 1.8,
                  color: colors.accent,
                ),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  current.content,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${model.doneCount}/${model.todos.length}',
                style: TextStyle(color: colors.textMuted, fontSize: 10.5),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 输入区外上方的只读任务卡：默认单行进度，用户点击后才展开完整清单。
class ConversationTaskCard extends StatefulWidget {
  const ConversationTaskCard({super.key, required this.model});

  final ConversationTasksModel model;

  @override
  State<ConversationTaskCard> createState() => _ConversationTaskCardState();
}

class _ConversationTaskCardState extends State<ConversationTaskCard> {
  bool _collapsed = true;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.model,
      builder: (context, _) {
        final model = widget.model;
        if (!model.loaded || model.todos.isEmpty) {
          return const SizedBox.shrink();
        }
        final colors = IdeColors.of(context);
        final done = model.doneCount;
        final total = model.todos.length;
        // 与 Trae 对齐：收起态是一条浅灰 pill；展开态浮层化为 elevated 卡片。
        // 进度条只在进行中（0<done<total）出现，未开始/全部完成时不显满条。
        final showProgress = done > 0 && done < total;
        return Container(
          key: const ValueKey('conversationTaskCard'),
          margin: const EdgeInsets.only(bottom: 8),
          decoration: BoxDecoration(
            color: _collapsed ? colors.panelHover : colors.panelElevated,
            borderRadius: BorderRadius.circular(_collapsed ? 10 : 12),
            border: Border.all(
              color: _collapsed ? colors.panelHover : colors.borderStrong,
            ),
            boxShadow: _collapsed
                ? null
                : [
                    BoxShadow(
                      color: colors.shadow,
                      blurRadius: 18,
                      offset: const Offset(0, 6),
                    ),
                  ],
          ),
          padding: EdgeInsets.fromLTRB(
            10,
            _collapsed ? 5 : 8,
            10,
            _collapsed ? 5 : 8,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Semantics(
                button: true,
                label: '任务清单，$done/$total 个任务已完成',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _collapsed = !_collapsed),
                  child: SizedBox(
                    height: 24,
                    child: Row(
                      children: [
                        Icon(
                          Icons.fact_check_rounded,
                          size: 13,
                          color: done == total
                              ? colors.statusOk
                              : colors.accent,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '$done/$total 个任务已完成',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: colors.textSecondary,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (showProgress) ...[
                          const SizedBox(width: 6),
                          SizedBox(
                            width: 44,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(99),
                              child: LinearProgressIndicator(
                                value: done / total,
                                minHeight: 3,
                                backgroundColor: colors.border,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  colors.accent,
                                ),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 6),
                        Icon(
                          _collapsed
                              ? Icons.expand_more_rounded
                              : Icons.expand_less_rounded,
                          size: 14,
                          color: colors.textMuted,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (!_collapsed)
                ConstrainedBox(
                  key: const ValueKey('conversationTaskList'),
                  constraints: const BoxConstraints(maxHeight: 200),
                  child: ListView.builder(
                    shrinkWrap: true,
                    padding: const EdgeInsets.only(top: 4),
                    itemCount: model.todos.length,
                    itemBuilder: (context, index) =>
                        _taskRow(model.todos[index], colors),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _taskRow(TodoEntry todo, IdeColors colors) {
    final active = todo.isInProgress;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: Container(
        key: ValueKey('conversationTaskRow-${todo.id}'),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        decoration: BoxDecoration(
          color: active ? colors.accentSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: _taskStatusIcon(todo, colors),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                todo.content,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.35,
                  color: active ? colors.textPrimary : colors.textMuted,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  decoration: todo.isCompleted
                      ? TextDecoration.lineThrough
                      : null,
                  decorationColor: colors.textMuted,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _taskStatusIcon(TodoEntry todo, IdeColors colors) {
    if (todo.isCompleted) {
      return Icon(Icons.check_circle_rounded, size: 13, color: colors.statusOk);
    }
    if (todo.isInProgress) {
      return SizedBox(
        width: 13,
        height: 13,
        child: CircularProgressIndicator(
          strokeWidth: 1.6,
          color: colors.accent,
        ),
      );
    }
    return Icon(
      Icons.radio_button_unchecked_rounded,
      size: 13,
      color: colors.textMuted,
    );
  }
}
