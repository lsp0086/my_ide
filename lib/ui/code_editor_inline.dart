part of 'code_editor.dart';

/// T38：inline ghost-text 内联补全（debounce 请求/Tab 接受/Esc 拒绝/
/// 光标几何测量）。
extension CodeEditorInline on CodeEditorPaneState {
  /// 编辑态是否可请求补全：只读 pane、大文件窗口未解锁、无设置开关、
  /// 无模型配置都不请求（不产生无谓请求/不打扰只读预览）。
  /// H15：多光标激活期间暂停补全建议——ghost 只服务单主光标，多光标
  /// 下逐光标建议无接受语义（Tab 会写主光标一处）。
  bool get _inlineEnabled {
    if (widget.readOnly) return false;
    if (_isLargeFile && !_largeFileEditMode) return false;
    if (_extraCursors.isNotEmpty) return false;
    final settings = SettingsStore.maybeInstance;
    if (settings == null) return false;
    // B2：FIM 端点补全开关（独立于 T38 chat 补全开关，默认关）任一
    // 开启即可走 ghost text 链路。R-FIM-FALLBACK：只看开关会漏掉
    // "开了 FIM 但端点和模型都没填"——那时 `_requestInlineCompletion`
    // 走 FIM 分支直接静默返回，ghost 永远不出，用户观感是"补全彻底坏了"。
    // 用 `_fimAutocompleteActive`（开关开且端点+模型已配）判定才算真正
    // 启用；FIM 未配好时仍按 chat 补全开关走 T38 链路。
    if (_fimAutocompleteActive) return true;
    return settings.inlineCompletionEnabled;
  }

  /// B2：FIM 端点模式是否生效——开关开且端点/模型均已配置。未配置完全
  /// 静默（不发请求、不报错），也不会误走 T38 chat 补全路径。
  bool get _fimAutocompleteActive {
    final settings = SettingsStore.maybeInstance;
    if (settings == null || !settings.fimAutocompleteEnabled) return false;
    final endpoint = settings.fimAutocompleteEndpoint?.trim() ?? '';
    final model = settings.fimAutocompleteModel?.trim() ?? '';
    return endpoint.isNotEmpty && model.isNotEmpty;
  }

  /// 由 `_onChanged` 在文本变化后调用：debounce 到用户停手再发请求。
  /// B2：FIM 端点模式停顿阈值 300ms（Continue Autocomplete 口径）；
  /// T38 chat 补全维持 600ms 现状。
  void _scheduleInlineCompletion() {
    _inlineDebounce?.cancel();
    if (!_inlineEnabled) {
      _dismissInlineSuggestion();
      return;
    }
    _inlineDebounce = Timer(
      Duration(milliseconds: _fimAutocompleteActive ? 300 : 600),
      _requestInlineCompletion,
    );
  }

  /// 取一次建议。任一步失败/空建议都静默回收（不弹错、不占上下文）。
  /// B2：FIM 端点模式优先分流（不走会话主模型），失败同样静默。
  Future<void> _requestInlineCompletion() async {
    if (!mounted || !_inlineEnabled) return;
    if (_fimAutocompleteActive) {
      await _requestFimCompletion();
      return;
    }
    if (_inlineRequesting) return;
    final settings = SettingsStore.instance;
    final providers = _inlineProvidersFor(settings);
    if (providers == null) return;
    final text = _controller.text;
    final sel = _controller.selection;
    // 光标绝对偏移（行首偏移 + 列）——用 CodeLineSelection 的 offset 语义：
    // extentIndex/extentOffset 为折叠光标所在行列。
    final lineIndex = sel.extentIndex;
    final column = sel.extentOffset;
    if (lineIndex < 0 || lineIndex >= _controller.codeLines.length) return;
    var beforeLen = 0;
    for (var i = 0; i < lineIndex; i++) {
      beforeLen += _controller.codeLines[i].text.length + 1;
    }
    final cursorOffset = (beforeLen + column).clamp(0, text.length);
    final before = text.substring(0, cursorOffset);
    final after = text.substring(cursorOffset);
    // 选区非折叠（用户正在拖选）不请求。
    if (!sel.isCollapsed) return;
    _inlineRequesting = true;
    try {
      // 跨文件上下文（导入 + 项目符号定义参考）：采集失败静默降级为空。
      final contextNote = await _completionContextNote(before);
      if (!mounted || !_inlineEnabled) return;
      final suggestion = await _inlineCompletions.request(
        before: before,
        after: after,
        language: _language.id,
        provider: providers.provider,
        model: providers.model,
        contextNote: contextNote,
      );
      if (!mounted || !_inlineEnabled) return;
      // 请求期间用户又输入/移动光标：代次失效即丢弃（服务内 token 也兜底）。
      if (!_controller.selection.isCollapsed ||
          _controller.selection.extentIndex != lineIndex ||
          _controller.selection.extentOffset != column) {
        return;
      }
      if (suggestion.trim().isEmpty) {
        _dismissInlineSuggestion();
        return;
      }
      _setInlineSuggestion(suggestion);
    } catch (_) {
      // 静默：补全失败不应打扰写作流。
    } finally {
      _inlineRequesting = false;
    }
  }

  /// B2：FIM 端点补全请求——OpenAI 兼容 /v1/completions（或用户直接配的
  /// /chat/completions，服务内按端点形态分流），prompt=FIM 模板（前缀
  /// 4KB + 后缀 1KB 在服务内截断），max_tokens=128、响应超 2s 静默丢弃、
  /// 连续 3 次失败熔断均在 FimCompletionService 内。未配置/离线不打扰输入。
  Future<void> _requestFimCompletion() async {
    final settings = SettingsStore.instance;
    final endpoint = settings.fimAutocompleteEndpoint?.trim() ?? '';
    final model = settings.fimAutocompleteModel?.trim() ?? '';
    if (endpoint.isEmpty || model.isEmpty) return; // 未配置完全静默。
    final text = _controller.text;
    final sel = _controller.selection;
    // 选区非折叠（用户正在拖选）不请求。
    if (!sel.isCollapsed) return;
    final lineIndex = sel.extentIndex;
    final column = sel.extentOffset;
    if (lineIndex < 0 || lineIndex >= _controller.codeLines.length) return;
    var beforeLen = 0;
    for (var i = 0; i < lineIndex; i++) {
      beforeLen += _controller.codeLines[i].text.length + 1;
    }
    final cursorOffset = (beforeLen + column).clamp(0, text.length);
    String apiKey = '';
    try {
      apiKey = await settings.fimAutocompleteApiKey() ?? '';
    } catch (_) {}
    // 跨文件上下文：仅 chat 形态 FIM 端点消费（服务内分流），纯 FIM
    // 模板端点忽略注入保持 prompt 纯净。
    final contextNote = await _completionContextNote(
      text.substring(0, cursorOffset),
    );
    if (!mounted) return;
    String suggestion;
    try {
      suggestion = await _fimCompletions.request(
        prefix: text.substring(0, cursorOffset),
        suffix: text.substring(cursorOffset),
        endpoint: endpoint,
        model: model,
        apiKey: apiKey,
        fimTemplate: settings.fimAutocompleteTemplate,
        contextNote: contextNote,
      );
    } catch (_) {
      return; // 静默：FIM 端点不可达不打扰输入。
    }
    if (!mounted || !_fimAutocompleteActive) return;
    // 在途期间用户又输入/移动光标：光标位置已变即丢弃（防错位插入）；
    // 服务内代次 token 兜底丢弃被新请求取代的旧响应。
    final now = _controller.selection;
    if (!now.isCollapsed ||
        now.extentIndex != lineIndex ||
        now.extentOffset != column) {
      return;
    }
    if (suggestion.trim().isEmpty) {
      _dismissInlineSuggestion();
      return;
    }
    _setInlineSuggestion(suggestion);
  }

  /// 解析当前供应商+模型：无配置/无启用模型返回 null（不请求）。
  ({AiProviderConfig provider, AiModelOption model})? _inlineProvidersFor(
    SettingsStore settings,
  ) {
    try {
      final activeId = settings.activeProviderId;
      if (activeId == null || activeId.isEmpty) return null;
      final raw = settings.providersRaw;
      for (final entry in raw) {
        // T29：providersRaw 已逐条兜底降级（坏 key 不抛），此处 fromJson
        // 不会再返 null，直接按 id 匹配，避免无谓 null 分支。
        final provider = AiProviderConfig.fromJson(entry);
        if (provider.id != activeId) continue;
        final modelId = settings.activeModelId;
        if (modelId == null || modelId.isEmpty) return null;
        for (final m in provider.models) {
          if (m.id == modelId) return (provider: provider, model: m);
        }
        return null;
      }
    } catch (_) {}
    return null;
  }

  /// 跨文件上下文采集（T38/FIM 两路径共用）。有界视图防大文件全文
  /// split：头部 16KB（导入声明区）+ 尾部 8KB（光标附近标识符区）；
  /// 任何失败静默降级空串（上下文是增强项，不得拖垮补全主链路）。
  Future<String> _completionContextNote(String before) async {
    try {
      var view = before;
      if (view.length > 24576) {
        view =
            '${view.substring(0, 16384)}\n'
            '${view.substring(view.length - 8192)}';
      }
      return await CompletionContextBuilder.build(
        filePath: widget.path,
        prefix: view,
      );
    } catch (_) {
      return '';
    }
  }

  /// R-COMPLETE-STALE：锚点在 pane 状态类里（extension 不能声明字段）。
  /// 校验：返回 false 表示当前光标与建议生成时的位置/前缀已对不上——用户
  /// 口径是补全宁可不出，也不能"Tab 一下插错字"。
  bool _inlineAnchorMatches() {
    final anchorLine = _inlineAnchorLine;
    final anchorPrefix = _inlineAnchorPrefix;
    if (anchorLine == null || anchorPrefix == null) return true;
    final sel = _controller.selection;
    if (!sel.isCollapsed) return false;
    if (sel.extentIndex != anchorLine) return false;
    final lines = _controller.codeLines;
    if (sel.extentIndex < 0 || sel.extentIndex >= lines.length) return false;
    final lineText = lines[sel.extentIndex].text;
    final col = sel.extentOffset.clamp(0, lineText.length);
    return lineText.substring(0, col) == anchorPrefix;
  }

  /// 当前光标的（行号, 行前缀）——锚点快照与校验共用同一口径。
  (int, String)? _inlineCursorAnchor() {
    final sel = _controller.selection;
    if (!sel.isCollapsed) return null;
    final lines = _controller.codeLines;
    if (sel.extentIndex < 0 || sel.extentIndex >= lines.length) return null;
    final lineText = lines[sel.extentIndex].text;
    final col = sel.extentOffset.clamp(0, lineText.length);
    return (sel.extentIndex, lineText.substring(0, col));
  }

  void _setInlineSuggestion(String suggestion) {
    if (!mounted) return;
    final anchor = _inlineCursorAnchor();
    _inlineAnchorLine = anchor?.$1;
    _inlineAnchorPrefix = anchor?.$2;
    editorSetState(() {
      _inlineSuggestion = suggestion;
    });
    _measureInlineCursor();
  }

  /// ⌘I：手动要一次建议（自动 debounce 没赶上、或用户刚把光标挪到想看
  /// 的地方时用）。取消排队中的 debounce 立刻请求；已在请求中则忽略。
  void requestInlineCompletionNow() {
    if (!mounted || !_inlineEnabled) return;
    _inlineDebounce?.cancel();
    unawaited(_requestInlineCompletion());
  }

  void _dismissInlineSuggestion() {
    if (_inlineSuggestion == null && _inlineCursorPoint == null) return;
    // 埋点：有建议在挂才算一次丢弃（无建议的空 dismiss 不计数）。
    if (_inlineSuggestion != null && _inlineSuggestion!.isNotEmpty) {
      _reportCompletionFeedback(accepted: false);
    }
    _inlineAnchorLine = null;
    _inlineAnchorPrefix = null;
    if (!mounted) {
      _inlineSuggestion = null;
      _inlineCursorPoint = null;
      return;
    }
    editorSetState(() {
      _inlineSuggestion = null;
      _inlineCursorPoint = null;
    });
  }

  /// 埋点分流：按当前生效的补全链路（FIM 优先）报接受/丢弃。
  void _reportCompletionFeedback({required bool accepted}) {
    if (_fimAutocompleteActive) {
      if (accepted) {
        _fimCompletions.reportAccept();
      } else {
        _fimCompletions.reportDismiss();
      }
    } else {
      if (accepted) {
        _inlineCompletions.reportAccept();
      } else {
        _inlineCompletions.reportDismiss();
      }
    }
  }

  /// Tab 接受：建议插入光标处，走 re_editor 的编辑入口（可撤销、可触发
  /// dirty + checkpoint user-edit 记账——与手打完全同路径）。
  /// 多行建议按原样插入（insert 后的光标落到建议末尾）。
  void _acceptInlineSuggestion() {
    final suggestion = _inlineSuggestion;
    if (suggestion == null || suggestion.isEmpty) return;
    // R-COMPLETE-STALE：锚点对不上（文本/光标已变，建议是旧上下文的）
    // 就不接受——丢弃并按当前位置重新请求，Tab 永远不会插错内容。
    if (!_inlineAnchorMatches()) {
      AppLogger.instance.info('editor.key', 'ghost Tab 锚点失效，丢弃并重新请求');
      _dismissInlineSuggestion();
      requestInlineCompletionNow();
      return;
    }
    final sel = _controller.selection;
    if (!sel.isCollapsed) {
      _dismissInlineSuggestion();
      return;
    }
    final lineIndex = sel.extentIndex;
    if (lineIndex < 0 || lineIndex >= _controller.codeLines.length) {
      _dismissInlineSuggestion();
      return;
    }
    _controller.replaceSelection(suggestion);
    // 清建议再复位光标：replaceSelection 已把光标推到插入尾部。
    _inlineSuggestion = null;
    _inlineCursorPoint = null;
    _reportCompletionFeedback(accepted: true);
    _inlineCompletions.invalidate();
    // B2：FIM 服务的未决响应一并失效（防接受后旧响应复挂 ghost）。
    _fimCompletions.invalidate();
    // 接受后立刻可再次请求（连续 Tab 补全），debounce 缩短。
    if (mounted && _inlineEnabled) {
      _inlineDebounce?.cancel();
      _inlineDebounce = Timer(
        const Duration(milliseconds: 350),
        _requestInlineCompletion,
      );
    }
  }

  /// 部分接受（对标 Copilot「接受下一个词/行」）：Ctrl+Right 接受到
  /// 下一个词边界（含前导缩进的首词），Ctrl+Down 接受到下一行行尾。
  /// 接受片段走与全量接受同一编辑入口（可撤销/记账），剩余建议继续
  /// 挂为 ghost（光标已移到插入尾部，重测即对齐）；剩余为空则清建议。
  void _acceptInlineSuggestionPartial({required bool byLine}) {
    final suggestion = _inlineSuggestion;
    if (suggestion == null || suggestion.isEmpty) return;
    if (!_inlineAnchorMatches()) {
      _dismissInlineSuggestion();
      requestInlineCompletionNow();
      return;
    }
    final sel = _controller.selection;
    if (!sel.isCollapsed) {
      _dismissInlineSuggestion();
      return;
    }
    final cut = byLine ? _nextLineCut(suggestion) : _nextWordCut(suggestion);
    if (cut <= 0) {
      // 建议首个非空行即终点（无词可分）：退化为全量接受。
      _acceptInlineSuggestion();
      return;
    }
    final accepted = suggestion.substring(0, cut);
    final remainder = suggestion.substring(cut);
    _controller.replaceSelection(accepted);
    if (remainder.trim().isEmpty) {
      _inlineSuggestion = null;
      _inlineCursorPoint = null;
      _reportCompletionFeedback(accepted: true);
    } else {
      // 剩余部分续挂 ghost：replaceSelection 已把光标推到插入尾部，
      // 重测光标几何即对齐到剩余建议的插入点。
      editorSetState(() {
        _inlineSuggestion = remainder;
      });
      _measureInlineCursor();
    }
  }

  /// 词接受切点：跳过前导空白后消费到下一个空白/换行前（含首词）。
  /// 返回 0 表示无词可切（全空白建议）。
  static int _nextWordCut(String suggestion) {
    var i = 0;
    while (i < suggestion.length &&
        (suggestion[i] == ' ' || suggestion[i] == '\t')) {
      i++;
    }
    final start = i;
    while (i < suggestion.length &&
        suggestion[i] != ' ' &&
        suggestion[i] != '\t' &&
        suggestion[i] != '\n') {
      i++;
    }
    return i > start ? i : 0;
  }

  /// 行接受切点：到首个换行（含换行符）；无换行则全量。
  static int _nextLineCut(String suggestion) {
    final nl = suggestion.indexOf('\n');
    return nl < 0 ? suggestion.length : nl + 1;
  }

  /// 测量光标在编辑器坐标系中的位置，供 ghost 覆盖层定位。
  /// 复用编辑器既有文本度量口径：字号 12.5 / 行高 1.55 / Menlo。
  /// 精确像素级测量依赖底层渲染对象（不可靠且与 re_editor 版本耦合），
  /// 这里用「行号 × 行高 + 前缀文本宽度」估算，误差 ≤ 一个字符宽度，
  /// ghost 只是预览，Tab 接受仍按真实光标列插入（不受该估算影响）。
  /// R20-E2：补偿 gutter 实测宽 + 编辑器 4px 左 padding + 横/纵滚动
  /// 偏移——坐标基线是包住整个 CodeEditor 的 Stack，此前未扣减这些
  /// 前缀导致行号≥10 的文件灰字系统性左移、滚动后错位。
  void _measureInlineCursor() {
    if (!mounted || _inlineSuggestion == null) {
      _inlineCursorPoint = null;
      return;
    }
    final sel = _controller.selection;
    final lineIndex = sel.extentIndex;
    final column = sel.extentOffset;
    if (lineIndex < 0 || lineIndex >= _controller.codeLines.length) {
      _inlineCursorPoint = null;
      return;
    }
    final lineText = _controller.codeLines[lineIndex].text;
    final tp = TextPainter(
      text: TextSpan(
        text: lineText.substring(0, column.clamp(0, lineText.length)),
        style: const TextStyle(
          fontFamily: 'Menlo',
          fontSize: 12.5,
          height: 1.55,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    const lineH = 12.5 * 1.55;
    // build 期间不得读 context.size（首帧未 layout 即断言），用帧末实测缓存。
    final gutterW = _gutterWidth;
    final vOff = _editorScroll.verticalScroller.hasClients
        ? _editorScroll.verticalScroller.offset
        : 0.0;
    final hOff = _editorScroll.horizontalScroller.hasClients
        ? _editorScroll.horizontalScroller.offset
        : 0.0;
    _inlineCursorPoint = Offset(
      gutterW + 4 + tp.width - hOff,
      lineIndex * lineH - vOff,
    );
    // 光标在行首（前缀为空）时 TextPainter 无行度量，取 0 基线兜底
    // （E2 测试钩子暴露的空文本边界，生产 Ctrl+Home 后出建议同路径）。
    final metrics = tp.computeLineMetrics();
    _inlineBaseline = metrics.isEmpty ? 0 : metrics.first.baseline;
    // TextPainter 持有原生段落资源：本方法每次滚动/光标移动都会调用，
    // 不释放会随滚动次数累积（同文件其它测量 helper 均已释放）。
    tp.dispose();
  }

  /// 光标移动即重新测量（拖选/方向键移动 ghost 跟着走）。
  void _syncInlineCursorPoint() {
    if (!mounted || _inlineSuggestion == null) return;
    final before = _inlineCursorPoint;
    _measureInlineCursor();
    if (before != _inlineCursorPoint && mounted) {
      editorSetState(() {});
    }
  }
}
