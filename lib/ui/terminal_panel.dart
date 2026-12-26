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

/// E2：常驻终端面板的【内容区】——底部可折叠面板的终端视图。
///
/// 面板级 tab（问题/输出/终端）、会话操作（新建/切换/中断/关闭）、拖拽
/// 高度与关闭面板统一由底部坞标题栏（_BottomDockPanel）承担；本 Widget
/// 不再自带 header/拖拽条，避免双行头部与两个关闭按钮（对齐 VS Code/
/// Trae：面板标题栏只有一行，终端会话在右侧会话选择器切换）。
///
/// 生命周期：会话由宿主（IdeShell）持有的 [TerminalPanelModel] 承载，
/// 面板收起 = 本 Widget 卸载 = 轮询暂停（输出由后端环形缓冲兜住不丢，
/// 重新展开后首帧 tick 补齐）。Timer/监听/控制器在 dispose 全部释放；
/// 模型通知回调做 mounted 检查，build 期间不 setState。
class TerminalPanel extends StatefulWidget {
  const TerminalPanel({
    super.key,
    required this.model,
  });

  final TerminalPanelModel model;

  @override
  State<TerminalPanel> createState() => _TerminalPanelState();
}

class _TerminalPanelState extends State<TerminalPanel> {
  static const Duration _pollInterval = Duration(milliseconds: 500);
  Timer? _pollTimer;
  final TextEditingController _input = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  final ScrollController _scroll = ScrollController();
  bool _autoFollow = true;
  String? _activeTabId;

  @override
  void initState() {
    super.initState();
    _activeTabId = widget.model.active?.id;
    _scroll.addListener(_onScrollFollow);
    widget.model.addListener(_onModelChanged);
    _pollTimer = Timer.periodic(_pollInterval, (_) => widget.model.tick());
    // 重新展开时先补一轮（消费隐藏期间积压的输出）；首帧布局完成后落到最新
    // 输出（短内容 maxScrollExtent=0，自然停在顶部，不把输入行推到面板底部）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.model.tick();
      // 进入终端无会话：默认自动新建一个，不再停在新建会话整页等点击。
      if (widget.model.tabs.isEmpty && !widget.model.creating) {
        unawaited(widget.model.createSession());
      }
      // 面板先前收起期间收到的「在终端打开」命令：挂载后回填到输入行。
      _consumePendingInput();
      _jumpToBottom(force: true);
    });
  }

  @override
  void didUpdateWidget(TerminalPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.model, widget.model)) {
      oldWidget.model.removeListener(_onModelChanged);
      widget.model.addListener(_onModelChanged);
      _activeTabId = widget.model.active?.id;
      _autoFollow = true;
      _scheduleBottomFollow(force: true);
    }
  }

  void _onModelChanged() {
    if (!mounted) return;
    // 「在终端打开」：命令预填进输入行并聚焦，不自动执行。
    _consumePendingInput();
    final activeId = widget.model.active?.id;
    final tabChanged = activeId != _activeTabId;
    if (tabChanged) {
      _activeTabId = activeId;
      // 新建/切换会话：恢复跟随并在帧末落到该会话最新位置。
      _autoFollow = true;
    }
    setState(() {});
    _scheduleBottomFollow(force: tabChanged);
  }

  /// 滚动位置监听：距底较近视为"跟随底部"，用户上滚看历史则暂停自动跟随。
  void _onScrollFollow() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    _autoFollow = pos.pixels >= pos.maxScrollExtent - 24;
  }

  /// 帧末跟随到底：仅在跟随态（或强制，如切换会话）时跳转；已在底部则不动。
  void _scheduleBottomFollow({bool force = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _jumpToBottom(force: force);
    });
  }

  void _jumpToBottom({bool force = false}) {
    if (!_scroll.hasClients) return;
    if (!force && !_autoFollow) return;
    final pos = _scroll.position;
    if (pos.pixels >= pos.maxScrollExtent - 0.5) return;
    _scroll.jumpTo(pos.maxScrollExtent);
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _pollTimer = null;
    widget.model.removeListener(_onModelChanged);
    _scroll.dispose();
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

  /// 消费模型上的待预填命令（一次）：写入输入行、光标落尾并聚焦。
  void _consumePendingInput() {
    final pending = widget.model.pendingInput;
    if (pending == null) return;
    _input.text = pending;
    _input.selection = TextSelection.collapsed(offset: pending.length);
    widget.model.consumePendingInput();
    _inputFocus.requestFocus();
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
        if (model.errorKind != null) _buildErrorBar(model, strings, colors),
        Expanded(
          child: empty
              ? _buildStartingOrBlank(model, colors)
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

  Widget _buildErrorBar(
    TerminalPanelModel model,
    AppStrings strings,
    IdeColors colors,
  ) {
    final detail = model.errorDetail;
    final text = switch (model.errorKind!) {
      TerminalPanelErrorKind.limitReached => strings.terminalLimitReached,
      TerminalPanelErrorKind.createFailed =>
        detail == null
            ? strings.terminalCreateFailed
            : '${strings.terminalCreateFailed}：$detail',
      TerminalPanelErrorKind.gateRejected =>
        detail ?? strings.terminalGateRejected,
      TerminalPanelErrorKind.sessionFinished => strings.terminalSessionFinished,
      TerminalPanelErrorKind.writeFailed =>
        detail == null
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
          Semantics(
            label: '清除错误',
            button: true,
            child: InkWell(
              onTap: model.clearError,
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  Icons.close_rounded,
                  size: 13,
                  color: colors.onDanger,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 无会话时的极简占位：进入终端会自动新建（见 initState 首帧回调），
  /// 创建在途只给一个很小的居中指示。
  /// D7（2026-12-22 轮）：三态区分——此前 !creating 且无会话即渲染
  /// 「终端创建失败」，但自动建会话在 postFrame 才发起，首帧"未尝试"态
  /// 被误报为失败且闪烁。现按 model 状态分流：创建中→小转圈；真失败
  /// （errorKind==createFailed）→指引文案（错误条仍承载具体原因）；
  /// 未尝试（首帧自动新建尚未发起）→留白，不误报。
  /// 注：保持既有"极简留白、无整页空态/无新建按钮"设计（进入即自动新建，
  /// 重试走标题栏 +，见 ui_panel_polish_test 锁定），不重新引入 EmptyState。
  Widget _buildStartingOrBlank(TerminalPanelModel model, IdeColors colors) {
    if (model.creating) {
      return Center(
        child: SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: colors.accent,
          ),
        ),
      );
    }
    // 创建失败非留白（D1）：一行极简提示指引标题栏新建入口（错误条
    // 仍承载具体原因），与既有极简口径一致。仅在真失败态渲染——未尝试
    // 首帧留白，不误报（D7）。
    if (model.errorKind == TerminalPanelErrorKind.createFailed) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            '终端创建失败，点击标题栏 + 新建会话重试',
            textAlign: TextAlign.center,
            style: TextStyle(color: colors.textMuted, fontSize: 12),
          ),
        ),
      );
    }
    // 未尝试（首帧自动新建尚未发起）：留白，不渲染任何文案。
    return const SizedBox.shrink();
  }

  Widget _buildOutput(
    TerminalPanelModel model,
    AppStrings strings,
    IdeColors colors,
  ) {
    final tab = model.active!;
    final lines = tab.lines;
    // REPL：提示行（$ 前缀 + 无边框输入）与历史输出同处一个 ListView，
    // 提示行恒为最后一项——去掉独立输入框容器后"一行一对话"：每条命令与它
    // 的输出同为一行行文本。列表正常从上到下排列（不再 reverse 贴底）：新会话
    // /输出不足一屏时内容从面板顶部开始、提示行跟在输出后面，而不是被钉在视口
    // 最底部、上方留大片空白；输出超过一屏后自动跟随到底部。
    final view = Container(
      // F14：底色改面板统一档（panelElevated）——与右侧编辑器/面板背景
      // 一致；此前 inputFill 填充色让输出区像一块嵌错位置的输入框。
      color: colors.panelElevated,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      // 正序取行：旧输出在上、最新输出与输入提示行在最后；是否自动滚底由
      // _onModelChanged/_jumpToBottom 按跟随态控制（上滚看历史不强制跳回）。
      child: ListView.builder(
        controller: _scroll,
        itemCount: lines.length + 1,
        itemBuilder: (context, i) {
          if (i == lines.length) {
            return _buildPromptRow(model, strings, colors);
          }
          final line = lines[i];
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
    // 真机 Computer Use 核对：新会话后只有提示行可点聚焦，输出区大片空白点击
    // 无反应、键盘输入也不落终端（且无 autofocus）。整块输出区干净单击即把
    // 焦点交给输入行；translucent 让列表空白视口也参与命中，onTap 只在单击
    // 胜出时触发——长按选择文本、列表滚动仍归子节点，不与之竞争。已结束会话
    // 输入禁用，不抢焦点。
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: tab.finished ? null : () => _inputFocus.requestFocus(),
      child: view,
    );
  }

  /// 行式提示（REPL 输入行）：`$ ` 前缀 + 无边框透明 TextField。
  /// 提示行是输出 ListView 的最后一项，与命令回显/结果一样从上到下流式排列，
  /// 没有外框/填充色等"输入框"视觉；内容不足一屏时停在输出末尾（靠近面板
  /// 顶部），输出超过一屏后随自动滚底保持可见。会话已结束时禁用。
  Widget _buildPromptRow(
    TerminalPanelModel model,
    AppStrings strings,
    IdeColors colors,
  ) {
    final tab = model.active!;
    final enabled = !tab.finished;
    // 提示前缀（user@host + 目录名）在长主机名/长目录名下可超过面板宽度：
    // Row 的非 flex 子项按固有宽度排布，会把整行推出边界（RenderFlex
    // overflow）。LayoutBuilder 取到可用宽度后给前缀设一半宽上限 + 单行
    // 省略——常见短前缀布局不变，长前缀最多占一半，输入行恒保至少一半。
    return LayoutBuilder(
      builder: (context, constraints) => Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: constraints.maxWidth.isFinite
                  ? constraints.maxWidth / 2
                  : double.infinity,
            ),
            child: Text(
              terminalPromptPrefix(cwdName: model.cwdName),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'Menlo',
                fontSize: 12,
                height: 1.35,
                color: enabled ? colors.accent : colors.textMuted,
              ),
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
      ),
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
