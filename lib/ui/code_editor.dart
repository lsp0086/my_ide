import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/all.dart';
import 'package:re_highlight/re_highlight.dart';

import '../ai/agent_client.dart';
import '../ai/agent_tools.dart';
import '../ai/completion_context.dart';
import '../ai/fim_completion_service.dart';
import '../ai/inline_completion_service.dart';
import '../ai/provider_config.dart' show AiModelOption, AiProviderConfig;
import '../diagnostics/app_logger.dart';
import '../diagnostics/diagnostics_store.dart';
import '../diagnostics/ide_diagnostic.dart';
import '../diagnostics/local_integrity_checker.dart';
import '../diagnostics/local_tsc_checker.dart';
import '../lsp/builtin_definition.dart';
import '../lsp/bundled_language_servers.dart';
// F3：保存即格式化（接线既有 LspClient.format）。
import '../lsp/format_on_save.dart';
import '../lsp/language_servers.dart';
import '../lsp/lsp_start_error.dart';
import '../lsp/lsp_client.dart';
import '../lsp/symbol_index.dart';
import '../settings/settings_store.dart';
import '../theme/app_colors.dart';
import '../theme/theme_controller.dart';
import '../version/checkpoint_store.dart' show CheckpointScope;
import '../workspace/code_language.dart';
import '../workspace/ide_completion_prompts_builder.dart';
import '../workspace/workspace_controller.dart';
import 'code_autocomplete_view.dart';
import 'code_editor_menu_edit.dart';
import 'editor_selection_ref.dart';
import 'frame_safe_editing_controller.dart';
import 'highlight_theme_utils.dart';
import 'inline_ghost_text.dart';

part 'code_editor_merge.dart';
part 'code_editor_inline.dart';
part 'code_inline_edit.dart';
part 'code_editor_goto.dart';
part 'code_editor_markdown.dart';
part 'code_editor_multicursor.dart';
part 'code_editor_edit_ops.dart';
part 'code_editor_colors.dart';
part 'code_editor_diagnostics.dart';
part 'code_editor_diag_overlay.dart';
part 'code_editor_load.dart';
part 'code_editor_save.dart';
part 'code_editor_widgets.dart';

/// G-R2-15 纯函数：首个差异行（0-based；无差异返回 -1）。
/// 按行前缀扫描：两文本逐行比较，第一处不等（或行数超出）即返回该行号。
@visibleForTesting
int firstDiffLineForTest(String oldText, String newText) {
  final a = oldText.split('\n');
  final b = newText.split('\n');
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return i;
  }
  return a.length == b.length ? -1 : n;
}

class CodeEditorPane extends StatefulWidget {
  const CodeEditorPane({
    super.key,
    required this.path,
    this.readOnly = false,
    this.onSaved,
    this.inlineCompletions,
    this.fimCompletions,
    this.inlineQuickEditClient,
  });

  final String path;
  final bool readOnly;
  final Future<void> Function(String path)? onSaved;

  /// E3 测试注入：自定义补全服务（生产默认自建并随 pane 释放）。
  final InlineCompletionService? inlineCompletions;

  /// B2 测试注入：FIM 行内补全服务（生产默认自建并随 pane 释放）。
  final FimCompletionService? fimCompletions;

  /// R1-G1 测试注入：选区快速编辑的客户端（生产默认 AgentClient()）。
  /// 生成结果仅作建议文本，采纳前不落盘。
  final AgentClient? inlineQuickEditClient;

  @override
  State<CodeEditorPane> createState() => CodeEditorPaneState();
}

class CodeEditorPaneState extends State<CodeEditorPane> {
  /// E61：本 pane 安装诊断回调时使用的 LSP client（dispose 注销用）。
  LspClient? _lspClient;

  /// F1：本 pane 注册过的诊断回调（单例，按身份摘除用）。_syncLspDocument
  /// 可能多次调用，缓存后以同一身份重复入集合=幂等。
  LspDiagnosticsHandler? _lspDiagHandler;

  /// E62：跨 pane 的打开文件登记表（模块级）——共享 LSP client 的诊断
  /// 回调对任意 path 都会写 store，已关闭文件的迟到推送据此丢弃。
  static final Set<String> _openEditorPaths = <String>{};
  late final CodeLineEditingController _controller;

  /// 传给 re_editor [CodeEditor] 的帧安全代理（包在 [_controller] 外）。
  ///
  /// re_editor 在 `CodeEditor.initState` 重挂 editing delegate 时，会在 build/layout
  /// 阶段无条件 `notifyListeners()` 并经代理链转发到真实 controller，同步重入监听
  /// controller 的框架 `ListenableBuilder`/`AnimatedBuilder`（`_AnimatedState.setState`），
  /// 触发 “setState/markNeedsBuild during build”（crash.log 2026-12-25 20:16 真实堆栈，
  /// 当前构建 `_ActionsScope`、出错 ListenableBuilder 是其祖先/旁支）。仅在 [_onChanged]
  /// 做 value 身份过滤挡不住 ChangeNotifier 对其他 listener 的同步通知，故在代理
  /// `notifyListeners` 出口做帧守卫：帧中延迟到 postFrame 补分发，帧外真实编辑同步放行。
  ///
  /// 生命周期：本代理是转发包装，不拥有 [_controller]；re_editor delegate 的
  /// `dispose()` 会连带 `_delegate.dispose()`，故 pane dispose 只释放 [_controller]，
  /// **不要再 dispose 本代理**，否则底层 controller 被 double-dispose。re_editor
  /// CodeEditor 在 `widget.controller != null` 时同样不 dispose 它内部那层代理。
  late final FrameSafeEditingControllerDelegate _editorController;
  late final FocusNode _focusNode;

  bool _loading = true;
  // R-LOAD-GEN：_load 代际计数（换 path 重载作废旧续体）。
  int _loadGen = 0;
  // MD 源码着色：代码围栏逐行状态（0 普通 / 1 围栏符 / 2 围栏内）。
  // 行级 spanBuilder 需要跨行状态，文本一变即失效、下次渲染重算。
  List<int>? _mdFenceFlags;
  bool _saving = false;
  bool _dirty = false;
  String? _error;
  String _savedContent = '';
  // 脏判定加速（D1）：保存内容哈希缓存，每击键全文比较 O(n) 改长度+哈希比。
  String? _savedHash;

  /// FNV-1a 64 内容指纹（脏判定加速用，非安全校验）：长度+指纹双等判干净，
  /// 与全文比较等价语义在指纹抗碰撞假设下成立（键入场景无对手构造）。
  static String _contentHash(String s) {
    var h = 0xcbf29ce484222325;
    for (final b in utf8.encode(s)) {
      h ^= b;
      h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return h.toRadixString(16);
  }

  void _setSavedContent(String content) {
    _savedContent = content;
    _savedHash = _contentHash(content);
  }

  late CodeLanguage _language;
  Mode? _languageMode;
  bool _gotoModifier = false;
  String? _gotoHint;

  /// 仅当前可跳转符号：行号 + 标识符起止列
  int? _gotoLine;
  int? _gotoStart;
  int? _gotoEnd;
  int _seenContentEpoch = 0;
  WorkspaceController? _workspace;
  DiagnosticsStore? _diagnostics;
  Timer? _localCheckTimer;
  int _docVersion = 0;
  // 最近一次同步给 LSP 的文档版本：诊断回调按此快照版本写入，
  // 迟到包（旧版本回包）由 store 侧按版本号丢弃，不覆盖新编辑诊断。
  int _syncLspVersion = 0;
  Map<String, CodeHighlightThemeMode>? _cachedHighlightLanguages;
  String? _cachedHighlightLanguageId;
  final Set<String> _promptingPackIds = {};

  /// 大文件窗口化：超 1MB 默认只加载前 2000 行窗口，可按需扩展；
  /// 仅在确认局部编辑后才允许保存窗口，避免整文件误写。
  static const _largeFileBytes = 1024 * 1024;
  static const _largeFileWindowLines = 2000;
  bool _isLargeFile = false;
  bool _largeFileEditMode = false;
  // 大文件窗口“加载全部”开关：置 true 后下次 _open() 加载整文件，
  // 与 _largeFileEditMode（局部编辑确认）共同构成保存放行条件。
  bool _largeFileExpanded = false;
  // D12：大文件提示条关闭标记（仅当前文件会话内生效，切文件重置）。
  bool _largeFileHintDismissed = false;
  // S5-9：窗口当前行数（2000 步进追加）；到尾/追加中标记供按钮与自动追加用。
  int _largeFileWindowCount = _largeFileWindowLines;
  bool _largeFileReachedEnd = false;
  bool _largeFileAppending = false;
  Timer? _largeFileAppendDebounce;
  late final CodeFindController _findController;
  // 2026-12-03：软换行/小地图按"不做项"移除（任务清单「不做项」分区
  // 定档不做）——入口与实现整体删除，编辑器固定不软换行。re_editor 的
  // wordWrap 默认 true，此处显式 false 保持原默认态。
  Timer? _signatureDebounce;
  String? _signatureHint;

  // ——— T38：inline ghost-text 补全 ———
  /// 当前建议（null/空=无）。只在本 pane 处于编辑态（非只读/大文件窗口
  /// 未解锁）时才可能非空；`_inlineRequesting` 防并发重复请求。
  String? _inlineSuggestion;
  Timer? _inlineDebounce;
  bool _inlineRequesting = false;
  late final InlineCompletionService _inlineCompletions;
  // 所有权（D1）：仅自建实例随 pane dispose；注入实例归宿主，pane 只
  // invalidate 在途请求（与 code_inline_edit owns 口径一致）。
  late final bool _ownsInlineCompletions;
  late final bool _ownsFimCompletions;

  /// B2：FIM 行内补全服务（本地 FIM 端点，OpenAI 兼容 /v1/completions）。
  /// 与 T38 chat 式补全共用 ghost text 展示/Tab 接受/Esc 丢弃链路，
  /// 按 `_fimAutocompleteActive` 分流请求路径。
  late final FimCompletionService _fimCompletions;

  /// 编辑器右键菜单的唯一正确入口：re_editor 的工具栏通道。
  ///
  /// 桌面右键由 re_editor 内部 `_CodeSelectionContainer` 的
  /// `onSecondaryTapDown` 处理，最终调 `toolbarController.show(...)`；
  /// 不提供 controller 时右键盘完全没有反应（实测右键编辑器毫无动静）。
  /// 外层 GestureDetector 的 onSecondaryTap**永远不会赢**内层手势的 arena，
  /// 所以只能从这里接。show 收到的是 anchors.primaryAnchor（全局坐标），
  /// 直接转给既有的 showInlineQuickEditContextMenu。
  late final SelectionToolbarController _inlineToolbarController =
      InlineQuickEditToolbarController(
        onShow: (globalPosition) =>
            showInlineQuickEditContextMenu(globalPosition),
      );

  /// 光标几何（编辑器坐标系）：Tab 接受与 ghost 渲染共用同一来源，
  /// 避免"接受位置"与"展示位置"分叉。
  Offset? _inlineCursorPoint;
  double _inlineBaseline = 0;

  /// R-COMPLETE-STALE：建议生成时光标所在行 + 行前缀（光标左边原文）。
  /// Tab 接受前校验，对不上就丢弃重取，绝不把按旧上下文生成的文本写入。
  int? _inlineAnchorLine;
  String? _inlineAnchorPrefix;

  // ——— 诊断覆盖层：行内波浪线 + hover 卡片（code_editor_diag_overlay.dart）———
  /// hover 命中的诊断 + 卡片锚点（Stack 局部坐标）。只在命中结果变化时
  /// 更新（非每像素跟随鼠标——避免 hover 期间整编辑器高频重建）；
  /// build 时校验命中条目仍存在于当前诊断列表（store 更新后旧条目
  /// 自然失效不渲染）。
  IdeDiagnostic? _diagHoverHit;
  Offset? _diagHoverAnchor;
  Timer? _diagHoverDebounce;

  /// 最近全局指针位置（快速修复菜单定位用；hover Listener 顺带记录）。
  Offset? _lastGlobalPointer;

  /// Menlo 12.5 等宽字符宽（一次实测缓存）：波浪线/hover 命中的
  /// 列→像素换算基准（编辑器全文等宽，与 ghost 测量同口径）。
  double? _monoCharWidth;

  /// 当前 build 是否产出了诊断覆盖 widget（滚动重建开关：有覆盖才随
  /// 滚动 setState 重算坐标）。
  bool _diagOverlayVisible = false;

  /// 诊断变更→覆盖层重建的帧末节流标记（LSP 批量推送防逐条重建）。
  bool _diagRebuildScheduled = false;

  /// 已监听诊断 store（换 scope 时摘旧 listener 用）。
  DiagnosticsStore? _diagStoreListened;

  /// R20-E2：ghost 定位补偿——此前 left=前缀文本宽度未计入行号+诊断
  /// gutter 左列与编辑器 4px 左 padding、水平/垂直滚动偏移，行号≥10 的
  /// 文件灰字系统性左移叠在行号/前文上。gutter 宽经 indicator 实测
  /// （_gutterKey），滚动偏移经注入编辑器的 CodeScrollController 读取。
  final CodeScrollController _editorScroll = CodeScrollController();
  final GlobalKey _gutterKey = GlobalKey();

  /// gutter 宽实测值（帧末落盘，build 期间只读缓存）。
  ///
  /// 此前 6 处 ghost / squiggle / documentColor / multicursor 定位直接读
  /// `_gutterKey.currentContext?.size?.width`——那是 **build 期间**读渲染对象
  /// 尺寸，首帧 gutter 还没 layout，debug 下直接抛
  /// "Cannot get size during build"（红屏），release 下拿到未布局的脏值导致
  /// 覆盖层错位。现改为帧末在 postFrame 里测量，build 只用上一帧结果；
  /// 宽度变化时补一次 setState，使下一帧落到正确位置后收敛。
  double _gutterWidth = 0.0;

  /// 帧末测量 gutter 宽（build/postFrame 之外读 size 才合法）。
  void _scheduleGutterMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final w = _gutterKey.currentContext?.size?.width;
      if (w == null || w <= 0) return;
      if ((w - _gutterWidth).abs() < 0.5) return;
      setState(() => _gutterWidth = w);
    });
  }

  /// R1-G1 选区内联快速编辑在途态：选区原文 + 全文绝对偏移区间
  /// （采纳时替换用）。方法域见 code_inline_edit.dart 扩展。
  ({String selectedText, int start, int end})? _inlineEditState;

  // ——— T-KEYDIAG：修饰键帧末提交在途态 ———
  /// 裸 HardwareKeyboard handler 内不 setState（Cmd+A/C/V 与编辑器重建
  /// 竞争的可疑根因）——Alt/goto 修饰键跳变改帧末一次性提交，见
  /// code_editor_goto.dart 的 _scheduleModifierCommit/_flushModifierCommit。
  bool _modifierCommitScheduled = false;
  bool? _pendingAltDown;
  bool? _pendingGotoModifier;

  /// D12：单条大文件提示条的文案——优先级：局部编辑模式提示 > 窗口化
  /// hint（加载行数进度，来自 _gotoHint）> 已加载全部 > 默认安全只读。
  String get _largeFileBannerText {
    // R4-A1：窗口态一律禁存，局部编辑仅浏览不落盘。
    if (_largeFileEditMode) {
      return '大文件局部编辑模式（只读浏览）：保存已禁用，请先点加载全部。';
    }
    final hint = _gotoHint;
    if (hint != null && _isLargeFileWindowHint(hint)) return hint;
    if (_largeFileExpanded) return '大文件已加载全部，可直接编辑并保存。';
    return '文件较大，默认安全只读打开；可切换局部编辑模式。';
  }

  /// D12：判定 hint 是否为大文件窗口化消息（是则并入单条提示条，
  /// 不再单独占一行堆叠）。
  static bool _isLargeFileWindowHint(String hint) => hint.startsWith('大文件窗口化');

  // ——— H15：多光标 ———
  /// 副光标/副选区（主光标始终是 controller.selection）。多光标时
  /// ghost 补全暂停、按键经 _handleMultiCursorKey 逐光标应用。
  List<CodeLineSelection> _extraCursors = const [];
  bool _altDown = false;

  /// 最近一次非折叠主选区（右键菜单的"选区快照"）。
  ///
  /// re_editor 的 `Listener.onPointerDown` 不区分按键，右键按下也会
  /// `_selectPosition` 把跨行选区重置成落点折叠光标；菜单里的复制于是
  /// 按"无选区"口径复制整行——用户看到的是"右键复制了一整段"。
  /// 这里在每次选区非折叠时留一份，右键菜单弹出前据此还原。
  CodeLineSelection? _rangeSelectionSnapshot;

  // ——— H16：LSP document colors 内联色块 ———
  List<LspDocumentColor> _documentColors = const [];
  Timer? _documentColorDebounce;
  String? _lastColorRequestText;

  /// 测试/内部可见：是否持有建议（用于回归断言）。
  bool get hasInlineSuggestionForTest =>
      _inlineSuggestion != null && _inlineSuggestion!.isNotEmpty;

  /// E2/E7 测试钩子：注入建议文本（焦点守卫/接受回归用）。
  void setInlineSuggestionForTest(String suggestion) =>
      _setInlineSuggestion(suggestion);

  /// 测试钩子：行编辑控制器（编辑器内容断言/大文件窗口化回归用）。
  @visibleForTesting
  CodeLineEditingController get controllerForTest => _controller;

  // ——— H15/H16 测试钩子 ———

  /// H15：是否存在副光标（多光标态）——无测试引用保留待用（多光标编辑
  /// 暂无直接回归入口，实际暴露了 H15 能力缺测）。

  /// H15：编辑器聚焦（键事件路径需要焦点守卫通过）。
  void focusEditorForTest() => _focusNode.requestFocus();

  /// 测试钩子：当前副选区列表（多光标复制回归要用它断言"片数"，不能只看
  /// 剪贴板结果，否则分不清是「没加光标」还是「加了但没复制」）。
  @visibleForTesting
  List<CodeLineSelection> get extraCursorsForTest =>
      List<CodeLineSelection>.unmodifiable(_extraCursors);

  /// 测试钩子：多光标当前是否可编辑（加载中/只读/窗口态大文件会禁用）。
  @visibleForTesting
  bool get multiCursorEditableForTest => _multiCursorEditable;

  bool get isDirty => _dirty;
  bool get isSaving => _saving;
  String get path => widget.path;

  /// 当前编辑区全文（含未保存改动）：供同文件只读预览在切入时取实时内容。
  /// 测试断言请用 [controllerForTest]；生产代码不要引用 ForTest 成员。
  String get currentText => _controller.text;

  /// 当前选区快照（「添加到对话」入口）：只读 / 窗口态大文件 / 无选区 → null。
  ///
  /// 文本范围与选区内联编辑同一口径（[_inlineEditAbsoluteRange]），行号是
  /// 1-based 闭区间；末列为 0 的多行选区不含末行（与 inline edit 一致）。
  EditorSelectionRef? get currentSelectionRef {
    if (widget.readOnly) return null;
    if (_isLargeFile && !_largeFileExpanded) return null;
    if (_loading || _error != null) return null;
    final sel = _controller.selection;
    if (sel.isCollapsed) return null;
    final range = _inlineEditAbsoluteRange();
    if (range == null || range.$2 <= range.$1) return null;
    final lines = _controller.codeLines;
    if (lines.isEmpty) return null;
    final text = _controller.text.substring(range.$1, range.$2);
    final startIdx = sel.startIndex.clamp(0, lines.length - 1);
    final endIdx = sel.endIndex.clamp(0, lines.length - 1);
    final endCol = sel.endOffset.clamp(0, lines[endIdx].text.length);
    final endLine = (endCol == 0 && endIdx > startIdx) ? endIdx : endIdx + 1;
    return EditorSelectionRef.build(
      path: widget.path,
      rootPath: WorkspaceScope.maybeOf(context)?.rootPath,
      startLine: startIdx + 1,
      endLine: endLine,
      text: text,
    );
  }

  /// 右键菜单 / ⌘L：把当前选区交给对话面板（成为输入区里的选区块）。
  /// 无选区或无消费者（面板未挂载）返回 false，调用方据此给提示。
  bool addSelectionToChat() {
    final ref = currentSelectionRef;
    if (ref == null) return false;
    return EditorSelectionBridge.addToChat(ref);
  }

  /// extension 分域拆分桥接：State.setState 标注 @protected，extension
  /// 成员调用会触发 invalid_use_of_protected_member；分域 part 统一经
  /// 此公开入口刷新 UI（与 setState 行为一致）。
  // ignore: invalid_use_of_protected_member
  void editorSetState(VoidCallback fn) => setState(fn);

  /// 当前加载进编辑器的行数（大文件窗口化时为窗口行数；测试/调试用）。
  int get loadedLineCount => _controller.codeLines.length;

  /// 关闭查找条（X / Esc 共用）并把焦点还给编辑器本体——否则关闭后
  /// 焦点留在已隐藏的查找输入框上，键盘输入无处可去。
  void _closeFindBar() {
    _findController.close();
    _focusNode.requestFocus();
  }

  @override
  void initState() {
    super.initState();
    _language = CodeLanguage.fromFileName(p.basename(widget.path));
    _languageMode = builtinAllLanguages[_language.id];
    _controller = CodeLineEditingController(spanBuilder: _gotoSpanBuilder);
    // 帧安全代理包一层传给 CodeEditor：拦截 re_editor delegate 重绑在 build/layout
    // 期的强制 notifyListeners（代理构造本身经父类 setter 也会触发一次，其内部按
    // schedulerPhase 决定延迟到 postFrame 还是立即转发，故构造期虚调用安全）。
    _editorController = FrameSafeEditingControllerDelegate(
      delegate: _controller,
    );
    _findController = CodeFindController(_controller);
    // T-KEYDIAG：debugLabel + 焦点跳变日志——"编辑器/输入框焦点被抢
    // 导致 Cmd+A/C/V 落错控件"类问题的定位依据（谁拿了/还了焦点）。
    _focusNode = FocusNode(debugLabel: 'code-editor');
    _focusNode.addListener(_onEditorFocusChanged);
    // E3：允许测试注入自建服务；生产默认自建（随 pane dispose 释放）。
    _ownsInlineCompletions = widget.inlineCompletions == null;
    _ownsFimCompletions = widget.fimCompletions == null;
    _inlineCompletions = widget.inlineCompletions ?? InlineCompletionService();
    // B2：同 E3 口径——FIM 服务允许测试注入，生产默认自建。
    _fimCompletions = widget.fimCompletions ?? FimCompletionService();

    _controller.addListener(_onChanged);
    // R20-E2：滚动时 ghost 跟随重测（监听器在 controller attach 前后都
    // 安全：hasClients=false 时 offset 读取已被 _measureInlineCursor 守卫）。
    _editorScroll.verticalScroller.addListener(_onEditorScrolled);
    _editorScroll.horizontalScroller.addListener(_onEditorScrolled);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    // 首载不能放这里：_load 同步段会读 WorkspaceScope（InheritedWidget），
    // initState 未完成时访问依赖会抛断言（真实树有 WorkspaceScope 时
    // 必现"无法读取文件"/编辑器空白），改由 didChangeDependencies 触发。
  }

  /// 首载只触发一次（依赖已就绪）；后续换文件由 didUpdateWidget 触发。
  bool _initialLoadStarted = false;

  /// R20-E2：滚动即重测 ghost 位置（有在途建议才实际更新）；
  /// H15/H16：多光标/色块覆盖层坐标随滚动偏移变化，需触发重建重算；
  /// 诊断波浪线/hover 同口径（覆盖层坐标含滚动偏移）。滚动即清 hover
  /// （命中点随内容移动，旧命中无意义）。
  void _onEditorScrolled() {
    _syncInlineCursorPoint();
    var hoverCleared = false;
    if (_diagHoverHit != null) {
      // 滚动即清 hover 卡片（锚点坐标随内容移动已失效）。
      _diagHoverDebounce?.cancel();
      _diagHoverHit = null;
      _diagHoverAnchor = null;
      hoverCleared = true;
    }
    // U2：零长度（点）诊断不产 squiggle 段，_diagOverlayVisible 恒 false，
    // 但 hover 卡是独立覆盖层——清了命中也必须重建移除，否则卡片滞留旧锚点，
    // 直到键入/诊断变更等无关重建才消失。
    if (_extraCursors.isNotEmpty ||
        _documentColors.isNotEmpty ||
        _diagOverlayVisible ||
        hoverCleared) {
      editorSetState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final workspace = WorkspaceScope.maybeOf(context);
    if (!identical(workspace, _workspace)) {
      _workspace?.removeListener(_onWorkspaceChanged);
      _workspace?.unregisterSaveHandler(widget.path);
      _workspace = workspace;
      _workspace?.addListener(_onWorkspaceChanged);
      _workspace?.registerSaveHandler(widget.path, save);
      // 首次挂载只记录世代，避免与 initState._load 重复读盘。
      _seenContentEpoch = workspace?.contentEpochOf(widget.path) ?? 0;
    } else {
      _workspace?.registerSaveHandler(widget.path, save);
      _syncExternalContent();
    }
    final diagStore = DiagnosticsScope.maybeOf(context);
    // 诊断 store 变更监听：波浪线/hover 覆盖层随诊断更新重建（gutter
    // 圆点经 painter repaint 已自更新，覆盖层 widget 需要 build 刷新）。
    if (!identical(diagStore, _diagStoreListened)) {
      _diagStoreListened?.removeListener(_onDiagnosticsChanged);
      _diagStoreListened = diagStore;
      _diagStoreListened?.addListener(_onDiagnosticsChanged);
    }
    _diagnostics = diagStore;
    if (!_initialLoadStarted) {
      _initialLoadStarted = true;
      unawaited(_load());
    }
  }

  /// 诊断变更→覆盖层帧末重建：本文件有诊断（或上次 build 有覆盖）才
  /// 排重建，无关文件的诊断推送不打扰本 pane。
  void _onDiagnosticsChanged() {
    if (!mounted || _diagRebuildScheduled) return;
    final store = _diagnostics;
    if (store == null) return;
    if (!_diagOverlayVisible && store.diagnosticsOf(widget.path).isEmpty) {
      return;
    }
    _diagRebuildScheduled = true;
    WidgetsBinding.instance.endOfFrame.then((_) {
      _diagRebuildScheduled = false;
      if (mounted) editorSetState(() {});
    });
  }

  @override
  void didUpdateWidget(covariant CodeEditorPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      // B5：注销旧文件诊断登记——迟到推送据此丢弃（此前仅 dispose 摘，
      // 同 State 换文件后 A 迟到诊断仍被接受复活进问题面板）。
      _openEditorPaths.remove(oldWidget.path);
      try {
        _diagnostics?.unpinFile(oldWidget.path);
      } catch (_) {}
      _workspace?.unregisterSaveHandler(oldWidget.path);
      _workspace?.registerSaveHandler(widget.path, save);
      _localCheckTimer?.cancel();
      // A5-3：换文件统一清理三防抖——旧文件防抖此前残留，到期后对新文档
      // 误发 LSP 请求（签名帮助/内联补全/文档颜色用了新 controller 内容）。
      _signatureDebounce?.cancel();
      _inlineDebounce?.cancel();
      _documentColorDebounce?.cancel();
      // 诊断 hover 同口径清理（旧文件命中不挂到新文件）。
      _diagHoverDebounce?.cancel();
      _diagHoverHit = null;
      _diagHoverAnchor = null;
      // B2：换文件使 FIM 在途响应失效，防旧文件补全挂到新文件光标上。
      _fimCompletions.invalidate();
      _diagnostics?.clearFile(oldWidget.path);
      _language = CodeLanguage.fromFileName(p.basename(widget.path));
      _languageMode = builtinAllLanguages[_language.id];
      _seenContentEpoch = _workspace?.contentEpochOf(widget.path) ?? 0;
      _docVersion = 0;
      // F11：LSP 版本号同步归零——新文件从版本 1 重新计数，否则沿用旧文件
      // 的版本号，LSP didChange 增量同步会被服务端判为过期丢弃。
      _syncLspVersion = 0;
      // 换文件必须重置“加载全部”开关，否则 A 文件点过加载全部后，
      // 打开另一大文件会静默整载（绕过大文件窗口化保护）。
      _largeFileExpanded = false;
      // D12：提示条关闭标记随文件重置——新大文件仍应给出窗口化提示。
      _largeFileHintDismissed = false;
      // R-LARGE-EDIT-RESET：局部编辑态同口径重置——A 文件切“局部编辑”
      // 后切到 B 大文件，只读开关状态残留（UI 状态错乱）。
      _largeFileEditMode = false;
      _load();
    }
  }

  @override
  void dispose() {
    // E61：注销诊断回调——共享 LSP client 跨 pane 存活，不注销则闭包
    // 滞留（State 泄漏）且 server 再推同文件诊断会触碰已 dispose 的
    // 控制器（异常被 _onBytes 总 catch 吞掉，诊断静默丢失）。
    // F1：按本 pane 注册的闭包身份摘除——共享 client 上其它 pane 的
    // 回调不受影响（此前无参全清会连带清掉它们，多开同类型文件时其余
    // 文件的 LSP 诊断静默停刷）。
    // E62：登记表同步摘除（迟到推送过滤用）。
    try {
      _lspClient?.clearDiagnosticsHandler(_lspDiagHandler);
    } catch (_) {}
    _lspClient = null;
    _openEditorPaths.remove(widget.path);
    // E4：解除钉住——pane 关闭后该文件诊断重新参与 LRU 淘汰。
    try {
      _diagnostics?.unpinFile(widget.path);
    } catch (_) {}
    // 未挂载脏取回：卸载时若脏则暂存内存稿并落侧车，关闭 tab 后仍可取回。
    // F3：切换项目后本 pane 才被 dispose 时，controller 的 root 已切到新项目——
    // 此时 stash 会把旧项目稿复活进新项目的内存稿，sidecar 会写进新项目目录。
    // 仅当文件仍属于当前 root 才暂存；切换场景由 openFolder/closeWorkspace
    // 清稿前统一 flushUnmountedDrafts 落旧 root 侧车兜底。
    if (_dirty) {
      var belongsToCurrentRoot = false;
      try {
        final root = _workspace?.rootPath;
        belongsToCurrentRoot =
            root != null &&
            (p.equals(root, widget.path) || p.isWithin(root, widget.path));
      } catch (_) {}
      if (belongsToCurrentRoot) {
        try {
          _workspace?.stashDraft(widget.path, _controller.text);
        } catch (_) {}
        try {
          unawaited(
            _workspace?.persistDraftSidecar(widget.path, _controller.text),
          );
        } catch (_) {}
      }
    }
    _signatureDebounce?.cancel();
    _largeFileAppendDebounce?.cancel();
    _localCheckTimer?.cancel();
    // H16：documentColor 防抖一并收——未 cancel 的 debounce 会在 pane
    // dispose 后再打 LSP 请求。
    _documentColorDebounce?.cancel();
    // 诊断覆盖层：hover 防抖一并收 + 摘 store 监听（防 dispose 后回调）。
    _diagHoverDebounce?.cancel();
    try {
      _diagStoreListened?.removeListener(_onDiagnosticsChanged);
    } catch (_) {}
    _diagStoreListened = null;
    // T38：补全 debounce 与在途请求一并收——未 cancel 的 debounce 会触发
    // 已 dispose 的 pane 再发网络请求（Closed client 报错噪声）。
    _inlineDebounce?.cancel();
    _editorScroll.verticalScroller.removeListener(_onEditorScrolled);
    _editorScroll.horizontalScroller.removeListener(_onEditorScrolled);
    _editorScroll.dispose();
    _inlineCompletions.invalidate();
    // E3：仅自建服务随 pane 释放（取消在途流 + 关闭内部 http client）；
    // 注入实例归宿主（多 pane 共享时关一个不得杀其余补全）。
    if (_ownsInlineCompletions) {
      try {
        _inlineCompletions.dispose();
      } catch (_) {}
    }
    // B2：FIM 服务同 E3 所有权口径。
    if (_ownsFimCompletions) {
      try {
        _fimCompletions.dispose();
      } catch (_) {}
    }
    _diagnostics?.clearFile(widget.path);
    _workspace?.removeListener(_onWorkspaceChanged);
    _workspace?.unregisterSaveHandler(widget.path);
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    _focusNode.removeListener(_onEditorFocusChanged);
    CodeEditorMenuEditTarget.release(_handleNativeMenuEdit);
    _controller.removeListener(_onChanged);
    _controller.dispose();
    _findController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// T-KEYDIAG：编辑器焦点跳变留痕（primary focus 进/出本 pane）。
  /// 排查"顶部编辑不停地亮/Cmd+ 快捷键落错控件"时按时间线核对：
  /// 若日志显示焦点在编辑器与外壳 Focus 之间高频往来，即焦点争抢。
  void _onEditorFocusChanged() {
    AppLogger.instance.info(
      'editor.focus',
      '${_focusNode.hasFocus ? '获得' : '失去'}焦点：${widget.path}',
    );
    // 原生 Edit 菜单动作（⌘C/⌘V/⌘X/⌘A/⌘Z）经 AppDelegate 菜单桥进 Dart 后，
    // 要知道"当前是哪个编辑器持焦"——输入框由 IdeShell 直接派发 Intent，
    // 自绘编辑器只能从这里拿处理器（见 CodeEditorMenuEditTarget）。
    if (_focusNode.hasFocus) {
      CodeEditorMenuEditTarget.current = _handleNativeMenuEdit;
    } else {
      CodeEditorMenuEditTarget.release(_handleNativeMenuEdit);
    }
  }

  /// 应用快捷键「查找/替换」入口（原生 ⌘F / ⌥⌘F 经 nativeShortcut 送到）。
  /// re_editor 的查找条由 CodeFindController 开关，外壳拿不到内层 state，
  /// 故在此暴露最小公开入口，与工具栏按钮/⌘F 走同一控件。
  void openFindBar({bool replace = false}) {
    if (replace) {
      _findController.replaceMode();
    } else {
      _findController.findMode();
    }
    AppLogger.instance.info(
      'editor.key',
      '${replace ? '替换' : '查找'}（原生快捷键）：${widget.path}',
    );
  }

  /// 应用快捷键「下一个/上一个匹配」入口（⌘G / ⇧⌘G，与 VS Code 同键位）。
  /// 查找条未打开时先按当前选中词开查找，再跳一条——省掉「先 ⌘F 再 Enter」。
  void findNextMatch({bool backwards = false}) {
    if (_findController.value == null) {
      openFindBar();
      return;
    }
    if (backwards) {
      _findController.previousMatch();
    } else {
      _findController.nextMatch();
    }
  }

  /// 应用快捷键「添加下一个匹配到多光标」入口（原生 ⌘D 经 nativeShortcut）。
  void addNextOccurrenceCursor() => _addNextOccurrenceCursor();

  /// 右键菜单弹出前的选区还原：把被右键按下打成折叠的光标恢复成原选区。
  ///
  /// 只在"当前是折叠光标 + 有非折叠快照"时还原；左键点空白取消选择后快照
  /// 已在外层 Listener 里清空，不会把旧选区复活。
  void restoreSelectionForContextMenu() {
    final snapshot = _rangeSelectionSnapshot;
    if (snapshot == null) return;
    if (!_controller.selection.isCollapsed) return;
    final lines = _controller.codeLines;
    if (lines.isEmpty) return;
    // 快照可能因期间编辑（删行/删字）越界：按当前文本 clamp 后再套，
    // 否则越界 offset 会抛 RangeError（右键一按就崩）。
    final endIndex = snapshot.endIndex.clamp(0, lines.length - 1);
    final startIndex = snapshot.startIndex.clamp(0, endIndex);
    final endOffset = snapshot.endOffset.clamp(0, lines[endIndex].text.length);
    final startOffset = snapshot.startOffset.clamp(
      0,
      lines[startIndex].text.length,
    );
    if (startIndex == endIndex && startOffset == endOffset) return;
    _controller.selection = CodeLineSelection(
      baseIndex: startIndex,
      baseOffset: startOffset,
      extentIndex: endIndex,
      extentOffset: endOffset,
    );
  }

  /// 复制选区到剪贴板：多光标激活时复制**全部**选区（按文档顺序拼接）。
  ///
  /// 缺陷背景：re_editor 0.10.0 的 `controller.copy()` 只看
  /// `controller.selection`（单选区）。⌘D / Alt+点击 产生的副选区存在
  /// `_extraCursors` 里、由本文件自绘高亮，于是用户看到 3 片高亮、按 ⌘C
  /// 却只得到主选区那一处，粘出来"不是所选的那一片"——即用户报的
  /// "直接复制错位"。VSCode 口径是多选区依次复制（每条选区一行）。
  Future<void> copySelection() async {
    final seen = <String>{};
    final selections =
        <CodeLineSelection>[
            _controller.selection,
            ..._extraCursors,
          ].where((s) => !s.isCollapsed).where((s) {
            // 去重：主选区与副选区理论上互斥，但 Alt+点击/⌘D 交错后可能残留
            // 同位置两条，重复会把同一片复制两遍。
            final key =
                '${s.startIndex}:${s.startOffset}-${s.endIndex}:${s.endOffset}';
            return seen.add(key);
          }).toList()
          ..sort((a, b) {
            final byLine = a.startIndex.compareTo(b.startIndex);
            return byLine != 0
                ? byLine
                : a.startOffset.compareTo(b.startOffset);
          });
    if (selections.isEmpty) {
      // 没有任何非空选区：re_editor 复制整行（与 VSCode 一致）。
      return _controller.copy();
    }
    final buffer = StringBuffer();
    for (var i = 0; i < selections.length; i++) {
      if (i > 0) buffer.write('\n');
      buffer.write(_plainTextOfSelection(selections[i]));
    }
    await Clipboard.setData(ClipboardData(text: buffer.toString()));
  }

  /// 取任意 [CodeLineSelection] 的纯文本（按 controller 当前内容切）。
  ///
  /// 偏移一律按 UTF-16 code unit 处理（与 re_editor 的 substring 同口径），
  /// 这样中文/emoji（代理对）/tab 都不会错位。
  String _plainTextOfSelection(CodeLineSelection selection) {
    final lines = _controller.value.codeLines;
    final buffer = StringBuffer();
    for (
      var i = selection.startIndex;
      i <= selection.endIndex && i < lines.length;
      i++
    ) {
      final text = lines[i].text;
      final from = (i == selection.startIndex ? selection.startOffset : 0)
          .clamp(0, text.length);
      final to = (i == selection.endIndex ? selection.endOffset : text.length)
          .clamp(from, text.length);
      buffer.write(text.substring(from, to));
      if (i < selection.endIndex) buffer.write('\n');
    }
    return buffer.toString();
  }

  /// 原生 Edit 菜单动作落到自绘编辑器：与右键菜单同一套 controller 调用。
  ///
  /// 为什么必须走菜单而不是框架快捷键：远程桌面/键位映射工具注入的按键常常
  /// 只带事件自带 flags、没有 flagsChanged，Flutter 的 Shortcuts 依赖
  /// HardwareKeyboard 修饰键状态，于是 ⌘C/⌘V 在编辑器与输入框一起失灵；
  /// AppKit 的 keyEquivalent 匹配只看事件 flags（豆包/Trae 能用即此原因）。
  void _handleNativeMenuEdit(String action) {
    final editable = !widget.readOnly && !(_isLargeFile && !_largeFileExpanded);
    switch (action) {
      case 'copy':
        unawaited(copySelection());
        break;
      case 'cut':
        if (editable) _controller.cut();
        break;
      case 'paste':
        if (editable) _controller.paste();
        break;
      case 'selectAll':
        _controller.selectAll();
        break;
      case 'undo':
        if (editable) _controller.undo();
        break;
      case 'redo':
        if (editable) _controller.redo();
        break;
    }
  }

  // 上一次 _onChanged 实际处理过的 controller value 对象身份与处理/跳过计数。
  // re_editor 在 CodeEditor.initState/didUpdateWidget 重挂 editing delegate 时，
  // delegate setter 会无条件 notifyListeners() 并转发给真实 controller，但不替换
  // value 对象；该“代理重绑”通知发生在子 State.initState（父 build 挂载子树）期间，
  // 同步重入 _onChanged 会走到 setState / WorkspaceScope.setDirty，触发 build 期
  // markNeedsBuild（crash.log 17:24 的 setState()/markNeedsBuild during build）。
  Object? _lastHandledControllerValue;
  int _controllerNotifyHandled = 0;
  int _controllerNotifySkipped = 0;

  /// 测试用：_onChanged 实际处理（value 身份变化）/ 跳过（同身份强制通知）次数。
  @visibleForTesting
  int get controllerNotifyHandledForTest => _controllerNotifyHandled;
  @visibleForTesting
  int get controllerNotifySkippedForTest => _controllerNotifySkipped;

  void _onChanged() {
    // value 对象身份未变 = re_editor delegate/painter 的强制重复通知（非真实编辑/
    // 选区/撤销——那些都经 ValueNotifier 赋新的不可变 CodeLineEditingValue，身份必变）。
    // build 期重入时直接跳过全部编辑副作用，避免 setState/markNeedsBuild during build；
    // 帧间正常通知与 re_editor 内部 render/painter 各自的 Listenable 监听不受影响。
    final controllerValue = _controller.value;
    if (identical(controllerValue, _lastHandledControllerValue)) {
      _controllerNotifySkipped++;
      return;
    }
    _lastHandledControllerValue = controllerValue;
    _controllerNotifyHandled++;
    // 选区快照：只在"真有选中内容"时更新，折叠/清空不动它（右键会把它打成
    // 折叠，见 _rangeSelectionSnapshot 注释；左键按下时由外层 Listener 清空）。
    final liveSelection = controllerValue.selection;
    if (!liveSelection.isCollapsed) {
      _rangeSelectionSnapshot = liveSelection;
    }
    // 文本变了，markdown 围栏状态失效（下次渲染按新行内容重算）。
    _mdFenceFlags = null;
    _signatureDebounce?.cancel();
    // 签名/跳转提示是「此刻这一处」的信息：文本一变即失效，不该继续占行
    // （此前手动点过「签名」后，提示会一直挂在编辑器顶部直到切文件）。
    if (_signatureHint != null) editorSetState(() => _signatureHint = null);
    if (_gotoHint != null && !_isLargeFileWindowHint(_gotoHint!)) {
      editorSetState(() => _gotoHint = null);
    }
    _signatureDebounce = Timer(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      if (_controller.text.contains('(')) _requestSignatureHelp(auto: true);
    });
    final curText = _controller.text;
    final dirty =
        curText.length != _savedContent.length ||
        (_savedHash != null
            ? _contentHash(curText) != _savedHash
            : curText != _savedContent);
    if (_dirty != dirty) {
      setState(() => _dirty = dirty);
    } else {
      _dirty = dirty;
    }
    WorkspaceScope.maybeOf(context)?.setDirty(widget.path, dirty);
    if (_gotoModifier) {
      _updateGotoTargetFromSelection();
    }
    // T38：文本变化必须作废旧建议（内容已变，旧 ghost 无意义），再
    // debounce 新请求。选区变化（光标移动/拖选/滚动）走 _onEditorScrolled
    // 只重测 ghost 位置、不重新发请求——否则每按一次方向键都打一次模型。
    //
    // R-COMPLETE-STALE：此前这里折叠光标分支 `_syncInlineCursorPoint()`
    // 后直接 `return`，把"文本变化"当成了"选区变化"——只要挂过一条建议，
    // 之后每次输入都只挪 ghost 位置、不重新请求，旧建议内容滞留；用户按
    // Tab 接受的是按旧上下文生成的文本，观感就是"Tab 补全错乱 / 补全
    // 失效"（且 _clampExtraCursors / 本地完整性检查 / documentColor 也被
    // 这条 return 一并跳过）。文本变化一律丢弃旧建议并继续往下走。
    if (_inlineSuggestion != null) {
      _dismissInlineSuggestion();
    }
    // H15：外部队列改动（粘贴/撤销/程序替换）后，副光标按新文档钳制；
    // 多光标自身编辑路径在循环结束后整体重设副光标，钳制不冲突。
    if (_extraCursors.isNotEmpty) {
      _clampExtraCursors();
    }
    _scheduleInlineCompletion();
    _scheduleLocalIntegrityCheck();
    // H16：文本变化后防抖重取 documentColor（仅文本变化会真正重发，
    // 选区移动在 _requestDocumentColors 内按文本指纹短路）。
    _scheduleDocumentColors();
  }

  /// S5-9 测试钩子：距底阈值内是否应自动追加（纯判定便于单测）。
  @visibleForTesting
  static bool shouldAutoAppendForTest({
    required double pixels,
    required double maxScrollExtent,
  }) => maxScrollExtent > 0 && maxScrollExtent - pixels < 200;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final themeController = ThemeScope.of(context);
    // 帧末测量 gutter 宽（build 期间读 context.size 会触发
    // "Cannot get size during build" 断言，见 _gutterWidth 注释）。
    _scheduleGutterMeasure();

    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (_error != null) {
      return Center(
        child: Text(
          '无法读取文件\n$_error',
          textAlign: TextAlign.center,
          style: TextStyle(color: colors.textMuted),
        ),
      );
    }

    final baseHighlightTheme = normalizeHighlightTheme(
      themeController.highlightTheme,
    );
    // U3：markdown 的行内强调在 re_highlight 里可跨行配对（正文里的单个 `*`
    // 会一路「斜」到几十行后），整段变斜属显示异常——markdown 一律清掉强调
    // 斜体/字重，颜色高亮不变（见 highlight_theme_utils.withoutInlineEmphasis）。
    final highlightTheme = isMarkdownLanguage(_language.id)
        ? withoutInlineEmphasis(baseHighlightTheme)
        : baseHighlightTheme;
    final languages = _buildHighlightLanguages();

    return Container(
      color: colors.panelElevated,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // D12：大文件提示警示条 + 三按钮 + 窗口化 _gotoHint 此前三行堆叠，
          // 合并为单条可关闭条（图标+提示文本+动作按钮+关闭）。窗口化 hint
          // （"大文件窗口化…"消息）并入本条展示，不再单独占行。
          if (_isLargeFile && !_largeFileHintDismissed)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              decoration: BoxDecoration(
                color: colors.panelHover,
                border: Border(bottom: BorderSide(color: colors.borderStrong)),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.warning_amber_rounded,
                    size: 14,
                    color: colors.accent,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _largeFileBannerText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: colors.textMuted, fontSize: 12),
                    ),
                  ),
                  const SizedBox(width: 4),
                  // S5-9：窗口分页追加：仅窗口态、未到尾时可见，到尾隐藏。
                  if (!_largeFileExpanded && !_largeFileReachedEnd)
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: Size.zero,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: _largeFileAppending
                          ? null
                          : () {
                              // ignore: discarded_futures
                              _appendLargeFileWindow();
                            },
                      child: Text(_largeFileAppending ? '加载中…' : '加载下一2000行'),
                    ),
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: Size.zero,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    // 加载全部：置 expanded 后重载整文件，再次保存即放行。
                    onPressed: widget.readOnly || _largeFileExpanded
                        ? null
                        : () {
                            setState(() => _largeFileExpanded = true);
                            // ignore: discarded_futures
                            _load();
                          },
                    child: Text(_largeFileExpanded ? '已加载全部' : '加载全部'),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: Size.zero,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: widget.readOnly
                        ? null
                        : () => setState(
                            () => _largeFileEditMode = !_largeFileEditMode,
                          ),
                    child: Text(_largeFileEditMode ? '恢复只读' : '局部编辑'),
                  ),
                  // D12：关闭提示条（本文件本次会话内不再打扰，切文件重置）。
                  Semantics(
                    label: '关闭提示',
                    button: true,
                    child: InkWell(
                      onTap: () =>
                          setState(() => _largeFileHintDismissed = true),
                      borderRadius: BorderRadius.circular(6),
                      child: Padding(
                        padding: const EdgeInsets.all(4),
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
            ),
          if (_gotoHint != null && !_isLargeFileWindowHint(_gotoHint!))
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: colors.accentSoft,
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Text(
                _gotoHint!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: colors.textSecondary, fontSize: 12),
              ),
            ),
          // 签名提示行同理：md 无语言服务，本就不会有签名，按 Trae 口径不占行。
          if (!isMarkdownLanguage(_language.id) && _signatureHint != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: colors.panel,
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Text(
                _signatureHint!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: colors.textMuted, fontSize: 12),
              ),
            ),
          // R1-G1：选区内联快速编辑面板（编辑器上方内联 overlay）。
          // 生成结果仅作建议文本，点「采纳」才写回编辑器缓冲（既有
          // 保存/快照链承担落盘），「弃用」直接关闭还原。
          if (_inlineEditState != null)
            InlineQuickEditPanel(
              selectedText: _inlineEditState!.selectedText,
              language: _language.label,
              generate: _generateInlineQuickEdit,
              onAccept: acceptInlineQuickEdit,
              onDiscard: dismissInlineQuickEdit,
            ),
          // 2026-12-25：markdown 的「查找/替换/签名」图标行按 Trae 口径移除——
          // Trae 的 md 源码头部只有面包屑一条，没有这排工具图标；Cmd+F 仍
          // 经 findController 打开下方查找条，能力不减。
          if (!isMarkdownLanguage(_language.id))
            Row(
              children: [
                IconButton(
                  tooltip: '查找',
                  icon: const Icon(
                    Icons.search_rounded,
                    size: 16,
                    semanticLabel: '查找',
                  ),
                  onPressed: _findController.findMode,
                ),
                IconButton(
                  tooltip: '替换',
                  icon: const Icon(
                    Icons.find_replace,
                    size: 16,
                    semanticLabel: '替换',
                  ),
                  onPressed: _findController.replaceMode,
                ),
                const Spacer(),
                TextButton(
                  onPressed: _requestSignatureHelp,
                  child: const Text('签名'),
                ),
              ],
            ),
          // 2026-12-04：查找条固定为编辑器面板第二行（工具栏行之下）——
          // 对齐 VS Code find widget 的位置口径。不再走 re_editor 的
          // findBuilder 浮层：那条路径下查找条被 CodeEditor 内部 Stack
          // 拉成整编辑器高、不透明底盖住代码、输入框竖直居中在整个页面
          // 中部（用户反馈"弹出位置不对/全页面竖直居中"）。
          // 关闭态（controller.value==null）整行不占位；Cmd/Ctrl+F
          // 与工具栏按钮都经同一 CodeFindController 开关本行。
          ValueListenableBuilder<CodeFindValue?>(
            valueListenable: _findController,
            builder: (context, value, _) => value == null
                ? const SizedBox.shrink()
                : _CodeFindBar(
                    controller: _findController,
                    onClose: _closeFindBar,
                  ),
          ),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  // S5-9：滚动近窗口末尾自动追加下一页（窗口态才监听）。
                  child: NotificationListener<ScrollNotification>(
                    onNotification: (notification) {
                      _onLargeFileScroll(notification);
                      return false;
                    },
                    child: Listener(
                      onPointerDown: (event) {
                        // 右键选区快照：左键/触摸按下 = 用户主动改选区（含
                        // 点空白取消选择），清掉快照避免右键菜单把旧选区复活；
                        // 右键按下不清——它会把选区打成折叠，正是要还原的场景。
                        if ((event.buttons & kSecondaryMouseButton) == 0) {
                          _rangeSelectionSnapshot = null;
                        }
                        // H15：普通点击（非 Alt）退出多光标——编辑器自身
                        // 随后把主光标移到点击处，副光标不再保留。
                        // Alt 按住时点击被覆盖层吸收，不会走到这里。
                        if (_extraCursors.isNotEmpty && !_altDown) {
                          _exitMultiCursor();
                        }
                        if (!_gotoModifierPressed) return;
                        // 跟光标位置：先刷新目标词，再跳转
                        _updateGotoTargetFromSelection();
                        final line =
                            _gotoLine ?? _controller.selection.extentIndex;
                        final character =
                            (_gotoStart != null && _gotoEnd != null)
                            ? ((_gotoStart! + _gotoEnd!) ~/ 2)
                            : _controller.selection.extentOffset;
                        jumpToDefinitionAtCursor(
                          line: line,
                          character: character,
                        );
                      },
                      // R1-G1：编辑器右键菜单由 re_editor 的工具栏通道触发
                      // （见 _inlineToolbarController）；这里的 GestureDetector
                      // 只做兜底——内层手势赢 arena，正常情况下它不会触发，
                      // 保留是为了 re_editor 某天不再自行处理 secondaryTap 时
                      // 右键仍然有菜单。
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onSecondaryTapUp: (details) {
                          // ignore: discarded_futures
                          showInlineQuickEditContextMenu(
                            details.globalPosition,
                          );
                        },
                        child: CodeAutocomplete(
                          viewBuilder: (context, notifier, onSelected) {
                            return IdeCodeAutocompleteListView(
                              notifier: notifier,
                              onSelected: onSelected,
                            );
                          },
                          // B2：AI ghost 建议与静态关键字补全互斥（AI 优先）——
                          // ghost 在挂期间关键字候选层不再构建（re_editor 在
                          // build 返回 null 时不弹层），Tab 语义始终归 ghost；
                          // 建议接受/丢弃后关键字补全自动恢复。
                          promptsBuilder: _GhostFirstPromptsBuilder(
                            inner: IdeCompletionPromptsBuilder(
                              languageId: _language.id,
                              languageMode: _languageMode,
                              controller: _controller,
                            ),
                            ghostActive: () =>
                                _inlineSuggestion != null &&
                                _inlineSuggestion!.isNotEmpty,
                          ),
                          // 诊断 hover 追踪层：translucent Listener 只观测
                          // 指针移动不拦截事件（编辑器点击/选区照常），供
                          // 波浪线 hover 卡片命中 + 快速修复菜单定位；
                          // MouseRegion 补指针离开检测（清 hover 卡片）。
                          child: MouseRegion(
                            onExit: _onDiagPointerExit,
                            child: Listener(
                              behavior: HitTestBehavior.translucent,
                              onPointerMove: _onDiagPointerMove,
                              child: Stack(
                                children: [
                                  CodeEditor(
                                    controller: _editorController,
                                    focusNode: _focusNode,
                                    scrollController: _editorScroll,
                                    toolbarController: _inlineToolbarController,
                                    readOnly:
                                        widget.readOnly ||
                                        (_isLargeFile && !_largeFileEditMode),
                                    autofocus: false,
                                    // findController 保留：编辑器内命中高亮/上下跳转/
                                    // 替换仍由 re_editor 的查找管线驱动；查找条 UI
                                    // 2026-12-04 起改为面板第二行常驻输入条
                                    // （见 build 内 ValueListenableBuilder）。
                                    findController: _findController,
                                    // 2026-12-03：软换行按不做项移除——显式 false
                                    // 保持原默认态（re_editor 默认 true，不传会变软换行）。
                                    // 2026-12-28 撤销 md 例外：曾按 Trae 观感让
                                    // markdown 走软换行，但 re_editor 0.10.0 在软换行
                                    // 下坐标→字符映射退化——拖选一行里的一小段会整段
                                    // 选中（md 长段落 = 一个逻辑行），复制出来"不是所选
                                    // 那一片"；且本文件所有覆盖层（ghost/多光标/色块/
                                    // 诊断）坐标按"固定行高、不软换行"写死。全部语言
                                    // 统一 false。
                                    wordWrap: false,
                                    padding: const EdgeInsets.only(
                                      left: 4,
                                      right: 12,
                                    ),
                                    style: CodeEditorStyle(
                                      // 2026-12-25：Trae md 源码实测字号 13、行距 22px
                                      // （≈1.7）；此前 12.5/1.55 偏小偏挤。
                                      fontSize: 13,
                                      fontFamily: 'Menlo',
                                      fontFamilyFallback: const [
                                        'SF Mono',
                                        'JetBrains Mono',
                                        'Courier New',
                                        'PingFang SC',
                                        'monospace',
                                      ],
                                      fontHeight: 1.7,
                                      textColor: colors.textPrimary,
                                      backgroundColor: colors.panelElevated,
                                      selectionColor: colors.accent.withValues(
                                        alpha: 0.28,
                                      ),
                                      cursorColor: colors.accent,
                                      cursorLineColor: colors.panelHover,
                                      codeTheme: languages.isEmpty
                                          ? null
                                          : CodeHighlightTheme(
                                              languages: languages,
                                              theme: highlightTheme,
                                            ),
                                    ),
                                    indicatorBuilder:
                                        (
                                          context,
                                          editingController,
                                          chunkController,
                                          notifier,
                                        ) {
                                          final store =
                                              _diagnostics ??
                                              DiagnosticsScope.maybeOf(context);
                                          return Container(
                                            // R20-E2：gutter 宽实测锚点——ghost
                                            // left 补偿 = 本容器实测宽 + padding.left。
                                            key: _gutterKey,
                                            color: colors.panel,
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                DefaultCodeLineNumber(
                                                  controller: editingController,
                                                  notifier: notifier,
                                                  textStyle:
                                                      const TextStyle(
                                                        fontFamily: 'Menlo',
                                                        fontSize: 13,
                                                        height: 1.7,
                                                      ).copyWith(
                                                        color: colors.textMuted,
                                                      ),
                                                  focusedTextStyle: TextStyle(
                                                    fontFamily: 'Menlo',
                                                    fontSize: 13,
                                                    height: 1.7,
                                                    color: colors.textPrimary,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                ),
                                                SizedBox(
                                                  width: 10,
                                                  // F2：gutter 高度随布局约束而非窗口高度——原
                                                  // 实现硬取 MediaQuery 窗口高度作画布：既与
                                                  // 编辑器视口/行号区高度脱节，又在纵向无界
                                                  // 约束下把 gutter 撑成整窗高、拉伸内容区。
                                                  // 约束有界时按约束高度绘制；无界时保持旧
                                                  // 窗口高度兜底，行为不回退。
                                                  child: LayoutBuilder(
                                                    builder: (context, gc) {
                                                      final h =
                                                          gc.maxHeight.isFinite
                                                          ? gc.maxHeight
                                                          : MediaQuery.sizeOf(
                                                              context,
                                                            ).height;
                                                      return CustomPaint(
                                                        size: Size(10, h),
                                                        painter: _DiagnosticGutterPainter(
                                                          repaints:
                                                              Listenable.merge([
                                                                notifier,
                                                                ?store,
                                                              ]),
                                                          notifier: notifier,
                                                          severitiesOf: () =>
                                                              store
                                                                  ?.severitiesByLine(
                                                                    widget.path,
                                                                  ) ??
                                                              const <
                                                                int,
                                                                DiagnosticSeverity
                                                              >{},
                                                          colors: IdeColors.of(
                                                            context,
                                                          ),
                                                        ),
                                                      );
                                                    },
                                                  ),
                                                ),
                                              ],
                                            ),
                                          );
                                        },
                                    shortcutOverrideActions: {
                                      CodeShortcutSaveIntent:
                                          CallbackAction<
                                            CodeShortcutSaveIntent
                                          >(
                                            onInvoke: (intent) {
                                              save();
                                              return null;
                                            },
                                          ),
                                      // 复制接管：re_editor 内建 ⌘C 只复制主
                                      // 选区（controller.copy），多光标下用户
                                      // 看到多片高亮却只粘出一片 = 用户报的
                                      // "直接复制错位"。走全选区拼接。
                                      CodeShortcutCopyIntent:
                                          CallbackAction<
                                            CodeShortcutCopyIntent
                                          >(
                                            onInvoke: (intent) {
                                              unawaited(copySelection());
                                              return null;
                                            },
                                          ),
                                    },
                                  ),
                                  // T38：ghost-text 覆盖层——Stack 第二层，吃
                                  // IgnorePointer，不挡编辑器点击/选区/滚动。
                                  // InlineGhostText 自带 Positioned（left/top 定位），
                                  // 此前外层再包一层 Positioned 形成双重 ParentData
                                  // （debug 渲染即抛 Competing ParentDataWidgets，
                                  // 建议从未真正上屏）——E2 回归暴露后去除外层，
                                  // 光标坐标经 left/top 传入。
                                  // H16：documentColor 内联色块覆盖层（同层机制，
                                  // IgnorePointer 不挡编辑）。
                                  ..._documentColorSwatchWidgets(),
                                  // H15：多光标副光标/副选区覆盖层。
                                  ..._multiCursorOverlayWidgets(),
                                  if (_inlineSuggestion != null &&
                                      _inlineSuggestion!.isNotEmpty &&
                                      _inlineCursorPoint != null)
                                    // E64：ghost 的"逻辑行号×固定行高"坐标换算
                                    // 在软换行下会挂错行——本编辑器不提供软换行
                                    // （不做项移除），该失效模式不存在，常渲染。
                                    InlineGhostText(
                                      text: _inlineSuggestion!,
                                      left: _inlineCursorPoint!.dx,
                                      top: _inlineCursorPoint!.dy,
                                      baseline: _inlineBaseline,
                                    ),
                                  // 诊断覆盖层：行内波浪线 + hover 卡片
                                  // （code_editor_diag_overlay.dart）。
                                  ..._diagnosticOverlayWidgets(context),
                                  // H15：Alt 按住时的点击吸收层（Stack 最顶层）——
                                  // Alt+Click 加/减光标，拦下点击不让编辑器移动
                                  // 主光标；松开 Alt 即消失，不影响常态交互。
                                  if (_altDown && _multiCursorEditable)
                                    Positioned.fill(
                                      child: Listener(
                                        behavior: HitTestBehavior.opaque,
                                        onPointerDown: _onAltClickDown,
                                        child: MouseRegion(
                                          cursor: SystemMouseCursors.precise,
                                          child: const SizedBox.expand(),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// B2：AI ghost 建议优先的关键字补全抑制层——ghost 在挂时 build 返回空，
/// re_editor 的 CodeAutocomplete 弹层不构建/已弹的在下一次触发时消失；
/// 建议被 Tab 接受或 Esc/继续打字丢弃后自动恢复静态关键字补全。两类建议
/// 同抢 Tab 语义（弹层选中候选 vs ghost 接受插入），ghost 在挂时必须让
/// 关键字层让位（AI 优先口径）。
class _GhostFirstPromptsBuilder implements CodeAutocompletePromptsBuilder {
  _GhostFirstPromptsBuilder({required this.inner, required this.ghostActive});

  final CodeAutocompletePromptsBuilder inner;
  final bool Function() ghostActive;

  @override
  CodeAutocompleteEditingValue? build(
    BuildContext context,
    CodeLine codeLine,
    CodeLineSelection selection,
  ) {
    if (ghostActive()) return null;
    return inner.build(context, codeLine, selection);
  }
}
