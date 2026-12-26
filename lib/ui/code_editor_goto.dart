part of 'code_editor.dart';

/// goto 定义跳转：修饰键状态、目标符号选取、span 下划线装饰、
/// LSP/内置索引跳转执行与 reveal。
extension CodeEditorGoto on CodeEditorPaneState {
  /// 主焦点是否落在文本输入控件内（聊天输入框/设置项/命令面板/查找输入
  /// 自身等）——Cmd/Ctrl+F 等搜索快捷键此时不抢占，避免抢走用户正在
  /// 输入的焦点。判定：沿 primaryFocus 的祖先 widget 链找 EditableText
  /// （编辑器的焦点节点不在任何 EditableText 祖先链上，故编辑器聚焦/
  /// 无焦点两种态都不误判）。
  bool get _primaryFocusInTextField {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null) return false;
    return context.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool get _gotoModifierPressed {
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    return pressed.contains(LogicalKeyboardKey.control) ||
        pressed.contains(LogicalKeyboardKey.controlLeft) ||
        pressed.contains(LogicalKeyboardKey.controlRight) ||
        pressed.contains(LogicalKeyboardKey.meta) ||
        pressed.contains(LogicalKeyboardKey.metaLeft) ||
        pressed.contains(LogicalKeyboardKey.metaRight);
  }

  bool _onHardwareKey(KeyEvent event) {
    // H15：Alt 修饰键跟踪放在焦点守卫之前——Alt+Click 需要在点击前
    // 感知 Alt 已按住（编辑器未聚焦时首次点击先聚焦，后续 Alt+Click 加光标）。
    // T-KEYDIAG：Alt 态变化不再在裸键分发通道里同步 setState——此前
    // 每次 Alt/Cmd 按下都在 HardwareKeyboard 全局 handler 内同步重建整个
    // 编辑器子树：正是"顶部编辑不停地亮 + Cmd+A/Cmd+C/Cmd+V 不生效"的
    // 可疑根因（Cmd 按下即触发重建，紧随的 A/C/V 文本动作落在重建中途
    // 的编辑器状态上被丢弃）。改为帧末提交，裸键分发路径零副作用。
    final altDown = _altModifierPressed;
    if (altDown != _altDown) {
      _pendingAltDown = altDown;
      _scheduleModifierCommit();
    }
    // 2026-12-04：查找/替换快捷键显式接线——Cmd/Ctrl+F 唤起查找条，
    // 再加 Alt 直接进替换态；Esc 关条由查找条自身消费（焦点可能在查找
    // 输入框内，编辑器的 Esc 快捷键够不着）。re_editor 的 Shortcuts 虽
    // 自带同款绑定，经本全局通道显式抢占保证本 pane 焦点在编辑器内时
    // 必达，且与 ghost Tab/Esc 同口径无双触发（返回 true 即阻止其再派发）。
    //
    // 位置调整：从焦点守卫之后移到守卫之前——此前 `!_focusNode.hasFocus`
    // 直接放行，用户从文件树点开文件（编辑器未获焦）后按 Cmd+F 毫无反应
    // （"快捷键弹不出"）。放行文本输入焦点（聊天输入/设置/命令面板/查找
    // 输入自身）之外的 Cmd+F：经 _primaryFocusInTextField 判定，避免抢
    // 其他控件的输入焦点。
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyF &&
        // Shift+F 归侧栏全局搜索面板（shell 层 Cmd/Ctrl+Shift+F），
        // 本通道不抢，避免一次按键双重触发（既开查找条又切侧栏）。
        !HardwareKeyboard.instance.isShiftPressed &&
        (HardwareKeyboard.instance.isMetaPressed ||
            HardwareKeyboard.instance.isControlPressed)) {
      if (_primaryFocusInTextField) return false;
      final withReplace = HardwareKeyboard.instance.isAltPressed;
      if (withReplace) {
        _findController.replaceMode();
      } else {
        _findController.findMode();
      }
      AppLogger.instance.info(
        'editor.key',
        '${withReplace ? '替换' : '查找'}快捷键唤起查找条（${widget.path}）',
      );
      return true;
    }
    // E2：全局键焦点守卫——ghost 建议在挂但焦点在别的输入框/对话框时，
    // 本 pane 不得抢占按键（Tab 会被当"接受建议"误写文件、Esc 会抢占
    // 对话框关闭）。失焦时直接放行，goto 修饰键 UI 同样不再维护。
    if (!_focusNode.hasFocus) return false;
    // H15：多光标键处理（优先于 ghost 与 goto——多光标激活期间输入/
    // 删除/Esc/Cmd+D 走逐光标路径）。
    if (_handleMultiCursorKey(event)) {
      // T-KEYDIAG：多光标消费按键留痕（含修饰组合键是否被放行）。
      AppLogger.instance.info(
        'editor.key',
        '多光标消费：${event.logicalKey.keyLabel}'
            '（meta=${HardwareKeyboard.instance.isMetaPressed}'
            ' ctrl=${HardwareKeyboard.instance.isControlPressed}）',
      );
      return true;
    }
    // F8 / Shift+F8：当前文件下一个/上一个问题跳转（VS Code 同款键位，
    // 到头尾回环）。优先于 ghost 键位块——有建议在挂时 F8 同样直达。
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.f8) {
      _jumpToNextDiagnostic(backward: HardwareKeyboard.instance.isShiftPressed);
      return true;
    }
    // Cmd/Ctrl+. ：快速修复（LSP codeAction，VS Code 同款键位）。
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.period &&
        (HardwareKeyboard.instance.isMetaPressed ||
            HardwareKeyboard.instance.isControlPressed)) {
      // ignore: discarded_futures
      showQuickFixMenuAt(_lastGlobalPointer);
      return true;
    }
    // T38：ghost-text 键位优先于既有 goto 修饰键逻辑——Tab 接受、Esc 拒绝。
    // 走 HardwareKeyboard 全局 handler 而非 Shortcuts：re_editor 的
    // CodeShortcutIndentIntent 已占用 Tab，焦点在编辑器内时外层 Shortcuts
    // 收不到；Esc 同理被 CodeShortcutEscIntent 占。全局键只在本 pane
    // 持有 ghost 建议时抢占，且仅 keyDown 消费一次，不影响其他 pane。
    if (_inlineSuggestion != null && _inlineSuggestion!.isNotEmpty) {
      if (event is KeyDownEvent) {
        if (event.logicalKey == LogicalKeyboardKey.tab) {
          AppLogger.instance.info('editor.key', 'ghost Tab 接受建议');
          _acceptInlineSuggestion();
          return true;
        }
        // 部分接受（Copilot 口径）：Ctrl+Right 接受下一个词、Ctrl+Down
        // 接受到行尾；剩余建议续挂 ghost。仅在建议在挂时抢占，无建议
        // 时放行给编辑器/系统默认绑定。
        if (HardwareKeyboard.instance.isControlPressed) {
          if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
            AppLogger.instance.info('editor.key', 'ghost Ctrl+Right 部分接受（词）');
            _acceptInlineSuggestionPartial(byLine: false);
            return true;
          }
          if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
            AppLogger.instance.info('editor.key', 'ghost Ctrl+Down 部分接受（行）');
            _acceptInlineSuggestionPartial(byLine: true);
            return true;
          }
        }
        if (event.logicalKey == LogicalKeyboardKey.escape) {
          AppLogger.instance.info('editor.key', 'ghost Esc 丢弃建议');
          _dismissInlineSuggestion();
          return true;
        }
      }
      // 其他任意键（含方向键/回车/退格）先行取消建议，避免陈旧 ghost
      // 挂在改动后的光标处误导用户。
      if (event is KeyDownEvent) {
        _dismissInlineSuggestion();
      }
    }
    final pressed = _gotoModifierPressed;
    if (pressed != _gotoModifier) {
      // T-KEYDIAG：同 Alt 口径——修饰键跳变不再在裸键分发通道同步重建，
      // 帧末提交（_flushModifierCommit）。持续按住期间的 _updateGoto...
      // （else if 分支）只读写 span 数据不触发 build，保持原行为。
      _pendingGotoModifier = pressed;
      _scheduleModifierCommit();
    } else if (pressed) {
      _updateGotoTargetFromSelection();
    }
    return false;
  }

  /// T-KEYDIAG：修饰键状态帧末提交（Alt 跟踪 + goto 修饰键跳变）——
  /// 裸 HardwareKeyboard handler 内零 setState，Cmd+A/C/V 等平台文本
  /// 动作不再与编辑器重建竞争。帧末一次性 flush，多次跳变合并为一次。
  /// 在途态字段声明在 CodeEditorPaneState（扩展不能声明实例字段）。
  void _scheduleModifierCommit() {
    if (_modifierCommitScheduled) return;
    _modifierCommitScheduled = true;
    WidgetsBinding.instance.endOfFrame.then((_) {
      _modifierCommitScheduled = false;
      if (!mounted) return;
      _flushModifierCommit();
    });
  }

  void _flushModifierCommit() {
    final alt = _pendingAltDown;
    final goto = _pendingGotoModifier;
    _pendingAltDown = null;
    _pendingGotoModifier = null;
    if (alt == null && goto == null) return;
    editorSetState(() {
      if (alt != null) _altDown = alt;
      if (goto != null) {
        _gotoModifier = goto;
        if (goto) {
          _updateGotoTargetFromSelection();
        } else {
          _gotoLine = null;
          _gotoStart = null;
          _gotoEnd = null;
          _gotoHint = null;
        }
      }
    });
    // T-KEYDIAG：修饰键跳变留痕（定位" Editor 不停重建"类问题时可核对）。
    AppLogger.instance.info(
      'editor.key',
      '修饰键跳变帧末提交：alt=$alt goto=$goto（${widget.path}）',
    );
  }

  void _updateGotoTargetFromSelection() {
    final selection = _controller.selection;
    _setGotoTarget(selection.extentIndex, selection.extentOffset);
  }

  void _setGotoTarget(int line, int offset) {
    if (line < 0 || line >= _controller.codeLines.length) {
      if (_gotoLine != null) {
        editorSetState(() {
          _gotoLine = null;
          _gotoStart = null;
          _gotoEnd = null;
        });
      }
      return;
    }
    final text = _controller.codeLines[line].text;
    if (text.isEmpty) {
      if (_gotoLine != null) {
        editorSetState(() {
          _gotoLine = null;
          _gotoStart = null;
          _gotoEnd = null;
        });
      }
      return;
    }
    final clamped = offset.clamp(0, text.length);
    final pattern = RegExp(r'[A-Za-z_\$][A-Za-z0-9_\$]*');
    Match? hit;
    for (final m in pattern.allMatches(text)) {
      if (clamped >= m.start && clamped <= m.end) {
        hit = m;
        break;
      }
    }
    if (hit == null) {
      final left = (clamped - 1).clamp(0, text.length);
      for (final m in pattern.allMatches(text)) {
        if (left >= m.start && left < m.end) {
          hit = m;
          break;
        }
      }
    }
    if (hit == null) {
      if (_gotoLine != null) {
        editorSetState(() {
          _gotoLine = null;
          _gotoStart = null;
          _gotoEnd = null;
        });
      }
      return;
    }
    if (_gotoLine == line && _gotoStart == hit.start && _gotoEnd == hit.end) {
      return;
    }
    editorSetState(() {
      _gotoLine = line;
      _gotoStart = hit!.start;
      _gotoEnd = hit.end;
    });
  }

  TextSpan _gotoSpanBuilder({
    required BuildContext context,
    required int index,
    required CodeLine codeLine,
    required TextSpan textSpan,
    required TextStyle style,
  }) {
    // markdown 源码：语法高亮交给逐行词法（标题层级/行内代码底纹/链接下划线），
    // 并在其结果上继续做「可跳转符号」下划线装饰。
    final markdownSpan = isMarkdownLanguage(_language.id)
        ? _mdLineSpanFor(
            context: context,
            index: index,
            codeLine: codeLine,
            style: style,
            fallback: textSpan,
          )
        : null;
    final sourceSpan = markdownSpan ?? textSpan;
    // 只给「当前可跳转符号」加下划线，不是全文标识符。
    if (!_gotoModifier ||
        _gotoLine != index ||
        _gotoStart == null ||
        _gotoEnd == null) {
      return sourceSpan;
    }
    final start = _gotoStart!;
    final end = _gotoEnd!;
    final accent = IdeColors.of(context).accent;

    InlineSpan decorate(InlineSpan node, int base) {
      if (node is! TextSpan) return node;
      if (node.children != null && node.children!.isNotEmpty) {
        var cursor = base;
        final kids = <InlineSpan>[];
        for (final child in node.children!) {
          final len = _spanLength(child);
          kids.add(decorate(child, cursor));
          cursor += len;
        }
        return TextSpan(style: node.style, children: kids);
      }
      final text = node.text ?? '';
      if (text.isEmpty) return node;
      final nodeStart = base;
      final nodeEnd = base + text.length;
      if (end <= nodeStart || start >= nodeEnd) {
        return TextSpan(text: text, style: node.style ?? style);
      }
      final localStart = (start - nodeStart).clamp(0, text.length);
      final localEnd = (end - nodeStart).clamp(0, text.length);
      if (localStart >= localEnd) {
        return TextSpan(text: text, style: node.style ?? style);
      }
      final children = <InlineSpan>[];
      if (localStart > 0) {
        children.add(
          TextSpan(
            text: text.substring(0, localStart),
            style: node.style ?? style,
          ),
        );
      }
      children.add(
        TextSpan(
          text: text.substring(localStart, localEnd),
          style: (node.style ?? style).copyWith(
            decoration: TextDecoration.underline,
            decorationColor: accent,
            color: accent,
          ),
        ),
      );
      if (localEnd < text.length) {
        children.add(
          TextSpan(text: text.substring(localEnd), style: node.style ?? style),
        );
      }
      return TextSpan(style: node.style, children: children);
    }

    final painted = decorate(sourceSpan, 0);
    return painted is TextSpan ? painted : TextSpan(children: [painted]);
  }

  int _spanLength(InlineSpan span) {
    if (span is! TextSpan) return 0;
    if (span.text != null) return span.text!.length;
    var n = 0;
    for (final c in span.children ?? const <InlineSpan>[]) {
      n += _spanLength(c);
    }
    return n;
  }

  Future<void> jumpToDefinitionAtCursor({int? line, int? character}) async {
    final workspace = WorkspaceScope.maybeOf(context);
    final root = workspace?.rootPath;
    if (root == null) {
      editorSetState(() => _gotoHint = '请先打开项目');
      return;
    }
    if (_controller.codeLines.isEmpty) {
      editorSetState(() => _gotoHint = '空文件无法跳转');
      return;
    }

    final selection = _controller.selection;
    final maxLine = _controller.codeLines.length - 1;
    final useLine = (line ?? _gotoLine ?? selection.extentIndex).clamp(
      0,
      maxLine,
    );
    final lineText = _controller.codeLines[useLine].text;
    final useChar =
        (character ??
                ((_gotoStart != null && _gotoEnd != null)
                    ? ((_gotoStart! + _gotoEnd!) ~/ 2)
                    : selection.extentOffset))
            .clamp(0, lineText.length);
    final symbol =
        (_gotoStart != null &&
            _gotoEnd != null &&
            _gotoLine == useLine &&
            _gotoStart! < lineText.length &&
            _gotoEnd! <= lineText.length)
        ? lineText.substring(_gotoStart!, _gotoEnd!)
        : BuiltinDefinition.identifierAt(lineText, useChar);
    if (symbol == null || symbol.isEmpty) {
      editorSetState(() => _gotoHint = '未选中可跳转符号');
      return;
    }

    editorSetState(() => _gotoHint = '查找中…');
    try {
      // 点在定义本体 → 反向引用；否则 → 跳定义
      final onDefinition =
          SymbolIndex.instance.definitionAt(
            filePath: widget.path,
            name: symbol,
            line: useLine,
          ) !=
          null;
      if (onDefinition) {
        final refs = SymbolIndex.instance.findReferences(
          name: symbol,
          currentPath: widget.path,
          currentLine: useLine,
        );
        if (!mounted) return;
        if (refs.isEmpty) {
          editorSetState(() => _gotoHint = '「$symbol」暂无引用');
          return;
        }
        if (refs.length == 1) {
          await _gotoLocation(workspace, refs.first, label: '引用');
          return;
        }
        final chosen = await showDialog<LspLocation>(
          context: context,
          builder: (ctx) {
            final colors = IdeColors.of(ctx);
            final rootPath = root;
            return AlertDialog(
              backgroundColor: colors.panel,
              title: Text(
                '「$symbol」的引用（${refs.length}）',
                style: TextStyle(color: colors.textPrimary, fontSize: 15),
              ),
              content: SizedBox(
                width: 420,
                height: 320,
                child: ListView.separated(
                  itemCount: refs.length,
                  separatorBuilder: (_, _) =>
                      Divider(height: 1, color: colors.border),
                  itemBuilder: (context, i) {
                    final r = refs[i];
                    final rel = p.isWithin(rootPath, r.filePath)
                        ? p.relative(r.filePath, from: rootPath)
                        : r.filePath;
                    return ListTile(
                      dense: true,
                      title: Text(
                        rel,
                        style: TextStyle(
                          color: colors.textPrimary,
                          fontSize: 12.5,
                          fontFamily: 'Menlo',
                        ),
                      ),
                      subtitle: Text(
                        'L${r.line + 1}:${r.character + 1}',
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 11,
                          fontFamily: 'Menlo',
                        ),
                      ),
                      onTap: () => Navigator.of(ctx).pop(r),
                    );
                  },
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('取消'),
                ),
              ],
            );
          },
        );
        if (!mounted || chosen == null) {
          editorSetState(() => _gotoHint = null);
          return;
        }
        await _gotoLocation(workspace, chosen, label: '引用');
        return;
      }

      LspLocation? loc;
      String via = '内置';

      // 1) 优先 LSP（设置里可配命令路径）
      final settings = SettingsStore.instance;
      final spec = DefinitionService.instance.specForExtension(
        p.extension(widget.path).toLowerCase(),
      );
      if (spec != null) {
        final diagnosticsVersion = DiagnosticsScope.maybeOf(
          context,
        )?.contentVersionOf(widget.path);
        final overrideCmd = settings.languageServerCommand(spec.id);
        final client = await DefinitionService.instance.clientFor(
          rootPath: root,
          spec: spec,
          commandOverride: overrideCmd,
        );
        if (!mounted) return;
        if (client != null) {
          final lspLang = spec.languageIds.contains(_language.id)
              ? _language.id
              : (spec.languageIds.isNotEmpty
                    ? spec.languageIds.first
                    : _language.id);
          client.didChangeIncremental(
            widget.path,
            _controller.text,
            version:
                diagnosticsVersion ??
                _diagnostics?.contentVersionOf(widget.path) ??
                1,
            languageId: lspLang,
          );
          final locations = await client.definition(
            filePath: widget.path,
            line: useLine,
            character: useChar,
          );
          if (locations.isNotEmpty) {
            loc = locations.first;
            via = spec.label;
          }
        }
      }

      // 2) 无 LSP / LSP 无结果 → 内置同文件 + 工作区粗搜
      loc ??= await BuiltinDefinition.find(
        rootPath: root,
        currentPath: widget.path,
        currentSource: _controller.text,
        symbol: symbol,
        currentLine: useLine,
        currentCharacter: useChar,
      );

      if (!mounted) return;
      if (loc == null) {
        final hint = spec == null
            ? '未找到「$symbol」定义（内置搜索）'
            : '未找到「$symbol」定义。可在设置 → 语言服务器 配置 ${spec.label}';
        editorSetState(() => _gotoHint = hint);
        return;
      }

      final sourceLabel = via == '内置'
          ? (SymbolIndex.instance.symbolCount > 0 ? '内置索引' : '内置规则')
          : via;
      await _gotoLocation(workspace, loc, label: sourceLabel);
    } catch (e) {
      if (!mounted) return;
      // LSP 失败时再试内置，避免直接崩
      try {
        final fallback = await BuiltinDefinition.find(
          rootPath: root,
          currentPath: widget.path,
          currentSource: _controller.text,
          symbol: symbol,
          currentLine: useLine,
          currentCharacter: useChar,
        );
        if (!mounted) return;
        if (fallback != null) {
          await _gotoLocation(workspace, fallback, label: '内置索引');
          return;
        }
      } catch (_) {}
      if (!mounted) return;
      editorSetState(() => _gotoHint = '跳转失败：$e');
    }
  }

  Future<void> _gotoLocation(
    WorkspaceController? workspace,
    LspLocation loc, {
    required String label,
  }) async {
    editorSetState(() => _gotoHint = '已跳转（$label）');
    workspace?.openFile(loc.filePath);
    workspace?.revealPosition(loc.filePath, loc.line, loc.character);
    if (loc.filePath == widget.path) {
      await _applyRevealIfAny();
    }
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (!mounted) return;
      if (_gotoHint?.startsWith('已跳转') == true) {
        editorSetState(() => _gotoHint = null);
      }
    });
  }

  Future<void> _applyRevealIfAny() async {
    final workspace = WorkspaceScope.maybeOf(context);
    if (workspace == null) return;
    final target = workspace.consumeReveal(widget.path);
    if (target == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_controller.codeLines.isEmpty) return;
      final maxLine = _controller.codeLines.length - 1;
      final line = target.line.clamp(0, maxLine);
      final text = _controller.codeLines[line].text;
      final offset = target.character.clamp(0, text.length);
      _controller.selection = CodeLineSelection.collapsed(
        index: line,
        offset: offset,
      );
      _controller.makeCursorCenterIfInvisible();
      _focusNode.requestFocus();
    });
  }

  /// F8 / Shift+F8：当前文件下一个/上一个问题跳转（按行·列排序，到头尾
  /// 回环）。与问题面板点击跳转同口径：折叠光标 + 居中滚动 + 聚焦。
  /// 无诊断时给一次性提示条（_gotoHint 既有 2s 自动清除机制）。
  void _jumpToNextDiagnostic({required bool backward}) {
    final diags = _fileDiagnostics();
    if (diags.isEmpty) {
      editorSetState(() => _gotoHint = '当前文件暂无诊断问题');
      Future<void>.delayed(const Duration(seconds: 2), () {
        if (!mounted) return;
        if (_gotoHint == '当前文件暂无诊断问题') {
          editorSetState(() => _gotoHint = null);
        }
      });
      return;
    }
    // 位置序（行→列，同级 severity 在前）：store 聚合序是 severity 优先，
    // 导航须按文档位置走，这里重排。
    final ordered = List<IdeDiagnostic>.of(diags)
      ..sort((a, b) {
        final byLine = a.startLine.compareTo(b.startLine);
        if (byLine != 0) return byLine;
        final byChar = a.startChar.compareTo(b.startChar);
        if (byChar != 0) return byChar;
        return _diagSeverityRank(
          a.severity,
        ).compareTo(_diagSeverityRank(b.severity));
      });
    final sel = _controller.selection;
    final curLine = sel.extentIndex;
    final curCol = sel.extentOffset;
    IdeDiagnostic? target;
    if (!backward) {
      for (final d in ordered) {
        if (d.startLine > curLine ||
            (d.startLine == curLine && d.startChar > curCol)) {
          target = d;
          break;
        }
      }
      target ??= ordered.first; // 回环。
    } else {
      for (final d in ordered.reversed) {
        if (d.startLine < curLine ||
            (d.startLine == curLine && d.startChar < curCol)) {
          target = d;
          break;
        }
      }
      target ??= ordered.last;
    }
    _dismissInlineSuggestion();
    final lines = _controller.codeLines;
    if (lines.isEmpty) return;
    final line = target.startLine.clamp(0, lines.length - 1);
    final offset = target.startChar.clamp(0, lines[line].text.length);
    _controller.selection = CodeLineSelection.collapsed(
      index: line,
      offset: offset,
    );
    _controller.makeCursorCenterIfInvisible();
    _focusNode.requestFocus();
  }

  static int _diagSeverityRank(DiagnosticSeverity s) {
    switch (s) {
      case DiagnosticSeverity.error:
        return 0;
      case DiagnosticSeverity.warning:
        return 1;
      case DiagnosticSeverity.info:
        return 2;
      case DiagnosticSeverity.hint:
        return 3;
    }
  }
}
