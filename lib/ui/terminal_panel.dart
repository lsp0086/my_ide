import 'dart:async';

import 'package:flutter/material.dart';

import '../i18n/app_strings.dart';
import '../theme/app_colors.dart';
import 'terminal_panel_model.dart';

export 'terminal_panel_model.dart'
    show
        TerminalPanelBackend,
        TerminalPanelErrorKind,
        TerminalPanelModel,
        TerminalPanelTab,
        TerminalSessionPanelBackend;

/// E2：常驻终端面板——底部可折叠面板，与 AI 面板并列。
///
/// 生命周期：会话由宿主（IdeShell）持有的 [TerminalPanelModel] 承载，
/// 面板收起 = 本 Widget 卸载 = 轮询暂停（输出由后端环形缓冲兜住不丢，
/// 重新展开后首帧 tick 补齐）。本 Widget 的 Timer/监听/控制器在 dispose
/// 全部释放；模型通知回调做 mounted 检查，build 期间不 setState。
class TerminalPanel extends StatefulWidget {
  const TerminalPanel({
    super.key,
    required this.model,
    this.onClose,
    this.onResize,
  });

  final TerminalPanelModel model;

  /// 收起面板（折叠入口）。
  final VoidCallback? onClose;

  /// 顶部拖拽条调整高度（dy 为拖拽位移，向上拖 dy<0 → 面板增高）。
  final ValueChanged<double>? onResize;

  @override
  State<TerminalPanel> createState() => _TerminalPanelState();
}

class _TerminalPanelState extends State<TerminalPanel> {
  static const Duration _pollInterval = Duration(milliseconds: 500);
  Timer? _pollTimer;
  final TextEditingController _input = TextEditingController();
  final FocusNode _inputFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    widget.model.onChanged = _onModelChanged;
    _pollTimer = Timer.periodic(_pollInterval, (_) => widget.model.tick());
    // 重新展开时先补一轮（消费隐藏期间积压的输出）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.model.tick();
    });
  }

  @override
  void didUpdateWidget(TerminalPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.model, widget.model)) {
      oldWidget.model.onChanged = null;
      widget.model.onChanged = _onModelChanged;
    }
  }

  void _onModelChanged() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _pollTimer = null;
    widget.model.onChanged = null;
    _input.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _input.text;
    if (text.trim().isEmpty) return;
    _input.clear();
    _inputFocus.requestFocus();
    await widget.model.sendCommand(text);
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final strings = AppStrings.of(context);
    final model = widget.model;
    final empty = model.tabs.isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildDragHandle(colors),
        _buildHeader(model, strings, colors),
        Divider(height: 1, thickness: 1, color: colors.border),
        if (model.errorKind != null) _buildErrorBar(model, strings, colors),
        Expanded(
          child: empty
              ? _buildEmpty(model, strings, colors)
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 状态行（退出码/状态逃逸）在提示行上方，不占输入区。
                    ?_buildStatusRow(model, strings, colors),
                    Expanded(child: _buildOutput(model, strings, colors)),
                  ],
                ),
        ),
      ],
    );
  }

  /// 顶部拖拽条：调高度（只改高度，窄窗口不横向溢出）。
  Widget _buildDragHandle(IdeColors colors) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragUpdate: (d) => widget.onResize?.call(d.delta.dy),
      child: MouseRegion(
        cursor: SystemMouseCursors.resizeUpDown,
        child: SizedBox(
          height: 8,
          child: Center(
            child: Container(
              width: 42,
              height: 3,
              decoration: BoxDecoration(
                color: colors.divider,
                borderRadius: BorderRadius.circular(99),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(
    TerminalPanelModel model,
    AppStrings strings,
    IdeColors colors,
  ) {
    return SizedBox(
      height: 36,
      child: Row(
        children: [
          Expanded(
            child: model.tabs.isEmpty
                ? Padding(
                    padding: const EdgeInsets.only(left: 10),
                    child: Text(
                      strings.terminal,
                      style: TextStyle(
                        color: colors.textMuted,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  )
                // 横向滚动 tab 列表：多会话窄窗口不溢出。
                : ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    itemCount: model.tabs.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 4),
                    itemBuilder: (context, i) {
                      final tab = model.tabs[i];
                      // F19：tab item 按会话 id 给 Key——与编辑器标签
                      // ValueKey(path) 口径一致，防复用错位（关闭/切换
                      // 亚后状态不串）。
                      return _TerminalTabChip(
                        key: ValueKey(tab.id),
                        label: '${strings.terminal} ${tab.title}',
                        selected: i == model.activeIndex,
                        finished: tab.finished,
                        onTap: () => model.setActive(i),
                        onClose: () => unawaited(model.closeSession(i)),
                      );
                    },
                  ),
          ),
          IconButton(
            tooltip: strings.terminalNewSession,
            visualDensity: VisualDensity.compact,
            onPressed: model.creating ? null : () => unawaited(model.createSession()),
            icon: model.creating
                ? SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: colors.accent,
                    ),
                  )
                : Icon(Icons.add_rounded, size: 18, color: colors.textMuted),
          ),
          Builder(
            builder: (context) {
              final tab = model.active;
              final canKill = tab != null && !tab.finished && !tab.killing;
              return IconButton(
                tooltip: strings.terminalInterrupt,
                visualDensity: VisualDensity.compact,
                onPressed: canKill ? () => unawaited(model.killActive()) : null,
                icon: Icon(
                  Icons.stop_rounded,
                  size: 18,
                  color: canKill ? colors.statusWarn : colors.textMuted,
                ),
              );
            },
          ),
          IconButton(
            tooltip: strings.terminalClosePanel,
            visualDensity: VisualDensity.compact,
            onPressed: widget.onClose,
            icon: Icon(Icons.close_rounded, size: 16, color: colors.textMuted),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorBar(
    TerminalPanelModel model,
    AppStrings strings,
    IdeColors colors,
  ) {
    final detail = model.errorDetail;
    final text = switch (model.errorKind!) {
      TerminalPanelErrorKind.limitReached => strings.terminalLimitReached,
      TerminalPanelErrorKind.createFailed => detail == null
          ? strings.terminalCreateFailed
          : '${strings.terminalCreateFailed}：$detail',
      TerminalPanelErrorKind.gateRejected =>
        detail ?? strings.terminalGateRejected,
      TerminalPanelErrorKind.sessionFinished => strings.terminalSessionFinished,
      TerminalPanelErrorKind.writeFailed => detail == null
          ? strings.terminalWriteFailed
          : '${strings.terminalWriteFailed}：$detail',
      TerminalPanelErrorKind.killFailed => strings.terminalKillFailed,
    };
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      color: colors.dangerStrong,
      child: Row(
        children: [
          Icon(Icons.warning_amber_rounded, size: 13, color: colors.onDanger),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: colors.onDanger, fontSize: 11.5),
            ),
          ),
          InkWell(
            onTap: model.clearError,
            borderRadius: BorderRadius.circular(6),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(Icons.close_rounded, size: 13, color: colors.onDanger),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty(
    TerminalPanelModel model,
    AppStrings strings,
    IdeColors colors,
  ) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.terminal_rounded, size: 28, color: colors.textMuted),
          const SizedBox(height: 10),
          Text(
            strings.terminalNoActiveSession,
            style: TextStyle(
              color: colors.textSecondary,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              strings.terminalEmptyHint,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 12,
                height: 1.45,
              ),
            ),
          ),
          const SizedBox(height: 10),
          FilledButton.icon(
            onPressed: model.creating
                ? null
                : () => unawaited(model.createSession()),
            icon: const Icon(Icons.add_rounded, size: 16),
            label: Text(strings.terminalNewSession),
          ),
        ],
      ),
    );
  }

  Widget _buildOutput(
    TerminalPanelModel model,
    AppStrings strings,
    IdeColors colors,
  ) {
    final tab = model.active!;
    final lines = tab.lines;
    // REPL：提示行（$ 前缀 + 无边框输入）与历史输出同处一个 ListView，
    // index 0（reverse 模式=最底）恒为提示行——去掉独立输入框容器后
    // "一行一对话"：每条命令与它的输出同为一行行文本。
    return Container(
      // F14：底色改面板统一档（panelElevated）——与右侧编辑器/面板背景
      // 一致；此前 inputFill 填充色让输出区像一块嵌错位置的输入框。
      color: colors.panelElevated,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      // reverse + 倒序取行：新输出贴底；用户上滚看历史时位置稳定不跳。
      child: ListView.builder(
        reverse: true,
        itemCount: lines.length + 1,
        itemBuilder: (context, i) {
          if (i == 0) return _buildPromptRow(model, strings, colors);
          final line = lines[lines.length - i];
          // F14：输出可选（长日志/错误栈可复制）——diff_view 同款
          // SelectableText 口径，此前 Text 不可选只能干看。
          return SelectableText(
            line,
            style: TextStyle(
              fontFamily: 'Menlo',
              fontSize: 12,
              height: 1.35,
              color: colors.textPrimary,
            ),
          );
        },
      ),
    );
  }

  /// 行式提示（REPL 输入行）：`$ ` 前缀 + 无边框透明 TextField。
  /// 对标 gemini-cli "stable input prompt that doesn't jump around"——
  /// 提示行就是输出的最后一行，不因新输出滚动而跳动位置（reverse 列表
  /// 天然贴底），也没有外框/填充色等"输入框"视觉。会话已结束时禁用。
  Widget _buildPromptRow(
    TerminalPanelModel model,
    AppStrings strings,
    IdeColors colors,
  ) {
    final tab = model.active!;
    final enabled = !tab.finished;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text(
          '\$ ',
          style: TextStyle(
            fontFamily: 'Menlo',
            fontSize: 12,
            height: 1.35,
            color: enabled ? colors.accent : colors.textMuted,
          ),
        ),
        Expanded(
          child: TextField(
            controller: _input,
            focusNode: _inputFocus,
            enabled: enabled,
            style: TextStyle(
              fontFamily: 'Menlo',
              fontSize: 12,
              height: 1.35,
              color: colors.textPrimary,
            ),
            decoration: InputDecoration(
              isDense: true,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              disabledBorder: InputBorder.none,
              filled: false,
              contentPadding: EdgeInsets.zero,
              hintText: enabled ? null : strings.terminalSessionFinished,
              hintStyle: TextStyle(
                fontFamily: 'Menlo',
                fontSize: 12,
                color: colors.textMuted,
              ),
            ),
            onSubmitted: (_) => unawaited(_send()),
          ),
        ),
      ],
    );
  }

  Widget? _buildStatusRow(
    TerminalPanelModel model,
    AppStrings strings,
    IdeColors colors,
  ) {
    final tab = model.active;
    if (tab == null) return null;
    final exited = tab.finished;
    final dirty = !exited && tab.stateHint != null;
    if (!exited && !dirty) return null;
    final text = exited
        ? strings.terminalExitLabel(tab.exitCode)
        : '${strings.terminalStateDirty}：${tab.stateHint}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
      child: Row(
        children: [
          Icon(
            exited ? Icons.check_circle_rounded : Icons.info_rounded,
            size: 12,
            color: exited ? colors.statusOk : colors.statusWarn,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: exited ? colors.textMuted : colors.statusWarn,
                fontSize: 11,
              ),
            ),
          ),
        ],
      ),
    );
  }

  }

class _TerminalTabChip extends StatelessWidget {
  const _TerminalTabChip({
    super.key,
    required this.label,
    required this.selected,
    required this.finished,
    required this.onTap,
    required this.onClose,
  });

  final String label;
  final bool selected;
  final bool finished;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: 26,
          margin: const EdgeInsets.symmetric(vertical: 5),
          padding: const EdgeInsets.only(left: 9, right: 3),
          decoration: BoxDecoration(
            color: selected ? colors.panelElevated : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: selected ? colors.borderStrong : Colors.transparent,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.terminal_rounded,
                size: 13,
                color: selected ? colors.accent : colors.textMuted,
              ),
              const SizedBox(width: 5),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 110),
                child: Text(
                  finished ? '$label ✓' : label,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected ? colors.textPrimary : colors.textMuted,
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
              InkWell(
                onTap: onClose,
                borderRadius: BorderRadius.circular(5),
                child: Padding(
                  padding: const EdgeInsets.all(3),
                  child: Icon(
                    Icons.close_rounded,
                    size: 12,
                    color: selected ? colors.textSecondary : colors.textMuted,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
