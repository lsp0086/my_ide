part of 'code_editor.dart';

/// 诊断链路：本地完整性检查、tsc 语义检查、语言包按需下载征询、
/// LSP 文档同步与诊断回调、签名帮助。
extension CodeEditorDiagnostics on CodeEditorPaneState {
  void _scheduleLocalIntegrityCheck({bool immediate = false}) {
    _localCheckTimer?.cancel();
    if (immediate) {
      _runLocalIntegrityCheck();
      return;
    }
    _localCheckTimer = Timer(const Duration(milliseconds: 400), () {
      if (!mounted) return;
      _runLocalIntegrityCheck();
    });
  }

  void _runLocalIntegrityCheck() {
    final store = _diagnostics ?? DiagnosticsScope.maybeOf(context);
    if (store == null) return;
    final version = store.bumpContentVersion(widget.path);
    _docVersion = version;
    final text = _controller.text;
    final issues = LocalIntegrityChecker.analyze(
      filePath: widget.path,
      text: text,
      languageId: _language.id,
      contentVersion: version,
    );
    store.setForFileSource(
      path: widget.path,
      source: LocalIntegrityChecker.source,
      diagnostics: issues,
      contentVersion: version,
    );
    // JS/TS：用已下载的 tsc 做语义检查（consle 等），不依赖 LSP checkJs 通道。
    _runLocalTscCheck(version: version, text: text);
    _syncLspDocument(version: version);
  }

  Future<void> _runLocalTscCheck({
    required int version,
    required String text,
  }) async {
    if (!LocalTscChecker.supports(_language.id, widget.path)) return;
    final store = _diagnostics ?? DiagnosticsScope.maybeOf(context);
    if (store == null) return;
    final issues = await LocalTscChecker.analyze(
      filePath: widget.path,
      text: text,
      languageId: _language.id,
      contentVersion: version,
    );
    if (!mounted) return;
    // 文档已继续编辑则丢弃过期结果。
    if (store.contentVersionOf(widget.path) != version) return;
    store.setForFileSource(
      path: widget.path,
      source: LocalTscChecker.source,
      diagnostics: issues,
      contentVersion: version,
    );
  }

  Future<bool> _ensureLanguagePackConsent(LanguageServerSpec spec) async {
    final service = DefinitionService.instance;
    if (!spec.autoInstall) return true;
    // 已有二进制 / PATH 覆盖：无需询问。
    final settings = SettingsStore.instance;
    final overrideCmd = settings.languageServerCommand(spec.id);
    if (overrideCmd != null && overrideCmd.trim().isNotEmpty) return true;
    final present = await BundledLanguageServers.instance.binaryPathIfPresent(
      spec.id,
    );
    if (present != null) return true;
    // PATH 上已有命令也视为可用，不再下载——但这会起 which/登录 shell 探测，
    // 只在用户允许自动探测本机时才跑（默认关：不进设置页不扫本机）。
    if (settings.lspAutoDetectLocal) {
      final onPath = await service.isAvailable(spec, ensureBundled: false);
      if (onPath) return true;
    }

    final consent = service.packConsent(spec);
    if (consent == true) return true;
    if (consent == false) return false;
    if (!mounted) return false;

    final consentId = spec.id == 'html-via-ts' ? 'typescript' : spec.id;
    if (_promptingPackIds.contains(consentId)) return false;
    _promptingPackIds.add(consentId);
    try {
      final ok = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) {
          final colors = IdeColors.of(ctx);
          return AlertDialog(
            backgroundColor: colors.panel,
            title: Text('下载语言包？', style: TextStyle(color: colors.textPrimary)),
            content: Text(
              '检测到 ${spec.label} 尚未安装。\n'
              '下载后将保存到应用支持目录，用于代码诊断与跳转。\n'
              '不会修改你的项目文件（不写 jsconfig/tsconfig）。\n\n'
              '${spec.installHint}',
              style: TextStyle(color: colors.textMuted, fontSize: 13),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('暂不下载'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('下载'),
              ),
            ],
          );
        },
      );
      await service.setPackConsent(spec, ok == true);
      if (ok == true && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('正在下载 ${spec.label}…')));
        final path = await BundledLanguageServers.instance.ensureInstalled(
          consentId,
          force: false,
        );
        if (!mounted) return path != null;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              path != null
                  ? '${spec.label} 已就绪'
                  : (BundledLanguageServers.instance.lastErrorFor(consentId) ??
                        '下载失败'),
            ),
          ),
        );
        // 下载完成后立刻补跑本地 tsc（首次打开时语言包可能尚未就绪）。
        if (path != null) {
          final store = _diagnostics ?? DiagnosticsScope.maybeOf(context);
          final version = store?.contentVersionOf(widget.path) ?? _docVersion;
          _runLocalTscCheck(
            version: version <= 0 ? 1 : version,
            text: _controller.text,
          );
        }
        return path != null;
      }
      return false;
    } finally {
      _promptingPackIds.remove(consentId);
    }
  }

  Future<void> _syncLspDocument({required int version}) async {
    final root = _workspace?.rootPath;
    if (root == null) return;
    final settings = SettingsStore.instance;
    final spec = DefinitionService.instance.specForExtension(
      p.extension(widget.path).toLowerCase(),
    );
    if (spec == null) return;
    final overrideCmd = settings.languageServerCommand(spec.id);
    // 「不进设置页就不扫本机」：没显式配置命令、应用目录也没有按需下载的
    // 语言包、且用户没打开自动探测开关时，直接跳过——不启动 LSP、不跑
    // which/登录 shell/flutter 探测，也不往问题面板写启动失败诊断。
    final overrideTrimmed = (overrideCmd ?? '').trim();
    if (overrideTrimmed.isEmpty && !spec.autoInstall) {
      // 这类服务器只能靠本机已装的命令（dart / python / gopls / rust-analyzer…）。
      // 没在设置里指定命令、又没打开自动探测：直接跳过——不跑 which / 登录
      // shell / flutter 兜底，也不往问题面板写启动失败诊断。
      if (!settings.lspAutoDetectLocal) return;
    }
    // 首次打开：弹窗询问是否下载语言包（Zed 式按需，不预置进安装包）。
    final allowed = await _ensureLanguagePackConsent(spec);
    if (!mounted) return;
    if (!allowed) {
      final consent = DefinitionService.instance.packConsent(spec);
      if (consent == false) {
        final store = _diagnostics ?? DiagnosticsScope.maybeOf(context);
        store?.setForFileSource(
          path: widget.path,
          source: 'lsp:${spec.id}',
          diagnostics: [
            IdeDiagnostic(
              filePath: widget.path,
              startLine: 0,
              startChar: 0,
              endLine: 0,
              endChar: 1,
              severity: DiagnosticSeverity.info,
              message: '已跳过 ${spec.label} 语言包；可在设置中重新下载',
              source: 'lsp:${spec.id}',
            ),
          ],
          contentVersion: store.contentVersionOf(widget.path),
        );
      }
      return;
    }
    final client = await DefinitionService.instance.clientFor(
      rootPath: root,
      spec: spec,
      commandOverride: overrideCmd,
    );
    // E61：缓存本次安装的 client——pane dispose 时注销诊断回调
    // （共享 client 跨 pane 存活，不注销即闭包滞留 + 触碰已 dispose
    // 的控制器）。
    _lspClient = client;
    // E62：登记打开文件（跨 pane 的迟到推送过滤用）。
    CodeEditorPaneState._openEditorPaths.add(widget.path);
    if (client == null) {
      if (!mounted) return;
      final err = DefinitionService.instance.lastStartError;
      if (err != null && err.isNotEmpty) {
        // 写一条可见诊断，避免「装了但完全没反馈」。
        // 文案走 humanizeLspStartError：此前原样贴 `ProcessException: No such
        // file or directory ...`（打开任何 .dart 都出现，还占问题面板 ⚠1），
        // 用户既看不懂也不知道该做什么。severity 降为 info：环境缺失是提示
        // 而非代码问题，不该让状态栏出现"有警告"。
        // mounted 已守卫后同步取 scope：同一帧内安全，后续回调不再碰 context。
        final fallbackStore = _diagnostics ?? DiagnosticsScope.maybeOf(context);
        fallbackStore?.setForFileSource(
          path: widget.path,
          source: 'lsp:${spec.id}',
          diagnostics: [
            IdeDiagnostic(
              filePath: widget.path,
              startLine: 0,
              startChar: 0,
              endLine: 0,
              endChar: 1,
              severity: DiagnosticSeverity.info,
              message: humanizeLspStartError(command: spec.command, raw: err),
              source: 'lsp:${spec.id}',
            ),
          ],
          contentVersion: fallbackStore.contentVersionOf(widget.path),
        );
      }
      return;
    }
    if (!mounted) return;
    // E4：钉住本文件诊断（mounted 守卫后同帧取 scope，与下方 fallbackStore
    // 同口径）——打开中的文件不再被 256 上限 FIFO 静默逐出（LSP 只在文档
    // 变更时重推，被逐出的文件诊断从问题面板消失且不恢复）。
    (_diagnostics ?? DiagnosticsScope.maybeOf(context))?.pinFile(widget.path);
    final lspLang = spec.languageIds.contains(_language.id)
        ? _language.id
        : (spec.languageIds.isNotEmpty ? spec.languageIds.first : _language.id);
    // F1：回调按 pane 缓存单例（同一 pane 重复 _syncLspDocument 时以同一
    // 身份重复入集合=幂等），dispose 凭身份摘除自己，不再连带清掉共享
    // client 上其它 pane 的回调（此前单槽互覆+互清，多开同类型文件时
    // 诊断静默停刷）。
    _lspDiagHandler ??= (path, diagnostics) {
      final store = _diagnostics;
      if (store == null) return;
      // E62：已关闭文件的迟到推送丢弃——pane 卸载已 clearFile，但注册
      // 在共享 client 上的回调对"任何 path"都会写 store（server 在
      // didClose 后推送的残留/连带诊断），已关闭文件的条目会被复活进
      // 问题面板。非当前文件仅在其仍被某 pane 打开时才写入。
      if (path != widget.path &&
          !CodeEditorPaneState._openEditorPaths.contains(path)) {
        return;
      }
      // 当前文件：用回调注册时的文档版本写入，迟到包（旧版本回包）由
      // store 侧丢弃，不再按到达时版本覆盖新编辑后的诊断。
      // 非当前文件（同 server 多文件）：到达时版本即最新，无需快照。
      final versionNow = path == widget.path
          ? _syncLspVersion
          : store.contentVersionOf(path);
      final clamped = diagnostics
          .map(
            (d) => _clampDiagnostic(
              d,
              path == widget.path ? _controller.text : null,
            ),
          )
          .toList(growable: false);
      store.setForFileSource(
        path: path,
        source: 'lsp:${spec.id}',
        diagnostics: clamped,
        contentVersion: versionNow,
      );
    };
    client.ensureDiagnosticsHandler(_lspDiagHandler!);
    // 同步最新文本；若上面安装较慢，用当前文档版本。
    // mounted 已守卫后同步取值，同一帧内不再跨 async gap。
    // 快照本次同步版本：诊断回调按此版本写入，迟到包由 store 丢弃。
    final latestStore = _diagnostics ?? DiagnosticsScope.maybeOf(context);
    final latestVersion = latestStore?.contentVersionOf(widget.path) ?? version;
    _syncLspVersion = latestVersion <= 0 ? 1 : latestVersion;
    client.didChangeIncremental(
      widget.path,
      _controller.text,
      version: latestVersion <= 0 ? 1 : latestVersion,
      languageId: lspLang,
    );
  }

  IdeDiagnostic _clampDiagnostic(IdeDiagnostic d, String? text) {
    if (text == null || text.isEmpty) return d;
    final lines = text.split('\n');
    final maxLine = (lines.length - 1).clamp(0, 1 << 30);
    final startLine = d.startLine.clamp(0, maxLine);
    final endLine = d.endLine.clamp(0, maxLine);
    final startChar = d.startChar.clamp(0, lines[startLine].length);
    final endChar = d.endChar.clamp(0, lines[endLine].length);
    if (startLine == d.startLine &&
        endLine == d.endLine &&
        startChar == d.startChar &&
        endChar == d.endChar) {
      return d;
    }
    return d.copyWith(
      startLine: startLine,
      startChar: startChar,
      endLine: endLine,
      endChar: endChar,
    );
  }

  // ——— 快速修复（LSP codeAction → WorkspaceEdit 直接应用）———

  /// 快速修复入口（右键菜单 / Cmd/Ctrl+.）：取光标处诊断作为上下文请求
  /// codeAction，弹候选菜单，选中后经编辑器编辑入口应用首条 TextEdit
  /// （可撤销/记账，与手改同路径）。无语言服务/无候选/失败都走一次性
  /// 提示条，不打断编辑流。
  Future<void> showQuickFixMenuAt(Offset? globalPosition) async {
    if (widget.readOnly) return;
    final workspace = _workspace ?? WorkspaceScope.maybeOf(context);
    final root = workspace?.rootPath;
    if (root == null) {
      _showQuickFixHint('请先打开项目');
      return;
    }
    final spec = DefinitionService.instance.specForExtension(
      p.extension(widget.path).toLowerCase(),
    );
    if (spec == null) {
      _showQuickFixHint('当前文件类型无语言服务');
      return;
    }
    final lines = _controller.codeLines;
    if (lines.isEmpty) return;
    final sel = _controller.selection;
    final line = sel.extentIndex.clamp(0, lines.length - 1);
    final character = sel.extentOffset.clamp(0, lines[line].text.length);
    // 光标所在行的诊断作为 codeAction context（server 按诊断找候选修复）。
    final lspDiags = <Map<String, dynamic>>[];
    for (final d in _fileDiagnostics()) {
      if (d.startLine <= line && d.endLine >= line) {
        lspDiags.add(_toLspDiagnosticMap(d));
      }
    }
    final settings = SettingsStore.instance;
    final overrideCmd = settings.languageServerCommand(spec.id);
    final client = await DefinitionService.instance.clientFor(
      rootPath: root,
      spec: spec,
      commandOverride: overrideCmd,
    );
    if (!mounted) return;
    if (client == null) {
      _showQuickFixHint(DefinitionService.instance.lastStartError ?? '语言服务未启动');
      return;
    }
    List<LspQuickFix> fixes;
    try {
      final raw = await client.codeAction(
        filePath: widget.path,
        startLine: line,
        endLine: line,
        startChar: character,
        endChar: character,
        diagnostics: lspDiags,
      );
      fixes = raw
          .map(LspQuickFix.fromCodeAction)
          .whereType<LspQuickFix>()
          .toList(growable: false);
    } catch (_) {
      fixes = const [];
    }
    if (!mounted) return;
    if (fixes.isEmpty) {
      _showQuickFixHint('无可用快速修复');
      return;
    }
    // 上限 12：server 一次回几十条时菜单不致溢出。
    if (fixes.length > 12) fixes = fixes.sublist(0, 12);
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final colors = IdeColors.of(context);
    final anchor = globalPosition ?? overlay.size.center(Offset.zero);
    final chosen = await showMenu<int>(
      context: context,
      position: RelativeRect.fromLTRB(
        anchor.dx,
        anchor.dy,
        overlay.size.width - anchor.dx,
        overlay.size.height - anchor.dy,
      ),
      color: colors.panelElevated,
      items: [
        for (var i = 0; i < fixes.length; i++)
          PopupMenuItem<int>(
            value: i,
            child: Row(
              children: [
                Icon(Icons.build_rounded, size: 15, color: colors.accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    fixes[i].title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, color: colors.textPrimary),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
    if (chosen == null || !mounted) return;
    _applyQuickFix(fixes[chosen]);
  }

  /// 应用快速修复：选区设为 TextEdit range 后经 replaceSelection 写入
  /// （可撤销、触发 dirty/记账，与手改同路径）。越界坐标钳制防恶意/
  /// 过期 server 数据崩溃。
  void _applyQuickFix(LspQuickFix fix) {
    final lines = _controller.codeLines;
    if (lines.isEmpty) return;
    final maxLine = lines.length - 1;
    final startLine = fix.line.clamp(0, maxLine);
    final endLine = fix.endLine.clamp(0, maxLine);
    final startChar = fix.character.clamp(0, lines[startLine].text.length);
    final endChar = fix.endCharacter.clamp(0, lines[endLine].text.length);
    final range = CodeLineSelection(
      baseIndex: startLine,
      baseOffset: startChar,
      extentIndex: endLine,
      extentOffset: endChar,
    );
    _dismissInlineSuggestion();
    _controller.replaceSelection(fix.newText, range);
    _focusNode.requestFocus();
  }

  /// IdeDiagnostic → LSP diagnostic wire 格式（codeAction context）。
  /// severity 映射按 LSP 规范：1=Error 2=Warning 3=Info 4=Hint。
  static Map<String, dynamic> _toLspDiagnosticMap(IdeDiagnostic d) {
    return <String, dynamic>{
      'range': <String, dynamic>{
        'start': <String, int>{'line': d.startLine, 'character': d.startChar},
        'end': <String, int>{'line': d.endLine, 'character': d.endChar},
      },
      'message': d.message,
      'severity': switch (d.severity) {
        DiagnosticSeverity.error => 1,
        DiagnosticSeverity.warning => 2,
        DiagnosticSeverity.info => 3,
        DiagnosticSeverity.hint => 4,
      },
      'source': d.source,
    };
  }

  /// 快速修复一次性提示（复用 _gotoHint 的 2s 自动清除口径）。
  void _showQuickFixHint(String message) {
    if (!mounted) return;
    editorSetState(() => _gotoHint = message);
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (!mounted) return;
      if (_gotoHint == message) editorSetState(() => _gotoHint = null);
    });
  }

  /// 签名提示。[auto] = 编辑后 350ms 的自动触发：此时语言服务缺失属
  /// 「常态」而非用户动作的结果，一律静默（此前把 `ProcessException: … /
  /// Command: dart language-server …` 原样钉在编辑器顶部常驻，打开任何
  /// .dart 文件就出现，属显示异常），只有用户主动点「签名」才给可见文案。
  Future<void> _requestSignatureHelp({bool auto = false}) async {
    void fail(String message) {
      final text = auto ? null : message;
      editorSetState(() => _signatureHint = text);
    }

    final workspace = _workspace ?? WorkspaceScope.maybeOf(context);
    final root = workspace?.rootPath;
    if (root == null) {
      fail('请先打开项目');
      return;
    }
    final selection = _controller.selection;
    // R4-A6 空文件守卫：空文档 codeLines 为空时 length-1==-1，
    // clamp(0,-1) 抛 RangeError。此前空文件点签名即崩。
    if (_controller.codeLines.isEmpty) {
      fail('空文件无签名');
      return;
    }
    final line = selection.extentIndex.clamp(
      0,
      _controller.codeLines.length - 1,
    );
    final lineText = _controller.codeLines[line].text;
    final character = selection.extentOffset.clamp(0, lineText.length);
    final spec = DefinitionService.instance.specForExtension(
      p.extension(widget.path).toLowerCase(),
    );
    if (spec == null) {
      fail('当前文件类型无语言服务');
      return;
    }
    if (!auto) editorSetState(() => _signatureHint = '请求签名中…');
    try {
      final client = await DefinitionService.instance.clientFor(
        rootPath: root,
        spec: spec,
      );
      if (client == null) {
        if (!mounted) return;
        fail(
          humanizeLspStartError(
            command: spec.command,
            raw: DefinitionService.instance.lastStartError,
          ),
        );
        return;
      }
      final help = await client.signatureHelp(
        filePath: widget.path,
        line: line,
        character: character,
      );
      if (!mounted) return;
      final signatures = (help?['signatures'] as List?) ?? const [];
      final active = (help?['activeSignature'] as num?)?.toInt() ?? 0;
      final item = active >= 0 && active < signatures.length
          ? signatures[active] as Map
          : null;
      final label = '${item?['label'] ?? ''}'.trim();
      if (label.isEmpty) {
        fail('无可用签名');
      } else {
        editorSetState(() => _signatureHint = label);
      }
    } catch (e) {
      if (!mounted) return;
      AppLogger.instance.warn('editor', '签名请求失败：$e');
      fail('签名请求失败：$e');
    }
  }
}
