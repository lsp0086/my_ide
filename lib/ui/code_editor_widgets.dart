part of 'code_editor.dart';

/// 编辑器私有子组件：查找条、诊断 gutter painter。
/// （小地图 2026-12-03 按任务清单「不做项」整体移除。）

/// 查找条：编辑器面板第二行的常驻输入条（工具栏行之下、编辑器之上），
/// 对齐 VS Code find widget 的位置口径。
///
/// 2026-12-04（同日二次迭代）：替换态第二行——「替换为」输入框独占一行、
/// 整行宽度可用，不再与查找框并排挤在固定 130px 窄槽里（用户反馈
/// "并在一起占一部分，既不美观也不方便长输入查看"）。替换/全部替换按钮
/// 随替换行移到第二行行尾（VS Code find widget 同款双行结构）。
///
/// 2026-12-04（同日三次迭代，见类内三列结构注释）：查找/替换两框
/// 同左缘、同右缘、同高度由结构保证；查找框不再被尾部控件簇五平分压成
/// 半行宽。
///
/// 2026-12-04：不再作为 re_editor `findBuilder` 的返回值——那条路径把
/// 查找条塞进 CodeEditor 内部 Stack 做非定位子节点，实测 Container 被
/// 拉成整编辑器高（1200x752）、不透明底色整块盖住编辑区、内容行随之
/// 被撑到 741 高，查找输入因此竖直居中在整个页面中部（用户反馈
/// "弹出位置不对/全页面竖直居中"）。改为编辑器面板 Column 的第二行后，
/// 宽度随面板、高度贴合内容（约 42），不再遮挡代码也不再居中。
class _CodeFindBar extends StatelessWidget {
  const _CodeFindBar({required this.controller, this.onClose});

  /// 2026-12-04（同日三次迭代）：查找栏内部从「两行各带尾部按钮」重构为
  /// 三列结构——chevron 列 | 输入列（查找/替换两框）| 尾部控件列。
  /// 旧的 `_kFindBarIndent`（写死的替换行左缘替身常量）已删除：chevron
  /// 独立成列后，两框左缘 = chevron 列实宽 + 6 由结构算出；该常量按错测的
  /// 40px 取值，实测 chevron 更窄，替换框左缘偏移 14px（用户截图反馈
  /// "替换框开头和长度和搜索未对齐"）。

  final CodeFindController controller;

  /// 关闭并把焦点还给编辑器（X / Esc 共用；缺省仅关闭不还焦点）。
  final VoidCallback? onClose;

  void _close() => onClose != null ? onClose!() : controller.close();

  // U2.1：查找/替换输入框接全应用统一装饰——inputFill 底、8px 圆角、
  // enabled 描边 border / focused 描边 accent、hint textMuted 12px；
  // 查找条为紧凑条，contentPadding 比常规面板（h12 v10）收窄为 h10 v6。
  InputDecoration _fieldDeco(IdeColors colors, String hint) {
    return InputDecoration(
      hintText: hint,
      isDense: true,
      filled: true,
      fillColor: colors.inputFill,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      hintStyle: TextStyle(color: colors.textMuted, fontSize: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: colors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: colors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: colors.accent, width: 1.2),
      ),
    );
  }

  // U2.1：条内图标按钮——常规 iconIdle、禁用 textMuted（不再掉回 M3
  // 纯白），hover/highlight 用 panelHover 提亮，显式 click 光标；
  // 收紧尺寸让单行条高贴合内容（替换态第二行同理）。
  IconButton _barButton(
    IdeColors colors, {
    required String tooltip,
    required IconData icon,
    VoidCallback? onPressed,
  }) {
    return IconButton(
      tooltip: tooltip,
      icon: Icon(icon, size: 18, semanticLabel: tooltip),
      onPressed: onPressed,
      color: colors.iconIdle,
      disabledColor: colors.textMuted,
      hoverColor: colors.panelHover,
      highlightColor: colors.panelHover,
      focusColor: colors.accentSoft,
      mouseCursor: SystemMouseCursors.click,
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.all(4),
      constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
    );
  }

  // U3.5：Aa/.* 文字开关（VS Code find widget 同款）——区分大小写/正则，
  // 激活态 accent 描边+Soft 底。click 区 26x26，与图标按钮紧凑档对齐。
  Widget _barToggle(
    IdeColors colors, {
    required String label,
    required bool active,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(6),
        child: Container(
          constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            color: active ? colors.accentSoft : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
            border: active
                ? Border.all(color: colors.accent.withValues(alpha: 0.4))
                : null,
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? colors.accent : colors.iconIdle,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }

  // U2.1：命中计数（"当前/总数"，textSecondary 11px）；无结果提示
  // statusWarn。随查找 controller 的 result 实时刷新。
  Widget _matchCount(IdeColors colors) {
    return ValueListenableBuilder<CodeFindValue?>(
      valueListenable: controller,
      builder: (context, value, _) {
        final result = value?.result;
        if (result == null || result.option.pattern.isEmpty) {
          return const SizedBox.shrink();
        }
        final count = result.matches.length;
        final String text;
        if (count == 0) {
          text = '无结果';
        } else if (result.index >= 0) {
          text = '${result.index + 1}/$count';
        } else {
          text = '$count';
        }
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Text(
            text,
            style: TextStyle(
              color: count == 0 ? colors.statusWarn : colors.textSecondary,
              fontSize: 11,
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final value = controller.value;
    final replaceMode = value?.replaceMode == true;
    final option = value?.option;
    return Container(
      // U2.1：查找条底色显式接 IdeColors（原 colorScheme.surface 间接映射），
      // 底部 divider 分隔线把输入条与编辑器内容区分开。
      decoration: BoxDecoration(
        color: colors.panel,
        border: Border(bottom: BorderSide(color: colors.divider)),
      ),
      child: Material(
        color: Colors.transparent,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          // Esc 关条：焦点在查找/替换输入框内时，re_editor 的 Esc 快捷键
          // 够不着（焦点已离开编辑器节点，CodeShortcutEscIntent 不触发），
          // 由查找条自行消费（与 VS Code 一致）。
          child: Focus(
            // 非占焦点祖先：只接收输入框冒泡上来的按键（自身不进 Tab
            // 序列、不抢焦点）。
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: (node, event) {
              if (event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.escape) {
                _close();
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: Row(
              children: [
                // 替换行展开/收起（VS Code find widget 同款前置 chevron）——
                // 修复"切到替换两个输入框后切不回来"：re_editor 的
                // findMode() 的 copyWith 不透传 replaceMode，只能显式
                // toggleMode；工具栏再点"查找"也不会收起替换行。
                // 2026-12-04（同日三次迭代）：chevron 独立成列，与输入列/
                // 尾部控件列同 30px 行高节奏——查找框/替换框的左缘即
                // "chevron 列实宽 + 6"，由结构算出，不再写死替身常量
                // （旧常量按错测的 40px 取值，实测 chevron 更窄，替换框
                // 左缘偏移 14px，用户截图反馈"开头和搜索未对齐"）。
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _barButton(
                      colors,
                      tooltip: replaceMode ? '收起替换' : '展开替换',
                      icon: replaceMode
                          ? Icons.keyboard_arrow_down_rounded
                          : Icons.keyboard_arrow_right_rounded,
                      onPressed: controller.toggleMode,
                    ),
                    if (replaceMode) const SizedBox(height: 4),
                  ],
                ),
                const SizedBox(width: 6),
                // 输入列：查找/替换两个输入框同列——左缘同为 chevron 列宽
                // + 6；右缘同为「条宽 - 尾部控件列宽 - 6」（尾部列两行
                // 共享同一列宽）；行高同为 30（与尾部按钮行同节奏）。
                // 旧实现两个偏差源一起消掉：写死的左缘替身常量（按错测值
                // 取值）+ 第二行按钮少导致替换框比查找框长 ~280px。
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: SizedBox(
                              height: 30,
                              child: TextField(
                                controller: controller.findInputController,
                                focusNode: controller.findInputFocusNode,
                                autofocus: true,
                                style: TextStyle(
                                  color: colors.textPrimary,
                                  fontSize: 12.5,
                                ),
                                decoration: _fieldDeco(colors, '查找'),
                                onSubmitted: (_) => controller.nextMatch(),
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (replaceMode) ...[
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Expanded(
                              child: SizedBox(
                                height: 30,
                                child: TextField(
                                  controller: controller.replaceInputController,
                                  focusNode: controller.replaceInputFocusNode,
                                  style: TextStyle(
                                    color: colors.textPrimary,
                                    fontSize: 12.5,
                                  ),
                                  decoration: _fieldDeco(colors, '替换为'),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                // 尾部控件列：行1 常规控件簇（计数/Aa/.*/上一个/下一个/
                // 关闭），行2 替换/全部替换（替换态）。列宽取两行最大
                // 宽度，因此输入列两框右缘严格一致；行高同为 30，与输入
                // 列同节奏。
                // 无分屏场景编辑器窗格 ≥280px > 固定控件簇 ~190px，放得
                // 下，不再要横向滚动兜底——旧实现 Flexible（默认 flex 1）
                // 与 Expanded 五平分 flex，把查找框压到半行宽（截图实测
                // 347/739 ≈ 47%）正是"查找框过短、长度不齐"的根因。
                // 窄宽兜底（D1）：窗格 <300px 时隐藏计数文本（尾部簇固定宽
                // 不可压），仍放不下则尾部列横向滚动，关闭按钮不被推出。
                Builder(
                  builder: (context) {
                    final narrow = MediaQuery.sizeOf(context).width < 300;
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            if (!narrow) _matchCount(colors),
                            _barToggle(
                              colors,
                              label: 'Aa',
                              active: option?.caseSensitive ?? false,
                              tooltip: '区分大小写',
                              onPressed: controller.toggleCaseSensitive,
                            ),
                            _barToggle(
                              colors,
                              label: '.*',
                              active: option?.regex ?? false,
                              tooltip: '正则表达式',
                              onPressed: controller.toggleRegex,
                            ),
                            _barButton(
                              colors,
                              tooltip: '上一个',
                              icon: Icons.keyboard_arrow_up_rounded,
                              onPressed: controller.previousMatch,
                            ),
                            _barButton(
                              colors,
                              tooltip: '下一个',
                              icon: Icons.keyboard_arrow_down_rounded,
                              onPressed: controller.nextMatch,
                            ),
                            _barButton(
                              colors,
                              tooltip: '关闭',
                              icon: Icons.close_rounded,
                              onPressed: _close,
                            ),
                          ],
                        ),
                        if (replaceMode) ...[
                          const SizedBox(height: 4),
                          Row(
                            children: [
                              _barButton(
                                colors,
                                tooltip: '替换当前匹配',
                                icon: Icons.find_replace,
                                onPressed: controller.replaceMatch,
                              ),
                              _barButton(
                                colors,
                                tooltip: '全部替换',
                                icon: Icons.done_all_rounded,
                                onPressed: controller.replaceAllMatches,
                              ),
                            ],
                          ),
                        ],
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DiagnosticGutterPainter extends CustomPainter {
  // repaints 只触发重绘不触发重建：re_editor 的 indicator notifier 在
  // 布局期通知，AnimatedBuilder 的 setState 会报 "Build scheduled during
  // frame"。经 CustomPainter 的 repaint 监听只走 paint 阶段。
  _DiagnosticGutterPainter({
    required Listenable? repaints,
    required this.notifier,
    required this.severitiesOf,
    // E14：语义状态色由构建处随主题传入（换主题必整树重建，painter
    // 拿到的是新一套取值），不再用不随亮暗的裸字面量。
    required this.colors,
  }) : super(repaint: repaints);

  final ValueNotifier<CodeIndicatorValue?> notifier;
  final Map<int, DiagnosticSeverity> Function() severitiesOf;
  final IdeColors colors;

  @override
  void paint(Canvas canvas, Size size) {
    final value = notifier.value;
    final severities = severitiesOf();
    if (value == null || severities.isEmpty) return;
    final paint = Paint()..style = PaintingStyle.fill;
    for (final para in value.paragraphs) {
      final severity = severities[para.index];
      if (severity == null) continue;
      paint.color = _colorOf(severity);
      final cy = para.top + para.height / 2;
      canvas.drawCircle(Offset(size.width / 2, cy), 3, paint);
    }
  }

  Color _colorOf(DiagnosticSeverity severity) {
    switch (severity) {
      case DiagnosticSeverity.error:
        return colors.statusError;
      case DiagnosticSeverity.warning:
        return colors.statusWarn;
      case DiagnosticSeverity.info:
        return colors.statusInfo;
      case DiagnosticSeverity.hint:
        return colors.textMuted;
    }
  }

  @override
  bool shouldRepaint(covariant _DiagnosticGutterPainter oldDelegate) {
    // 内容变化经 repaint listenable 驱动；此处仅在 painter 语义变化时重建。
    return oldDelegate.notifier != notifier;
  }
}
