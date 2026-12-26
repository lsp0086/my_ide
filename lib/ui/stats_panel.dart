import 'package:flutter/material.dart';

import '../ai/chat_store.dart';
import '../ai/usage_ledger.dart';
import '../theme/app_colors.dart';
import '../version/checkpoint_store.dart';
import 'empty_state.dart';
import 'ui_format.dart';

/// 每日聚合统计：对话轮次 + token 消耗 + 文件改动。
class _DayStat {
  int userMessages = 0;
  int assistantTurns = 0;
  int promptTokens = 0;
  int completionTokens = 0;
  int durationMs = 0;
  int checkpointCount = 0;
  int fileChanges = 0;

  int get totalTokens => promptTokens + completionTokens;
  bool get isEmpty =>
      userMessages == 0 &&
      assistantTurns == 0 &&
      checkpointCount == 0 &&
      fileChanges == 0;

  /// 热力强度：对话轮次 + 文件改动。
  int get score => assistantTurns + fileChanges;
}

/// 边栏统计面板：GitHub 风格贡献热力图，点击每天弹出当日详情。
///
/// E6：聚合缓存必须是实例级。此前是 `static` 字段，同进程多窗口共用一份：
/// 窗口 B（项目 B）重建时直接命中窗口 A（项目 A）写进的缓存，热力图与
/// 小结卡展示的是别的项目的数据。改为实例缓存 + 指纹纳入 `rootPath`，
/// 不同项目/不同内容永不碰撞。
class StatsPanel extends StatefulWidget {
  const StatsPanel({super.key, this.onClose});

  final VoidCallback? onClose;

  @override
  State<StatsPanel> createState() => _StatsPanelState();

  /// 日键归一（测试可见）：同一天的消息/checkpoint 归入同一桶。
  static DateTime dayKeyOf(DateTime dt) => DateTime(dt.year, dt.month, dt.day);

  /// 会话内容指纹（消息数 + 最后消息时间），轻量粗键。
  ///
  /// E6：纯函数提到 Widget 上，实例 State 只做缓存读写——指纹口径不变，
  /// 单测可直接调用（不依赖 build）。
  static int chatsFingerprint(List<ChatSession> sessions) {
    var h = sessions.length;
    for (final s in sessions) {
      h = h * 31 + s.messages.length;
      final last = s.messages.isEmpty
          ? 0
          : (s.messages.last.createdAt ?? DateTime.now())
                .millisecondsSinceEpoch;
      h = h * 31 + last.hashCode;
      // D3（本轮）：指纹纳入 token 累计——流式完成后回填的 token 统计
      // 不改消息数也不改末条 createdAt，旧指纹命中缓存则热力图/汇总
      // 短暂陈旧到下一条消息。各会话累计 token 变化即失效重算。
      var tokens = 0;
      for (final m in s.messages) {
        tokens += (m.promptTokens ?? 0) + (m.completionTokens ?? 0);
      }
      h = h * 31 + tokens;
    }
    return h;
  }
}

class _StatsPanelState extends State<StatsPanel> {
  /// 实例级聚合缓存（键 = 内容指纹，含 rootPath）。
  int? _aggCacheKey;
  Map<DateTime, _DayStat>? _aggCache;

  // B10：费用维度——账本按 provider+model 真实定价记日费用；
  // 汇总与热力图 tooltip 展示，无单价配置（cost=0）时只显示 token。
  double _ledgerTotalCost = 0;
  Map<String, double> _ledgerDayCosts = const {};

  @override
  void initState() {
    super.initState();
    () async {
      try {
        final ledger = await UsageLedger.load();
        if (!mounted) return;
        setState(() {
          _ledgerTotalCost = ledger.totalCost;
          _ledgerDayCosts = {
            for (final k in ledger.dayKeysSorted) k: ledger.costOfDay(k),
          };
        });
      } catch (_) {}
    }();
  }

  /// B10（展示侧）：tooltip 追加当日费用尾缀（无费用返回空串）。
  String _dayCost(Map<String, double> dayCosts, DateTime day) {
    final c = dayCosts[UsageLedger.dayKey(day)] ?? 0;
    return c > 0 ? ' · \$${c.toStringAsFixed(2)}' : '';
  }

  Map<DateTime, _DayStat> _aggregate(
    String rootPath,
    List<ChatSession> sessions,
    List<CheckpointInfo> checkpoints,
  ) {
    // R-STATS-CACHE：按会话内容指纹粗粒度失效——长 token 统计累积后
    // 每次 rebuild 全量遍历会话×消息 O(N)，UI 卡顿。粗键漏检代价仅为
    // 一次重算（无正确性风险）。
    // E6：指纹纳入 rootPath——跨项目/跨窗口不得命中同一缓存。
    final sessionsStamp = Object.hash(
      rootPath,
      StatsPanel.chatsFingerprint(sessions),
      checkpoints.length,
      checkpoints.isEmpty
          ? 0
          : checkpoints.first.createdAt.millisecondsSinceEpoch,
    );
    if (_aggCacheKey == sessionsStamp && _aggCache != null) {
      return _aggCache!;
    }
    final map = <DateTime, _DayStat>{};
    _DayStat statOf(DateTime dt) {
      final key = StatsPanel.dayKeyOf(dt);
      return map.putIfAbsent(key, () => _DayStat());
    }

    for (final s in sessions) {
      for (final m in s.messages) {
        final st = statOf(m.createdAt ?? DateTime.now());
        if (m.role == 'user') {
          st.userMessages++;
        } else {
          st.assistantTurns++;
          st.promptTokens += m.promptTokens ?? 0;
          st.completionTokens += m.completionTokens ?? 0;
          st.durationMs += m.durationMs ?? 0;
        }
      }
    }
    for (final cp in checkpoints) {
      final st = statOf(cp.createdAt);
      st.checkpointCount++;
      st.fileChanges += cp.files.where((e) => !e.endsWith('.DS_Store')).length;
    }
    _aggCacheKey = sessionsStamp;
    _aggCache = map;
    return map;
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final chats = ChatScope.of(context);
    final checkpoints = CheckpointScope.of(context);
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[chats, checkpoints]),
      builder: (context, _) {
        // 热力色阶跟随当前主题亮度：暗色主题用深灰空格 + 提亮绿谱。
        final levels = _StatsPanelLevels.forBrightness(
          Theme.of(context).brightness,
        );
        final stats = _aggregate(
          checkpoints.rootPath ?? '',
          chats.sessions,
          checkpoints.checkpoints,
        );
        var maxScore = 0;
        for (final st in stats.values) {
          if (st.score > maxScore) maxScore = st.score;
        }
        var totalTurns = 0;
        var totalTokens = 0;
        var activeDays = 0;
        for (final st in stats.values) {
          totalTurns += st.assistantTurns;
          totalTokens += st.totalTokens;
          if (!st.isEmpty) activeDays++;
        }

        // E17：本周/本月小结数据——右侧小卡给"最近干了多少"的即时反馈，
        // 不必去数 26×7 格热力图（除本面板太散、无焦点）。
        final today = StatsPanel.dayKeyOf(DateTime.now());
        final weekStart = today.subtract(Duration(days: today.weekday - 1));
        final monthStart = DateTime(today.year, today.month);
        var weekTurns = 0;
        var weekTokens = 0;
        var weekChanges = 0;
        var monthTurns = 0;
        var monthTokens = 0;
        var monthChanges = 0;
        for (final entry in stats.entries) {
          final day = entry.key;
          final st = entry.value;
          final inWeek = !day.isBefore(weekStart) && !day.isAfter(today);
          final inMonth = !day.isBefore(monthStart) && !day.isAfter(today);
          if (inWeek) {
            weekTurns += st.assistantTurns;
            weekTokens += st.totalTokens;
            weekChanges += st.fileChanges;
          }
          if (inMonth) {
            monthTurns += st.assistantTurns;
            monthTokens += st.totalTokens;
            monthChanges += st.fileChanges;
          }
        }

        // 最近 26 周（182 天），列为周、行为星期一~日。
        const weeks = 26;
        final weekday = today.weekday; // 1=周一
        final lastMonday = today.subtract(
          Duration(days: weekday - 1 + (weeks - 1) * 7),
        );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Row(
                children: [
                  Text(
                    '贡献统计',
                    style: TextStyle(
                      color: colors.textSecondary,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.4,
                    ),
                  ),
                  const Spacer(),
                  if (widget.onClose != null)
                    IconButton(
                      tooltip: '关闭',
                      visualDensity: VisualDensity.compact,
                      onPressed: widget.onClose,
                      icon: Icon(
                        Icons.close_rounded,
                        size: 16,
                        semanticLabel: '关闭',
                        color: colors.textMuted,
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
              child: Wrap(
                spacing: 16,
                runSpacing: 4,
                children: [
                  _SummaryItem(label: '对话轮次', value: '$totalTurns'),
                  _SummaryItem(
                    label: '消耗 tokens',
                    value: formatTokens(totalTokens),
                  ),
                  // B10：费用维度——账本按模型定价折算 USD；未配置单价
                  //（恒 0）时只显示 token，不显示 NaN/0 伪费用。
                  if (_ledgerTotalCost > 0)
                    _SummaryItem(
                      label: '累计费用',
                      value: '\$${_ledgerTotalCost.toStringAsFixed(2)}',
                    ),
                  _SummaryItem(label: '活跃天数', value: '$activeDays'),
                  // E17：本周/本月小结卡——与总量并排，聚焦"最近"。
                  _SummaryItem(label: '本周轮次', value: '$weekTurns'),
                  _SummaryItem(
                    label: '本周 tokens',
                    value: formatTokens(weekTokens),
                  ),
                  _SummaryItem(label: '本周改动文件', value: '$weekChanges'),
                  _SummaryItem(label: '本月轮次', value: '$monthTurns'),
                  _SummaryItem(
                    label: '本月 tokens',
                    value: formatTokens(monthTokens),
                  ),
                  _SummaryItem(label: '本月改动文件', value: '$monthChanges'),
                ],
              ),
            ),
            Expanded(
              child: stats.isEmpty && checkpoints.checkpoints.isEmpty
                  // UI-3：收敛到统一 EmptyState 组件（D13 规格）——原 E17
                  // 手写图标+双行文案删除，规格与文件树/搜索/版本面板一致。
                  ? const EmptyState(
                      icon: Icons.query_stats_rounded,
                      title: '暂无统计数据，先开始一次 AI 对话',
                      detail: '用户编辑与 AI 改动都会自动记为版本节点，此处按天汇总',
                    )
                  : SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.all(14),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // 星期标签列
                          Column(
                            children: [
                              for (var r = 0; r < 7; r++)
                                Container(
                                  height: 13,
                                  margin: const EdgeInsets.only(bottom: 3),
                                  alignment: Alignment.centerRight,
                                  child: Text(
                                    // R6-2：r=0..6 对应周一..周日（lastMonday
                                    // 为周一锚点），标签须画在 r=0/2/4 行。
                                    r == 0
                                        ? '一'
                                        : r == 2
                                        ? '三'
                                        : r == 4
                                        ? '五'
                                        : '',
                                    style: TextStyle(
                                      color: colors.textMuted,
                                      // D5：9→10，中文单字（一/三/五）在暗色
                                      // 背景上才可辨。A22 批量提号时特调值
                                      // 豁免（10 已是 D5 结论，不再上探）。
                                      fontSize: 10,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(width: 6),
                          // E17：月份标签行——26 周横向很长，无月份参照时
                          // 用户数不清"哪一段对应哪个月"。每列按月变化处标注
                          // "M月"（与 GitHub 贡献图的月份标签同思路）。
                          // D5：此处在外层横向 SingleChildScrollView 的 Row
                          // 内，主轴宽度无界，Expanded 会抛「non-zero flex but
                          // unbounded width」断言（debug 下有数据即崩）——
                          // 列内容本就 shrink-wrap，去掉 flex 包装。
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  // U5.9：月份标签槽位与热力图列节距同宽（16px，
                                  // 含 3px 列间隙），改格子命中区扩宽后仍按列对齐。
                                  for (var w = 0; w < weeks; w++)
                                    SizedBox(
                                      width: 16,
                                      child: Builder(
                                        builder: (_) {
                                          final colDay = lastMonday.add(
                                            Duration(days: w * 7),
                                          );
                                          final prevDay = lastMonday.add(
                                            Duration(days: (w - 1) * 7),
                                          );
                                          if (colDay.month != prevDay.month) {
                                            return Text(
                                              '${colDay.month}月',
                                              // U5.9：月份标签 9→10，与星期
                                              // 标签同档位（中文单字可辨）。
                                              style: TextStyle(
                                                color: colors.textMuted,
                                                fontSize: 10,
                                              ),
                                            );
                                          }
                                          return const SizedBox.shrink();
                                        },
                                      ),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 2),
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  for (var w = 0; w < weeks; w++)
                                    Row(
                                      children: [
                                        Column(
                                          children: [
                                            for (var r = 0; r < 7; r++)
                                              Builder(
                                                builder: (_) {
                                                  final day = lastMonday.add(
                                                    Duration(days: w * 7 + r),
                                                  );
                                                  if (day.isAfter(today)) {
                                                    // U5.9：未来日期占位与
                                                    // 命中槽位同节距（16×16）。
                                                    return const SizedBox(
                                                      width: 16,
                                                      height: 16,
                                                    );
                                                  }
                                                  final st = stats[day];
                                                  final level = _levelFor(
                                                    st?.score ?? 0,
                                                    maxScore,
                                                  );
                                                  // U5.9：13px 格子外包透明
                                                  // GestureDetector，命中区扩到
                                                  // 16×16（=行/列节距，覆盖格间
                                                  // 空隙；再大须改网格节距，会破
                                                  // 坏与星期/月份标签的像素对齐），
                                                  // 并补点击指针。
                                                  return Tooltip(
                                                    // B10：tooltip 追加当日费用
                                                    //（账本定价折算，无记录不显示）。
                                                    message:
                                                        '${_dateLabel(day)} · ${st?.assistantTurns ?? 0} 轮 · ${formatTokens(st?.totalTokens ?? 0)} tokens'
                                                        '${_dayCost(_ledgerDayCosts, day)}',
                                                    child: MouseRegion(
                                                      cursor: SystemMouseCursors
                                                          .click,
                                                      child: SizedBox(
                                                        width: 16,
                                                        height: 16,
                                                        child: GestureDetector(
                                                          behavior:
                                                              HitTestBehavior
                                                                  .opaque,
                                                          onTap: () =>
                                                              _showDayDetail(
                                                                context,
                                                                colors,
                                                                day,
                                                                st ??
                                                                    _DayStat(),
                                                              ),
                                                          child: Container(
                                                            width: 13,
                                                            height: 13,
                                                            margin:
                                                                const EdgeInsets.only(
                                                                  bottom: 3,
                                                                ),
                                                            decoration: BoxDecoration(
                                                              color:
                                                                  levels[level],
                                                              borderRadius:
                                                                  BorderRadius.circular(
                                                                    3,
                                                                  ),
                                                              border: Border.all(
                                                                color: colors
                                                                    .border,
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  );
                                                },
                                              ),
                                          ],
                                        ),
                                      ],
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
              child: Row(
                children: [
                  Text(
                    '少',
                    style: TextStyle(color: colors.textMuted, fontSize: 11),
                  ),
                  const SizedBox(width: 6),
                  for (var i = 0; i < levels.length; i++)
                    Container(
                      width: 13,
                      height: 13,
                      margin: const EdgeInsets.only(right: 3),
                      decoration: BoxDecoration(
                        color: levels[i],
                        borderRadius: BorderRadius.circular(3),
                        border: Border.all(color: colors.border),
                      ),
                    ),
                  const SizedBox(width: 6),
                  Text(
                    '多',
                    style: TextStyle(color: colors.textMuted, fontSize: 11),
                  ),
                  const Spacer(),
                  // F17：窄面板下右侧说明文字必须可收缩+截断——原裸 Text
                  // 在 Row+Spacer 布局里无弹性约束，窄视口 RenderFlex 溢出。
                  Flexible(
                    child: Text(
                      '点击每天查看对话次数与 tokens',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      style: TextStyle(color: colors.textMuted, fontSize: 11),
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  // ── 展示辅助（原 StatsPanel 实例方法，E6 迁入 State） ──

  int _levelFor(int score, int maxScore) {
    if (score <= 0 || maxScore <= 0) return 0;
    final ratio = score / maxScore;
    if (ratio > 0.75) return 4;
    if (ratio > 0.5) return 3;
    if (ratio > 0.25) return 2;
    return 1;
  }

  String _dateLabel(DateTime day) =>
      '${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

  void _showDayDetail(
    BuildContext context,
    IdeColors colors,
    DateTime day,
    _DayStat st,
  ) {
    showDialog(
      context: context,
      barrierDismissible: true,
      // R1-D10：颜色在 builder 内取——弹层挂起期间切主题不刷新旧主题色。
      builder: (ctx) {
        final colors = IdeColors.of(ctx);
        return Dialog(
          backgroundColor: colors.panelElevated,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: colors.borderStrong),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _dateLabel(day),
                          style: TextStyle(
                            color: colors.textPrimary,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            fontFamily: 'Menlo',
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => Navigator.of(ctx).pop(),
                        icon: Icon(
                          Icons.close_rounded,
                          size: 18,
                          semanticLabel: '关闭',
                          color: colors.textMuted,
                        ),
                      ),
                    ],
                  ),
                  Divider(height: 16, color: colors.divider),
                  _DetailRow(
                    label: '对话轮次',
                    value:
                        '${st.assistantTurns}（用户 ${st.userMessages} / 助手 ${st.assistantTurns}）',
                  ),
                  const SizedBox(height: 8),
                  _DetailRow(
                    label: '消耗 tokens',
                    value:
                        '共 ${formatTokens(st.totalTokens)}（输入 ${formatTokens(st.promptTokens)} / 输出 ${formatTokens(st.completionTokens)}）',
                  ),
                  const SizedBox(height: 8),
                  _DetailRow(
                    label: '文件改动',
                    value: '${st.fileChanges} 个（${st.checkpointCount} 个版本节点）',
                  ),
                  const SizedBox(height: 8),
                  _DetailRow(
                    label: '对话耗时',
                    value: formatDuration(st.durationMs),
                  ),
                  if (st.isEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      '当天暂无对话与改动记录',
                      style: TextStyle(color: colors.textMuted, fontSize: 12),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 色阶（主题亮度分两套）+ 纯函数工具：从实例 build 中拆出，保持类体聚焦。
class _StatsPanelLevels {
  const _StatsPanelLevels._();

  /// GitHub 贡献绿色阶：空 + 4 档由浅到深，按主题亮度分两套——暗色主题
  /// 下空格用中性深灰（亮色 #EBEDF0 在暗面板上刺眼），绿谱同步提亮。
  static const List<Color> _lightLevels = <Color>[
    Color(0xFFEBEDF0),
    Color(0xFF9BE9A8),
    Color(0xFF40C463),
    Color(0xFF30A14E),
    Color(0xFF216E39),
  ];

  static const List<Color> _darkLevels = <Color>[
    Color(0xFF2B2B30),
    Color(0xFF0E4429),
    Color(0xFF006D32),
    Color(0xFF26A641),
    Color(0xFF39D353),
  ];

  static List<Color> forBrightness(Brightness brightness) =>
      brightness == Brightness.dark ? _darkLevels : _lightLevels;
}

class _SummaryItem extends StatelessWidget {
  const _SummaryItem({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          style: TextStyle(
            color: colors.textPrimary,
            fontSize: 15,
            fontWeight: FontWeight.w700,
            fontFamily: 'Menlo',
          ),
        ),
        Text(label, style: TextStyle(color: colors.textMuted, fontSize: 11)),
      ],
    );
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 76,
          child: Text(
            label,
            style: TextStyle(color: colors.textMuted, fontSize: 12.5),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              color: colors.textPrimary,
              fontSize: 12.5,
              fontFamily: 'Menlo',
            ),
          ),
        ),
      ],
    );
  }
}
