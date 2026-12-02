part of 'ide_shell.dart';

/// T-QUEUE：排队对话条（Trae 排队口径）——输入框上方展示当前会话排队
/// 中的追问：本轮结束会按序自动接着发（轮末 drain）。支持单条取消与
/// 一键清空；排队变化经 Runner 结构态签名触发重建（流式 delta 静默，
/// 不增流式期重建成本——签名只含队列长度与内容指纹）。

class _QueuedMessagesStrip extends StatefulWidget {
  const _QueuedMessagesStrip({
    required this.runner,
    required this.sessionId,
  });

  final AgentRunner runner;

  /// 当前会话 id（空=无活动会话，不展示）。
  final String sessionId;

  @override
  State<_QueuedMessagesStrip> createState() => _QueuedMessagesStripState();
}

class _QueuedMessagesStripState extends State<_QueuedMessagesStrip> {
  List<String> _messages = const [];

  @override
  void initState() {
    super.initState();
    widget.runner.addListener(_onRunnerChanged);
    _syncFromRunner();
  }

  @override
  void didUpdateWidget(covariant _QueuedMessagesStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.runner, widget.runner)) {
      oldWidget.runner.removeListener(_onRunnerChanged);
      widget.runner.addListener(_onRunnerChanged);
    }
    if (oldWidget.sessionId != widget.sessionId) {
      _syncFromRunner();
    }
  }

  @override
  void dispose() {
    widget.runner.removeListener(_onRunnerChanged);
    super.dispose();
  }

  /// 流式期每个 delta 都会 notifyListeners；签名只在队列长度/内容变化时
  /// 才重建，delta 静默丢弃（与 _AiPanel 的 _onRunnerStructureChanged 同思路）。
  void _onRunnerChanged() {
    final next = widget.runner.queuedMessagesOf(widget.sessionId);
    if (next.length == _messages.length) {
      var same = true;
      for (var i = 0; i < next.length; i++) {
        if (next[i] != _messages[i]) {
          same = false;
          break;
        }
      }
      if (same) return;
    }
    _syncFromRunner();
  }

  void _syncFromRunner() {
    if (!mounted) return;
    setState(() {
      _messages = widget.runner.queuedMessagesOf(widget.sessionId);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.sessionId.isEmpty || _messages.isEmpty) {
      return const SizedBox.shrink();
    }
    final colors = IdeColors.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: colors.accentSoft.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.accent.withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.schedule_rounded, size: 12, color: colors.accent),
              const SizedBox(width: 5),
              Text(
                '排队中 ${_messages.length} 条（本轮结束后按序发送）',
                style: TextStyle(
                  color: colors.textSecondary,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  final n = widget.runner.clearQueue(widget.sessionId);
                  if (n > 0) _syncFromRunner();
                },
                child: Text(
                  '清空',
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          for (var i = 0; i < _messages.length; i++)
            _queuedRow(colors, i, _messages[i]),
        ],
      ),
    );
  }

  Widget _queuedRow(IdeColors colors, int index, String message) {
    // 排队文本可能含附件上下文折叠（多行）——只展示首行摘要。
    final firstLine = message.split('\n').first.trim();
    final preview = firstLine.isEmpty ? '（空）' : firstLine;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Row(
        children: [
          Text(
            '${index + 1}.',
            style: TextStyle(
              color: colors.textMuted,
              fontSize: 11,
              fontFamily: 'Menlo',
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              preview,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: colors.textSecondary, fontSize: 11.5),
            ),
          ),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              if (widget.runner.dequeueMessage(widget.sessionId, index)) {
                _syncFromRunner();
              }
            },
            child: Padding(
              padding: const EdgeInsets.all(3),
              child: Icon(
                Icons.close_rounded,
                size: 12,
                color: colors.textMuted,
              ),
            ),
          ),
        ],
      ),
    );
  }
}