import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
import 'highlight_theme_utils.dart';
import 'inline_ghost_text.dart';

part 'code_editor_merge.dart';
part 'code_editor_inline.dart';
part 'code_inline_edit.dart';
part 'code_editor_goto.dart';
part 'code_editor_multicursor.dart';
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
  late final FocusNode _focusNode;

  bool _loading = true;
  // R-LOAD-GEN：_load 代际计数（换 path 重载作废旧续体）。
  int _loadGen = 0;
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

  /// 光标几何（编辑器坐标系）：Tab 接受与 ghost 渲染共用同一来源，
  /// 避免"接受位置"与"展示位置"分叉。
  Offset? _inlineCursorPoint;
  double _inlineBaseline = 0;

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

  bool get isDirty => _dirty;
  bool get isSaving => _saving;
  String get path => widget.path;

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
    if (_diagHoverHit != null) {
      // 滚动即清 hover 卡片（锚点坐标随内容移动已失效）。
      _diagHoverDebounce?.cancel();
      _diagHoverHit = null;
      _diagHoverAnchor = null;
    }
    if (_extraCursors.isNotEmpty ||
        _documentColors.isNotEmpty ||
        _diagOverlayVisible) {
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
  }

  void _onChanged() {
    _signatureDebounce?.cancel();
    _signatureDebounce = Timer(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      if (_controller.text.contains('(')) _requestSignatureHelp();
    });
    final curText = _controller.text;
    final dirty = curText.length != _savedContent.length ||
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
    // T38：文本变化先取消旧建议（内容已变，旧 ghost 无意义），再 debounce
    // 新请求。选区变化（光标移动/拖选）只重新测量 ghost 位置或撤销建议，
    // 不重新发请求——否则每按一次方向键都打一次模型。
    if (_inlineSuggestion != null) {
      final sel = _controller.selection;
      if (!sel.isCollapsed) {
        _dismissInlineSuggestion();
      } else {
        _syncInlineCursorPoint();
        return;
      }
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

    final highlightTheme = normalizeHighlightTheme(
      themeController.highlightTheme,
    );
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
                  InkWell(
                    onTap: () => setState(() => _largeFileHintDismissed = true),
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
          if (_signatureHint != null)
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
          Row(
            children: [
              IconButton(
                tooltip: '查找',
                icon: const Icon(Icons.search_rounded, size: 16),
                onPressed: _findController.findMode,
              ),
              IconButton(
                tooltip: '替换',
                icon: const Icon(Icons.find_replace, size: 16),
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
                      // R1-G1：编辑器右键菜单——「AI 编辑选区」（无选区
                      // 置灰）。包在 Listener 外层不拦截左键路径。
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onSecondaryTapDown: (details) {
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
                                controller: _controller,
                                focusNode: _focusNode,
                                scrollController: _editorScroll,
                                readOnly:
                                    widget.readOnly ||
                                    (_isLargeFile && !_largeFileEditMode),
                                autofocus: false,
                                // findController 保留：编辑器内命中高亮/上下跳转/
                                // 替换仍由 re_editor 的查找管线驱动；查找条 UI
                                // 2026-12-04 起改为面板第二行常驻输入条
                                // （见 build 内 ValueListenableBuilder）。
                                findController: _findController,
                                // 2026-12-03：软换行按不做项移除——显式 false 保持原默认态
                                // （re_editor 默认 true，不传会变软换行）。
                                wordWrap: false,
                                padding: const EdgeInsets.only(
                                  left: 4,
                                  right: 12,
                                ),
                                style: CodeEditorStyle(
                                  fontSize: 12.5,
                                  fontFamily: 'Menlo',
                                  fontHeight: 1.55,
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
                                      CallbackAction<CodeShortcutSaveIntent>(
                                        onInvoke: (intent) {
                                          save();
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
