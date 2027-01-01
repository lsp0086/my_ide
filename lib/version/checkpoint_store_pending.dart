part of 'checkpoint_store.dart';

/// 未记录变更（git status 口径）。
///
/// 关键差异取向：**节点不再由事件流堆出来**。任何时刻工作区与最新节点
/// 的净差异都能从「全量扫描 ↔ 基线树」算出来，所以
///
/// * 外部拖入 / 编辑器外部改写 / 命令行删除 → 自动出现在这份清单里；
/// * 同一文件连续变化多次 → 清单里永远只有一条（净差异天然去重）；
/// * 文件改了又改回去 → 自动从清单里消失（不产生任何节点）；
/// * 只有显式「记录」（或 AI 轮末、发送前）才真正落节点。
///
/// 扫描口径必须与 [capture] 一致（见 `_reconcileCapturedTrees`），
/// 否则会出现"面板显示有改动、点记录却什么都没有"的错位。
extension CheckpointStorePending on CheckpointStore {
  /// 当前未记录变更（按路径排序，净差异）。
  List<FileChange> get pendingChanges => List.unmodifiable(_pendingChanges);

  /// 未记录变更的基线节点 id（null=库里还没有任何节点）。
  String? get pendingBaseId => _pendingBaseId;

  /// 是否正在扫描。
  bool get pendingScanning => _pendingScanning;

  /// 未记录变更条目数（面板标题用，不必展开列表）。
  int get pendingCount => _pendingChanges.length;

  /// 最近一次扫描时刻（UI 显示"刚刚更新"用）。
  DateTime? get pendingLastScanAt => _pendingLastScanAt;

  /// 面板/视图可见性开关：只有可见时才真扫。
  ///
  /// 关闭后 watch burst 仅置脏标（[_pendingDirty]），不读盘——否则每次
  /// 外部改动都要全量扫描一遍工作区，面板没开时纯浪费；重新开启时立刻
  /// 补一次扫描。
  void setPendingEnabled(bool enabled) {
    if (_pendingEnabled == enabled) {
      if (enabled && _pendingDirty) {
        unawaited(refreshPendingChanges(force: true));
      }
      return;
    }
    _pendingEnabled = enabled;
    _pendingRecheckTimer?.cancel();
    _pendingRecheckTimer = null;
    if (enabled) {
      unawaited(refreshPendingChanges(force: true));
    } else {
      _pendingDirty = false;
    }
  }

  bool get pendingEnabled => _pendingEnabled;

  /// 重扫未记录变更。
  ///
  /// [force] 跳过节流；[notify] 结果与上次不同才广播（默认）。
  Future<void> refreshPendingChanges({
    bool force = false,
    bool notify = true,
  }) async {
    if (!_pendingEnabled && !force) {
      _pendingDirty = true;
      return;
    }
    final root = _rootPath;
    if (root == null || _versionsDir == null || _storeDisposed) {
      _setPending(const [], null, notify: notify);
      return;
    }
    // 版本操作在途：扫描读到的是半提交现场，等它收尾再扫（置脏标 + 排一次
    // 重试）。只在置脏标就返回会让面板永远停在"尚未建立基线"——打开项目
    // 时基线 checkpoint 要写上千个 blob，面板此时打开必撞在途窗口。
    if (_busy) {
      _pendingDirty = true;
      _schedulePendingRecheck();
      return;
    }
    // 已有扫描在途：非 force 合并进在途那轮即可；force（记录/记录后刷新/
    // 面板重新可见）必须等它落地再扫，否则调用方 await 完立刻读清单会
    // 读到上一轮的旧结果。
    final inflight = _pendingInflight;
    if (inflight != null) {
      if (!force) {
        _pendingDirty = true;
        return;
      }
      await inflight;
      if (_busy || _pendingScanning || _storeDisposed) {
        _pendingDirty = true;
        _schedulePendingRecheck();
        return;
      }
    }
    // 节流：watch burst 可能在几百毫秒内连打好几次，合并成一次扫描。
    final last = _pendingLastScanAt;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < CheckpointStore._pendingMinInterval) {
      _pendingDirty = true;
      _schedulePendingRecheck();
      return;
    }
    _pendingScanning = true;
    _pendingDirty = false;
    final done = Completer<void>();
    _pendingInflight = done.future;
    try {
      _pendingLastScanAt = DateTime.now();
      final result = <String, String>{};
      final scanned = await _captureWorkspace(root);
      // manifest 还在加载（bind 早期）：此时内存列表为空不等于"没有基线"，
      // 若照空基线算会把整个工作区广播成"全部新增"，把真正的差异淹掉。
      // 置脏标后由 finally 排的重试接着算。
      if (!_manifestLoaded && _checkpoints.isEmpty && !_storeDisposed) {
        _pendingDirty = true;
        return;
      }
      final baseId = _checkpoints.isEmpty ? null : _checkpoints.first.id;
      final prevFiles = baseId == null
          ? <String, String>{}
          : await _loadTree(baseId);
      result.addAll(scanned);
      await _reconcileCapturedTrees(
        root: root,
        prevFiles: prevFiles,
        currentFiles: result,
      );
      var changes = _diffTrees(prevFiles, result);
      // 与 checkpoint 同口径：跳过名单内的路径不进变更清单（构建产物/
      // 临时旁车等），否则面板会被 .flutter-plugins-dependencies 之类灌满。
      changes = changes
          .where((c) => !CheckpointStore._isSnapshotSkipped(c.path))
          .toList();
      changes.sort((a, b) => a.path.compareTo(b.path));
      if (_storeDisposed) return;
      _setPending(changes, baseId, notify: notify);
    } catch (e) {
      try {
        AppLogger.instance.warn('version', '未记录变更扫描失败', e);
      } catch (_) {}
      _pendingDirty = true;
    } finally {
      _pendingScanning = false;
      _pendingInflight = null;
      if (!done.isCompleted) done.complete();
      // 扫描期间又有 burst：再补一次（节流入口已置脏标）。
      if (_pendingDirty && _pendingEnabled && !_storeDisposed) {
        _schedulePendingRecheck();
      }
    }
  }

  /// 排一次"节流窗口后再扫"的重试。只有面板/视图可见才排（不可见时省 IO，
  /// 等 setPendingEnabled(true) 时按脏标补扫）。
  void _schedulePendingRecheck() {
    if (_storeDisposed || !_pendingEnabled) return;
    _pendingRecheckTimer ??= Timer(CheckpointStore._pendingMinInterval, () {
      _pendingRecheckTimer = null;
      if (!_pendingEnabled || _storeDisposed) return;
      unawaited(refreshPendingChanges(force: true));
    });
  }

  /// 排一次延迟重算（节点落盘/回退恢复等基线变更后调用）。
  ///
  /// 不立即扫描：调用点多半在版本操作收尾的同一帧里，此刻同步扫描会往
  /// 通知序列里插一次广播（restore 的 busy 次序审计会破）并可能读到半
  /// 提交现场。延迟到下一个节流窗口再算，期间可被后续 force 覆盖。
  void schedulePendingRefresh() {
    _pendingDirty = true;
    if (!_pendingEnabled || _storeDisposed) return;
    _schedulePendingRecheck();
  }

  /// 排一次外部改动自动记录（git 式：不用手动点「记录」）。
  ///
  /// 静默窗口 [delay]（默认 2s）内连续到来的触发会合并——拖入动作、随后
  /// 的工作区 watch burst、同一文件被连改几次，最终只落一个节点；落盘内容
  /// 是全量扫描算出的净差异，所以同一文件永远只出现一条，改回去的改动
  /// 自动消失、不产生节点。
  ///
  /// 面板不可见时也照扫：自动记录本来就要求"不管改动从哪来都记"，
  /// 关掉自动记录（设置项 `checkpointAutoRecordExternal`）才退化为只刷清单。
  void scheduleAutoRecord({Duration? delay}) {
    if (_storeDisposed) return;
    final d = delay ?? CheckpointStore._autoRecordDelay;
    final at = DateTime.now().add(d);
    // 合并取向：已有更早的截止时间就不要把它推后——显式动作（拖入/删除）
    // 用零延迟请求立即落盘，随后 watch burst 的 2s 请求不得把它顶回去。
    final prev = _autoRecordDeadline;
    if (_autoRecordTimer != null && prev != null && prev.isBefore(at)) return;
    _autoRecordTimer?.cancel();
    _autoRecordDeadline = at;
    _autoRecordTimer = Timer(d, () {
      _autoRecordTimer = null;
      _autoRecordDeadline = null;
      unawaited(_runAutoRecord());
    });
  }

  /// 自动记录本体：扫描 → 有净差异才落节点。
  Future<void> _runAutoRecord() async {
    if (_storeDisposed) return;
    if (!await CheckpointStore.autoRecordExternalEnabled()) {
      // 用户关掉自动记录：外部改动退回"只进清单"，等手动记录/AI 轮末收录。
      await refreshPendingChanges();
      return;
    }
    if (_autoRecordRunning) {
      // 上一轮还在落盘：本次变化并进下一次静默窗口，不并发两次写。
      scheduleAutoRecord();
      return;
    }
    _autoRecordRunning = true;
    try {
      await refreshPendingChanges(force: true);
      if (_storeDisposed) return;
      if (_pendingDirty) {
        // 扫描被版本操作打断（_busy 窗口）：收尾后再来一次。
        scheduleAutoRecord();
        return;
      }
      final changes = _pendingChanges;
      if (changes.isEmpty) return;
      if (_pendingBaseId == null) {
        // 库里还没有任何节点：以当前工作区现状立基线，而不是把全量现状
        // 记成一次"外部改动"（打开项目时那步正常已经立过，这里是兜底）。
        await checkpoint(message: '打开项目时的工作区现状', kind: 'baseline');
        return;
      }
      final paths = changes.map((c) => c.path).toList(growable: false);
      final head = paths.take(3).join('、');
      final tail = paths.length > 3 ? ' 等 ${paths.length} 个文件' : '';
      await checkpoint(
        message: '外部改动 $head$tail',
        kind: 'auto-external',
        allowEmpty: false,
      );
      await refreshPendingChanges(force: true);
    } catch (e) {
      // 不重排：失败重试会在坏盘/坏 manifest 上形成死循环，下次真实改动
      // 触发时会再试。
      try {
        AppLogger.instance.warn('version', '外部改动自动记录失败', e);
      } catch (_) {}
    } finally {
      _autoRecordRunning = false;
    }
  }

  /// 把当前未记录变更落成一个节点（等价 `git commit -a`）。
  ///
  /// 不走事件流：checkpoint 自己会重算一次全量差异，因此这里不传 changes，
  /// 避免"面板显示的和记录下来的不一致"。成功后清空清单并广播。
  Future<CheckpointInfo?> recordPendingChanges({
    String message = '记录工作区改动',
    String? chatId,
    String kind = 'user-edit',
  }) async {
    if (_pendingChanges.isEmpty && _pendingDirty) {
      await refreshPendingChanges(force: true);
    }
    if (_pendingChanges.isEmpty) return null;
    final info = await checkpoint(
      message: message,
      chatId: chatId,
      kind: kind,
      allowEmpty: false,
    );
    if (info == null) return null;
    await refreshPendingChanges(force: true);
    return info;
  }

  /// 单个未记录变更的行级差异（面板点开某文件时按需算，不在扫描期做）。
  ///
  /// 返回 unified diff 文本；文件被删/新增都能正确定向（旧文 ↔ 空）。
  Future<String> pendingDiffOf(FileChange change) async {
    final root = _rootPath;
    if (root == null) return '';
    final baseId = _pendingBaseId;
    var prevText = '';
    if (baseId != null && change.type != 'added') {
      prevText = (await fileContentAt(baseId, change.path)) ?? '';
    }
    var curText = '';
    if (change.type != 'deleted') {
      try {
        final f = File(p.join(root, change.path));
        if (await f.exists()) {
          final len = await f.length();
          // 与 capture 的 2MB 大文件口径对齐：超限不读全文。
          if (len <= 2 * 1024 * 1024) {
            curText = await f.readAsString();
          }
        }
      } catch (_) {}
    }
    if (change.binary) {
      return '二进制文件，${change.type == 'added' ? '新增' : change.type == 'deleted' ? '删除' : '修改'}（不展示行级差异）';
    }
    return _lineDiffText(prevText, curText, change.path);
  }

  /// 内部：设置清单；内容不变则不广播（避免刷新按钮/定时扫描打爆 UI）。
  void _setPending(
    List<FileChange> next,
    String? baseId, {
    bool notify = true,
  }) {
    final sameBase = baseId == _pendingBaseId;
    var changed = !sameBase || next.length != _pendingChanges.length;
    if (!changed) {
      for (var i = 0; i < next.length; i++) {
        final a = next[i];
        final b = _pendingChanges[i];
        if (a.path != b.path || a.type != b.type || a.hash != b.hash) {
          changed = true;
          break;
        }
      }
    }
    _pendingBaseId = baseId;
    _pendingChanges = next;
    if (changed && notify) notifyVersionChanged();
  }

  /// bindProject 换项目时清空（旧项目的清单不能带到新项目）。
  void resetPendingForBind() {
    _pendingRecheckTimer?.cancel();
    _pendingRecheckTimer = null;
    // 换项目时旧项目排着的自动记录必须撤销，否则会落到新项目的库上。
    _autoRecordTimer?.cancel();
    _autoRecordTimer = null;
    _autoRecordRunning = false;
    _pendingChanges = const [];
    _pendingBaseId = null;
    _pendingDirty = false;
    _pendingLastScanAt = null;
  }
}
