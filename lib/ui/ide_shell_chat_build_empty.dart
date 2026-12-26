part of 'ide_shell.dart';

/// 主聊天空态与加载态（自绘，替换原来 EmptyState 的灰圆 + 胶囊堆叠）。
///
/// 设计要点：
/// - 背景层放一块极淡的品牌水印（大字形 + 「暂无对话」大字），让"没有对话"
///   这件事在空白区域也读得出来，而不是一片纯白像界面坏了；
/// - 前景是一张居中的欢迎卡：品牌方块 → 标题 → 一句说明 → 2×2 建议卡 →
///   主按钮（附 ⌘N 提示）；
/// - 加载态复用同一水印，前景换成骨架条 + 「正在加载对话…」，避免启动/切
///   项目时先闪空白再突然出现内容。

/// 空态/加载态共用的背景水印：超大淡图标 + 底部大字，颜色全部走主题，
/// 深色主题下自动变成淡光而非灰块。
class _ChatEmptyWatermark extends StatelessWidget {
  const _ChatEmptyWatermark({required this.colors, required this.text});

  final IdeColors colors;
  final String text;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Stack(
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                // 顶部极淡的品牌光晕，把注意力收到中间的卡片上。
                gradient: RadialGradient(
                  center: const Alignment(0, -0.35),
                  radius: 0.9,
                  colors: [
                    colors.accent.withValues(alpha: 0.07),
                    colors.panel.withValues(alpha: 0),
                  ],
                ),
              ),
            ),
          ),
          // 水印只放大图标：卡片会盖住它的中段，配文字就会出现"半截
          // 大字露在按钮边上"的脏感；"暂无对话"的语义交给前景标题。
          Align(
            alignment: const Alignment(0, -0.05),
            child: Semantics(
              label: text,
              child: Icon(
                Icons.forum_outlined,
                size: 210,
                color: colors.textPrimary.withValues(alpha: 0.028),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 初始空对话：欢迎卡。
class _ChatEmptyView extends StatelessWidget {
  const _ChatEmptyView({
    required this.colors,
    required this.t,
    required this.hasProject,
    required this.running,
    required this.onNewChat,
    required this.starters,
    this.fresh = true,
  });

  final IdeColors colors;
  final AppStrings t;
  final bool hasProject;
  final bool running;
  final VoidCallback onNewChat;

  /// (icon, label, hint, onTap)
  final List<({IconData icon, String label, String hint, VoidCallback onTap})>
  starters;

  /// true = 还没有任何会话（欢迎态：图标 + 建议卡）；
  /// false = 已经新建了会话但还没发第一条消息（干净的草稿态，不再重复
  /// 首页那套建议卡——否则点「新对话」后屏幕一模一样，用户以为没生效）。
  final bool fresh;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        if (fresh) _ChatEmptyWatermark(colors: colors, text: t.chatWatermark),
        // 内容高于视口时不能整体居中：Center + 滚动视图会让超出的部分
        // 从顶部被裁，观感像「试试从这些开始」被卡片压住。改为给内容一个
        // 最小高度、在其中居中，真溢出时从顶部开始滚。
        LayoutBuilder(
          builder: (context, constraints) {
            final minH = constraints.maxHeight - 48;
            return SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: 344,
                    minHeight: minH > 0 ? minH : 0,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.max,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 52,
                        height: 52,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              colors.accent.withValues(alpha: 0.20),
                              colors.accent.withValues(alpha: 0.06),
                            ],
                          ),
                          borderRadius: BorderRadius.circular(15),
                          border: Border.all(
                            color: colors.accent.withValues(alpha: 0.22),
                          ),
                        ),
                        child: Icon(
                          Icons.auto_awesome_rounded,
                          size: 25,
                          color: colors.accent,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        fresh ? t.emptyChat : t.chatDraftEmptyTitle,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: colors.textPrimary,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 7),
                      Text(
                        fresh ? t.chatEmptySubtitle : t.chatDraftEmptySubtitle,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 12,
                          height: 1.55,
                        ),
                      ),
                      if (fresh) ...[
                        const SizedBox(height: 22),
                        // 建议区分区标题（保留原"试试从这些开始"口径）。
                        Text(
                          t.chatStartersTitle,
                          style: TextStyle(
                            color: colors.textMuted,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            letterSpacing: 0.2,
                          ),
                        ),
                        const SizedBox(height: 11),
                        // 单列整宽：面板通常只有 340~360px，2 列会把
                        // 「找出可能的 bug 风险」这类主文案截断成省略号。
                        Column(
                          children: [
                            for (var i = 0; i < starters.length; i++) ...[
                              if (i > 0) const SizedBox(height: 8),
                              _ChatStarterChip(
                                icon: starters[i].icon,
                                label: starters[i].label,
                                hint: starters[i].hint,
                                colors: colors,
                                onTap: starters[i].onTap,
                              ),
                            ],
                          ],
                        ),
                      ],
                      // 草稿态（已建会话、还没发消息）只留提示，不再重复
                      // 「新对话」按钮：这里本来就是新对话，按钮点下去还是
                      // 自己（用户口径：这个不要，仅提示）。需要再开新对话
                      // 走顶栏 ⊕ 或 ⌘N。
                      if (fresh) ...[
                        const SizedBox(height: 22),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            FilledButton.icon(
                              // 空态新建会话：无项目或运行中一律禁用
                              // （此前判 current != null 恒假，禁用失效）。
                              onPressed: !hasProject || running
                                  ? null
                                  : onNewChat,
                              icon: const Icon(Icons.add_rounded, size: 16),
                              label: Text(t.newChat),
                            ),
                            const SizedBox(width: 10),
                            Text(
                              t.chatNewChatShortcut,
                              style: TextStyle(
                                color: colors.textMuted,
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

/// 会话列表载入中：骨架条 + 「正在加载对话…」，替代首帧空白。
class _ChatLoadingView extends StatefulWidget {
  const _ChatLoadingView({required this.colors, required this.t});

  final IdeColors colors;
  final AppStrings t;

  @override
  State<_ChatLoadingView> createState() => _ChatLoadingViewState();
}

class _ChatLoadingViewState extends State<_ChatLoadingView>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = widget.colors;
    // 骨架条宽度（比例）：模拟"用户提问 + 回答 + 追问"的节奏。
    const bars = <({double w, double h, bool alignEnd})>[
      (w: 0.62, h: 12, alignEnd: true),
      (w: 0.86, h: 34, alignEnd: false),
      (w: 0.74, h: 12, alignEnd: false),
      (w: 0.52, h: 12, alignEnd: true),
    ];
    return Stack(
      children: [
        _ChatEmptyWatermark(colors: colors, text: widget.t.chatWatermark),
        Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedBuilder(
                    animation: _ctl,
                    builder: (context, _) {
                      final alpha = 0.30 + 0.45 * _ctl.value;
                      return Column(
                        children: [
                          for (final b in bars) ...[
                            Align(
                              alignment: b.alignEnd
                                  ? Alignment.centerRight
                                  : Alignment.centerLeft,
                              child: FractionallySizedBox(
                                widthFactor: b.w,
                                child: Container(
                                  height: b.h,
                                  decoration: BoxDecoration(
                                    color: colors.panelHover.withValues(
                                      alpha: alpha,
                                    ),
                                    borderRadius: BorderRadius.circular(
                                      b.h > 20 ? 10 : 6,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 10),
                          ],
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.6,
                          valueColor: AlwaysStoppedAnimation(colors.accent),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        widget.t.chatLoading,
                        style: TextStyle(color: colors.textMuted, fontSize: 12),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
