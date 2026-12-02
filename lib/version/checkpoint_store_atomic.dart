part of 'checkpoint_store.dart';

/// 原子写/rename、提交事务 journal、崩溃残留 tmp 清理
extension CheckpointStoreAtomic on CheckpointStore {
  /// R3-03：提交事务 journal——tree/diff/manifest 三步落盘前先记 journal，
  /// 成功后清 journal；崩溃重启经 bindProject 重放：journal 记的 id 若
  /// tree+diff 已齐则补 manifest 收尾，否则删孤儿 tree/diff 不留半提交。
  /// C4：[kind] 区分事务类型——`checkpoint`（默认）为新建节点；`rewrite`
  /// 为 revertSingleFile/Hunk 的既有节点 tree+diff 重写（重放规则不同，
  /// 见 _replayCommitJournal）。
  Future<void> _writeCommitJournal(
    String id,
    String? prevId, {
    String kind = 'checkpoint',
  }) async {
    final versions = _versionsDir;
    if (versions == null) return;
    try {
      await _writeFileAtomic(
        File(p.join(versions.path, 'commit.json')),
        jsonEncode({
          'id': id,
          'prevId': prevId,
          'kind': kind,
          'at': DateTime.now().toIso8601String(),
        }),
      );
    } catch (e) {
      // R2-3：journal 只是崩溃恢复辅助，写失败不阻断提交链，
      // 但全静默则事务失效无痕迹——记 warn 可观测。
      AppLogger.instance.warn('checkpoint', '提交journal写入失败：$e');
      // B9：登记降级标记（与 journal 同 shape，GC 侧同口径豁免）——
      // F5 的 GC 豁免依赖 journal 登记在飞 id：缺登记时并发他窗
      // bindProject 触发 GC 会把已落盘 tree/diff 当孤儿删除，C3 兜底
      // 后本节点静默丢失。降级标记尽力而为（也写不进去即无防护，
      // 至少 warn 留痕）。
      try {
        await _writeFileAtomic(
          File(p.join(versions.path, 'commit.degraded.json')),
          jsonEncode({
            'id': id,
            'prevId': prevId,
            'kind': kind,
            'at': DateTime.now().toIso8601String(),
            'degraded': true,
          }),
        );
      } catch (_) {}
    }
  }

  Future<void> _clearCommitJournal() async {
    final versions = _versionsDir;
    if (versions == null) return;
    try {
      final f = File(p.join(versions.path, 'commit.json'));
      if (await f.exists()) await f.delete();
    } catch (_) {}
    // B9：同步清降级标记——提交成功后在飞 id 已入 manifest，标记无存留意义。
    try {
      final d = File(p.join(versions.path, 'commit.degraded.json'));
      if (await d.exists()) await d.delete();
    } catch (_) {}
  }

  Future<void> _replayCommitJournal() async {
    final versions = _versionsDir;
    if (versions == null) return;
    try {
      final f = File(p.join(versions.path, 'commit.json'));
      if (!await f.exists()) return;
      // B3：有界读（8MB）——超限/读失败按损坏 journal 处理：清除并返回
      // （既有"清 journal 交宽容重建兜底"分支），不再 readAsString 无上限。
      final raw = await CheckpointStore.readMetadataBounded(f);
      if (raw == null) {
        await _clearCommitJournal();
        return;
      }
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final id = '${data['id'] ?? ''}';
      if (!CheckpointStore._isSafeVersionId(id)) {
        await _clearCommitJournal();
        return;
      }
      // C4：rewrite 事务（revertSingleFile/Hunk 的 tree+diff 重写）重放——
      // id 已在 manifest，不能走下方孤儿删除分支（删 tree 会让 manifest
      // 悬指）。先写 tree 后写 diff，撕裂只可能是"新 tree + 旧 diff"
      //（rename 自身原子，旧态/新态各自完整）：以盘上 tree 为准重算该
      // 节点 diff 收尾（幂等，tree/diff 均已新时结果不变）。重算失败保留
      // journal 下次 bindProject 再试（事务未完成不销账）；tree 缺失说明
      // 重写未开始或库已损，清 journal 交给宽容重建兜底。
      if ('${data['kind'] ?? 'checkpoint'}' == 'rewrite') {
        final inManifest = _checkpoints.any((e) => e.id == id);
        final treeOk = await File(
          p.join(versions.path, 'trees', '$id.json'),
        ).exists();
        if (inManifest && treeOk) {
          try {
            final rawPrev = data['prevId'];
            final prevId =
                rawPrev is String && rawPrev.isNotEmpty ? rawPrev : null;
            final tree = await _loadTree(id);
            final prevTree = prevId == null
                ? <String, String>{}
                : await _loadTree(prevId);
            final changes = await _materializeDiffs(
              changes: _diffTrees(prevTree, tree),
              prevFiles: prevTree,
              currentFiles: tree,
              prevId: prevId,
              currentId: id,
            );
            await _writeFileAtomic(
              File(p.join(versions.path, 'diffs', '$id.json')),
              jsonEncode({
                'id': id,
                'prevId': prevId,
                'changes': changes.map((e) => e.toJson()).toList(),
              }),
            );
            // 重放写盘后同步回填缓存：上方 materialize 重建 current 时
            // changesOf 已把撕裂旧 diff 灌进 _diffCache，不回填则本进程
            // 首查命中旧链（与 revertSingleFile 主路径缓存更新同口径）。
            _diffCache[id] = changes;
            _boundVersionCaches();
          } catch (_) {
            return;
          }
        }
        await _clearCommitJournal();
        return;
      }
      final treeOk = await File(
        p.join(versions.path, 'trees', '$id.json'),
      ).exists();
      final diffOk = await File(
        p.join(versions.path, 'diffs', '$id.json'),
      ).exists();
      final inManifest = _checkpoints.any((e) => e.id == id);
      if (treeOk && diffOk && !inManifest) {
        try {
          final tree = await _loadTree(id);
          final changes = await changesOf(id);
          _checkpoints.insert(
            0,
            CheckpointInfo(
              id: id,
              message: 'crash-recovered',
              createdAt: DateTime.now(),
              kind: 'auto-backup',
              files: changes.isEmpty
                  ? tree.keys.toList()
                  : changes.map((e) => e.path).toList(),
            ),
          );
          // R2-CK3：manifest保存成功才清journal——此前内层吞错后
          // 外层无条件清，磁盘满/只读时journal丢失无法再收尾。
          await _saveManifest();
          _manifestLoaded = true;
        } catch (_) {
          return;
        }
      } else if (!treeOk || !diffOk) {
        try {
          final t = File(p.join(versions.path, 'trees', '$id.json'));
          if (await t.exists()) await t.delete();
        } catch (_) {}
        try {
          final d = File(p.join(versions.path, 'diffs', '$id.json'));
          if (await d.exists()) await d.delete();
        } catch (_) {}
      }
    } catch (_) {}
    await _clearCommitJournal();
  }
  /// R-GC-TMP：清 versions 根下的崩溃残留 tmp/.new 侧车（mtime 超 1h）。
  /// R1-B6：改递归扫描——原子写 tmp 创建在目标文件同目录，目标含
  /// manifest.json（根）与 trees/diffs 子目录文件，子目录内 kill -9
  /// 残留此前永不回收（注释声称由 live 集清理覆盖不成立：该扫描按
  /// `!name.endsWith('.json') continue` 直接跳过 tmp）。
  Future<void> _gcStaleTempFiles(Directory versions) async {
    final cutoff = DateTime.now().subtract(const Duration(hours: 1));
    await for (final e in versions.list(
      recursive: true,
      followLinks: false,
    )) {
      if (e is! File) continue;
      final name = p.basename(e.path);
      // R20-D5：.myide-orig（回滚原件 sidecar）同属崩溃残留——提交收尾
      // 正常删除，kill -9 残留此前永不回收。
      if (!name.endsWith('.tmp') &&
          !name.endsWith('.new') &&
          !name.endsWith('.myide-orig')) {
        continue;
      }
      try {
        final st = await e.stat();
        if (st.modified.isBefore(cutoff)) await e.delete();
      } catch (_) {}
    }
  }
  /// 通用原子写：唯一 tmp+flush+rename，崩溃不留半写文件。
  /// trees/diffs/blob/session 统一走这里，不再直接 writeAsString。
  /// 固定 `.tmp` 名此前并发写同目标会互盖侧车，改唯一名。
  /// nonce 用 Random.secure（_rng）：micros+hashCode 仅 16bit 非稳定。
  /// R-ATOMIC-RETRY：rename 失败改重试（退避 5/25/50ms）——此前回退
  /// 非原子直写，Windows 上目标被 AV/索引器占用时进程崩溃留半写
  /// manifest/redo/tree。重试仍失败上抛放弃本次保存（与 S4-8 口径对齐）。
  Future<void> _writeFileAtomic(File target, String content) async {
    await target.parent.create(recursive: true);
    final nonce =
        '${DateTime.now().microsecondsSinceEpoch}-${_rng.nextInt(1 << 32).toRadixString(36)}';
    final tmp = File('${target.path}.$nonce.tmp');
    try {
      await tmp.writeAsString(content, flush: true);
      await CheckpointStore._renameWithRetry(tmp, target);
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }
  /// 二进制原子写：blob/tree 二进制统一走这里。
  Future<void> _writeBytesAtomic(File target, List<int> bytes) async {
    await target.parent.create(recursive: true);
    final nonce =
        '${DateTime.now().microsecondsSinceEpoch}-${_rng.nextInt(1 << 32).toRadixString(36)}';
    final tmp = File('${target.path}.$nonce.tmp');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      await CheckpointStore._renameWithRetry(tmp, target);
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }
}
