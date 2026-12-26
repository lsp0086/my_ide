part of 'workspace_controller.dart';

/// 标签页域：激活/跳转/关闭、页面标签与脏态管理。
extension WorkspaceControllerTabs on WorkspaceController {
  void activateTab(String path) {
    if (!_tabs.any((tab) => tab.path == path)) return;
    _activePath = path;
    _selectedPath = path;
    notifyWorkspaceChanged();
    scheduleSessionPersist();
  }

  /// ⌃Tab / ⌃⇧Tab：按标签栏顺序循环切换（delta=+1 下一个 / -1 上一个）。
  ///
  /// 与 [activateTab] 同一副作用（激活 + 选中 + 会话持久化）；单标签或未打开
  /// 任何标签时不动。多标签编辑必须能纯键盘切换——Trae / VS Code / Codex
  /// 都有，此前只能点鼠标。
  void activateNextTab(int delta) {
    if (_tabs.length < 2 || delta == 0) return;
    final cur = _tabs.indexWhere((tab) => tab.path == _activePath);
    final base = cur < 0 ? 0 : cur;
    final next = (base + delta) % _tabs.length;
    final path = _tabs[next < 0 ? next + _tabs.length : next].path;
    activateTab(path);
  }

  /// ⌘1…⌘9：激活标签栏第 N 个（1 起）；9 是"最后一个"（VS Code / Trae 口径）。
  ///
  /// 序号越界（标签数不足）时不动，避免误跳；单标签/无标签同样不动。
  void activateTabAt(int oneBased) {
    if (_tabs.isEmpty || oneBased < 1) return;
    final index = (oneBased >= 9 ? _tabs.length : oneBased) - 1;
    if (index < 0 || index >= _tabs.length) return;
    final path = _tabs[index].path;
    if (path == _activePath) return;
    activateTab(path);
  }

  /// 一次性取出跳转目标，避免行列分两次取时的竞态。
  RevealTarget? consumeReveal(String path) {
    if (_pendingRevealPath != path) return null;
    final line = _pendingRevealLine;
    final character = _pendingRevealColumn;
    _pendingRevealPath = null;
    _pendingRevealLine = null;
    _pendingRevealColumn = null;
    if (line == null) return null;
    return RevealTarget(line: line, character: character ?? 0);
  }

  void revealPosition(String path, int line, int character) {
    this.openFile(path);
    // A5-12：非文本 tab（图片/SVG/文档/浏览器页）无编辑器消费方，
    // pendingReveal 此前永不消费、残留脏跳转状态。非文本即不登记。
    final name = p.basename(path);
    final kind = WorkspaceController.detectFileKind(name, path: path);
    if (kind != FileKind.text) {
      return;
    }
    _pendingRevealPath = path;
    _pendingRevealLine = line;
    _pendingRevealColumn = character;
    notifyWorkspaceChanged();
  }

  void closeTab(String path) {
    final index = _tabs.indexWhere((tab) => tab.path == path);
    if (index < 0) return;

    // ⇧⌘T 关闭栈：误关标签可原位恢复（VS Code / Trae 同能力）。
    // 只记仍存在于工作区内的普通文件标签；浏览器页等虚拟路径不入栈。
    final closed = _tabs[index];
    if (closed.kind == FileKind.text) {
      _recentlyClosedPaths.remove(path);
      _recentlyClosedPaths.add(path);
      if (_recentlyClosedPaths.length > 20) _recentlyClosedPaths.removeAt(0);
    }

    final wasActive = _activePath == path;
    _tabs.removeAt(index);
    // 未挂载脏取回：tab 行可删，但脏态保留供侧车取回，不在这里清 _dirtyPaths。

    if (_tabs.isEmpty) {
      _activePath = null;
      _selectedPath = null;
    } else if (wasActive) {
      final next = _tabs[index.clamp(0, _tabs.length - 1)];
      _activePath = next.path;
      _selectedPath = next.path;
    }

    notifyWorkspaceChanged();
    scheduleSessionPersist();
  }

  /// ⇧⌘T：重新打开最近关闭的标签（无则返回 false，调用方可提示）。
  bool reopenLastClosedTab() {
    while (_recentlyClosedPaths.isNotEmpty) {
      final path = _recentlyClosedPaths.removeLast();
      if (_tabs.any((tab) => tab.path == path)) {
        activateTab(path);
        return true;
      }
      final before = _tabs.length;
      this.openFile(path);
      if (_tabs.length > before) return true;
    }
    return false;
  }

  /// Agent 唤起页面标签页（Trae 式"打开即看"）：browser_open 成功后由
  /// shell 经 BrowserService.pageOpened 调入。同路径更新 URL/标题并激活。
  void openBrowserTab(String url) {
    final clean = url.trim();
    if (clean.isEmpty) return;
    var name = clean;
    try {
      final uri = Uri.parse(clean);
      final host = uri.host.isEmpty ? uri.scheme : uri.host;
      name = host.isEmpty
          ? clean
          : '$host${uri.path == '/' || uri.path.isEmpty ? '' : uri.path}';
    } catch (_) {}
    // C10：按 rune 截断，防代理对（emoji/生僻字）被 code unit 切半出乱码。
    if (name.runes.length > 40) {
      name = '${String.fromCharCodes(name.runes.take(40))}…';
    }
    final idx = _tabs.indexWhere((t) => t.path == WorkspaceController.browserTabPath);
    if (idx >= 0) {
      _tabs[idx] = OpenEditorTab(
        path: WorkspaceController.browserTabPath,
        name: name,
        kind: FileKind.browser,
        isDirty: false,
        url: clean,
      );
    } else {
      _tabs.add(
        OpenEditorTab(
          path: WorkspaceController.browserTabPath,
          name: name,
          kind: FileKind.browser,
          url: clean,
        ),
      );
    }
    _activePath = WorkspaceController.browserTabPath;
    _selectedPath = WorkspaceController.browserTabPath;
    notifyWorkspaceChanged();
    scheduleSessionPersist();
  }

  void setDirty(String path, bool dirty) {
    final index = _tabs.indexWhere((tab) => tab.path == path);
    if (index < 0) {
      // 未挂载脏态可见：tab 不存在但有内存稿/侧车关联时仍记录 dirty，供取回。
      if (dirty && _hasDraftAssociation(path)) {
        if (_dirtyPaths.add(path)) notifyWorkspaceChanged();
      } else if (!dirty) {
        if (_dirtyPaths.remove(path)) notifyWorkspaceChanged();
      }
      return;
    }

    final changed = dirty ? _dirtyPaths.add(path) : _dirtyPaths.remove(path);
    final tab = _tabs[index];
    if (!changed && tab.isDirty == dirty) return;

    // 预览标签一旦被编辑就转正：用户已经动过内容，不能再被下一次单击顶掉。
    _tabs[index] = tab.copyWith(
      isDirty: dirty,
      isTransient: dirty ? false : tab.isTransient,
    );
    notifyWorkspaceChanged();
  }

  /// 标记磁盘内容已变：刷新树，并通知已打开的编辑器重新加载。
  /// 脏 tab 不再这里清 dirty：编辑器侧按三向合并处理（干净才合，脏则弹冲突），
  /// 避免旧缓冲被静默覆盖且撤销栈被销毁。
  /// [relativeOrAbsolutePaths] 为空时刷新全部打开标签。
  Future<void> notifyExternalChanges([
    Iterable<String> relativeOrAbsolutePaths = const [],
  ]) async {
    final root = _rootPath;
    final targets = <String>{};
    if (relativeOrAbsolutePaths.isEmpty) {
      for (final tab in _tabs) {
        targets.add(tab.path);
      }
    } else {
      for (final raw in relativeOrAbsolutePaths) {
        if (raw.isEmpty) continue;
        final abs = root != null && !p.isAbsolute(raw)
            ? p.normalize(p.join(root, raw))
            : p.normalize(raw);
        targets.add(abs);
      }
    }
    _contentEpoch++;
    for (final path in targets) {
      _pathContentEpoch[path] = _contentEpoch;
      rememberDiskStamp(path);
    }
    await loadTree();
  }

  /// 收集当前脏文件的绝对路径（发送前落盘用户编辑用）。
  List<String> dirtyPaths() => _dirtyPaths.toList(growable: false);

  void selectInTree(
    String path, {
    required bool isDirectory,
    bool transient = true,
  }) {
    _selectedPath = path;
    if (!isDirectory) {
      // 文件树单击 = 预览位（VS Code / Trae 口径），不再每点一下堆一个标签。
      this.openFile(path, transient: transient);
      return;
    }
    notifyWorkspaceChanged();
  }

  /// 把预览位转正（双击文件树 / 双击标签 / 需要固定时调用）。
  void pinTab(String path) {
    final index = _tabs.indexWhere((tab) => tab.path == path);
    if (index < 0) return;
    final tab = _tabs[index];
    if (!tab.isTransient) return;
    _tabs[index] = tab.copyWith(isTransient: false);
    notifyWorkspaceChanged();
  }
}
