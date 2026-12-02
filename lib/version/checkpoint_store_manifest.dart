part of 'checkpoint_store.dart';

/// manifest 加载/保存、影子仓重建与多窗口合并
extension CheckpointStoreManifest on CheckpointStore {
  Future<void> _loadManifest() async {
    // D7-1：bindProject 目录创建失败会先把 _versionsDir 置 null 再走到这里，
    // version_panel refresh 亦可达；此前 `_versionsDir!` 直接空指针。
    final versions = _versionsDir;
    if (versions == null) return;
    final manifest = File(p.join(versions.path, 'manifest.json'));
    if (!await manifest.exists()) {
      _checkpoints = [];
      // 无文件即空库：GC可正常清理孤儿（无磁盘tree/diff需保护）。
      _manifestLoaded = true;
      // manifest 缺失时用影子仓补骨架（新库无影子即保持空）。
      await _rebuildCheckpointsFromShadows(versions);
      return;
    }
    // 主文件失败时读备份；都失败则保留内存历史，不静默清空。
    final candidates = [
      manifest,
      File(p.join(versions.path, 'manifest.json.bak')),
    ];
    for (final file in candidates) {
      try {
        if (!await file.exists()) continue;
        // B3：有界读（8MB）——超限/读失败按损坏处理，continue 换下一个
        // 候选（.bak），主备双坏走影子重建既有分支，不再 readAsString
        // 无上限进内存。
        final raw = await CheckpointStore.readMetadataBounded(file);
        if (raw == null) continue;
        final data = jsonDecode(raw) as Map<String, dynamic>;
        final loaded = ((data['checkpoints'] as List?) ?? [])
            .whereType<Map>()
            .map((e) => CheckpointInfo.fromJson(Map<String, dynamic>.from(e)))
            // manifest 毒化过滤：crafted id（如 ../../x）不进内存，
            // 否则后续 _relinkDiffs/dropVersions 用 cp.id 拼路径穿越写盘外。
            .where((e) => CheckpointStore._isSafeVersionId(e.id))
            .toList();
        // manifest 数组顺序即时间线（新→旧），不再按 createdAt 重排，
        // 避免同毫秒/时钟回拨错乱。
        _checkpoints = loaded;
        _manifestLoaded = true;
        // B7：加载完成即内存=磁盘，本地改动登记表失效（否则保存合并会
        // 错误地把本窗加载前的旧 id 继续当"本地改过"以内存覆盖磁盘）。
        _locallyMutatedIds.clear();
        return;
      } catch (_) {
        continue;
      }
    }
    // 主备都坏：保留内存历史，等待下次成功保存覆盖，不清空。
    // 影子恢复：主备解析都失败时，用影子仓重建骨架保证版本链不丢。
    await _rebuildCheckpointsFromShadows(versions);
  }
  /// 影子恢复：manifest 缺失或主备解析失败时，用影子仓重建骨架。
  /// 只在当前 _checkpoints 为空时补（不覆盖主备已读出的节点），
  /// 骨架 message='影子恢复'、kind='auto-backup'，files 取影子 tree 的 key。
  Future<void> _rebuildCheckpointsFromShadows(Directory versions) async {
    try {
      if (_checkpoints.isNotEmpty) return;
      final shadows = await ShadowStore.loadAllShadows(versions.path);
      if (shadows.isEmpty) return;
      final ids = shadows.keys.where(CheckpointStore._isSafeVersionId).toList()..sort();
      _checkpoints = [
        for (final id in ids.reversed)
          CheckpointInfo(
            id: id,
            message: '影子恢复',
            createdAt: DateTime.now(),
            kind: 'auto-backup',
            files: (shadows[id]!.keys.toList()..sort()),
          ),
      ];
      _manifestLoaded = true;
    } catch (_) {}
  }
  Future<void> _saveManifest() {
    final versions = _versionsDir;
    if (versions == null) return Future<void>.value();
    // B2-R1：写盘即推进世代（refresh 的加载窗口竞态检测见字段注释）。
    _manifestSaveGen++;
    final key = p.normalize(versions.path);
    final prev = CheckpointStore._manifestSaveChain[key];
    final fut = (prev ?? Future<void>.value()).then(
      (_) => _saveManifestWithFileLock(versions),
    );
    // 链上吞错防未处理异步错误；调用方仍拿原始 fut（失败上抛语义同旧版）。
    final done = fut.catchError((Object _) {});
    CheckpointStore._manifestSaveChain[key] = done;
    // 链尾自清理：仅当仍指向本链尾（后续保存已接链时不动）。
    done.whenComplete(() {
      if (identical(CheckpointStore._manifestSaveChain[key], done)) {
        CheckpointStore._manifestSaveChain.remove(key);
      }
    });
    return fut;
  }

  /// R20-F3：重命名节点消息（AI 拟名/手动改名落点）——仅改 manifest 内
  /// message 字段并持久化，不动 tree/diff 数据。未知 id 抛 StateError；
  /// 消息钳 200 字符、去首尾空白；busy 拒绝（与 bindProject 同守卫口径）。
  Future<void> renameCheckpoint(String id, String message) async {
    if (_busy) throw StateError('版本操作进行中，请稍后再试');
    final msg = message.trim();
    if (msg.isEmpty) throw StateError('消息不能为空');
    final clipped = msg.length > 200 ? msg.substring(0, 200) : msg;
    final idx = _checkpoints.indexWhere((c) => c.id == id);
    if (idx < 0) throw StateError('版本节点不存在：$id');
    _checkpoints[idx].message = clipped;
    // B7：登记本地改动——保存合并时本 id 以内存为准（详见字段注释）。
    _locallyMutatedIds.add(id);
    _diffCache.clear();
    await _saveManifest();
    notifyVersionChanged();
  }
  /// 读取节点 diff 文件中记录的 prevId（仅用于 D3 分叉检测）。
  /// 文件缺失/解析失败返回 null（保守视为无分叉，重建有宽容路径兜底）。
  Future<String?> _readDiffPrevId(String id) async {
    final versions = _versionsDir;
    if (versions == null || !CheckpointStore._isSafeVersionId(id)) return null;
    try {
      final f = File(p.join(versions.path, 'diffs', '$id.json'));
      if (!await f.exists()) return null;
      // B3：有界读（8MB）——超限/读失败按损坏返回 null（既有保守口径）。
      final raw = await CheckpointStore.readMetadataBounded(f);
      if (raw == null) return null;
      final data = jsonDecode(raw);
      if (data is Map<String, dynamic>) {
        final v = data['prevId'];
        return v is String ? v : null;
      }
    } catch (_) {}
    return null;
  }

  Future<void> _saveManifestLocked(Directory versions) async {
    try {
      final diskManifest = File(p.join(versions.path, 'manifest.json'));
      if (await diskManifest.exists()) {
        // R21-D8 注释见本方法末尾 catch：合并块内任何失败（有界读超限/
        // 解析损坏/IO 异常）一律中止本次保存，不得带着未合并的内存态覆盘。
        // B3：有界读（8MB）——超限/读失败按损坏处理：抛错由外层 catch 吞掉，
        // 跳过本次合并直接落盘内存态（与解析失败同口径），不再 readAsString
        // 无上限进内存。
        final raw = await CheckpointStore.readMetadataBounded(diskManifest);
        if (raw == null) {
          throw StateError('manifest 有界读超限/失败，按损坏跳过本次合并');
        }
        final data = jsonDecode(raw) as Map<String, dynamic>;
        final disk = ((data['checkpoints'] as List?) ?? [])
            .whereType<Map>()
            .map((e) => CheckpointInfo.fromJson(Map<String, dynamic>.from(e)))
            .where((e) => CheckpointStore._isSafeVersionId(e.id))
            .toList();
        // S4-6：合并不得按 createdAt 整体 sort 重排——manifest 数组顺序即
        // 时间线（新→旧，见 _loadManifest 不变量），同毫秒/时钟回拨下 sort
        // 会把双窗节点错序。改为：本窗独有节点（内存有、磁盘无，即本窗新
        // checkpoint）按内存序置前；新发现的磁盘节点按磁盘顺序插在其后；
        // 既有节点相对顺序保持磁盘序（=加载时序），不重排。
        final diskIds = disk.map((e) => e.id).toSet();
        final memById = {for (final cp in _checkpoints) cp.id: cp};
        // C3：memOnly 并回前核验产物在盘——他窗 dropVersions 已存 manifest
        //（不含该节点）但尚未删产物时，本窗旧内存会把该节点当 memOnly 无条件
        // 复活并回写 manifest；随后他窗删除 trees/<id>.json 即成悬指（restore
        // 报"版本数据缺失"）。并入前核验 trees/<id>.json 存在，缺失按已删
        // 剔除（探测异常 fail-closed 同剔除，不复活）。
        final memOnly = <CheckpointInfo>[];
        for (final c in _checkpoints) {
          if (diskIds.contains(c.id)) continue;
          try {
            final treeFile = File(
              p.join(versions.path, 'trees', '${c.id}.json'),
            );
            if (!await treeFile.exists()) continue;
          } catch (_) {
            continue;
          }
          memOnly.add(c);
        }
        final merged = <CheckpointInfo>[
          ...memOnly,
          // B7：本窗 locally 改过的 id（改名刚发生、磁盘还是旧快照）以
          // 内存为准，保住本窗改名持久化；未登记的共有 id 一律以磁盘
          // 为准——原"内存优先"会让本窗陈旧内存把他窗刚完成的改名/元
          // 信息更新静默回滚（多窗口并发场景）。
          for (final cp in disk)
            if (!_pendingDropTombstones.contains(cp.id) ||
                memById.containsKey(cp.id))
              _locallyMutatedIds.contains(cp.id)
                  ? memById[cp.id] ?? cp
                  : cp,
        ];
        // D3：多窗口并发 checkpoint 的 diff 链分叉检测。本窗 memOnly 无条件
        // 置前，与磁盘新节点互为并发时都基于同一旧头算 diff（prevId 相同），
        // 合并后线性链上必有一方 prevId≠其实际前驱——重建时按 manifest 序
        // 逐个 apply，错基 diff 产出错乱文本。checkpoint 的 prevId 只存于
        // diff 文件（CheckpointInfo 无此字段），故只核验"最旧 memOnly 节点"
        // 在合并序中的实际前驱是否等于其落盘 prevId：memOnly 内部按捕获顺序
        // 自洽、disk 节点相对顺序保持磁盘序自洽，唯一可能错位的就是该边界。
        var forked = false;
        if (memOnly.isNotEmpty) {
          final oldestMem = memOnly.last;
          String? pred;
          for (final cp in merged.reversed) {
            if (cp.id == oldestMem.id) break;
            pred = cp.id;
          }
          final stored = await _readDiffPrevId(oldestMem.id);
          if (stored != null && stored != pred) {
            forked = true;
          }
        }
        var changed = merged.length != _checkpoints.length;
        if (!changed) {
          for (var i = 0; i < merged.length; i++) {
            if (!identical(merged[i], _checkpoints[i])) {
              changed = true;
              break;
            }
          }
        }
        if (changed || forked) {
          _checkpoints = merged;
        }
        if (forked) {
          try {
            await _relinkDiffs();
          } catch (e) {
            // 重链失败不阻塞 manifest 落盘：节点仍在、重建走宽容路径。
            try {
              AppLogger.instance.warn(
                'version',
                'D3 多窗口合并后 diff 链分叉，重链失败（宽容重建兜底）',
                e,
              );
            } catch (_) {}
          }
        }
      }
    } catch (e) {
      // R21-D8：多窗合并失败 fail-closed——此前 `catch(_){}` 吞掉读盘/解析
      // 失败后，仍以本窗内存 _checkpoints 覆写 manifest.json，他窗刚落盘的
      // 节点会连同被抹掉（比不覆盘更糟：静默丢数据）。
      // 现改为中止本次保存：日志留痕后原样上抛（_saveManifestWithFileLock
      // 的 finally 正常释放文件锁；调用方 fut 失败语义同既有路径）。保住
      // 的数据口径：磁盘 manifest 保持现状（他窗节点不丢），内存与盘同样
      // 保持现状；本次本窗新节点留待下一次保存成功时随合并补上。
      AppLogger.instance.warn(
        'version',
        'R21-D8 多窗 manifest 合并失败，本次保存中止（fail-closed：不覆盘，保留磁盘现状）',
        e,
      );
      rethrow;
    }
    final manifest = File(p.join(versions.path, 'manifest.json'));
    final payload = jsonEncode({
      'format': 'cas-v2',
      'checkpoints': _checkpoints.map((e) => e.toJson()).toList(),
    });
    // 先把旧 manifest 拷到 .bak，再原子覆盖主文件，主备双读才有意义。
    // R2-A1 备份侧车唯一名：固定 .bak.new 并发双写互盖，此处同样唯一 nonce。
    try {
      final bak = File(p.join(versions.path, 'manifest.json.bak'));
      if (await manifest.exists()) {
        final bakNonce =
            '${DateTime.now().microsecondsSinceEpoch}-${_rng.nextInt(1 << 32).toRadixString(36)}';
        final bakNew = File(
          p.join(versions.path, 'manifest.json.bak.$bakNonce.new'),
        );
        await manifest.copy(bakNew.path);
        try {
          await bakNew.rename(bak.path);
        } catch (_) {
          await bakNew.copy(bak.path);
          try {
            await bakNew.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
    await _writeFileAtomic(manifest, payload);
  }
}
