part of 'workspace_controller.dart';

/// H18：文件树 git 状态（着色数据源）。
enum GitTreeStatus { modified, untracked, deleted }

/// 目录树域：加载、代际竞态防护、懒展开与 isolate 建树。
extension WorkspaceControllerTree on WorkspaceController {
  Future<void> loadTree() async {
    final rootPath = _rootPath;
    if (rootPath == null) {
      _tree = const [];
      _treeError = null;
      notifyWorkspaceChanged();
      return;
    }

    // 静默刷新：已有树时（watch burst / 保存 / 文件操作）不进 loading、
    // 也不先 notify——高频场景每次先通知会让整棵文件树重绘，观感就是
    // "文件列表一直在闪"。首帧（树为空）才显示 loading。
    final silent = _tree.isNotEmpty;
    if (!silent) {
      _loadingTree = true;
      notifyWorkspaceChanged();
    }
    _treeError = null;

    // D4：入口捕获代际/根/在途序号——await 间隙切项目后，旧在途结果
    // 写回前校验失配即丢弃，不得覆盖新项目的树（与 _handleWatchEvent
    // 代际校验同口径）。
    final gen = _openGeneration;
    final seq = ++_treeLoadSeq;
    try {
      final root = Directory(rootPath);
      if (!await root.exists()) {
        if (_staleTreeLoad(gen, seq, rootPath)) return;
        // 目录被删：回退到未打开状态，而不是卡在错误页。
        _ProcessProjectLocks.release(rootPath, this);
        await _releaseProjectLock();
        _rootPath = null;
        _tree = const [];
        _tabs.clear();
        _dirtyPaths.clear();
        // F5：对齐 closeWorkspace 清单——目录被删后旧项目的保存回调/内存稿/
        // 监听与周期自动保存必须一并停掉，否则残留回调误写已消失的项目。
        _saveHandlers.clear();
        _draftBuffers.clear();
        _stopWatch();
        _autosaveTimer?.cancel();
        _autosaveTimer = null;
        _activePath = null;
        _selectedPath = null;
        _treeError = null;
        _openGeneration++;
      } else {
        final gate = debugTreeReadGate;
        if (gate != null) await gate();
        final children = await _readDirectory(root);
        if (_staleTreeLoad(gen, seq, rootPath)) return;
        // F7：附加根并列顶级节点（懒展开），主根在前保持既有顺序。
        _tree = [
          WorkspaceFile(
            path: root.path,
            name: p.basename(root.path),
            isDirectory: true,
            children: children,
          ),
          ..._additionalRootNodes(),
        ];
        // 超量截断提示：children 已按上限截断，此处给出可见提示。
        final total = _countFiles(_tree);
        if (children.length >= effectiveMaxFiles || total >= effectiveMaxFiles) {
          _treeError =
              '文件数较多，已截断到前 $effectiveMaxFiles 项（可在设置调整 workspaceMaxFiles），子目录可按需展开';
        } else {
          // 空文件夹：正常展示根节点即可，清除任何残留错误。
          _treeError = null;
        }
      }
    } catch (error) {
      // 空目录偶发 IO 异常时仍按新项目空态处理。
      final root = Directory(rootPath);
      if (await root.exists()) {
        if (_staleTreeLoad(gen, seq, rootPath)) return;
        _tree = [
          WorkspaceFile(
            path: root.path,
            name: p.basename(root.path),
            isDirectory: true,
            children: const [],
          ),
          ..._additionalRootNodes(),
        ];
        _treeError = null;
      } else {
        if (_staleTreeLoad(gen, seq, rootPath)) return;
        _ProcessProjectLocks.release(rootPath, this);
        await _releaseProjectLock();
        _rootPath = null;
        _tree = const [];
        _treeError = null;
        // F5：同 try 分支，对齐 closeWorkspace 清单。
        _tabs.clear();
        _dirtyPaths.clear();
        _saveHandlers.clear();
        _draftBuffers.clear();
        _stopWatch();
        _autosaveTimer?.cancel();
        _autosaveTimer = null;
        _openGeneration++;
      }
    } finally {
      // D4：仅本次仍是最新在途加载时才清在途标记并通知——旧代次迟到
      // 完成不得把新一代的 loading 状态提前收官。
      if (seq == _treeLoadSeq) {
        _loadingTree = false;
        // A13：await 间隙 dispose 后不再 notify（同 _handleWatchBurst 防护口径）。
        if (!_disposed) {
          // 内容未变（同样的节点 + 同样的展开态 + 同样的提示）时不 notify：
          // watch 事件与文件操作都会走 loadTree，无 diff 的重绘就是闪烁源。
          final sig = _treeSignatureOf(_tree, _treeError);
          final changed = sig != _lastTreeSignature;
          _lastTreeSignature = sig;
          if (!silent || changed) {
            notifyWorkspaceChanged();
          }
          // H18：git 状态着色随树刷新（fire-and-forget，不阻塞树加载；
          // 完成后自行 notify）。文件操作/外部 watch 事件都经 loadTree
          // 收敛，此处单点挂接即可覆盖新建/重命名/删除/外部改动。
          unawaited(_refreshGitStatus());
        }
      }
    }
  }

  /// 树内容签名：覆盖路径/类型/懒加载态/截断提示，用于"内容没变不重绘"。
  String _treeSignatureOf(List<WorkspaceFile> nodes, String? error) {
    final buf = StringBuffer(error ?? '');
    void walk(List<WorkspaceFile> list) {
      for (final node in list) {
        buf
          ..write(node.path)
          ..write(node.isDirectory ? 'd' : 'f')
          ..write(node.childrenLoaded ? '1' : '0')
          ..write('|');
        if (node.isDirectory && node.childrenLoaded) walk(node.children);
      }
    }

    walk(nodes);
    return buf.toString();
  }

  // ── H18：git 状态着色（Zed 1.10/1.27 文件树 git 状态着色对齐）────────
  // 字段托管在主类（extension 不能声明实例字段），见 _gitStatusByPath。

  /// 某路径的 git 状态（无记录/无 git 仓返回 null）。
  GitTreeStatus? gitStatusOf(String absolutePath) =>
      _gitStatusByPath[p.normalize(absolutePath)];

  /// 测试注入：等待在途刷新并返回当前状态表快照（键=绝对路径）。
  @visibleForTesting
  Future<Map<String, GitTreeStatus>> debugGitStatusForTest() async {
    // 在途刷新最多 8s（Process.run 自带超时），轮询等它落定。
    for (var i = 0; i < 200 && _gitStatusRefreshing; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    return Map.unmodifiable(_gitStatusByPath);
  }

  /// 刷新 git 状态：`git status --porcelain`（8s 超时、safe.directory 同
  /// git_anchor 口径）。无 .git/无 git 命令/失败一律静默清空（无着色，
  /// 不阻断文件树）。并发去重：在途时跳过（loadTree 高频触发防堆积）。
  Future<void> _refreshGitStatus() async {
    final root = _rootPath;
    if (_disposed || _gitStatusRefreshing) return;
    if (root == null) {
      // 项目已关闭：清空着色表（dispose 前的 notify 防护同上）。
      if (_gitStatusByPath.isNotEmpty) {
        _gitStatusByPath.clear();
        if (!_disposed) notifyWorkspaceChanged();
      }
      return;
    }
    try {
      if (!await Directory(p.join(root, '.git')).exists()) {
        if (_gitStatusByPath.isEmpty) return;
        _gitStatusByPath.clear();
        notifyWorkspaceChanged();
        return;
      }
    } catch (_) {
      return;
    }
    _gitStatusRefreshing = true;
    try {
      // B7：改带 kill 的有界执行——`Process.run().timeout` 超时后 git 子进程
      // 仍存活并挂住管道成孤儿进程（大仓 status 超过 8s 即复现）；
      // GitSnapshot.runProcessBounded 超时/超限即 SIGKILL 返回 null
      // （只读复用版本库既有有界执行，F10 环境净化一并生效）。
      final res = await GitSnapshot.runProcessBounded(
        'git',
        const [
          '-c',
          'safe.directory=*',
          '-c',
          'core.fsmonitor=false',
          'status',
          '--porcelain',
        ],
        workingDirectory: root,
        timeout: const Duration(seconds: 8),
      );
      if (_disposed || _rootPath != root) return;
      final next = <String, GitTreeStatus>{};
      if (res != null && res.exitCode == 0) {
        for (final rawLine in '${res.stdout}'.split('\n')) {
          final line = rawLine.trimRight();
          // porcelain v1：XY<space>path；重命名为 'XY old -> new'。
          if (line.length < 4) continue;
          final code = line.substring(0, 2);
          var rel = line.substring(3).trim();
          if (rel.isEmpty) continue;
          final arrow = rel.indexOf(' -> ');
          if (arrow >= 0) rel = rel.substring(arrow + 4).trim();
          if (rel.startsWith('"') && rel.endsWith('"') && rel.length >= 2) {
            rel = rel.substring(1, rel.length - 1);
          }
          final abs = p.normalize(p.join(root, rel));
          next[abs] = code == '??'
              ? GitTreeStatus.untracked
              : (code.contains('D') ? GitTreeStatus.deleted : GitTreeStatus.modified);
        }
      }
      final changed = !_mapsEqual(_gitStatusByPath, next);
      _gitStatusByPath
        ..clear()
        ..addAll(next);
      if (changed && !_disposed) notifyWorkspaceChanged();
    } catch (_) {
      // git 缺失/非仓/超时：清空着色，不打扰文件树。
      if (_gitStatusByPath.isNotEmpty && !_disposed) {
        _gitStatusByPath.clear();
        notifyWorkspaceChanged();
      }
    } finally {
      _gitStatusRefreshing = false;
    }
  }

  static bool _mapsEqual(Map<String, GitTreeStatus> a, Map<String, GitTreeStatus> b) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      if (b[e.key] != e.value) return false;
    }
    return true;
  }

  /// D4：旧代次/旧根的在途树加载结果丢弃判定（切项目竞态防护）。
  bool _staleTreeLoad(int gen, int seq, String rootPath) =>
      gen != _openGeneration || seq != _treeLoadSeq || _rootPath != rootPath;

  /// F7：附加根顶级节点（懒展开，不占主根 maxFiles 预算）。
  /// 节点标题=展示名（未设置回退 basename），与主根视觉可区分。
  List<WorkspaceFile> _additionalRootNodes() => [
    for (final extra in _additionalRoots)
      WorkspaceFile(
        path: extra,
        name: displayNameOfAdditionalRoot(extra),
        isDirectory: true,
        children: const [],
        childrenLoaded: false,
      ),
  ];

  /// 临时预览外部文件（Dock 图标拖入 / Finder "打开方式"）。
  ///
  /// 与 [openFile] 的差别只有围栏：区内文件照旧走 openFile（普通标签），
  /// 区外文件也允许打开成 `isPreview` 标签——不改项目根、不锁项目、不写回
  /// session（恢复时 session 按围栏过滤，外部路径不会残留在下次启动）。
  /// 保存链路直接原子写该 path，所以预览标签同样可编辑可保存。
  void openPreviewFile(String path) {
    final abs = p.normalize(path);
    if (!File(abs).existsSync() || FileSystemEntity.isDirectorySync(abs)) {
      return;
    }
    final root = _rootPath;
    if (root != null && _insideAnyRootAfterRealpath(abs)) {
      // 区内文件没有"预览"语义，按普通标签打开（可被 session 记住）。
      openFile(abs);
      return;
    }
    final name = p.basename(abs);
    final kind = WorkspaceController.detectFileKind(name, path: abs);
    if (!_tabs.any((tab) => tab.path == abs)) {
      _tabs.add(
        OpenEditorTab(
          path: abs,
          name: name,
          kind: kind,
          isPreview: true,
        ),
      );
    }
    _activePath = abs;
    _selectedPath = abs;
    rememberDiskStamp(abs);
    notifyWorkspaceChanged();
  }

  /// [transient] = 单击预览（文件树单击）：打开到「预览位」——项目内只保留
  /// 一个预览标签，下一次单击替换它；编辑即转正。其它入口（搜索跳转、符号
  /// 跳转、AI 链接、快速打开、会话恢复）一律普通打开，不占预览位。
  void openFile(String path, {bool transient = false}) {
    // 区内围栏：session.json/外部调用此前无围栏，crafted 路径可打开区外文件。
    // F7：附加根内路径同样合法（多根围栏收敛判定）。
    final root = _rootPath;
    if (root != null) {
      final abs = p.normalize(path);
      if (!_insideAnyRootAfterRealpath(abs)) return;
    }
    final file = File(path);
    if (!file.existsSync() || FileSystemEntity.isDirectorySync(path)) {
      return;
    }

    final name = p.basename(path);
    final kind = WorkspaceController.detectFileKind(name, path: path);
    final existingIndex = _tabs.indexWhere((tab) => tab.path == path);

    if (existingIndex >= 0) {
      // 已开：普通打开把预览位转正；再次单击同一文件也视为「决定留下」。
      final existing = _tabs[existingIndex];
      if (existing.isTransient) {
        _tabs[existingIndex] = existing.copyWith(isTransient: false);
      }
    } else {
      if (transient) {
        // 预览位只有一个：清掉上一个「没被编辑过」的预览标签。
        // 脏的预览标签已经算转正（setDirty 里转），这里只兜底清干净的那些。
        _tabs.removeWhere((tab) => tab.isTransient && !tab.isDirty);
      }
      _tabs.add(
        OpenEditorTab(
          path: path,
          name: name,
          kind: kind,
          isTransient: transient,
        ),
      );
    }

    _activePath = path;
    _selectedPath = path;
    rememberDiskStamp(path);
    notifyWorkspaceChanged();
    scheduleSessionPersist();
  }

  Future<List<WorkspaceFile>> _readDirectory(Directory directory) =>
      compute(_readDirectoryIsolate, {
        'path': directory.path,
        'maxFiles': effectiveMaxFiles,
      });

  int get effectiveMaxFiles {
    if (maxFilesOverrideForTest != null) return maxFilesOverrideForTest!;
    final store = SettingsStore.maybeInstance;
    if (store == null) return 8000;
    try {
      return store.workspaceMaxFiles;
    } catch (_) {
      return 8000;
    }
  }

  int _countFiles(List<WorkspaceFile> nodes) {
    var n = 0;
    for (final node in nodes) {
      n++;
      if (node.isDirectory && node.childrenLoaded) {
        n += _countFiles(node.children);
      }
    }
    return n;
  }

  /// 懒加载：子目录按需展开。占位节点 childrenLoaded=false，展开后替换。
  Future<void> expandDir(String dirPath) async {
    final root = _rootPath;
    if (root == null) return;
    final abs = p.normalize(dirPath);
    // F7：附加根本身与其子目录同样可展开（多根归属收敛判定）。
    if (_containingRootOf(abs) == null) return;
    // B5：入口捕获 openGeneration 与根——懒展开有两个 await，期间切项目
    // （openFolder 会 bump 代际并重建 _tree）后旧萌结果可能写进新项目的
    // 树（loadTree 的三重校验只覆盖全量加载路径，此前懒展开没有）。
    final gen = _openGeneration;
    // 链接目录复检：区内 symlink->区外此前按词法放行，直接列出区外内容。
    if (!_insideAnyRootAfterRealpath(abs)) return;
    final dir = Directory(abs);
    if (!await dir.exists()) return;
    // E10：两处 await 后复检 dispose——目录树懒展开期间窗口可能已销毁，
    // 继续写 _tree 与 notify 会操作已 dispose 的 ChangeNotifier。
    if (_disposed) return;
    final children = await _readDirectory(dir);
    if (_disposed) return;
    // B5：await 间隙切项目/重载后代际变化或根已换，丢弃旧萌结果。
    if (gen != _openGeneration || _rootPath != root) return;
    final next = _replaceChildren(_tree, abs, children);
    // 内容与现状一致（重复展开同一目录、或目录本身没变）时不重绘：
    // 展开集合恢复/帧末补开都会重复调用这里，无 diff 的 notify 就是闪烁。
    final sig = _treeSignatureOf(next, _treeError);
    if (sig == _treeSignatureOf(_tree, _treeError)) return;
    _tree = next;
    _lastTreeSignature = sig;
    notifyWorkspaceChanged();
  }

  List<WorkspaceFile> _replaceChildren(
    List<WorkspaceFile> nodes,
    String target,
    List<WorkspaceFile> children,
  ) {
    return [
      for (final node in nodes)
        if (p.equals(node.path, target) && node.isDirectory)
          WorkspaceFile(
            path: node.path,
            name: node.name,
            isDirectory: true,
            children: children,
            childrenLoaded: true,
          )
        else if (node.isDirectory && !node.childrenLoaded)
          node
        else if (node.isDirectory)
          WorkspaceFile(
            path: node.path,
            name: node.name,
            isDirectory: node.isDirectory,
            children: _replaceChildren(node.children, target, children),
            childrenLoaded: node.childrenLoaded,
          )
        else
          node,
    ];
  }
}

// ---- 原 WorkspaceController 私有静态成员转同库顶层 ----

List<WorkspaceFile> _readDirectoryIsolate(Object arg) {
  final String path;
  final int maxFiles;
  if (arg is Map) {
    path = '${arg['path']}';
    maxFiles = (arg['maxFiles'] as num?)?.toInt() ?? 8000;
  } else {
    path = '$arg';
    maxFiles = 8000;
  }
  final dir = Directory(path);
  if (!dir.existsSync()) return const [];
  final entities = dir.listSync(followLinks: false);
  return _buildTreeFromEntities(entities, maxFiles: maxFiles);
}

List<WorkspaceFile> _buildTreeFromEntities(
    List<FileSystemEntity> entities,
    {int maxFiles = 8000}) {
  entities.sort((a, b) {
    final aIsDir = a is Directory;
    final bIsDir = b is Directory;
    if (aIsDir != bIsDir) return aIsDir ? -1 : 1;
    return p
        .basename(a.path)
        .toLowerCase()
        .compareTo(p.basename(b.path).toLowerCase());
  });

  final result = <WorkspaceFile>[];
  var added = 0;
  for (final entity in entities) {
    if (added >= maxFiles) break;
    final name = p.basename(entity.path);
    if (name.startsWith('.') && !_visibleDotFiles.contains(name)) {
      continue;
    }
    if (_ignoredNames.contains(name)) continue;

    if (entity is Directory) {
      // 懒加载占位：子目录不递归展开，展开时走 expandDir 按需加载。
      result.add(
        WorkspaceFile(
          path: entity.path,
          name: name,
          isDirectory: true,
          children: const [],
          childrenLoaded: false,
        ),
      );
      added++;
    } else if (entity is File) {
      result.add(
        WorkspaceFile(
          path: entity.path,
          name: name,
          isDirectory: false,
        ),
      );
      added++;
    }
  }
  return result;
}

const _visibleDotFiles = <String>{
  '.gitignore',
  '.metadata',
};
