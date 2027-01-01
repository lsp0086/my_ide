part of 'checkpoint_store.dart';

/// 绑定/持久化生命周期：bindProject、版本 id、redo 栈落盘、孤儿 GC、manifest 文件锁保存、刷新
extension CheckpointStorePersist on CheckpointStore {
  void _boundVersionCaches() {
    while (_diffCache.length > 64) {
      _diffCache.remove(_diffCache.keys.first);
    }
    while (_treeCache.length > 64) {
      _treeCache.remove(_treeCache.keys.first);
    }
  }

  /// 短随机 hash（12 hex），保证 manifest 内唯一。
  /// 收敛：时间戳兜底同样判重——此前32连撞后兜底直接返回，
  /// 极端碰撞下可与现存 id 重复致 manifest 互盖。现兜底同样查 existing，
  /// 仍撞则拼随机后缀。对齐 Roo Code checkpoint 可恢复口径。
  /// E4：判重补盘上存在性探测——内存 _checkpoints 只含本窗已加载节点，
  /// 12 位截断 sha1 跨窗口碰撞（两台机器/两个窗口同项目）时内存判重看不见
  /// 磁盘上已存在的 trees/*.json（候选 id 同名文件），直接落盘即互盖对方节点。现候选 id
  /// 同时查内存表与磁盘 tree 文件，命中任一即重新生成。
  String _newVersionId() {
    final existing = _checkpoints.map((e) => e.id).toSet();
    bool idTaken(String id) {
      if (existing.contains(id)) return true;
      final versions = _versionsDir;
      if (versions == null) return false;
      // 磁盘探测失败（IO/权限）按未占用处理：generate 路径本就无坏 tree，
      // 把探测故障升级为"永不返回"会阻断建版本；互盖风险由 journal 逐条
      // 落盘顺序与 manifest 文件锁兜底（既有口径）。
      try {
        return File(p.join(versions.path, 'trees', '$id.json')).existsSync();
      } catch (_) {
        return false;
      }
    }

    for (var i = 0; i < 32; i++) {
      final bytes = List<int>.generate(8, (_) => _rng.nextInt(256));
      final id = sha1.convert(bytes).toString().substring(0, 12);
      if (!idTaken(id)) return id;
    }
    // 极端碰撞：时间戳兜底同样判重，仍撞拼随机后缀。
    for (var i = 0; i < 8; i++) {
      final stamp =
          '${DateTime.now().microsecondsSinceEpoch}-${_rng.nextInt(1 << 32).toRadixString(36)}-$i';
      final id = sha1.convert(utf8.encode(stamp)).toString().substring(0, 12);
      if (!idTaken(id)) return id;
    }
    return sha1
        .convert(
          utf8.encode(
            '${DateTime.now().microsecondsSinceEpoch}-${_rng.nextInt(1 << 64)}',
          ),
        )
        .toString()
        .substring(0, 12);
  }

  Future<void> bindProject(String? rootPath) async {
    // D7-4：在途 restore/checkpoint 时拒绝切项目/清库。否则 _commitOps 等
    // 提交路径会用新 _rootPath 执行旧 ops，把旧项目的恢复内容写穿到新项目。
    // A1：守卫对齐 _lockedForOthers 借位口径——clearAll 删库后借位重入
    // bindProject 重绑（undo.dart），此前只查 _busy 必抛“版本操作进行中”，
    // 版本库已删而 _checkpoints/_diffCache/_treeCache 未重置，后续
    // checkpoint 以陈旧 prevId 写悬指 manifest 账实分裂。
    if (_lockedForOthers) throw StateError('版本操作进行中，请稍后再试');
    // B6：bind 全程占 _busy——loadManifest/replayJournal/gcOrphan/bak 回迁
    // 的多个 await 窗口内并发 checkpoint()/dropVersions 可引用半载状态
    // （_checkpoints 被整体替换中的交错）。owned 口径同 R-DROP-2PC：
    // clearAll 借位重入（_busyBorrow>0）时不夺权也不误释对方的 _busy。
    final ownedBind = !_busy;
    if (ownedBind) _busy = true;
    try {
      await _bindProjectInner(rootPath);
    } finally {
      if (ownedBind) _busy = false;
    }
  }

  Future<void> _bindProjectInner(String? rootPath) async {
    _rootPath = rootPath;
    _versionsDirError = null;
    // D1：跨项目必须重置 manifest 加载标记。上一项目的 true 会沿用到新项目，
    // 若新项目 manifest.json 与 .bak 双坏，_loadManifest 走影子重建后仍可能为空，
    // _gcOrphanArtifacts 的 fail-closed 守卫（!_manifestLoaded 直接返回）被击穿，
    // live={} 会把新项目的 trees/diffs/影子全部当作孤儿删光。
    _manifestLoaded = false;
    _checkpoints = [];
    _diffCache.clear();
    _treeCache.clear();
    // 未记录变更清单属于上一个项目，跨项目必须清空（否则新项目面板
    // 会列出旧项目的路径，点开即空）。
    resetPendingForBind();
    _redoPatches.clear();
    _redoLabels.clear();
    _redoBaseDigests.clear();
    if (rootPath == null) {
      _versionsDir = null;
      notifyVersionChanged();
      return;
    }
    // A2-2：符号链接/越界守卫——.my_ide 与 versions 任一已存在且为符号
    // 链接（或 realpath 落到工作区外）即拒绝绑定：create(recursive:true)
    // 会跟随链接把版本库（快照差量明文含 .env/密钥）落盘到区外任意目录。
    // 按本文件既有错误风格降级：留痕 + _versionsDirError + 置 null（版本
    // 功能不可用，应用其余功能不受影响），不静默跟随链接落盘。
    final myIdePath = p.join(rootPath, '.my_ide');
    final versionsPath = p.join(myIdePath, 'versions');
    final symlinkReject =
        _rejectStoreSymlinkPath(rootPath, myIdePath) ??
        _rejectStoreSymlinkPath(rootPath, versionsPath);
    if (symlinkReject != null) {
      try {
        AppLogger.instance.warn(
          'version',
          '版本库路径为符号链接/越界，已拒绝绑定：$symlinkReject',
        );
      } catch (_) {}
      _versionsDirError = '版本库路径为符号链接/越界，已拒绝绑定：$symlinkReject';
      _versionsDir = null;
    } else {
      _versionsDir = Directory(versionsPath);
      try {
        await _ensureDir(_versionsDir!);
        await _ensureDir(
          Directory(p.join(_versionsDir!.path, 'objects', 'blobs')),
        );
        await _ensureDir(Directory(p.join(_versionsDir!.path, 'trees')));
        await _ensureDir(Directory(p.join(_versionsDir!.path, 'diffs')));
        await _ensureDir(Directory(p.join(_versionsDir!.path, 'snapshots')));
      } catch (e) {
        // 项目目录权限不足时仍允许使用（对话落盘也容错），仅清空内存缓存。
        // A4-10：置 null 前必须留痕——此前静默降级后 checkpoint() 恒 return
        // null，版本功能无感知失效、无日志，用户完全看不出为什么没有版本
        // 节点。现 AppLogger.warn 记告警行 + _versionsDirError 透出可见
        // 错误（版本面板/调用方可读），不再无声失败。
        try {
          AppLogger.instance.warn(
            'version',
            'versions 目录创建失败，版本功能不可用：$rootPath',
            e,
          );
        } catch (_) {}
        _versionsDirError = '$e';
        _versionsDir = null;
      }
    }
    await _loadManifest();
    await _loadRedoStack();
    // R20-D1：versions 树权限收紧——capture 刻意收录 .env/id_rsa/.pem 等，
    // 差量明文落盘默认 0644/0755，共享主机其他用户可直接读全部密钥（与
    // device.key 严格 0600 口径不一致）。bind 时单次递归 go-rwx 兜底存量
    // 与他进程写入，非 Windows only，尽力而为不阻塞绑定。
    _hardenVersionsPerms();
    // C6：回迁三步覆盖崩溃残留 bak，修复工作区现场。
    await _reconcileBakResidue();
    // R3-03/04：提交事务 journal 重放 + 孤儿清理 + 多窗口 manifest 互斥预检。
    await _replayCommitJournal();
    await _gcOrphanArtifacts();
    notifyVersionChanged();
  }

  Future<void> _ensureDir(Directory dir) async {
    try {
      await dir.create(recursive: true);
    } catch (_) {
      if (!await dir.exists()) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await dir.create(recursive: true);
      }
    }
  }

  /// A2-2：版本库路径符号链接/越界判定。返回拒绝原因文案，null=放行。
  /// 词法符号链接直接拒；已存在路径 realpath 落到根外（跨区链接/挂载）
  /// 同样拒。探测异常按可疑拒绝（fail-closed），与恢复门禁 R1-A4 同口径。
  String? _rejectStoreSymlinkPath(String rootPath, String path) {
    try {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        return '$path（符号链接）';
      }
      if (type == FileSystemEntityType.notFound) return null;
      final rootReal = WorkspaceFs.realpathOf(p.normalize(rootPath));
      final real = WorkspaceFs.realpathOf(path);
      if (real != rootReal && !p.isWithin(rootReal, real)) {
        return '$path（realpath 越界：$real）';
      }
      return null;
    } catch (e) {
      return '$path（realpath 探测异常：$e）';
    }
  }

  /// R20-D1：versions 树权限收紧（单次递归 chmod go-rwx，尽力而为）——
  /// 快照差量明文含敏感文件内容，默认 0644 共享主机他用户可读。bind 与
  /// 每次 capture 后各跑一次，3s 超时放弃，失败静默（权限收紧是纵深而
  /// 非功能依赖）。Windows 无 POSIX mode 跳过。
  void _hardenVersionsPerms() {
    final versions = _versionsDir;
    if (versions == null || Platform.isWindows) return;
    unawaited(() async {
      try {
        // B11：chmod -R 大树改走 runProcessBounded——裸 Process.run
        // 的 timeout(3s) 只弃 future，chmod 进程孤儿存活仍挂管道；
        // 有界执行超时/超限即 SIGKILL，与 B10 口径一致。
        await GitSnapshot.runProcessBounded('chmod', [
          '-R',
          'go-rwx',
          versions.path,
        ], timeout: const Duration(seconds: 3));
      } catch (_) {}
    }());
  }

  /// Redo 栈持久化：重启不再丢，bindProject 时恢复。
  /// 此前纯内存，重启后 Restore 保险直接没了。
  /// R-REDO-BUDGET：序列化结果 >8MB 时丢最旧 patch 重试——
  /// 20 条 patch 无大小上限时一次大范围 restore 的反向 diff 可达数十 MB，
  /// 每次 undo/redo 全量序列化落盘即卡顿/磁盘膨胀。
  Future<void> _saveRedoStack() async {
    final versions = _versionsDir;
    if (versions == null) return;
    try {
      const redoBudget = 8 * 1024 * 1024;
      var patches = _redoPatches
          .map((patch) => patch.map((e) => e.toJson()).toList())
          .toList();
      var labels = List<String>.from(_redoLabels);
      // D3-S2：基线指纹随 patch/labels 同序持久化——重启后 Redo 前
      // 仍可复检漂移（缺指纹的旧数据 fail-closed）。
      var digests = List<String>.from(_redoBaseDigests);
      String encode() => jsonEncode({
        'labels': labels,
        'patches': patches,
        'baseDigests': digests,
      });
      var payload = encode();
      while (payload.length > redoBudget && patches.isNotEmpty) {
        // 丢最旧（栈底）patch，对齐 labels/digests。
        patches.removeAt(0);
        if (labels.isNotEmpty) labels.removeAt(0);
        if (digests.isNotEmpty) digests.removeAt(0);
        payload = encode();
      }
      if (patches.isEmpty && payload.length > redoBudget) return;
      await _writeFileAtomic(File(p.join(versions.path, 'redo.json')), payload);
    } catch (_) {}
  }

  Future<void> _loadRedoStack() async {
    _redoPatches.clear();
    _redoLabels.clear();
    _redoBaseDigests.clear();
    final versions = _versionsDir;
    if (versions == null) return;
    try {
      final file = File(p.join(versions.path, 'redo.json'));
      if (!await file.exists()) return;
      // B3：有界读（8MB）——超限/读失败按损坏丢弃，栈保持为空（既有
      // catch 全吞口径），不再 readAsString 无上限进内存。
      final raw = await CheckpointStore.readMetadataBounded(file);
      if (raw == null) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final labels = (data['labels'] as List?) ?? const [];
      final patches = (data['patches'] as List?) ?? const [];
      // D3-S2：基线指纹同序恢复；旧数据无该字段（空串占位→fail-closed）。
      final digests = (data['baseDigests'] as List?) ?? const [];
      for (var i = 0; i < patches.length && i < 20; i++) {
        final raw2 = patches[i];
        if (raw2 is! List) continue;
        // R2-1：脏条逐条跳过——fromJson现抛错，全批map即整批丢，
        // 合法条被单脏条连带。现逐条try，脏条跳过不进栈。
        final items = <FileChange>[];
        for (final e in raw2.whereType<Map>()) {
          try {
            items.add(FileChange.fromJson(Map<String, dynamic>.from(e)));
          } catch (_) {}
        }
        // B13：空 patch 不进栈——脏条全被剔除（或注入的空数组）条目入栈
        // 会成为纯占位 redo（弹出即空操作）且白耗一节 slots；直接跳过，
        // patches/labels/digests 三表保持同齐。
        if (items.isEmpty) continue;
        _redoPatches.add(items);
        _redoLabels.add(i < labels.length ? '${labels[i]}' : 'Redo');
        _redoBaseDigests.add(i < digests.length ? '${digests[i]}' : '');
      }
    } catch (_) {}
  }

  /// R3-03：孤儿产物清理——manifest 未引用但落盘的 tree/diff 即上次崩溃
  /// 半提交残留，bindProject 时清掉不留垃圾。
  /// R2-CK1：manifest未成功加载（主备双坏）时live={}会删光全库，
  /// 此时直接返回不删。
  Future<void> _gcOrphanArtifacts() async {
    final versions = _versionsDir;
    if (versions == null) return;
    if (!_manifestLoaded) return;
    try {
      final live = _checkpoints.map((e) => e.id).toSet();
      // F5：豁免 commit.json journal 登记的在飞 id——tree 先于 journal
      // 落盘是既有顺序（tree 需先算 diff 链），并发窗口内另一进程
      // bindProject 触发 GC 时，已写未入 manifest 的 trees/<id>.json 会
      // 被当孤儿删掉，随后本进程 manifest 并入该 id 即悬指缺失 tree
      // （restore 报"版本数据缺失"）。journal 登记即"即将落地"。
      try {
        final jf = File(p.join(versions.path, 'commit.json'));
        if (await jf.exists()) {
          // B3：有界读（8MB）——超限/读失败按损坏 journal 处理（不豁免）。
          final jraw = await CheckpointStore.readMetadataBounded(jf);
          if (jraw != null) {
            final jd = jsonDecode(jraw);
            if (jd is Map) {
              final jid = '${jd['id'] ?? ''}';
              if (CheckpointStore._isSafeVersionId(jid)) live.add(jid);
            }
          }
        }
      } catch (_) {}
      // B9：journal 写失败时的降级标记同口径豁免——标记登记的在飞 id
      // 与 journal 等效（缺豁免时他窗 GC 会删掉已落盘 tree/diff，
      // 本进程 manifest 并入后成悬指节点）。
      try {
        final df = File(p.join(versions.path, 'commit.degraded.json'));
        if (await df.exists()) {
          final draw = await CheckpointStore.readMetadataBounded(df);
          if (draw != null) {
            final dd = jsonDecode(draw);
            if (dd is Map) {
              final did = '${dd['id'] ?? ''}';
              if (CheckpointStore._isSafeVersionId(did)) live.add(did);
            }
          }
        }
      } catch (_) {}
      // B2-3：trees/diffs 增加 1h mtime 宽限——捕获流程是
      // _writeTree → _materializeDiffs → _writeCommitJournal，跨进程
      // bindProject 触发 GC 的窗口内，已写未登记的 tree/diff 会被当孤儿
      // 删掉，随后 manifest 并入成悬指节点。与 shadow/tmp 同口径。
      final graceCutoff = DateTime.now().subtract(const Duration(hours: 1));
      for (final sub in const ['trees', 'diffs']) {
        final dir = Directory(p.join(versions.path, sub));
        if (!await dir.exists()) continue;
        await for (final e in dir.list(followLinks: false)) {
          if (e is! File) continue;
          final name = p.basename(e.path);
          if (!name.endsWith('.json')) continue;
          final id = name.substring(0, name.length - 5);
          if (!CheckpointStore._isSafeVersionId(id) || !live.contains(id)) {
            try {
              final stat = await e.stat();
              if (stat.modified.isAfter(graceCutoff)) continue;
              await e.delete();
            } catch (_) {}
          }
        }
      }
      // R2-2：历史泄漏影子兜底回收（R2-1 只覆盖此后删除）。mtime 超 1h
      // 才删——多窗口并发时影子先落 manifest 后存，新影子不在对方 live
      // 集属正常窗口；_manifestLoaded 守卫同上，防双坏时 live 空删光。
      await ShadowStore.gcOrphanShadows(versions.path, live);
      // R-GC-TMP：原子写 tmp/.bak.new 侧车依赖 finally 清理，kill -9/掉电
      // 时 finally 不执行即永久堆积。兜底扫 versions 根下非活动后缀的
      // *.tmp/*.new（manifest.json.bak.<nonce>.new 亦在此列）：mtime 超
      // 1h 才删，与影子 GC 同口径——进行中写盘的新 tmp 不受影响。
      await _gcStaleTempFiles(versions);
    } catch (_) {}
  }

  Future<void> _saveManifestWithFileLock(Directory versions) async {
    // F4：5s 竞争超时不再降级无锁写——合并是"先读后写"，无锁时多进程
    // 交错即丢更新（A 读盘无X → B 读盘无X → A 写含X → B 按陈旧读回写，
    // X 丢失/已删节点被"复活"）。现退避重试至更硬上限（3×5s=15s），
    // 仍失败抛错让调用方稍后重试，不做无锁保存（失败发生在任何写前，
    // 不产生半量状态）。
    RandomAccessFile? raf;
    for (var attempt = 0; attempt < 3 && raf == null; attempt++) {
      raf = await CheckpointStore._acquireManifestLock(versions);
    }
    if (raf == null) {
      throw StateError('manifest 跨进程锁竞争超时（>15s），请稍后重试');
    }
    try {
      await _saveManifestLocked(versions);
    } finally {
      try {
        raf.unlockSync();
      } catch (_) {}
      try {
        await raf.close();
      } catch (_) {}
    }
  }

  /// 时间线旧→新：以 manifest 数组顺序（新→旧）反转得到，不依赖 createdAt 排序。
  List<CheckpointInfo> _orderedOldToNew() =>
      _checkpoints.reversed.toList(growable: false);

  Future<void> refresh() async {
    // B12：版本操作进行中拒绝刷新——_loadManifest 会用磁盘内容整体覆盖
    // _checkpoints，把在途 checkpoint/drop 刚改写的内存状态冲掉。
    if (_busy) return;
    // B2-R1：check→load 之间完整跑完的写盘（checkpoint/drop/rename 在
    // 本窗口内开始并结束，_busy 已释放，上方检查观察不到）会让磁盘读
    // 出的列表缺那次新节点，整体覆盖=丢节点。捕获世代，加载后世代
    // 变化即放弃本次刷新，内存正确态留给下一轮 refresh 重读生效。
    final gen = _manifestSaveGen;
    await _loadManifest();
    if (_manifestSaveGen != gen) return;
    // B7：refresh 重载后内存与磁盘同源，本地改动登记表失效（理由见
    // _loadManifest 内的同款清理）。
    _locallyMutatedIds.clear();
    notifyVersionChanged();
  }

  String _stagingPath(String abs) =>
      '$abs.${DateTime.now().microsecondsSinceEpoch}-${_rng.nextInt(1 << 32).toRadixString(36)}.myide-restore';

  /// 某对话里最近一次改动过 [relPath] 的版本节点 id（新→旧找第一个命中）。
  /// 气泡的"改动文件"行失去 afterVersionId（该节点采集失败/被裁）时用它
  /// 回溯到同文件的上一个可查看版本，而不是把行做成死链。
  Future<String?> latestVersionForPath(String chatId, String relPath) async {
    for (final cp in _checkpoints) {
      if (cp.chatId != chatId) continue;
      if (!cp.files.contains(relPath)) continue;
      final changes = await changesOf(cp.id);
      for (final c in changes) {
        if (c.path == relPath && c.type != 'deleted') return cp.id;
      }
    }
    return null;
  }

  /// 某对话关联的全部版本节点（含 chatId 匹配）。
  Set<String> versionIdsForChat(String chatId) {
    final ids = <String>{};
    for (final cp in _checkpoints) {
      if (cp.chatId == chatId) ids.add(cp.id);
    }
    return ids;
  }
}
