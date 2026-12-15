part of 'workspace_controller.dart';

/// 工作区开关域：选目录/打开项目/关闭工作区/停监听。
extension WorkspaceControllerWorkspace on WorkspaceController {
  /// 选择并打开文件夹。失败返回错误文案；取消选择返回 null。
  Future<String?> pickAndOpenFolder() async {
    if (_pickingFolder) return null;

    // 先打开系统目录选择器，避免提前 notify 触发重建影响原生对话框交互。
    _pickingFolder = true;
    String? selected;
    try {
      selected = await getDirectoryPath(confirmButtonText: '选择文件夹');
    } catch (error) {
      _pickingFolder = false;
      final msg = '打开项目失败：$error';
      if (_rootPath == null) {
        _treeError = msg;
      }
      notifyWorkspaceChanged();
      return msg;
    }

    if (selected == null || selected.isEmpty) {
      _pickingFolder = false;
      notifyWorkspaceChanged();
      return null;
    }

    notifyWorkspaceChanged();
    try {
      final err = await openFolder(selected);
      if (err != null) {
        // 无当前项目时才用错误页；已有项目时由调用方 SnackBar 提示。
        if (_rootPath == null) {
          _treeError = err;
        }
        notifyWorkspaceChanged();
      }
      return err;
    } catch (error) {
      final msg = '打开项目失败：$error';
      if (_rootPath == null) {
        _treeError = msg;
      }
      notifyWorkspaceChanged();
      return msg;
    } finally {
      _pickingFolder = false;
      notifyWorkspaceChanged();
    }
  }

  /// 打开项目。失败返回错误文案；成功返回 null。
  /// 抢锁失败时保留原项目与原锁，不破坏当前工作区。
  Future<String?> openFolder(String path) async {
    final directory = Directory(path);
    if (!await directory.exists()) {
      final msg = '所选文件夹不存在';
      if (_rootPath == null) {
        _treeError = msg;
        notifyWorkspaceChanged();
      }
      return msg;
    }

    final normalized = directory.absolute.path;
    // 本窗口已打开该项目：不重载、不清 tabs，只提示。
    if (_rootPath != null && p.equals(_rootPath!, normalized)) {
      return '该项目已经打开';
    }
    // 进程内已有其它窗口持有该项目（同进程多窗口 PID 相同，文件锁区分不开）。
    final processOwner = _ProcessProjectLocks.ownerOf(normalized);
    if (processOwner != null && processOwner != this) {
      return '该项目已经打开';
    }

    final previousRoot = _rootPath;
    final previousLock = _heldLockPath;
    final lockError = await _acquireProjectLock(normalized);
    // A14：await 间隙 dispose 后不得把已 dispose 控制器放回静态 map 占死
    // 项目锁（其他窗口永久打不开该项目）——释放新拿的文件锁并返回。
    if (_disposed) {
      await _releaseProjectLock();
      return '窗口已关闭';
    }
    if (lockError != null) {
      // 抢锁失败：保留原项目与原锁，只返回提示。
      _heldLockPath = previousLock;
      if (_rootPath == null) {
        _treeError = lockError;
        notifyWorkspaceChanged();
      }
      return lockError;
    }
    // F3：先验证旧项目全部未挂载脏稿已落侧车，再释放旧锁。此前写盘
    // 异常被吞掉后仍继续清 _draftBuffers，旧稿随切根永久丢失。
    final draftFlush = await flushUnmountedDrafts();
    if (draftFlush < 0) {
      await _releaseProjectLock();
      _heldLockPath = previousLock;
      const msg = '未保存草稿写入失败，已取消切换项目并保留当前现场，请检查磁盘权限/空间后重试';
      if (_rootPath == null) {
        _treeError = msg;
        notifyWorkspaceChanged();
      }
      return msg;
    }
    if (_disposed) {
      await _releaseProjectLock();
      return '窗口已关闭';
    }
    if (previousRoot != null &&
        previousLock != null &&
        previousLock != _heldLockPath) {
      _ProcessProjectLocks.release(previousRoot, this);
      await _deleteLockFileIfOwned(previousLock);
      // A14：await 间隙 dispose——dispose 已释放旧静态锁与新文件锁，
      // 此处不得继续把本控制器 acquire 进静态 map。
      if (_disposed) {
        await _releaseProjectLock();
        return '窗口已关闭';
      }
    }
    // F1：切根前先同步落盘旧项目会话并取消防抖。挂起的 300ms 防抖若在
    // 切换后触发，persistSessionNow 的 root 捕获与 _tabs 读取之间隔着 IO
    // await，会和 openFolder 清 tabs/切 root 交错——把 A 的 tab 写进 B 的
    // session.json（root 与 tabs 撕裂）。此刻 root 仍是旧项目，落盘即旧布局。
    await persistSessionNow();
    // E1：await 后 dispose 复检——关窗/销毁间隙到此必须停手，不得继续
    // 切根起 Timer（见下方 _startWatch 前的守卫口径）。
    if (_disposed) return '窗口已关闭';
    _sessionSaveDebounce?.cancel();
    _sessionSaveDebounce = null;
    _ProcessProjectLocks.acquire(normalized, this);
    _rootPath = normalized;
    _tabs.clear();
    _dirtyPaths.clear();
    _draftBuffers.clear();
    // 仅清内存稿：磁盘侧车保留，供下次打开取回。
    _conflictPaths.clear();
    _pathContentEpoch.clear();
    _diskMtimeUs.clear();
    _contentEpoch = 0;
    _activePath = null;
    _selectedPath = null;
    _treeError = null;
    _openGeneration++;
    // F7：切换项目即清空附加根（旧根列表已随 persistSessionNow 落入旧项目
    // session.json），再从新项目 session.json 恢复其自有附加根。
    _additionalRoots.clear();
    _syncFsAdditionalRoots();
    await _restoreAdditionalRoots();
    if (_disposed) return '窗口已关闭';
    // 空目录 / 仅剩隐藏目录也当新项目打开，不报错。
    await loadTree();
    // E1：_startWatch/_startAutosave 前必须有一道 dispose 复检——loadTree
    // 内含多个 await（目录 exists/读子目录），间隙 dispose 后继续起监听与
    // 周期定时器即成孤儿 Timer，回调再 notify 已 dispose 的控制器。
    if (_disposed) return '窗口已关闭';
    _startWatch();
    _startAutosave();
    await _restoreSessionTabs();
    if (_disposed) return '窗口已关闭';
    // 遥测绑定当前项目：落盘目录随项目切换。
    try {
      Telemetry.bindProject(normalized);
    } catch (_) {}
    return null;
  }

  Future<String?> closeWorkspace() async {
    // F3：关闭前把无挂载 pane 的内存脏稿落当前项目侧车；失败则保留
    // 工作区、自动保存与全部内存态，不得清稿后只留一条日志。
    final draftFlush = await flushUnmountedDrafts();
    if (draftFlush < 0) {
      return '未保存草稿写入失败，已取消关闭项目并保留当前现场，请检查磁盘权限/空间后重试';
    }
    _autosaveTimer?.cancel();
    _autosaveTimer = null;
    // 切项目/关窗前先同步落盘，避免 300ms 防抖被 cancel 丢标签布局。
    await persistSessionNow();
    _stopWatch();
    final closing = _rootPath;
    if (closing != null) {
      _ProcessProjectLocks.release(closing, this);
    }
    await _releaseProjectLock();
    _rootPath = null;
    // F7：关闭工作区清附加根并注销 fs 注册表。
    _additionalRoots.clear();
    _syncFsAdditionalRoots();
    _tree = const [];
    _tabs.clear();
    _dirtyPaths.clear();
    _conflictPaths.clear();
    // 旧项目闭包与全文缓冲必须清：否则 saveAll/autosave 会误调旧项目。
    _saveHandlers.clear();
    _draftBuffers.clear();
    // 仅清内存稿：磁盘侧车保留，供下次打开取回。
    _overwriteConfirmPending.clear();
    _pathContentEpoch.clear();
    _diskMtimeUs.clear();
    _contentEpoch = 0;
    _activePath = null;
    _selectedPath = null;
    _treeError = null;
    _loadingTree = false;
    _openGeneration++;
    // 遥测解绑：无项目时只记内存不落盘。
    try {
      Telemetry.bindProject(null);
    } catch (_) {}
    notifyWorkspaceChanged();
    return null;
  }

  void _stopWatch() {
    _watchDebounce?.cancel();
    _watchDebounce = null;
    // cancel() 返回 Future 必须 await，否则残余事件仍回调旧 rootPath。
    // 同步方法内无法 await，改为 unawaited 并加代际校验兜底（见 _onWatchEvent）。
    final sub = _watchSub;
    _watchSub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
  }
}
