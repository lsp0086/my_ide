part of 'checkpoint_store.dart';

/// 工作区同步/写盘原子提交、漂移检测与回退前安全备份
extension CheckpointStoreRestore on CheckpointStore {
  /// 回退同步落盘前的漂移复检（C7 写分支补齐）：安全快照到实际落盘之间
  /// 隔着 materialize/relink/manifest/GC 数秒窗口，窗口内的用户/自动保存
  /// 改动会被旧版本内容静默覆盖且不在任何版本节点中（无痕丢失）。
  /// [expectLiveHash] 为回退开始时该路径的已记录现场 hash（安全节点树，
  /// 缺失时最近记录树），由调用方在重写历史**之前**捕获——单文件回退会
  /// 重写 tree/diff，重写后旧内容可能不再被任何 tree 引用，"任意记录"
  /// 基准会把合法回退误判为漂移。落盘/删除前盘上内容必须仍等于该基准；
  /// 不一致即窗口内出现未记录改动，fail-closed 中止。基准与盘上均无文件
  /// （全新创建场景）无需保护，放行。
  Future<void> _recheckRevertSyncTargetOrAbort(
    File target,
    String relativePath,
    String? expectLiveHash,
  ) async {
    String? liveHash;
    if (await target.exists()) {
      try {
        final bytes = await CheckpointStore.readFileBounded(
          target,
          2 * 1024 * 1024,
        );
        if (bytes != null) liveHash = sha1.convert(bytes).toString();
      } catch (_) {}
      if (liveHash == null) {
        throw StateError('回退同步窗内文件不可读（可能被外部修改），已中止避免丢写：$relativePath');
      }
    }
    if (liveHash == expectLiveHash) return;
    throw StateError('回退同步窗内工作区被外部修改（内容未记录），已中止避免丢写：$relativePath');
  }

  /// 回退开始时该路径的已记录现场 hash：优先安全节点树，缺失（checkpoint
  /// 失败被吞/无漂移未建节点）时取最近包含该路径的记录树。必须在重写
  /// 历史（revertSingleFile 的 tree/diff 重写）之前调用。
  Future<String?> _recordedLiveHashAtRevertStart(
    String relativePath, {
    String? safetyId,
  }) async {
    if (safetyId != null) {
      try {
        return (await _loadTree(safetyId))[relativePath];
      } catch (_) {}
    }
    // 最新优先：_orderedOldToNew 为旧→新，倒序取最近包含该路径的记录树。
    final newestFirst = _orderedOldToNew().reversed.toList(growable: false);
    for (final e in newestFirst) {
      try {
        final t = await _loadTree(e.id);
        if (t.containsKey(relativePath)) return t[relativePath];
      } catch (_) {}
    }
    return null;
  }

  Future<void> _syncPathToLatest(
    String relativePath, {
    String? excludeId,
    String? expectLiveHash,

    /// A2-6：预演"重写后最新 tree"——单文件/单块回退改为先动盘后写史时，
    /// 由调用方传入按重写结果推导的最新 tree（重链只改 diff 不改各节点
    /// tree：唯一变化是目标节点换新 tree 或被删除）。非空时不再从链上加载
    /// 最新 tree，其余口径（C7 复检/直通保护/门禁）不变。
    Map<String, String>? previewLatestTree,
  }) async {
    final root = _rootPath;
    if (root == null) return;
    // 毒化 path 防护：diffs 里的 crafted path（如 ../../x）不得删出区外，
    // 此前删除分支不走 _commitOps 门禁，直接拼接删除。
    if (!_isSafeRestoreRel(root, relativePath)) return;
    final ordered = _orderedOldToNew()
        .where((e) => e.id != excludeId)
        .toList(growable: false);
    // 排除安全节点后有效历史为空：说明回退删光了版本链，
    // 此时保持现场（安全节点内容）不动，不删文件，避免数据丢失。
    final effective = ordered.isEmpty && excludeId != null
        ? _orderedOldToNew()
              .where((e) => e.id == excludeId)
              .toList(growable: false)
        : ordered;
    final latestTree =
        previewLatestTree ??
        (effective.isEmpty
            ? <String, String>{}
            : await _loadTree(effective.last.id));
    if (!latestTree.containsKey(relativePath)) {
      final target = File(p.join(root, relativePath));
      if (await target.exists()) {
        // R-SYNC-DEL-2MB：删除分支同享大文件直通保护（与下方写分支、
        // checkpoint、restore 同口径）——用户在版本删除后又把该路径
        // 涨超 2MB（日志/数据重建）时不得静默删除，只跳过并留痕。
        // 毒化 path 二次复检：与 _commitOps 双检口径对齐。
        if (!_isSafeRestoreRel(root, relativePath)) return;
        try {
          if (await target.length() > 2 * 1024 * 1024) {
            AppLogger.instance.warn(
              'checkpoint',
              '回退同步跳过删超2MB大文件：$relativePath',
            );
            return;
          }
        } catch (_) {}
        // 测试钩子：删除漂移复检前注入（备份→删除窗口无法定时命中）。
        if (CheckpointStore.debugBeforeRevertSyncDelete != null) {
          try {
            await CheckpointStore.debugBeforeRevertSyncDelete!(relativePath);
          } catch (_) {}
        }
        // C7：删除前漂移复检（与 _commitOps 删除复检同口径）——安全备份
        //（safetyId）之后到删除前的窗口内，文件被改/换链而未记录时直删
        // 会无痕丢弃这些改动。重读比对 safetyId tree 中该路径 hash，漂移
        // 即中止；备份 tree 不含该路径而盘上存在（备份后新建）同样按漂移
        // 中止，读失败 fail-closed 不删。
        if (excludeId != null) {
          String? safetyHash;
          try {
            safetyHash = (await _loadTree(excludeId))[relativePath];
          } catch (_) {}
          String? liveHash;
          try {
            final bytes = await CheckpointStore.readFileBounded(
              target,
              2 * 1024 * 1024,
            );
            if (bytes != null) liveHash = sha1.convert(bytes).toString();
          } catch (_) {}
          if (liveHash == null || liveHash != safetyHash) {
            throw StateError('回退同步窗内工作区被外部修改，已中止删除避免丢写：$relativePath');
          }
        } else {
          // C7 补齐：无安全节点（checkpoint 失败被吞）时按回退开始时的
          // 已记录现场复检——窗口内未记录改动直删会无痕丢失。
          await _recheckRevertSyncTargetOrAbort(
            target,
            relativePath,
            expectLiveHash,
          );
        }
        await target.delete();
      }
      return;
    }
    final payload = await _filePayload(
      path: relativePath,
      hash: latestTree[relativePath],
      // A2-6：previewLatestTree 场景下 effective 可能为空（预演 tree 来自
      // 安全节点兜底），versionId 提示仅影响重建链扫描起点，置 null 安全。
      versionId: effective.isEmpty ? null : effective.last.id,
    );
    final bytes =
        payload.bytes ??
        (payload.text != null ? utf8.encode(payload.text!) : null);
    // R2-CK4：缺失抛错不谎报成功——此前静默return，调用方仍return true，
    // UI显示回退成功但磁盘未动。现抛错由调用方转失败提示。
    if (bytes == null) {
      throw StateError('版本数据缺失，无法回退：$relativePath');
    }
    // D7-2：大文件直通保护（与 checkpoint :543、restore :1440 同口径）——
    // 盘上文件已被用户涨超 2MB 时跳过覆写，不用旧的小文件内容覆盖大文件。
    try {
      final target = File(p.join(root, relativePath));
      if (await target.exists() && await target.length() > 2 * 1024 * 1024) {
        AppLogger.instance.warn('checkpoint', '回退同步跳过超2MB大文件：$relativePath');
        return;
      }
    } catch (_) {}
    // C7 写分支补齐：落盘前复检盘上内容已在版本链中记录（安全快照→落盘
    // 窗口内的未记录改动不得被旧版本内容静默覆盖）。
    // 测试钩子：漂移复检前注入（备份→落盘窗口无法定时命中，同上惯例）。
    if (CheckpointStore.debugBeforeRevertSyncWrite != null) {
      try {
        await CheckpointStore.debugBeforeRevertSyncWrite!(relativePath);
      } catch (_) {}
    }
    await _recheckRevertSyncTargetOrAbort(
      File(p.join(root, relativePath)),
      relativePath,
      expectLiveHash,
    );
    // B2：单文件路径字节量小，经惰性加载器走同一 _commitOps 通道。
    await _commitOps([_WsOp.write(relativePath, () async => bytes)]);
  }

  Future<void> _applyChangesToWorkspace(
    List<FileChange> changes, {
    // R20-D3：redo 回放传入复检时树快照——_commitOps 提交期逐文件比对
    // 基线（R1-B2），复检→rename 窗口内外部写入不再被静默覆盖。
    Map<String, String>? baseline,
  }) async {
    final root = _rootPath;
    if (root == null) return;
    // B2：逐文件流水线——ops 只记路径+惰性加载器；读 blob/读当前内容+
    // 套 diff 的字节在 staging 阶段逐文件产生并释放，不再为整个 patch
    // 预构建 bytes 列表全量驻留内存。缺失判定统一收口到 _commitOps
    // 的 missing（rename 前中止，回滚语义不变）。
    final ops = <_WsOp>[];
    for (final c in changes) {
      if (c.type == 'deleted') {
        // N7：>2MB 直通保护对称——restore 删大文件被跳过（1730-1740），
        // redo 回放同样跳过（restore 没动它，回放也不动）。
        try {
          final f = File(p.join(root, c.path));
          if (await f.exists() && await f.length() > 2 * 1024 * 1024) {
            continue;
          }
        } catch (_) {}
        ops.add(_WsOp.delete(c.path));
        continue;
      }
      // N7：>2MB modified/added 文本文件跳过——redo.json 跨重启后
      // patch 可注入任意大文件，readAsString 全文进内存可 OOM。与 restore
      // 直通保护对称（restore 没写它，回放也不写）。
      if (!c.binary) {
        try {
          final f = File(p.join(root, c.path));
          if (await f.exists() && await f.length() > 2 * 1024 * 1024) {
            continue;
          }
        } catch (_) {}
      }
      if (c.binary) {
        ops.add(
          _WsOp.write(c.path, () async {
            if (c.hash == null) return null;
            final bytes = await _readBlobBytes(c.hash!);
            // B2：redo 二进制回放前 sha1 复核——blob 经篡改/损坏时直接
            // 写回会把错误内容落入工作区（内容寻址完整性防线，与 loader
            // 的 D5 同口径），不符即抛错按 missing 中止本轮。
            if (bytes != null && sha1.convert(bytes).toString() != c.hash) {
              throw StateError('版本数据 blob 校验失败：${c.hash}');
            }
            return bytes;
          }),
        );
        continue;
      }
      late final _WsOp textOp;
      textOp = _WsOp.write(c.path, () async {
        final file = File(p.join(root, c.path));
        var current = '';
        if (await file.exists()) {
          // B6：读取有界化（2MB+1）——上方 2MB 判定与读取之间文件被涨大
          // （TOCTOU）时按大文件直通口径跳过本条（与 precheck 命中同结果），
          // 不再 readAsString 全量进内存。
          final bounded = await CheckpointStore.readFileBounded(
            file,
            2 * 1024 * 1024,
          );
          if (bounded == null) {
            AppLogger.instance.warn(
              'checkpoint',
              'Redo 回放读入超2MB，按大文件直通跳过：${c.path}',
            );
            // B2：直通跳过经 op.skip 信号（不写不删），不按 missing 中止。
            textOp.skip = true;
            return null;
          }
          current = utf8.decode(bounded);
        }
        final next = _applyUnifiedDiff(
          c.type == 'added' ? '' : current,
          c.diff,
          validateContext: c.type != 'added',
        );
        return utf8.encode(next);
      });
      ops.add(textOp);
    }
    await _commitOps(ops, baseline: baseline);
  }

  Future<void> _replaceOver(File tmp, File target, {int? modeAtRecheck}) async {
    // 权限保留：覆盖前记下完整 permission bits，rename 后 chmod 复原。
    // R1-B3：此前只补可执行位——0600 私钥/凭据恢复后被放宽为 0644
    // （同机其他用户可读），0750 被放大为 0755。现按原 mode 整体复原
    //（st_mode & 0o7777，Windows 无 POSIX mode 跳过）。
    // R20-D6：chmod 不再逐文件 fork——登记到 _pendingChmods，提交收尾
    // 单次批量执行（5000 文件恢复此前 5000 次进程创建，数十秒纯开销）。
    // B14：[modeAtRecheck] 为调用方漂移复检同拍读到的 mode——优先采用，
    // 不在 rename 前新开 stat 窗口（复检后 gate/hook/rename 间的 await
    // 点内换文件/换权限即按错误 mode 复原）。
    int? originalMode = modeAtRecheck;
    try {
      if (originalMode == null &&
          !Platform.isWindows &&
          await target.exists()) {
        originalMode = (await target.stat()).mode & 0xFFF;
      }
    } catch (_) {}
    // R1-Win同口径：Windows三步原子（目标→.bak→新→目标→删bak），
    // 与agent_tools._writeFileAtomic一致，崩溃窗口不丢版本文件。
    File? bak;
    if (Platform.isWindows && await target.exists()) {
      bak = File('${target.path}.myide-bak');
      try {
        if (await bak.exists()) await bak.delete();
      } catch (_) {}
      await target.rename(bak.path);
    }
    try {
      await tmp.rename(target.path);
    } catch (e) {
      if (bak != null && await bak.exists()) {
        try {
          await bak.rename(target.path);
        } catch (_) {}
      }
      rethrow;
    }
    if (bak != null && await bak.exists()) {
      try {
        await bak.delete();
      } catch (_) {}
    }
    if (!Platform.isWindows && originalMode != null) {
      _pendingChmods.add((target.path, originalMode));
      return;
    }
    // B45：恢复重建"原本不存在"的文件（originalMode 缺失）时权限回落
    // 至 umask 默认（通常 0644）——曾以 0600 保存的私钥/凭据被删除后
    // 经版本恢复重建，同机其他用户可读。敏感命名（.pem/.key/.p12/
    // id_rsa/.env 等，与 secret_vault 敏感判定同口径）统一收敛 0600。
    if (Platform.isWindows) return;
    if (_isSensitiveFileName(p.basename(target.path))) {
      _pendingChmods.add((target.path, 384)); // 384 = 0o600 十进制
    }
  }

  /// C6：bindProject 回迁 Windows 三步覆盖崩溃残留的 `*.myide-bak`——
  /// 崩在 target→bak 后 tmp→target 前则 target 缺失，恢复 bak 回 target；
  /// 崩在 tmp→target 后删 bak 前则两全，丢弃 bak。扫描口径与快照一致
  ///（跳过忽略目录），单条失败不阻塞绑定。
  Future<void> _reconcileBakResidue() async {
    final root = _rootPath;
    if (root == null) return;
    // B4：固定名（无 nonce 段）残留提示不自动处理——无法区分用户自建的
    // 同名文件，此前无差别清扫/按 lastIndexOf 误剥会把用户文件错位回迁
    // 甚至删除；残留留痕交人工确认，误删代价高于残留提示。
    void warnFixedResidue(String name) {
      try {
        AppLogger.instance.warn(
          'checkpoint',
          '发现固定名侧车残留 $name（无 nonce 段，无法确认归属），'
              '已保留不自动处理：请人工确认后清理',
        );
      } catch (_) {}
    }

    try {
      await for (final e in Directory(
        root,
      ).list(recursive: true, followLinks: false)) {
        if (e is! File) continue;
        final rel = p.relative(e.path, from: root);
        final name = p.basename(rel);
        // R20-D5：.myide-orig（回滚原件 sidecar）崩溃残留——提交收尾正常
        // 删除，kill -9 残留绑定项目时统一回收（sidecar 内容即覆盖前
        // 原件：target 缺失可回迁，target 存在则丢弃）。
        if (name.endsWith('.myide-orig')) {
          // B4：仅处理带 nonce 结构的侧车（`<target>.<micros>-<rand>.myide-orig`，
          // 与生成侧 _commitOps 唯一名同构）；固定名残留提示不自动处理。
          var targetRel = rel.substring(0, rel.length - '.myide-orig'.length);
          if (targetRel.isEmpty || targetRel.endsWith(p.separator)) continue;
          final nonceM = RegExp(
            r'\.\d{15,17}-[0-9a-z]+$',
          ).firstMatch(targetRel);
          if (nonceM == null) {
            warnFixedResidue(name);
            continue;
          }
          targetRel = targetRel.substring(0, nonceM.start);
          if (targetRel.isEmpty || targetRel.endsWith(p.separator)) continue;
          try {
            final target = File(p.join(root, targetRel));
            if (await target.exists()) {
              await e.delete();
            } else {
              await e.rename(p.join(root, targetRel));
            }
          } catch (_) {}
          continue;
        }
        // B43：`.myide-restore` 恢复暂存侧车崩溃残留——_replaceOver 写
        // tmp 与 rename 之间被 kill -9/断电打断时，工作区残留
        // `<target>.<micros>-<rand>.myide-restore`：进程内成功/失败路径
        // 都会清，但崩溃残留此前无任何 sweeper 覆盖（_gcStaleTempFiles
        // 只扫 versions 目录），文件树（_readDirectoryIsolate 不过滤）
        // 会持续显示垃圾文件。此处同口径回收：target 缺失则暂存即恢复
        // 中的最新内容可回迁，target 存在则丢弃。
        if (name.endsWith('.myide-restore')) {
          var targetRel = rel.substring(
            0,
            rel.length - '.myide-restore'.length,
          );
          if (targetRel.isEmpty || targetRel.endsWith(p.separator)) continue;
          // 非空侧车多为进程内中间态：非空文件名结构同 myide-bak 的非空段
          // 剥离（严格结构匹配）。B4：无 nonce 段的固定名残留提示不自动处理。
          final nonceM = RegExp(
            r'\.\d{15,17}-[0-9a-z]+$',
          ).firstMatch(targetRel);
          if (nonceM == null) {
            warnFixedResidue(name);
            continue;
          }
          targetRel = targetRel.substring(0, nonceM.start);
          if (targetRel.isEmpty || targetRel.endsWith(p.separator)) continue;
          try {
            final target = File(p.join(root, targetRel));
            if (await target.exists()) {
              await e.delete();
            } else {
              await e.rename(p.join(root, targetRel));
            }
          } catch (_) {}
          continue;
        }
        if (!name.endsWith('.myide-bak')) continue;
        if (CheckpointStore._isSnapshotSkipped(rel)) continue;
        var targetRel = rel.substring(0, rel.length - '.myide-bak'.length);
        if (targetRel.isEmpty || targetRel.endsWith(p.separator)) continue;
        // A4：写通道（_writeBytesAtomic）/补丁通道（_replaceOver）的备份名
        // 带 nonce（`<target>.<micros>-<rand>.myide-bak`），恢复/内存/待办
        // 通道为固定名（`<target>.myide-bak`）——nonce 段按严格结构匹配才
        // 剥离，原名本身含点号时不受影响；误剥会把原名截短回迁错文件。
        // B4：无 nonce 段的固定名残留提示不自动处理（无法区分用户自建
        // 同名文件，误删/错位回迁代价高于残留提示）。
        final nonceM = RegExp(r'\.\d{15,17}-[0-9a-z]+$').firstMatch(targetRel);
        if (nonceM == null) {
          warnFixedResidue(name);
          continue;
        }
        targetRel = targetRel.substring(0, nonceM.start);
        if (targetRel.isEmpty || targetRel.endsWith(p.separator)) continue;
        try {
          final target = File(p.join(root, targetRel));
          if (await target.exists()) {
            await e.delete(); // 两全：target 已是新版，丢弃残留 bak
          } else {
            await e.rename(p.join(root, targetRel)); // 缺失：回迁恢复
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 恢复路径门禁：拒绝对路径/`..` 越界/空路径/链接侧车文件，
  /// 与 WorkspaceFs.zoneOf 基准一致。版本文件被篡改或拷贝不可信项目
  /// 注入 `../../` 时在此拦截，不再直写区外。
  /// 另拦截父目录链接逃逸、版本库自毁（.my_ide/versions）。
  /// D3-S1：通用敏感名过滤（.gitignore/.env/.git 配置等）不再用于本
  /// 门禁——capture 侧从不排除这些文件（树里一直有它们的 hash），
  /// 此前 loadTree/恢复侧却过滤，口径不对称导致：非 force 恢复恒拒、
  /// force 恢复抛 StateError、空 diff、Redo 写空。修复后本门禁只保留
  /// .my_ide（回收站豁免）/越界/链接/自毁四类拦截，与 capture 统一。
  bool _isSafeRestoreRel(
    String root,
    String rel, {
    bool allowFinalLink = false,
  }) {
    if (rel.isEmpty) return false;
    if (p.isAbsolute(rel)) return false;
    if (_isTempSidecar(rel)) return false;
    final normalized = p.normalize(rel);
    if (normalized == '.' || normalized.startsWith('..')) return false;
    if (normalized.split(p.separator).contains('..')) return false;
    // 版本库自毁拦截：crafted tree/diff 此前可覆盖 manifest/redo/blob。
    // .my_ide/trash/ 豁免：回收站恢复走同一恢复出口（其内容即被删文件）。
    final lower = normalized.replaceAll('\\', '/').toLowerCase();
    if (lower == '.my_ide' ||
        lower == '.my_ide/versions' ||
        lower.startsWith('.my_ide/versions/')) {
      return false;
    }
    if (lower.startsWith('.my_ide/') && !lower.startsWith('.my_ide/trash/')) {
      return false;
    }
    final abs = p.normalize(p.join(root, normalized));
    final rootNorm = p.normalize(root);
    if (abs != rootNorm && !p.isWithin(rootNorm, abs)) return false;
    // 写恢复拒 symlink：目标现为链接时读跟随、写替换分裂，必须中止。
    // 删除恢复允许最终路径是链接，由 _commitOps 跳过删除并留痕；父目录
    // 链接仍在下方统一拒绝，不会因此写/删区外目标。
    try {
      final type = FileSystemEntity.typeSync(abs, followLinks: false);
      if (type == FileSystemEntityType.link && !allowFinalLink) return false;
      // 父目录链同样拦截：a/link->/etc 时 `a/link/file` 词法在区内，
      // 此前 parent.create+write 会跟随出狱。
      var dir = Directory(p.dirname(abs));
      final rootReal = WorkspaceFs.realpathOf(rootNorm);
      // D25：父链判定按轮缓存——restore 数千文件时每算子最多 32 次
      // typeSync、_commitOps 每算子调用两遍，全部同步 IO 跑在 UI isolate
      // 可卡秒级。调用方（_commitOps）按轮开启缓存：同一恢复轮内父目录
      // 链接状态视为稳定（窗口内换链属攻击场景，门禁预检+rename 前双检
      // 的时间窗本就依赖该假设）。缓存只跳过 typeSync，仍逐级走完整链
      // ——中途命中 true 不代表更上层目录已验证。
      final parentCache = CheckpointStore._safeRestoreParentCache;
      // B2-4：父链上溯必须到达根；此前 for(i<32) 之后无条件 return true，
      // 32 层以上路径直接 fail-open（深层 symlink 逃逸）。改为 while 全链
      // 上溯，未到根（到文件系统根/异常环）一律 fail-closed。
      var depth = 0;
      while (true) {
        if (dir.path == rootNorm || dir.path == rootReal) break;
        if (depth++ > 512) return false;
        final hit = parentCache?[dir.path];
        if (hit != true) {
          try {
            final t = FileSystemEntity.typeSync(dir.path, followLinks: false);
            if (t == FileSystemEntityType.link) {
              if (parentCache != null) parentCache[dir.path] = false;
              return false;
            }
            if (parentCache != null) parentCache[dir.path] = true;
          } catch (_) {
            // R1-A4 fail-closed：探测异常按可疑拒绝，不再 break 放行。
            return false;
          }
        }
        final parent = p.dirname(dir.path);
        if (parent == dir.path) return false;
        dir = Directory(parent);
        if (!p.isWithin(rootNorm, dir.path) && dir.path != rootNorm) {
          return false;
        }
      }
    } catch (_) {
      // R1-A4 fail-closed：外层异常同样拒绝。
      return false;
    }
    return true;
  }

  /// 最近一次被版本系统记录的状态索引：path → 所有版本 tree 里出现过的 hash。
  /// 仅在存在未记录漂移候选时才构建（复用 _treeCache，成本可控）。
  Future<Map<String, Set<String>>> _recordedHashesByPath() async {
    final out = <String, Set<String>>{};
    for (final cp in _checkpoints) {
      try {
        final tree = await _loadTree(cp.id);
        tree.forEach((path, hash) {
          (out[path] ??= <String>{}).add(hash);
        });
      } catch (_) {}
    }
    return out;
  }

  /// A4：找出本次恢复将改写、但盘上内容未被版本系统记录的文件。
  /// 判定口径：盘上 hash 与最新节点 tree 不一致，且也不在任何历史 tree 中
  /// （历史 tree 出现过即"已被记录"，如上一次 restore 留下的现场）——
  /// 这正是"用户在快照后改动过且未被版本系统记录"的集合。
  /// >2MB 大文件由直通保护保证不写不删，无需拒绝；基线不可读时不拒绝，
  /// 交给 Redo 保险与漂移复检兜底。
  Future<Set<String>> _unrecordedDriftPaths({
    required Map<String, String> desired,
    required Map<String, String> current,
  }) async {
    final root = _rootPath;
    if (root == null || _checkpoints.isEmpty) return {};
    Map<String, String> newest;
    try {
      // manifest 数组头即最新节点：其 tree 是最近一次被记录的现场。
      newest = await _loadTree(_checkpoints.first.id);
    } catch (_) {
      return {};
    }
    Map<String, Set<String>>? recorded;
    final refused = <String>{};
    for (final path in {...desired.keys, ...current.keys}) {
      final cur = current[path];
      final des = desired[path];
      // 本次恢复不会改写的文件无需拒绝。
      if (cur != null && cur == des) continue;
      try {
        final f = File(p.join(root, path));
        if (await f.exists() && await f.length() > 2 * 1024 * 1024) continue;
      } catch (_) {}
      if (cur == newest[path]) continue;
      if (cur != null) {
        recorded ??= await _recordedHashesByPath();
        if (recorded[path]?.contains(cur) == true) continue;
      }
      refused.add(path);
    }
    return refused;
  }

  /// 回退前把磁盘漂移（未进版本的改动）先记一个安全节点，
  /// 避免目标态由版本树推导时覆盖用户已落盘的编辑。
  /// 无漂移时 checkpoint() 返回 null，开销只是一次目录扫描。
  /// 返回新节点 id（无漂移返回 null）：调用方在重链/同步时必须排除它，
  /// 否则"同步到最新"会把刚备份的现场又写回去，回退失效。
  /// 安全节点保留在版本链中，可从版本面板再恢复。
  /// [allowBusyOwner] 为 true 时允许在外层已占 _busy 的情况下记安全节点：
  /// 外层先占位防并发，内层 checkpoint 借位执行后恢复占位，不真正释放。
  Future<String?> _safetyCheckpointIfDrifted({
    bool allowBusyOwner = false,
  }) async {
    // B1：外层已占 _busy 时经私有 _checkpointBorrowed 借位执行——_busy
    // 全程不动，且不再自增 _busyBorrow（计数仅保留 clearAll→bindProject
    // 重绑借位）：借位窗口内 _lockedForOthers 恒为 true，公共 checkpoint()
    // 按其排队，第二路 revert/restore/bindProject 一律按在途拒绝/排队，
    // 杜绝借位窗口内的任何并发落盘。
    // A2-5：不再吞异常——安全检查点建不起来（磁盘满/权限等）必须让调用方
    // 中止回退（fail-closed），null 仅保留"无漂移无节点"语义；异常吞掉后
    // 回退照常执行会覆盖未备份的用户改动（fail-open）。调用方（revert 侧
    // 三处）按"保险建不起来即中止"同口径处理（对齐 restore :617-620）。
    if (allowBusyOwner && _busy) {
      final cp = await _checkpointBorrowed(
        owner: this,
        message: '回退前自动备份',
        kind: 'auto-backup',
      );
      return cp?.id;
    }
    final cp = await checkpoint(message: '回退前自动备份', kind: 'auto-backup');
    return cp?.id;
  }

  /// B3-6：AI 动手前为用户的脏变更落一个版本库快照点（Aider dirty
  /// commits 思想 https://aider.chat/docs/git.html ；不写用户 git 历史、
  /// 非可选——每个 Agent 轮首调用，干净工作区零开销零节点）。
  ///
  /// 语义：本层与上一个版本 node 有差量（用户的新增/修改未提交，无论
  /// 是否 git 仓库）即记一个 `auto-backup` 节点；无差量时 [checkpoint]
  /// 内部短路返回 null（无盘写、无 git 调用）。
  /// 之后 AI 的写盘各自落 ai-edit 节点，用户旧改动始终停在独立节点上：
  /// git stash/diff 可干净分离"用户旧改动 vs AI 新改动"，版本面板恢复
  /// 该快照点即原样找回用户改动（Aider 的 dirty commit 定位，但落在
  /// 自研版本库而非用户 git 历史）。
  Future<String?> safetyCheckpointBeforeAiEdit({String? chatId}) async {
    if (_rootPath == null || _versionsDir == null) return null;
    try {
      final cp = await checkpoint(
        message: 'AI 编辑前自动备份用户脏变更',
        kind: 'auto-backup',
        chatId: chatId,
      );
      return cp?.id;
    } catch (_) {
      // 落备份失败不得阻断 Agent 轮次（无备份只是少一个回退点）。
      return null;
    }
  }

  /// 恢复中止/失败路径统一弹栈回收 Redo 保险（patch+label，基线指纹尚未
  /// 入栈时不涉及）。保险在 restore 准备阶段入栈，此后任何中止都必须回收，
  /// 否则 patch 与 _redoBaseDigests 永久失配（redoLastRestore fail-closed），
  /// 整条 Redo 链当次会话失效。失败仅留痕不阻断原异常上抛。
  Future<void> _discardRedoInsurance() async {
    if (_redoPatches.isEmpty) return;
    _redoPatches.removeLast();
    if (_redoLabels.isNotEmpty) _redoLabels.removeLast();
    try {
      await _saveRedoStack();
    } catch (e) {
      AppLogger.instance.warn('checkpoint', '恢复中止弹栈落盘失败：$e');
    }
  }

  /// 恢复工作区到指定版本。
  /// A4（Aider git 口径）：恢复前逐文件比对盘上内容与版本库已记录状态，
  /// 用户在快照后改动过且未被任何版本记录的文件默认拒绝恢复（不整批失败，
  /// 其余文件正常恢复）；[force] 为 true 时忽略拒绝强制覆盖。
  /// 返回被拒文件路径列表（已排序）；未记录改动的数据安全仍由先行的
  /// Redo 保险兜底，与漂移复检（恢复期间变化即中止）口径互不替代。
  Future<List<String>> restoreWorkspaceTo(
    String versionId, {
    bool force = false,
  }) async {
    if (!CheckpointStore._isSafeVersionId(versionId)) {
      throw StateError('非法版本 id');
    }
    if (_busy) throw StateError('版本操作进行中，请稍后再试');
    final root = _rootPath;
    if (root == null) throw StateError('未打开项目');
    _busy = true;
    // R2-06 restore 写盘互斥+审批不复用：_busy 只拦版本操作不拦 Agent 写盘，
    // 此处登记全局 restore 世代，AgentTools 写盘侧见 restore 在途即排队等待
    // （而非仅事后指纹中止），C/R 安全论文口径：恢复边界必须覆盖写依赖。
    // B5：进入登记全局在途。
    _beginRestore();
    final myGen = _restoreGenLocal;
    notifyVersionChanged();
    // B3-R1：保险入栈后所有中止/失败路径的统一弹栈守卫。此前
    // _saveRedoStack/_captureWorkspace 复检/_unrecordedDriftPaths 等
    // await 抛错时直落 finally，孤儿 patch 留在 _redoPatches——与
    // _redoBaseDigests 永久失配，redoLastRestore 恒 fail-closed，已
    // 成功 restore 的"恢复前现场"一并失去找回手段。本地一次性弹栈
    // （digest 已入栈的同步摘除）保证任何路径只弹本路保险一次。
    var redoDiscarded = false;
    var redoDigestPushed = false;
    Future<void> discardRedoOnce() async {
      if (redoDiscarded) return;
      redoDiscarded = true;
      if (redoDigestPushed) {
        redoDigestPushed = false;
        if (_redoBaseDigests.isNotEmpty) _redoBaseDigests.removeLast();
      }
      try {
        await _discardRedoInsurance();
      } catch (_) {}
    }

    // 高风险前 push：开启时先推远端，失败只记日志不抛错。
    try {
      if (await GitAnchor.prefsPushBeforeRisky()) {
        final pushed = await GitAnchor.maybePushBeforeRisky(root);
        if (!pushed) {
          AppLogger.instance.warn('checkpoint', '恢复前 push 失败，继续本地恢复');
        }
      }
    } catch (_) {}
    try {
      // restore 起点快照钉住：_captureWorkspace → 建 redo 保险 → 应用树
      // 三段之间 Agent/外部写入会让保险与落盘基线分叉（丢写/回滚错位）。
      // _busy 已阻止第二路版本操作，但不阻止 Agent 写盘；此处记录基线
      // 生成时的树指纹，恢复提交按树重算、提交前验证漂移并中止。
      final current = await _captureWorkspace(root);
      final toFiles = await _loadTree(versionId);
      final currentDigest = CheckpointStore._treeDigest(current);
      // 先建立 Redo 保险，失败则中止恢复：
      // 恢复会删除目标树之外的文件，没有 Redo 兜底会造成不可恢复丢失。
      final List<FileChange> reverse;
      try {
        reverse = await _materializeDiffs(
          changes: _diffTrees(toFiles, current),
          prevFiles: toFiles,
          currentFiles: current,
          prevId: versionId,
          currentFromWorkspace: true,
        );
      } catch (e) {
        AppLogger.instance.error('checkpoint', '建立回退保险失败，已中止恢复', e);
        throw StateError('无法建立回退保险，已中止恢复：$e');
      }
      _redoPatches.add(reverse);
      final redoLabel =
          'Restore 前现场 ${DateTime.now().hour.toString().padLeft(2, '0')}:${DateTime.now().minute.toString().padLeft(2, '0')}';
      _redoLabels.add(redoLabel);
      while (_redoPatches.length > 20) {
        _redoPatches.removeAt(0);
        _redoLabels.removeAt(0);
        if (_redoBaseDigests.isNotEmpty) _redoBaseDigests.removeAt(0);
      }
      await _saveRedoStack();
      // S4-4 测试钩子：复检前注入外部改动（建保险→复检窗口漂移）。
      if (CheckpointStore.debugBeforeRestoreRecheck != null) {
        try {
          await CheckpointStore.debugBeforeRestoreRecheck!();
        } catch (_) {}
      }
      // 提交前验证漂移：建保险后工作区若被 Agent/外部改动，
      // redo 保险基于旧现场，直接应用目标树会静默丢写。此时中止恢复，
      // 调用方重试即基于新现场重建保险。
      final recheck = await _captureWorkspace(root);
      if (CheckpointStore._treeDigest(recheck) != currentDigest) {
        // S4-4：中止前弹栈回收——保险已入栈并持久化，留栈则中止后 Redo
        // 对 added 项无上下文校验（validateContext: c.type != 'added'），
        // 可覆盖恢复中止期间的新写入。弹栈并落盘，保持栈与现场一致。
        await discardRedoOnce();
        throw StateError('恢复期间工作区发生变化，已中止恢复避免丢写：请重试');
      }
      // 世代校验：并发第二路 restore 已推进世代时，本路基线已过期，直接中止。
      if (myGen != _restoreGenLocal) {
        // S4-4：同上，中止前弹栈回收（与漂移中止同口径）。
        await discardRedoOnce();
        throw StateError('恢复期间有新恢复启动，已中止旧恢复避免错位');
      }
      // A4：未记录改动文件默认拒绝（force 绕过）。被拒文件钉在当前现场——
      // 不覆写不删除；并从 Redo 保险中剔除（恢复不触碰它们，Redo 才能整体
      // 回放到恢复前现场）。拒绝判定在漂移复检之后：复检保证此刻盘上内容
      // 仍等于 current，逐文件判定才与提交内容一致。
      final refused = <String>[];
      if (!force) {
        refused.addAll(
          await _unrecordedDriftPaths(desired: toFiles, current: current),
        );
        refused.sort();
      }
      var effectiveDesired = toFiles;
      if (refused.isNotEmpty) {
        AppLogger.instance.warn(
          'checkpoint',
          '恢复拒绝覆盖未记录改动 ${refused.length} 个文件：${refused.take(5).join(', ')}',
        );
        effectiveDesired = Map<String, String>.from(toFiles);
        for (final path in refused) {
          final cur = current[path];
          if (cur != null) {
            effectiveDesired[path] = cur;
          } else {
            effectiveDesired.remove(path);
          }
        }
        try {
          final refined = await _materializeDiffs(
            changes: _diffTrees(effectiveDesired, current),
            prevFiles: effectiveDesired,
            currentFiles: current,
            prevId: versionId,
            currentFromWorkspace: true,
          );
          _redoPatches.removeLast();
          _redoLabels.removeLast();
          _redoPatches.add(refined);
          _redoLabels.add(redoLabel);
          await _saveRedoStack();
        } catch (_) {
          // 重建失败保留原全量保险：数据安全优先，Redo 或需漂移校验兜底。
        }
      }
      // B4：落盘前最后一道复检——漂移复检通过到 _applyTreeToWorkspace 之间
      // 仍有耗时窗口（拒绝集计算/Redo 重算落盘），期间外部写入会被目标树
      // 静默覆盖且不在 Redo 保险内。对将被改写/删除的目标文件逐个重读比对
      // hash（>2MB 直通保护不写不删，无需复检），与起点快照不一致即中止恢复。
      final affected = <String>{
        for (final entry in effectiveDesired.entries)
          if (current[entry.key] != entry.value) entry.key,
        ...current.keys.where((rel) => !effectiveDesired.containsKey(rel)),
      };
      for (final rel in affected) {
        if (CheckpointStore.debugModifyBeforeRestoreApply != null) {
          try {
            await CheckpointStore.debugModifyBeforeRestoreApply!(rel);
          } catch (_) {}
        }
        String? live;
        try {
          final target = File(p.join(root, rel));
          if (await target.exists() &&
              await target.length() > 2 * 1024 * 1024) {
            // E6：>2MB 大文件直通保护（与 _applyTreeToWorkspace 同口径：
            // 恢复写侧对 >2MB 目标跳过覆写/跳过删除，live 复检对它无意义）。
            // 早先此处 continue 无留痕，注释却称"live 置空由下方漂移判定
            // 中止恢复"——与该路径实际行为不符（直通跳过即无漂移判定）。
            // 现补 warn 留痕，行为与注释对齐：本路径按大文件直通跳过复检，
            // 覆盖风险由 apply 侧 >2MB 直通保护承担。
            AppLogger.instance.warn(
              'checkpoint',
              '恢复前复检跳过超2MB大文件（直通保护，不覆写不删除）：$rel',
            );
            continue;
          }
          if (await target.exists()) {
            // B6：有界读（2MB+1）——length 判定与读取之间文件被涨大
            // （TOCTOU）时不再 readAsBytes 全量进内存；读入超限按大文件
            // 直通口径跳过复检（与上方 length 门同口径：文件已涨超 2MB，
            // apply 侧直通保护不覆写不删除）。若该 rel 在 current 快照里
            // 有记录 hash（current[rel] 非空），live 保持 null 仍会被下方
            // `live != current[rel]` 判漂移中止；仅"快照无记录 + 盘上大
            // 文件"的组合才静默跳过（apply 侧同样不碰它，无覆盖风险）。
            final bytes = await CheckpointStore.readFileBounded(
              target,
              2 * 1024 * 1024,
            );
            if (bytes == null) {
              AppLogger.instance.warn(
                'checkpoint',
                '恢复前复检读入超2MB，按大文件直通跳过：$rel',
              );
              continue;
            }
            live = sha1.convert(bytes).toString();
          }
        } catch (_) {}
        if (live != current[rel]) {
          // 保险已入栈但基线指纹尚未添加：B4 中止若留栈，patch 与
          // _redoBaseDigests 永久失配（后续成功的 restore 只再 push 一个
          // digest，差 1 恒成立），redoLastRestore 每次 fail-closed 中止——
          // 此前成功 restore 的"恢复前现场"一并失去找回手段。与漂移中止
          // 同口径弹栈回收后再抛。
          await discardRedoOnce();
          throw StateError('检测到工作区在恢复准备期间被外部修改，请重试');
        }
      }
      try {
        await _applyTreeToWorkspace(
          effectiveDesired,
          versionId: versionId,
          // D7-3：复检通过后复用同一 current 快照，不再二次 _captureWorkspace——
          // 两快照之间落盘的 Agent 写入会被目标树覆盖且不在 redo 保险内。
          currentSnapshot: current,
        );
      } catch (e) {
        // apply 阶段失败（版本数据缺失/提交窗漂移等）同样弹栈回收：失败
        // restore 不得在 Redo 栈中留下无基线指纹的孤儿 patch，否则整条
        // Redo 链当次会话永久失效。
        await discardRedoOnce();
        rethrow;
      }
      // D3-S2：记录恢复后基线树指纹——Redo 回放前按它复检漂移
      // （apply 成功即钉住，后续用户/Agent 写入会被 redo 检出）。
      // A2-4：指纹按 Redo 复检同源口径计算——effectiveDesired 含 checkpoint
      // 大文件直通沿用的旧 hash（capture 对 >2MB 文件跳过后并入 prevFiles
      // 旧 hash），而 Redo 复检用 _captureWorkspace（同样跳过 >2MB）——
      // 直通条目键集必不一致，"恢复后工作区已被修改"误判，Redo 永久锁死。
      // 现对盘上 >2MB 的条目（恢复本就不写不删、复检 capture 亦不可见）
      // 不参与指纹，与复检 capture 同源比较。
      var baseDigestSource = effectiveDesired;
      final captureComparableView = <String, String>{};
      var oversizedDropped = false;
      for (final entry in effectiveDesired.entries) {
        try {
          final f = File(p.join(root, entry.key));
          if (await f.exists() && await f.length() > 2 * 1024 * 1024) {
            oversizedDropped = true;
            continue;
          }
        } catch (_) {}
        captureComparableView[entry.key] = entry.value;
      }
      if (oversizedDropped) baseDigestSource = captureComparableView;
      _redoBaseDigests.add(CheckpointStore._treeDigest(baseDigestSource));
      redoDigestPushed = true;
      await _saveRedoStack();
      notifyVersionChanged();
      // 遥测：恢复成功后记一条（仅数量）。
      try {
        await Telemetry.record('restore', {'count': effectiveDesired.length});
      } catch (_) {}
      return refused;
    } catch (e) {
      // B3-R1 兜底：保险入栈后任何未显式处理的 await 抛错（保险落盘 /
      // 复检快照 / 拒绝集计算 / refine 落盘 / 基线指纹落盘等）都必须
      // 先回收本路保险再上抛——留孤儿 patch 会使 _redoPatches 与
      // _redoBaseDigests 永久失配，redoLastRestore 恒 fail-closed。
      // 已显式弹栈的路径经 redoDiscarded 去重，不会二次弹栈。
      await discardRedoOnce();
      rethrow;
    } finally {
      _busy = false;
      // restore 结束即推进世代：写盘侧排队者凭世代变化放行，避免永久等待。
      // B5：退出注销全局在途。
      _endRestore();
      notifyVersionChanged();
    }
  }
}

/// B45：敏感文件名判定（恢复新建文件的 0600 收敛口径，与 secret_vault
/// 的敏感名清单同源）. 私钥/证书/凭据类文件名恢复重建后强制 0600，
/// 防 umask 默认 0644 使同机其他用户可读。
bool _isSensitiveFileName(String base) {
  final lower = base.toLowerCase();
  if (lower.endsWith('.pem') ||
      lower.endsWith('.key') ||
      lower.endsWith('.p12') ||
      lower.endsWith('.pfx') ||
      lower.endsWith('.jks') ||
      lower.endsWith('.keystore') ||
      lower.endsWith('.ppk') ||
      lower.endsWith('.gpg') ||
      lower.endsWith('.asc')) {
    return true;
  }
  if (lower == 'id_rsa' ||
      lower == 'id_dsa' ||
      lower == 'id_ecdsa' ||
      lower == 'id_ed25519' ||
      lower == '.env' ||
      lower.startsWith('.env.')) {
    return true;
  }
  return false;
}
