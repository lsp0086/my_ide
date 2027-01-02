part of 'ide_shell.dart';

/// T-QUEUE：排队对话条（Trae 排队口径）——输入框上方展示当前会话排队
/// 中的追问：本轮结束会按序自动接着发（轮末 drain）。支持单条取消与
/// 一键清空；排队变化经 Runner 结构态签名触发重建（流式 delta 静默，
/// 不增流式期重建成本——签名只含队列长度与内容指纹）。

/// 类名公开（ChatBubble/CommandBlock 同例）：widget 测试可直接构造排队条。
class QueuedMessagesStrip extends StatefulWidget {
  const QueuedMessagesStrip({
    super.key,
    required this.runner,
    required this.sessionId,
  });

  final AgentRunner runner;

  /// 当前会话 id（空=无活动会话，不展示）。
  final String sessionId;

  @override
  State<QueuedMessagesStrip> createState() => _QueuedMessagesStripState();
}

class _QueuedMessagesStripState extends State<QueuedMessagesStrip> {
  List<String> _messages = const [];
  // T-ROUND-CFG：与 _messages 同下标的配置快照——每条排队轮按哪套
  // 模型/模式跑，排队条直接标出来（切换后所见即所得）。
  List<QueuedTurnConfig> _configs = const [];
  /// 展开/收起：默认收起——排多了只占一行摘要（首条 + 「另有 N-1 条」），
  /// 点「展开」才列全部。此前一律展开并限高 96，20 条时把消息区压掉一半。
  bool _expanded = false;
  // 第6轮-D2：帧末顺延标记——通知在 build 期派发时（runner 的
  // notifyListeners 可能源于 didChangeDependencies 内的同步 loadSettings），
  // 同步 setState 即 setState-during-build；合并到帧末只重建一次。
  bool _pendingRefresh = false;

  @override
  void initState() {
    super.initState();
    widget.runner.addListener(_onRunnerChanged);
    _syncFromRunner();
  }

  @override
  void didUpdateWidget(covariant QueuedMessagesStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.runner, widget.runner)) {
      oldWidget.runner.removeListener(_onRunnerChanged);
      widget.runner.addListener(_onRunnerChanged);
    }
    if (oldWidget.sessionId != widget.sessionId) {
      _expanded = false;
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
      // 配置快照只会随入队/出队（文本长度或内容变化）一起变，文本比对
      // 已覆盖；此处不额外取样，流式 delta 期零额外开销。
      if (same) return;
    }
    _syncFromRunner();
  }

  void _syncFromRunner() {
    if (!mounted) return;
    // 第6轮-D2：构建/持久回调帧内到达的刷新顺延帧末（合并多次通知）。
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      if (_pendingRefresh) return;
      _pendingRefresh = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _pendingRefresh = false;
        _syncFromRunnerNow();
      });
      return;
    }
    _syncFromRunnerNow();
  }

  void _syncFromRunnerNow() {
    if (!mounted) return;
    setState(() {
      _messages = widget.runner.queuedMessagesOf(widget.sessionId);
      _configs = widget.runner.queuedConfigsOf(widget.sessionId);
      // 队列缩到一条以内就没有"排多了"可言，收回折叠态，避免下次排多时
      // 意外还停在上一次展开的样子。
      if (_messages.length <= 1) _expanded = false;
    });
  }

  /// 配置短标签（模型名 · 模式）；无快照返回 null 不占位。
  static String? _configLabel(QueuedTurnConfig cfg) {
    final parts = <String>[
      if (cfg.model != null) cfg.model!.displayName ?? cfg.model!.id,
      if (cfg.mode != null)
        switch (cfg.mode!) {
          AgentMode.chat => 'Chat',
          AgentMode.plan => 'Plan',
          AgentMode.agent => 'Agent',
        },
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    if (widget.sessionId.isEmpty || _messages.isEmpty) {
      return const SizedBox.shrink();
    }
    final colors = IdeColors.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: colors.accentSoft.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(10),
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
              Expanded(
                child: Text(
                  // 停止后本轮已结束、队列仍在：文案不能再说「本轮结束后发送」
                  // （会永远等一个不存在的本轮）。发下一条消息即续发。
                  widget.runner.isSessionRunning(widget.sessionId)
                      ? '排队中 ${_messages.length} 条（本轮结束后按序发送）'
                      : '排队中 ${_messages.length} 条（发送下一条消息后按序发送）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.textSecondary,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              // Expanded 已吸收剩余宽度并让长文案省略；固定间距替代 Spacer，
              // 保证最窄 AI 面板（280）下「展开」/「清空」恒在右缘可点、不溢出。
              const SizedBox(width: 8),
              if (_messages.length > 1)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _expanded = !_expanded),
                  child: Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Text(
                      _expanded ? '收起' : '展开',
                      style: TextStyle(color: colors.textMuted, fontSize: 11),
                    ),
                  ),
                ),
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
          // 排多了默认收起：只留一行「首条 · 另有 N-1 条」，点「展开」才列
          // 全部。此前一律展开限高 96，十几条时把消息区压掉大半，且矮面板
          // 下只看得见一行，观感像"只能排一条"。
          if (_messages.length > 1 && !_expanded)
            _collapsedSummary(colors)
          else
            // 限高滚动：排队条位于消息区之上，20~50 条时整列展开会把
            // Expanded 消息区挤到零并溢出。头部计数与清空常显，只滚列表。
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 96),
              child: SingleChildScrollView(
                key: const ValueKey('queuedMessagesList'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < _messages.length; i++)
                      _queuedRow(
                        colors,
                        i,
                        _messages[i],
                        i < _configs.length
                            ? _configs[i]
                            : QueuedTurnConfig.none,
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 收起态摘要：首条预览 + 「另有 N-1 条」。整行可点=展开。
  Widget _collapsedSummary(IdeColors colors) {
    final more = _messages.length - 1;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _expanded = true),
      child: Row(
        children: [
          Text(
            '1.',
            style: TextStyle(
              color: colors.textMuted,
              fontSize: 11,
              fontFamily: 'Menlo',
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              _previewOf(_messages.first),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: colors.textSecondary, fontSize: 11.5),
            ),
          ),
          const SizedBox(width: 6),
          Text(
            '另有 $more 条',
            maxLines: 1,
            style: TextStyle(color: colors.accent, fontSize: 10.5),
          ),
        ],
      ),
    );
  }

  /// 排队文本可能含附件上下文折叠（多行）——剥离附件块后只展示首行摘要。
  static String _previewOf(String message) {
    final parts = splitUserAttachments(message);
    final preview = parts.text.split('\n').first.trim();
    if (preview.isEmpty) {
      return parts.attachments.isNotEmpty ? '（附件）' : '（空）';
    }
    return preview;
  }

  Widget _queuedRow(
    IdeColors colors,
    int index,
    String message,
    QueuedTurnConfig config,
  ) {
    final preview = _previewOf(message);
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
          // T-ROUND-CFG：该条排队轮将用的模型/模式（入队时快照，切换只影响
          // 之后入队的条目与下一次发送）。
          if (_configLabel(config) case final label?)
            Padding(
              padding: const EdgeInsets.only(left: 6),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: colors.textMuted, fontSize: 10.5),
              ),
            ),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              // 按文本身份取消：本列表是上一帧快照，其间轮末 drain
              // 可能已取走队首，按下标会删错条。
              if (widget.runner.dequeueMessageByText(
                widget.sessionId,
                message,
              )) {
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
