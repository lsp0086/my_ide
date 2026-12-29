part of 'ide_shell.dart';

/// T1：工具活动摘要行——Trae 对话流「已读取 3 个文件，搜索 3 次 ›」样式。
/// 灰色轻文本行穿插在助手内容头部（无卡片面），点击展开逐组子行（缩进）。
/// 数据源：历史轮次读 ChatMessage.toolCounts（落盘），流式期传 runner 实时桶。
class ToolSummaryRow extends StatefulWidget {
  const ToolSummaryRow({
    super.key,
    required this.counts,
    this.readFiles = const [],
    this.searchQueries = const [],
  });

  /// reads/searches/computers/browsers → 次数；只渲染非零组，全零不渲染。
  final Map<String, int> counts;

  /// 本轮读取过的具体文件相对路径（去重保序）；展开后随 reads 组逐行列出。
  final List<String> readFiles;

  /// 本轮搜索过的关键词（去重保序）；展开后随 searches 组逐行列出。
  final List<String> searchQueries;

  @override
  State<ToolSummaryRow> createState() => _ToolSummaryRowState();
}

class _ToolSummaryRowState extends State<ToolSummaryRow> {
  bool _expanded = false;

  /// 单组文案（Trae 措辞口径）。
  static String labelForTest(String key, int n) => switch (key) {
    'reads' => '已读取 $n 个文件',
    'searches' => '搜索 $n 次文件',
    'computers' => '已使用了 $n 次电脑控制',
    'browsers' => '已使用 $n 次浏览器',
    _ => '$key $n',
  };

  /// 组顺序固定（读取→搜索→电脑→浏览器），只保留非零组。
  static List<(String, int)> groupsOfTest(Map<String, int> counts) => [
    for (final key in const ['reads', 'searches', 'computers', 'browsers'])
      if ((counts[key] ?? 0) > 0) (key, counts[key]!),
  ];

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final groups = groupsOfTest(widget.counts);
    if (groups.isEmpty) return const SizedBox.shrink();
    final summary = groups.map((g) => labelForTest(g.$1, g.$2)).join('，');
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // 整行可点（含尾部空白），热区不只有文字。
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            borderRadius: BorderRadius.circular(6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: colors.textMuted, fontSize: 11.5),
                  ),
                ),
                Icon(
                  _expanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  size: 14,
                  color: colors.textMuted,
                ),
              ],
            ),
          ),
          if (_expanded)
            Padding(
              padding: const EdgeInsets.only(top: 2, left: 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final (key, n) in groups) ...[
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        labelForTest(key, n),
                        style: TextStyle(color: colors.textMuted, fontSize: 11),
                      ),
                    ),
                    // reads 组展开后逐行列出具体读了哪几个文件（等宽缩进）；
                    // 长路径单行省略，不撑破气泡。
                    if (key == 'reads')
                      for (final path in widget.readFiles)
                        Padding(
                          padding: const EdgeInsets.only(top: 1, left: 14),
                          child: Text(
                            path,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: colors.textMuted,
                              fontSize: 10.5,
                              fontFamily: 'Menlo',
                            ),
                          ),
                        ),
                    // searches 组同口径：逐行列出搜了什么关键词，不再只给
                    // 一个次数（用户口径「读了搜了什么也要记录」）。
                    if (key == 'searches')
                      for (final q in widget.searchQueries)
                        Padding(
                          padding: const EdgeInsets.only(top: 1, left: 14),
                          child: Text(
                            '搜索：$q',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: colors.textMuted,
                              fontSize: 10.5,
                            ),
                          ),
                        ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}
