part of 'checkpoint_store.dart';

/// Redo/GC/删版/清库：恢复保险回放、blob 回收、两阶段重链删版
extension CheckpointStoreUndo on CheckpointStore {

  /// 弹出最近一次 Restore 前差量并写回工作区，返回标签；空栈返回 null。
  Future<String?> redoLastRestore() async {
    if (_busy) throw StateError('版本操作进行中，请稍后再试');
    if (_redoPatches.isEmpty) return null;
    if (_rootPath == null) throw StateError('未打开项目');
    _busy = true;
    // R7-01：redo 同样是恢复类写盘（与 restore/revert 同族），推进 restore
    // 世代，写盘侧排队可见 redo 在途；结束再+1 放行。
    // B5：进入登记全局在途（跨窗 busy 可见）。
    _beginRestore();
    notifyVersionChanged();
    try {
      // R11-7-A 先窥视后执行：此前removeLast+save后才apply，崩在save后apply前
      // 唯一回退数据丢（与commit journal不对称）。现先窥视栈顶，apply成功再弹栈落盘。
      final patch = _redoPatches.last;
      final label = _redoLabels.isNotEmpty ? _redoLabels.last : 'Redo';
      // D3-S2：Redo 前做恢复后基线树指纹复检——保险差量基于 restore
      // 完成瞬间的现场，恢复后用户/Agent 的写入若仍在盘上，直接回放
      // 反向差量会静默删除这些写入或写回旧内容（内容错乱）。漂移即
      // 中止并保留栈顶（用户可先处理现场再重试）；旧数据缺指纹时
      // fail-closed 中止（禁止无校验回放）。
      final baseDigest =
          _redoBaseDigests.length == _redoPatches.length &&
                  _redoBaseDigests.isNotEmpty
              ? _redoBaseDigests.last
              : null;
      // B5：空串与缺失同档——崩溃残留 patches 多于 digests 时 _loadRedoStack
      // 按位补 ''，空串此前穿透 null 判走漂移复检：与任何树指纹必不等，
      // 恒报"恢复后工作区已被修改"（误导）且栈顶卡死重试无效。
      if (baseDigest == null || baseDigest.isEmpty) {
        throw StateError('Redo 保险缺少恢复后基线指纹（旧数据），已中止；请重新恢复');
      }
      final beforeRedo = await _captureWorkspace(_rootPath!);
      if (CheckpointStore._treeDigest(beforeRedo) != baseDigest) {
        AppLogger.instance.warn(
          'checkpoint',
          'Redo 前漂移复检未过：恢复后工作区已被修改，已中止避免覆盖这些改动',
        );
        throw StateError('恢复后工作区已被修改，Redo 会覆盖这些改动，已中止');
      }
      // Redo 前快照现场：半落盘时按快照直恢复，不再删成缺失。
      final root = _rootPath!;
      final snapshots = <String, List<int>?>{};
      // R3-2：超大哨兵集合隔离——此前>2MB用[]哨兵与正常空文件[]同值，
      // 回滚bytes.isEmpty分支把空文件误判为大文件保留现场跳过恢复。
      // 现oversized集合单独记录，空文件走正常写回。
      final oversized = <String>{};
      // C5：快照记录完整 permission bits（D10 只补了 _commitOps 回滚路径
      // 的 +x；本路径回滚走 _writeBytesAtomic，新 tmp 默认 0644 rename
      // 覆盖，含 +x 的脚本回退后变 0644）。按原 mode 整体复原，
      //（st_mode & 0o7777，Windows 无 POSIX mode 跳过），与 _replaceOver
      // R1-B3 同口径。
      final snapshotsMode = <String, int>{};
      for (final c in patch) {
        // 快照与回滚同样走恢复门禁：redo.json 被篡改注入 `../` 时，
        // 此前快照直读、回滚直写可读写区外，旁路 _isSafeRestoreRel。
        if (!_isSafeRestoreRel(root, c.path)) {
          throw StateError('版本数据含非法路径，已中止恢复：${c.path}');
        }
        // 测试钩子：快照段读取前注入（复检→快照窗口无法定时命中）。
        if (CheckpointStore.debugBeforeRedoSnapshotFile != null) {
          try {
            await CheckpointStore.debugBeforeRedoSnapshotFile!(c.path);
          } catch (_) {}
        }
        try {
          final f = File(p.join(root, c.path));
          // N7：大小门禁——此前裸读全文，redo.json 跨重启持久化后
          // patch 内文件可任意大，快照全文进内存可 OOM。>2MB 存空列表哨兵
          //（回滚保留现场不误删），null 仍表示"原不存在"（回滚删除）。
          // D4：length→read 间隙 TOCTOU——exists/length 复检后文件仍可能在
          // readAsBytes 前被外部涨大，改 readFileBounded 单次有界读（超限返
          // null），与 _applyChangesToWorkspace 同口径。文件存在但读失败
          // （权限/IO）同样按 oversized 保留现场——null 语义只留给
          // "确认不存在"，读错误映射成 null 会让回滚误删现存文件。
          var over = false;
          List<int>? bytes;
          if (await f.exists()) {
            bytes = await CheckpointStore.readFileBounded(f, 2 * 1024 * 1024);
            if (bytes == null) over = true;
            try {
              if (!Platform.isWindows) {
                snapshotsMode[c.path] = (await f.stat()).mode & 0xFFF;
              }
            } catch (_) {}
          }
          if (over) oversized.add(c.path);
          snapshots[c.path] = over ? const <int>[] : bytes;
        } catch (_) {
          // C1：exists/readFileBounded 抛 IO 异常（权限/占用）时不得映射为
          // null——null 语义只留给"确认不存在"（回滚删除），读错误置 null
          // 会让 apply 失败的回滚误删现存文件，与上方 D4 自述不变量矛盾
          //（此前只修了超限返 null 情形）。按 oversized 同款哨兵保留现场。
          oversized.add(c.path);
          snapshots[c.path] = const <int>[];
        }
      }
      try {
        // R20-D3：复检时的快照即期望现场——传入 _commitOps 基线做提交期
        // 逐文件漂移复检（与 restore B4 对称）。此前复检→rename 大窗口内
        // 外部写入被静默覆盖且不在 redo 保险内；added 型补丁此前还不做
        // 上下文校验，基线复检是唯一防线。
        await _applyChangesToWorkspace(patch, baseline: beforeRedo);
      } catch (_) {
        for (final entry in snapshots.entries) {
          // 回滚同样复检门禁：快照 key 即 patch 路径，理论已验，双重保险。
          if (!_isSafeRestoreRel(root, entry.key)) continue;
          try {
            final f = File(p.join(root, entry.key));
            final bytes = entry.value;
            if (bytes == null) {
              if (await f.exists()) await f.delete();
            } else if (bytes.isEmpty && oversized.contains(entry.key)) {
              // N7：>2MB 哨兵——restore 直通保护没动它，回滚保留现场
              // 不误删（此前与"原不存在"共用 null 语义会删大文件）。
              // R3-2续：仅oversized集合内才跳过，正常空文件写回空文件。
              continue;
            } else {
              await f.parent.create(recursive: true);
              await _writeBytesAtomic(f, bytes);
              // C5：回滚写回按快照 mode 复原——_writeBytesAtomic 新 tmp
              // 默认 0644，含 +x（或 0600 私钥等收紧位）的文件回退后权限
              // 被重置。与 _commitOps D10 回滚补偿、_replaceOver R1-B3
              // 同族；Windows 无 POSIX mode 跳过（快照侧同样不记录）。
              final mode = snapshotsMode[entry.key];
              if (mode != null && !Platform.isWindows) {
                try {
                  await Process.run('chmod', [
                    mode.toRadixString(8),
                    f.path,
                  ]);
                } catch (_) {}
              }
            }
          } catch (_) {}
        }
        // 先窥视未弹栈：应用失败栈顶仍在，无需放回，直接抛错。
        rethrow;
      }
      // apply成功再弹栈落盘：崩在apply前栈顶仍在可重试，不丢数据。
      _redoPatches.removeLast();
      if (_redoLabels.isNotEmpty) _redoLabels.removeLast();
      if (_redoBaseDigests.isNotEmpty) _redoBaseDigests.removeLast();
      await _saveRedoStack();
      notifyVersionChanged();
      return label;
    } finally {
      _busy = false;
      // R7-01：redo 结束推进世代放行排队者。
      // B5：退出注销全局在途。
      _endRestore();
      notifyVersionChanged();
    }
  }

  /// blob GC：收集所有 tree 引用的 hash，无引用的 blob 文件删除，避免只涨不收。
  /// 为防误删进行中的写入，仅删 mtime 超过 1 小时的孤儿 blob。
  /// redo 栈引用的 hash 同样保留：redo 差量含二进制 hash，不统计会误删
  /// Redo 所需 blob，导致 Redo 时 missing 报错。
  /// R5：删前二次复查引用——收集与删除之间可能有并发 checkpoint 落盘新
  /// blob，删除前重载该 hash 的引用状态，已被引用即跳过。
  Future<int> gcBlobs() async {
    final versions = _versionsDir;
    if (versions == null) return 0;
    // R9-1：未加载守卫——主备manifest双坏时内存_checkpoints为空，
    // referenced空即删光mtime>1h全库。与_gcOrphanArtifacts R2-CK1同口径收敛。
    if (!_manifestLoaded) return 0;
    final referenced = <String>{};
    // R2-CK5：任一tree加载失败即中止本轮——此前catch跳过致引用集不全，
    // 坏tree窗口可删live blob致restore/redo missing。现fail-closed返回0。
    for (final cp in _checkpoints) {
      try {
        final tree = await _loadTree(cp.id);
        referenced.addAll(tree.values);
      } catch (_) {
        return 0;
      }
    }
    for (final patch in _redoPatches) {
      for (final c in patch) {
        final h = c.hash;
        if (h != null && h.isNotEmpty) referenced.add(h);
      }
    }
    final blobsDir = Directory(p.join(versions.path, 'objects', 'blobs'));
    if (!await blobsDir.exists()) return 0;
    var removed = 0;
    final cutoff = DateTime.now().subtract(const Duration(hours: 1));
    // E5：删前复查的"已复查节点"集合——删除前只补查尚未复查过的节点 tree，
    // 避免每个候选 hash 都全量重载。此前收集阶段一次性预填全部
    // _checkpoints，复查循环对所有节点恒 skip，"收集与删除之间并发落盘的
    // 新节点引用了该 blob"的保护从未执行（死代码 + 注释放空炮）。
    // 现初始为空：首个候选 hash 触发一次全量复查（_loadTree 命中缓存，
    // 成本近零），复查过的节点登记进 knownIds 后跳过。
    final knownIds = <String>{};
    await for (final entity in blobsDir.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final rel = p.relative(entity.path, from: blobsDir.path);
      final hash = rel.replaceAll(RegExp(r'[/\\]'), '');
      if (hash.isEmpty || referenced.contains(hash)) continue;
      try {
        final stat = await entity.stat();
        if (stat.modified.isAfter(cutoff)) continue;
        // 删前复查：收集后新增的 checkpoint 可能引用该 blob。
        // R2-CK5续：删前全量复查tree+redo——此前只补查新增checkpoint的tree，
        // 并发新入Redo栈的hash不查。现逐hash重扫redo+新增tree。
        for (final cp in _checkpoints) {
          if (knownIds.contains(cp.id)) continue;
          try {
            final tree = await _loadTree(cp.id);
            referenced.addAll(tree.values);
          } catch (_) {
            // 复查期tree坏同样fail-closed：跳过该hash不删。
            referenced.add(hash);
            break;
          }
          knownIds.add(cp.id);
        }
        for (final patch in _redoPatches) {
          for (final c in patch) {
            final h = c.hash;
            if (h != null && h.isNotEmpty) referenced.add(h);
          }
        }
        if (referenced.contains(hash)) continue;
        await entity.delete();
        removed++;
      } catch (_) {}
    }
    return removed;
  }

  /// 删除指定版本节点，保留更新的节点并重算 diff 链。
  /// 必须先用完整差量链重算剩余节点，再删被丢弃节点；否则文本无法从差量重建。
  Future<void> dropVersions(Set<String> ids) async {
    if (ids.isEmpty) return;
    // revertDropVersions 借位调用：外层已占 _busy 并记了安全节点，
    // 此时允许同栈重入继续重链；外部并发仍抛错。
    final reentrant = _dropReentrancy > 0;
    if (_busy && !reentrant) {
      throw StateError('版本操作进行中，请稍后再试');
    }
    final owned = !_busy;
    if (owned) {
      _busy = true;
      notifyVersionChanged();
    }
    // R-DROP-2PC：staged 声明提到 try 外——finally 清理 tmp 需要引用。
    final staged =
        <({File tmp, File target, String content, String id, List<Object?> changes})>[];
    try {
      // 非法 id 不进重链/删除路径：此前 crafted id 可穿越删版本库外 json。
      final safeIds = ids.where(CheckpointStore._isSafeVersionId).toSet();
      final remaining = _orderedOldToNew()
          .where((e) => !safeIds.contains(e.id))
          .toList();
      // R-DROP-2PC：两阶段提交——阶段一只计算并写各新 diff 的 tmp 文件
      //（不碰正式文件、不更新缓存），全部成功后阶段二统一 rename 提交。
      // 此前逐节点边算边写，中途 _materializeDiffs 抛错（A11 文本不可重建）
      // 即"半重链"：已写节点指向新链、未写节点仍指向被删节点。
      String? prevId;
      for (final cp in remaining) {
        final tree = await _loadTree(cp.id);
        final prevTree = prevId == null
            ? <String, String>{}
            : await _loadTree(prevId);
        final changes = await _materializeDiffs(
          changes: _diffTrees(prevTree, tree),
          prevFiles: prevTree,
          currentFiles: tree,
          prevId: prevId,
          currentId: cp.id,
        );
        final versions = _versionsDir;
        if (versions != null) {
          final target = File(p.join(versions.path, 'diffs', '${cp.id}.json'));
          final content = jsonEncode({
            'id': cp.id,
            'prevId': prevId,
            'changes': changes.map((e) => e.toJson()).toList(),
          });
          final tmp = File(
            '${target.path}.${DateTime.now().microsecondsSinceEpoch}-${_rng.nextInt(1 << 32)}.tmp',
          );
          staged.add((
            tmp: tmp,
            target: target,
            content: content,
            id: cp.id,
            changes: changes,
          ));
        } else {
          staged.add((
            tmp: File(''),
            target: File(''),
            content: '',
            id: cp.id,
            changes: changes,
          ));
        }
        prevId = cp.id;
      }
      // 阶段二：先写全部 tmp（到此为止任何失败都不改正式文件），再统一 rename。
      for (final s in staged) {
        if (s.content.isEmpty) continue;
        await s.tmp.writeAsString(s.content, flush: true);
      }
      // F6：提交回滚快照——逐个 rename 中途失败（AV/索引器占用重试耗尽）
      // 此前留"半新半旧"混合链：已 rename 的 diff 指向新链、未 rename 的
      // 仍指向被删节点（manifest 尚未更新），与自述的 2PC 原子承诺不符。
      // 现 rename 前存各 target 原内容（null=原不存在），失败即原子写回
      // /删除，整组回到旧链（同 _commitOps originals 回滚口径）。
      final originalContents = <String, String?>{};
      // D15：有界读超限的目标集合——回滚时保留 rename 后现场（orig 语义
      // null=原不存在会触发删除，超限文件绝不能走该分支）。
      final oversizedRollback = <String>{};
      for (final s in staged) {
        if (s.content.isEmpty) continue;
        // D15：回滚快照有界读——_materializeDiffs(lossy:false) 的完整 diff
        // 可达数 MB，逐个全量 readAsString 无上限。
        if (await s.target.exists()) {
          final bounded =
              await CheckpointStore.readFileBounded(s.target, 2 * 1024 * 1024);
          if (bounded == null) {
            oversizedRollback.add(s.target.path);
            continue;
          }
          originalContents[s.target.path] = utf8.decode(
            bounded,
            allowMalformed: true,
          );
        } else {
          originalContents[s.target.path] = null;
        }
      }
      final renamed = <String>[];
      try {
        for (final s in staged) {
          if (s.content.isEmpty) continue;
          try {
            await s.tmp.rename(s.target.path);
            renamed.add(s.target.path);
          } catch (e) {
            // rename 失败：重试数次（AV/索引器占用）后放弃，tmp 由 finally 清。
            Object? lastError = e;
            for (final wait in [
              const Duration(milliseconds: 10),
              const Duration(milliseconds: 40),
              null,
            ]) {
              if (wait != null) await Future<void>.delayed(wait);
              try {
                await s.tmp.rename(s.target.path);
                lastError = null;
                renamed.add(s.target.path);
                break;
              } catch (e2) {
                lastError = e2;
              }
            }
            if (lastError != null) {
              throw StateError('重链 diff 提交失败：${s.target.path}：$lastError');
            }
          }
        }
      } catch (_) {
        // F6：整组回滚到旧链后再抛错（ manifest 尚未更新，旧链=self-consistent）。
        for (final path in renamed) {
          try {
            // D15：有界读超限的目标保留 rename 后现场——originalContents
            // 无该条目是超限跳过而非"原不存在"，走 null 分支会误删。
            if (oversizedRollback.contains(path)) continue;
            final orig = originalContents[path];
            if (orig == null) {
              final f = File(path);
              if (await f.exists()) await f.delete();
            } else {
              await _writeFileAtomic(File(path), orig);
            }
          } catch (_) {}
        }
        rethrow;
      }
      // 提交成功后才更新缓存与正式状态。
      for (final s in staged) {
        _diffCache[s.id] = s.changes.cast();
      }
      _boundVersionCaches();
      // R5：先落盘 manifest（指向已移除被删节点的剩余集），再删被删
      // 节点文件——旧顺序“删文件→存 manifest”在删后存前崩溃即悬指缺失 tree。
      // B6：摘除节点到保存之间用墓碑挡住合并回灌（磁盘 manifest 仍含被删
      // 节点），否则被删节点被当作"磁盘多出的节点"复活，上限 GC 永不生效。
      _checkpoints.removeWhere((e) => safeIds.contains(e.id));
      _pendingDropTombstones = safeIds;
      try {
        await _saveManifest();
      } finally {
        _pendingDropTombstones = const <String>{};
      }
      for (final id in safeIds) {
        await _deleteVersionArtifacts(id);
      }
      try {
        await gcBlobs();
      } catch (_) {}
      notifyVersionChanged();
    } finally {
      // R-DROP-2PC：任何路径退出清理残留 tmp（提交失败/中断均不污染 diffs 目录）。
      try {
        for (final s in staged) {
          if (s.content.isEmpty) continue;
          if (await s.tmp.exists()) await s.tmp.delete();
        }
      } catch (_) {}
      if (owned) {
        _busy = false;
        notifyVersionChanged();
      }
    }
  }

  /// B7 锁下的整库清空。Windows 限制：递归删除无法移除本进程持有的
  /// `manifest.lock` 开句柄（errno 32；POSIX 允许删开文件故原实现
  /// 三平台一致）。分阶段：持锁删非锁内容 → 解锁关锁 → 删残余目录。
  /// 关锁后仅剩最后一次 rmdir 的毫秒级窗口，跨进程保护面与原实现
  /// 实质一致；rmdir 失败不阻塞清库（bindProject 会重建版本目录）。
  Future<void> _clearVersionsDirUnderLock(
    Directory versions,
    RandomAccessFile? lock,
  ) async {
    try {
      await for (final e in versions.list(followLinks: false)) {
        if (p.basename(e.path) == 'manifest.lock') continue;
        try {
          await e.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
    try {
      lock?.unlockSync();
    } catch (_) {}
    try {
      await lock?.close();
    } catch (_) {}
    try {
      await versions.delete(recursive: true);
    } catch (e) {
      try {
        AppLogger.instance.warn('checkpoint', '清库残余目录删除失败：$e');
      } catch (_) {}
    }
  }

  Future<void> clearAll() async {
    // D7-4：在途 restore/checkpoint 时拒绝清库——先于任何删除动作，
    // 否则版本库在恢复中途被整目录删除，_commitOps 继续执行旧 ops。
    // R-CLEAR-BUSY：反向防护——清库进入即占 _busy，exists/delete 的
    // await 窗口内 restore/checkpoint/revert 一律被拒或排队，
    // 不再出现"边删库边落盘"的半库撕裂。
    if (_busy) throw StateError('版本操作进行中，请稍后再试');
    _busy = true;
    // B7：整目录递归删除纳入 manifest 跨进程锁——此前仅 manifest 写有锁，
    // 清库与他进程 checkpoint 的 manifest 保存无互斥，"边删边保存"可撕裂出
    // 悬指 manifest/半库。删除前取锁（5s 轮询；取不到按尽力而为降级并 warn，
    // 不阻塞清库主流程）。
    final versionsForLock = _versionsDir;
    RandomAccessFile? clearLock;
    if (versionsForLock != null) {
      clearLock = await CheckpointStore._acquireManifestLock(versionsForLock);
      if (clearLock == null) {
        AppLogger.instance.warn(
          'checkpoint',
          '清库未取得 manifest 跨进程锁，按尽力而为降级执行',
        );
      }
    }
    try {
      final versions = _versionsDir;
      if (versions != null && await versions.exists()) {
        await _clearVersionsDirUnderLock(versions, clearLock);
      }
      // R8-01：清版本库是恢复类写盘终态，推进世代唤醒写盘侧排队者，
      // 否则排队者卡满 30s 超时才放行。
      _bumpRestoreGen();
      notifyVersionChanged();
      // A2-10：重绑在 _busy 释放前完成——此前 finally 先置 _busy=false，
      // bindProject 前的异步窗口内并发 checkpoint 落盘的新节点随后被
      // 重绑清出内存（磁盘 manifest 尚在，属一致性毛刺）。借位重入
      // bindProject 的 _busy 拒收（B1 机制，restore 同款）。
      _busyBorrow++;
      try {
        await bindProject(_rootPath);
      } finally {
        _busyBorrow--;
      }
    } finally {
      _busy = false;
      // B7：释放在删除前取得的跨进程锁（finally 保证删库抛错也释放）。
      try {
        clearLock?.unlockSync();
      } catch (_) {}
      try {
        await clearLock?.close();
      } catch (_) {}
    }
    notifyVersionChanged();
  }
}
