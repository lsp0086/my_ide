part of 'ide_shell.dart';

/// TASK-LIST：每次对话任务清单卡片（参考 Trae 任务清单 / Cline Task
/// Tracker）：聊天面板输入区上方只读展示当前对话的待办——内容由 Agent
/// 经 todo_write 维护（UI 不提供编辑入口，编辑权归模型），用户可折叠。
/// 数据源：AgentTools.readTodos(rootPath, sessionId) + 进程级变更信号
/// AgentToolsTodos.todoRevision（写入即刷新）。空清单不占位。

class _ConversationTaskCard extends StatefulWidget {
  const _ConversationTaskCard({
    required this.sessionId,
    required this.rootPath,
  });

  /// 当前对话 id（空=无活动会话，不展示）。
  final String sessionId;

  /// 工作区根路径（空=未打开项目，不展示）。
  final String rootPath;

  @override
  State<_ConversationTaskCard> createState() => _ConversationTaskCardState();
}

class _ConversationTaskCardState extends State<_ConversationTaskCard> {
  List<TodoEntry> _todos = const [];
  bool _loaded = false;
  bool _collapsed = false;

  @override
  void initState() {
    super.initState();
    AgentToolsTodos.todoRevision.addListener(_onTodoChanged);
    _reload();
  }

  @override
  void didUpdateWidget(covariant _ConversationTaskCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionId != widget.sessionId ||
        oldWidget.rootPath != widget.rootPath) {
      _reload();
    }
  }

  @override
  void dispose() {
    AgentToolsTodos.todoRevision.removeListener(_onTodoChanged);
    super.dispose();
  }

  void _onTodoChanged() => _reload();

  Future<void> _reload() async {
    if (widget.sessionId.isEmpty || widget.rootPath.isEmpty) {
      if (!mounted) return;
      setState(() {
        _todos = const [];
        _loaded = true;
      });
      return;
    }
    final list = await readTodos(
      widget.rootPath,
      sessionId: widget.sessionId,
    );
    if (!mounted) return;
    setState(() {
      _todos = list;
      _loaded = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded || _todos.isEmpty) return const SizedBox.shrink();
    final colors = IdeColors.of(context);
    final done = _todos.where((t) => t.isCompleted).length;
    final total = _todos.length;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: colors.panelHover.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _collapsed = !_collapsed),
            child: Row(
              children: [
                Icon(
                  Icons.fact_check_rounded,
                  size: 13,
                  color: done == total ? colors.statusOk : colors.accent,
                ),
                const SizedBox(width: 6),
                Text(
                  '任务清单',
                  style: TextStyle(
                    color: colors.textSecondary,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '$done/$total',
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                ),
                const Spacer(),
                // 进度迷你条：完成率一眼可见（不用文字百分比占位）。
                SizedBox(
                  width: 44,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(99),
                    child: LinearProgressIndicator(
                      value: total == 0 ? 0 : done / total,
                      minHeight: 3,
                      backgroundColor: colors.border,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        done == total ? colors.statusOk : colors.accent,
                      ),
                    ),
                  ),
                ),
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
          if (!_collapsed) ...[
            const SizedBox(height: 4),
            // 清单有界（todo_write 上限 50），直接构建不虚拟化；
            // 单条截断防超长文案把输入区顶走。
            for (final t in _todos)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 1.5),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _taskStatusIcon(t, colors),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        t.content,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.35,
                          color: t.isCompleted
                              ? colors.textMuted
                              : colors.textSecondary,
                          decoration: t.isCompleted
                              ? TextDecoration.lineThrough
                              : null,
                          decorationColor: colors.textMuted,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _taskStatusIcon(TodoEntry t, IdeColors colors) {
    if (t.isCompleted) {
      return Icon(Icons.check_circle_rounded, size: 13, color: colors.statusOk);
    }
    if (t.isInProgress) {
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