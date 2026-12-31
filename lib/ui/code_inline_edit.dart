part of 'code_editor.dart';

/// re_editor 的右键工具栏适配器：把「桌面右键 → 弹我们自己的菜单」接进
/// re_editor 唯一对外的手势出口。
///
/// 背景（实测）：re_editor 的 `_CodeSelectionContainer` 自己绑了
/// `onSecondaryTapDown`，内层手势必然赢 arena，外层 GestureDetector 的
/// secondaryTap 永远不会触发；它弹出的就是我们这个 controller 的 show。
/// 不给 controller = 右键完全没反应。所以菜单只能从这里挂。
class InlineQuickEditToolbarController implements SelectionToolbarController {
  InlineQuickEditToolbarController({required this.onShow});

  /// 收到右键（或选区工具栏请求）时把全局锚点交给既有的菜单函数。
  final void Function(Offset globalPosition) onShow;

  @override
  void show({
    required BuildContext context,
    required CodeLineEditingController controller,
    required TextSelectionToolbarAnchors anchors,
    Rect? renderRect,
    required LayerLink layerLink,
    required ValueNotifier<bool> visibility,
  }) {
    onShow(anchors.primaryAnchor);
  }

  @override
  void hide(BuildContext context) {}
}

// R1-G1 选区内联快速编辑（来源 Void Ctrl+K，https://voideditor.com/changelog）：
// 编辑器选中代码 → Cmd+K / 右键「AI 编辑选区」→ 编辑器上方内联输入框 →
// 当前会话模型一次非工具调用生成替换文本 → 内联红/绿行 diff 预览 →
// 采纳（写回编辑器缓冲，走既有保存/快照链）或弃用（关闭还原）。
// 安全约束：模型输出仅作建议文本，采纳（点击「采纳」）之前不写编辑器缓冲、
// 不落盘不改文件；生成请求不挂工具（tools: null），不产生对话轮次。

/// 预览 diff 行：removed=红（原选区行），added=绿（替换行），其余为未变行。
class InlineEditDiffLine {
  const InlineEditDiffLine({
    required this.text,
    this.removed = false,
    this.added = false,
  });

  final String text;
  final bool removed;
  final bool added;
}

/// 行级 diff（纯函数，测试可见）：裁掉公共前后缀行，中段原行标红、
/// 替换行标绿。快速编辑作用于小选区，前缀/后缀裁剪已足够直观，
/// 不引入完整 LCS（与 code_editor_merge 的三向合并各司其职）。
@visibleForTesting
List<InlineEditDiffLine> buildInlineEditDiffLinesForTest(
  String original,
  String replacement,
) {
  final a = original.split('\n');
  final b = replacement.split('\n');
  // 去掉两侧公共前缀行（首行按内容整体比较，末行同理）。
  var start = 0;
  while (start < a.length && start < b.length && a[start] == b[start]) {
    start++;
  }
  var endA = a.length;
  var endB = b.length;
  while (endA > start && endB > start && a[endA - 1] == b[endB - 1]) {
    endA--;
    endB--;
  }
  return [
    for (var i = 0; i < start; i++) InlineEditDiffLine(text: a[i]),
    for (var i = start; i < endA; i++)
      InlineEditDiffLine(text: a[i], removed: true),
    for (var j = start; j < endB; j++)
      InlineEditDiffLine(text: b[j], added: true),
    for (var i = endA; i < a.length; i++) InlineEditDiffLine(text: a[i]),
  ];
}

/// 生成一次替换文本：单条 user 消息、不挂工具（一次非工具调用，与
/// InlineCompletionService 同口径）。失败/空输出返回 null（调用方呈现
/// 错误提示，不写缓冲）。输出经 sanitize（剥围栏），仅作建议文本，
/// 由用户在预览中确认后才进编辑器缓冲。
Future<String?> inlineEditGenerate({
  required AiProviderConfig provider,
  required AiModelOption model,
  required String instruction,
  required String selectedText,
  required String language,
  AgentClient? client,
}) async {
  // D2：本地新建的 client 归本函数所有，三条 return 路径（请求抛错的
  // null、空输出的 null、正常返回）统一走 finally dispose，不再泄漏
  // http 连接池；注入的 client（测试注入 / 调用方持有）不代为释放。
  final owns = client == null;
  final c = client ?? AgentClient();
  final prompt =
      '你是编辑器内联代码编辑助手。请按用户指令改写【选区代码】，'
      '只输出改写后的完整代码文本。\n'
      '规则：\n'
      '- 只输出代码本身：不要解释、不要 markdown 围栏、不要保留未改动的'
      '省略号占位\n'
      '- 保持原代码语言与缩进风格\n'
      '- 若指令与代码无关，原样输出选区代码\n\n'
      '语言：$language\n\n【选区代码】\n$selectedText\n\n【编辑指令】\n$instruction';
  final reply = StringBuffer();
  try {
    await for (final event in c.streamChat(
      provider: provider,
      model: model,
      messages: [
        {'role': 'user', 'content': prompt},
      ],
      // R1-G1：快速编辑不挂工具——纯文本生成，模型无任何执行/写路径。
      tools: null,
      toolChoiceAuto: false,
    )) {
      if (event.content != null) reply.write(event.content);
      if (event.done) break;
    }
  } catch (_) {
    return null;
  } finally {
    if (owns) {
      try {
        c.dispose();
      } catch (_) {}
    }
  }
  var out = _sanitizeInlineEditOutput(reply.toString());
  if (out.isEmpty) return null;
  return out;
}

/// 清洗模型输出：剥整段围栏（模型偶尔无视指令）+ 首尾空白。
String _sanitizeInlineEditOutput(String raw) {
  var s = raw.trim();
  if (s.startsWith('```')) {
    final firstNl = s.indexOf('\n');
    if (firstNl > 0) s = s.substring(firstNl + 1);
    final lastFence = s.lastIndexOf('```');
    if (lastFence > 0) s = s.substring(0, lastFence);
    s = s.trim();
  }
  return s;
}

/// 内联快速编辑面板：指令输入 → 生成 → 红/绿 diff 预览 → 采纳/弃用。
/// 状态机两相：input（输入+生成中）与 preview（diff+确认）。
class InlineQuickEditPanel extends StatefulWidget {
  const InlineQuickEditPanel({
    super.key,
    required this.selectedText,
    required this.language,
    required this.generate,
    required this.onAccept,
    required this.onDiscard,
  });

  final String selectedText;
  final String language;

  /// 生成回调（编辑器侧装配：解析当前模型 + inlineEditGenerate）。
  /// 返回 null = 生成失败（未配置模型/请求错误）。
  final Future<String?> Function(String instruction) generate;

  final ValueChanged<String> onAccept;
  final VoidCallback onDiscard;

  @override
  State<InlineQuickEditPanel> createState() => _InlineQuickEditPanelState();
}

class _InlineQuickEditPanelState extends State<InlineQuickEditPanel> {
  final _instruction = TextEditingController();
  bool _generating = false;
  String? _replacement;
  String? _error;

  @override
  void dispose() {
    _instruction.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    final text = _instruction.text.trim();
    if (text.isEmpty || _generating) return;
    setState(() {
      _generating = true;
      _error = null;
    });
    String? out;
    try {
      out = await widget.generate(text);
    } catch (_) {
      out = null;
    }
    if (!mounted) return;
    setState(() {
      _generating = false;
      if (out == null || out.trim().isEmpty) {
        _error = '生成失败：未配置可用模型或请求出错，请重试';
      } else {
        _replacement = out;
      }
    });
  }

  Widget _diffRow(InlineEditDiffLine line, IdeColors colors) {
    final bg = line.removed
        ? colors.statusError.withValues(alpha: 0.14)
        : line.added
        ? colors.statusOk.withValues(alpha: 0.14)
        : null;
    final fg = line.removed
        ? colors.statusError
        : line.added
        ? colors.statusOk
        : colors.textMuted;
    return Container(
      width: double.infinity,
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      child: Text(
        '${line.removed
            ? '-'
            : line.added
            ? '+'
            : ' '}${line.text}',
        style: TextStyle(
          fontFamily: 'Menlo',
          fontSize: 11.5,
          height: 1.45,
          color: fg,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final showPreview = _replacement != null;
    return Container(
      key: const ValueKey('inline-quick-edit-panel'),
      margin: const EdgeInsets.fromLTRB(8, 6, 8, 0),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: colors.panelElevated,
        borderRadius: BorderRadius.circular(8),
        border: Border(left: BorderSide(color: colors.accent, width: 3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.auto_fix_high_rounded, size: 14, color: colors.accent),
              const SizedBox(width: 6),
              Text(
                'AI 编辑选区',
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              InkWell(
                onTap: _generating ? null : widget.onDiscard,
                borderRadius: BorderRadius.circular(6),
                // U5.8：关闭钮热区扩到 24px（内距 3→5，图标保持 14px）并补 tooltip。
                child: Tooltip(
                  message: '关闭',
                  child: Padding(
                    padding: const EdgeInsets.all(5),
                    child: Icon(
                      Icons.close_rounded,
                      size: 14,
                      color: colors.textMuted,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (!showPreview) ...[
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('inline-edit-input'),
                    controller: _instruction,
                    enabled: !_generating,
                    autofocus: true,
                    style: TextStyle(color: colors.textPrimary, fontSize: 12.5),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: '输入编辑指令，如：给这段代码加错误处理',
                      hintStyle: TextStyle(
                        color: colors.textMuted,
                        fontSize: 12,
                      ),
                      filled: true,
                      fillColor: colors.inputFill,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 8,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: BorderSide(color: colors.border),
                      ),
                    ),
                    onSubmitted: (_) => _run(),
                  ),
                ),
                const SizedBox(width: 6),
                TextButton(
                  onPressed: _generating ? null : _run,
                  child: Text(_generating ? '生成中…' : '生成'),
                ),
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: 6),
              Text(
                _error!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: colors.statusError, fontSize: 11.5),
              ),
            ],
          ],
          if (showPreview) ...[
            Container(
              constraints: const BoxConstraints(maxHeight: 220),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: colors.border),
              ),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final line in buildInlineEditDiffLinesForTest(
                      widget.selectedText,
                      _replacement!,
                    ))
                      _diffRow(line, colors),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton(
                  key: const ValueKey('inline-edit-accept'),
                  onPressed: () => widget.onAccept(_replacement!),
                  child: const Text('采纳', style: TextStyle(fontSize: 12)),
                ),
                const SizedBox(width: 8),
                TextButton(
                  key: const ValueKey('inline-edit-discard'),
                  onPressed: widget.onDiscard,
                  child: const Text('弃用', style: TextStyle(fontSize: 12)),
                ),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: () => setState(() {
                    _replacement = null;
                    _error = null;
                  }),
                  child: const Text('重新编辑', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// R1-G1 编辑器接线：选区捕获/面板开关/采纳写回（复用既有文本操作 API）。
/// 在途态字段挂在 CodeEditorPaneState（extension 不能声明实例字段），
/// 本库内可见，UI 刷新统一走 editorSetState。
extension CodeEditorInlineQuickEdit on CodeEditorPaneState {
  /// 测试可见：面板是否在途。
  bool get hasInlineQuickEditPanel => _inlineEditState != null;

  /// 是否可触发：非只读、非窗口态大文件、选区非折叠。
  bool get hasInlineQuickEditSelection {
    if (widget.readOnly) return false;
    if (_isLargeFile && !_largeFileExpanded) return false;
    if (_loading || _error != null) return false;
    return !_controller.selection.isCollapsed;
  }

  /// 选区全文绝对偏移：行首偏移累加 + 列（与 _requestInlineCompletion
  /// 的 cursorOffset 同口径，CodeLineSelection.start/end 已按方向归一）。
  (int, int)? _inlineEditAbsoluteRange() {
    final sel = _controller.selection;
    if (sel.isCollapsed) return null;
    final lines = _controller.codeLines;
    if (lines.isEmpty) return null;
    int absOf(int lineIdx, int col) {
      var off = 0;
      for (var i = 0; i < lineIdx && i < lines.length; i++) {
        off += lines[i].text.length + 1;
      }
      return (off + col).clamp(0, _controller.text.length);
    }

    final startIdx = sel.startIndex.clamp(0, lines.length - 1);
    final endIdx = sel.endIndex.clamp(0, lines.length - 1);
    final startCol = sel.startOffset.clamp(0, lines[startIdx].text.length);
    final endCol = sel.endOffset.clamp(0, lines[endIdx].text.length);
    // 末列 0 = 选区止于该行行首（不含该行）。
    final endAbs = endCol == 0 && endIdx > startIdx
        ? absOf(endIdx, 0)
        : absOf(endIdx, endCol);
    return (absOf(startIdx, startCol), endAbs);
  }

  /// 触发入口：捕获选区并打开面板。不可触发/无选区为 no-op（调用方
  /// Cmd+K 路径据 hasInlineQuickEditSelection 先行判断，保持命令面板行为）。
  void beginInlineQuickEdit() {
    if (!hasInlineQuickEditSelection) return;
    final range = _inlineEditAbsoluteRange();
    if (range == null) return;
    final text = _controller.text;
    if (range.$2 <= range.$1) return;
    final selected = text.substring(range.$1, range.$2);
    // T-KEYDIAG：选区内联快速编辑（编辑器"顶部编辑"面板）开/关/采纳
    // 留痕——"顶部编辑不停地亮/Cmd+ 失灵"按此时间线核对焦点归属。
    AppLogger.instance.info(
      'editor.inlineEdit',
      '打开选区快速编辑（${selected.length} 字符，${widget.path}）',
    );
    editorSetState(() {
      _inlineEditState = (
        selectedText: selected,
        start: range.$1,
        end: range.$2,
      );
    });
    _focusNode.unfocus();
  }

  /// 采纳：替换文本写回编辑器缓冲（经 controller.text setter，re_editor
  /// 记一条可撤销操作，Ctrl+Z 可回退；dirty/checkpoint 由既有 _onChanged
  /// → setDirty → 保存链承担）。仅写缓冲不落盘——落盘走既有保存链。
  /// R20-E1：采纳前校验原文仍在原位——面板打开期间缓冲可被改（用户点
  /// 回编辑器输入 / Agent 落盘触发 _applyDiskText 整文替换），用打开瞬间
  /// 的绝对偏移直接拼接会把建议文本插到错误位置静默损坏代码。失配即
  /// 弃用（关面板不写缓冲，用户重新选中再试）。
  void acceptInlineQuickEdit(String replacement) {
    final state = _inlineEditState;
    if (state == null) return;
    AppLogger.instance.info(
      'editor.inlineEdit',
      '采纳选区快速编辑（替换 ${replacement.length} 字符）',
    );
    final text = _controller.text;
    final start = state.start.clamp(0, text.length);
    final end = state.end.clamp(start, text.length);
    final live = text.substring(start, end);
    if (live != state.selectedText) {
      editorSetState(() => _inlineEditState = null);
      _focusNode.requestFocus();
      return;
    }
    final newText =
        '${text.substring(0, start)}$replacement${text.substring(end)}';
    editorSetState(() => _inlineEditState = null);
    _controller.text = newText;
    _focusNode.requestFocus();
  }

  /// 弃用：关闭面板还原（生成/预览阶段从未写缓冲，无需任何回滚）。
  void dismissInlineQuickEdit() {
    if (_inlineEditState == null) return;
    AppLogger.instance.info('editor.inlineEdit', '关闭选区快速编辑（弃用）');
    editorSetState(() => _inlineEditState = null);
    _focusNode.requestFocus();
  }

  /// 生成装配：解析当前会话 provider/model（与 inline 补全同口径），
  /// 经注入 client（生产默认 AgentClient()）一次非工具调用生成。
  Future<String?> _generateInlineQuickEdit(String instruction) {
    final state = _inlineEditState;
    if (state == null) return Future.value(null);
    final settings = SettingsStore.maybeInstance;
    if (settings == null) return Future.value(null);
    final pm = _inlineProvidersFor(settings);
    if (pm == null) return Future.value(null);
    return inlineEditGenerate(
      provider: pm.provider,
      model: pm.model,
      instruction: instruction,
      selectedText: state.selectedText,
      language: _language.label,
      client: widget.inlineQuickEditClient,
    );
  }

  /// 编辑器右键菜单：剪切/复制/粘贴/全选 + 「AI 编辑选区」/「快速修复」。
  ///
  /// 复制粘贴此前只有系统菜单（Edit▸Copy 的 keyEquivalent）与 re_editor 的
  /// 内建快捷键两条路：macOS 上 ⌘C/⌘V 先被 AppKit 菜单吃掉（见
  /// MainFlutterWindow.performKeyEquivalent 放行），自绘编辑器又要靠
  /// framework 的 Shortcuts 才能到，用户于是"编辑器里复制粘贴没了"。
  /// 右键菜单是最直接的兜底入口（VSCode/Trae 同款四项在最上）。
  Future<void> showInlineQuickEditContextMenu(Offset globalPosition) async {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    // 右键按下会被 re_editor 的 Listener 当成普通点击，落点不在选区内时把
    // 选区重置成折叠光标；菜单里的「复制」于是按"无选区"口径复制当前整行
    // （md 长段落一行 = 一整段，用户看到"右键复制出一整段"）。菜单弹出前
    // 把原选区还原，复制/剪切/AI 编辑都还是用户选中的那片。
    restoreSelectionForContextMenu();
    final colors = IdeColors.of(context);
    final enabled = hasInlineQuickEditSelection;
    // 编辑态判定：只读 / 窗口态大文件（未展开）不能剪切粘贴。
    final editable = !widget.readOnly && !(_isLargeFile && !_largeFileExpanded);
    var hasClipboardText = false;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      hasClipboardText = (data?.text ?? '').isNotEmpty;
    } catch (_) {
      hasClipboardText = false;
    }
    if (!mounted) return;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPosition.dx,
        globalPosition.dy,
        overlay.size.width - globalPosition.dx,
        overlay.size.height - globalPosition.dy,
      ),
      color: colors.panelElevated,
      items: [
        _contextMenuItem(
          value: 'cut',
          icon: Icons.content_cut_rounded,
          label: '剪切',
          shortcut: '⌘X',
          enabled: editable && !_controller.selection.isCollapsed,
          colors: colors,
        ),
        _contextMenuItem(
          value: 'copy',
          icon: Icons.content_copy_rounded,
          label: '复制',
          shortcut: '⌘C',
          // 无选区时 re_editor 复制整行（与 VSCode 一致），故恒可用。
          enabled: true,
          colors: colors,
        ),
        _contextMenuItem(
          value: 'paste',
          icon: Icons.content_paste_rounded,
          label: '粘贴',
          shortcut: '⌘V',
          enabled: editable && hasClipboardText,
          colors: colors,
        ),
        const PopupMenuDivider(height: 8),
        _contextMenuItem(
          value: 'selectAll',
          icon: Icons.select_all_rounded,
          label: '全选',
          shortcut: '⌘A',
          enabled: true,
          colors: colors,
        ),
        const PopupMenuDivider(height: 8),
        PopupMenuItem<String>(
          value: 'aiEditSelection',
          enabled: enabled,
          child: Row(
            children: [
              Icon(
                Icons.auto_fix_high_rounded,
                size: 15,
                color: enabled ? colors.accent : colors.textMuted,
              ),
              const SizedBox(width: 8),
              Text(
                'AI 编辑选区',
                style: TextStyle(
                  fontSize: 12.5,
                  color: enabled ? colors.textPrimary : colors.textMuted,
                ),
              ),
            ],
          ),
        ),
        // 添加到对话（Cursor/Trae 口径）：把选中这段原文丢进输入区的选区块，
        // 由 Agent 按「哪个文件、第几行、原文是什么」理解，不用用户自己粘贴。
        PopupMenuItem<String>(
          value: 'addToChat',
          enabled: enabled,
          height: 34,
          child: Row(
            children: [
              Icon(
                Icons.add_comment_outlined,
                size: 15,
                color: enabled ? colors.accent : colors.textMuted,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '添加到对话',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: enabled ? colors.textPrimary : colors.textMuted,
                  ),
                ),
              ),
              Text(
                '⌘L',
                style: TextStyle(fontSize: 11, color: colors.textMuted),
              ),
            ],
          ),
        ),
        // 快速修复（LSP codeAction；无候选/无语言服务时菜单内给提示条）。
        PopupMenuItem<String>(
          value: 'quickFix',
          child: Row(
            children: [
              Icon(Icons.build_rounded, size: 15, color: colors.accent),
              const SizedBox(width: 8),
              Text(
                '快速修复',
                style: TextStyle(fontSize: 12.5, color: colors.textPrimary),
              ),
            ],
          ),
        ),
      ],
    );
    if (action == 'cut') _controller.cut();
    if (action == 'copy') unawaited(copySelection());
    if (action == 'paste') _controller.paste();
    if (action == 'selectAll') _controller.selectAll();
    if (action == 'aiEditSelection') beginInlineQuickEdit();
    if (action == 'addToChat') addSelectionToChat();
    if (action == 'quickFix') {
      // ignore: discarded_futures
      showQuickFixMenuAt(globalPosition);
    }
  }

  /// 右键菜单项：图标 + 文案 + 右侧快捷键提示，禁用态整行置灰。
  PopupMenuItem<String> _contextMenuItem({
    required String value,
    required IconData icon,
    required String label,
    required String shortcut,
    required bool enabled,
    required IdeColors colors,
  }) {
    return PopupMenuItem<String>(
      value: value,
      enabled: enabled,
      height: 34,
      child: Row(
        children: [
          Icon(
            icon,
            size: 15,
            color: enabled ? colors.textSecondary : colors.textMuted,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                color: enabled ? colors.textPrimary : colors.textMuted,
              ),
            ),
          ),
          Text(
            shortcut,
            style: TextStyle(fontSize: 11, color: colors.textMuted),
          ),
        ],
      ),
    );
  }
}
