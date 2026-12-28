part of 'ide_shell.dart';

/// 连续工具活动聚合卡（用户口径：「多个连续调用工具应该收起来和任务清单
/// 一样」）。
///
/// 现状是一轮里跑 10 条命令 + 5 个文件改动时，对话流会竖排：命令组（>4 露
/// 4）+ 工具摘要行 + 文件改动行（>3 露 3 + 一个"点击查看全部"弹窗按钮），
/// 一屏全是块，正文被顶走。任务清单卡的口径是「收起成一条浅灰 pill，点开
/// 就地展开列表」，本卡照抄那套形态与配色：
///   - 收起态：24 高一行 pill（图标 + 摘要 + 展开箭头），panelHover 底、圆角 10；
///   - 展开态：panelElevated + borderStrong + 阴影、圆角 12，内容原样就地展开
///     （不弹窗、不跳转）。
///
/// 只有【条目 ≥2】才收：单条工具活动直显原组件，避免把唯一一条信息藏进
/// pill 里（点开才发现只有一行命令，反而多一次点击）。
class ConversationToolActivityCard extends StatefulWidget {
  const ConversationToolActivityCard({
    super.key,
    required this.summary,
    required this.detail,
    this.initiallyCollapsed = true,
  });

  /// 收起态摘要文案（由 [summaryOf] 生成，调用方可自行覆盖）。
  final String summary;

  /// 展开后内容：调用方按原有顺序拼好的组件列（命令组/文件行/摘要行）。
  final List<Widget> detail;

  final bool initiallyCollapsed;

  /// 收起态摘要：只列有内容的类目，顺序 命令 → 文件改动 → 读取/搜索等。
  static String summaryOf({
    int commands = 0,
    int files = 0,
    Map<String, int> counts = const {},
  }) {
    final parts = <String>[
      if (commands > 0) '$commands 条命令',
      if (files > 0) '$files 个文件改动',
      for (final (key, n) in _ToolSummaryRowState.groupsOfTest(counts))
        _ToolSummaryRowState.labelForTest(key, n),
    ];
    if (parts.isEmpty) return '工具活动';
    return parts.join(' · ');
  }

  /// 是否聚合收起：条目数合计 ≥2（命令逐条计数，文件改动与只读活动摘各自
  /// 只算 1 个条目——它们在展开态里本来就是成组呈现）。
  static bool shouldCollapseForTest({
    int commands = 0,
    int files = 0,
    Map<String, int> counts = const {},
  }) {
    final items =
        commands +
        (files > 0 ? 1 : 0) +
        (counts.values.any((v) => v > 0) ? 1 : 0);
    return items >= 2;
  }

  @override
  State<ConversationToolActivityCard> createState() =>
      _ConversationToolActivityCardState();
}

class _ConversationToolActivityCardState
    extends State<ConversationToolActivityCard> {
  late bool _collapsed = widget.initiallyCollapsed;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      key: const ValueKey('conversationToolActivityCard'),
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
            label: '工具活动，${widget.summary}',
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _collapsed = !_collapsed),
              child: SizedBox(
                height: 24,
                child: Row(
                  children: [
                    Icon(
                      Icons.construction_rounded,
                      size: 13,
                      color: colors.accent,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        widget.summary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.textSecondary,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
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
            ),
          ),
          if (!_collapsed)
            Padding(
              key: const ValueKey('conversationToolActivityDetail'),
              padding: const EdgeInsets.only(top: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: widget.detail,
              ),
            ),
        ],
      ),
    );
  }
}
