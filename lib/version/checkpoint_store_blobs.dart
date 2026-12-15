part of 'checkpoint_store.dart';

/// blob/tree 读取与写入、文本解码、侧车判定
extension CheckpointStoreBlobs on CheckpointStore {
  File _blobFile(String hash) {
    // B8：hash 必须为 hex，否则 crafted tree/diff 可经 ../../ 穿越到版本库外。
    if (!CheckpointStore._isHexHash(hash)) throw StateError('非法 blob hash');
    final versions = _versionsDir!;
    final prefix = hash.length >= 2 ? hash.substring(0, 2) : '00';
    final rest = hash.length >= 2 ? hash.substring(2) : hash;
    return File(p.join(versions.path, 'objects', 'blobs', prefix, rest));
  }
  Future<void> _writeBlob(String hash, List<int> bytes) async {
    final file = _blobFile(hash);
    if (await file.exists()) return;
    await _writeBytesAtomic(file, bytes);
  }

  /// E7：blob 落盘单一入口——hex 不合规（crafted/被篡改的 tree hash）明确
  /// 跳过（不落盘、不抛到调用方）；已存在即跳；否则有界原子写。
  /// diffing 侧 _persistBinaryPayload 收敛到此，不再自带第二份组合。
  Future<void> _storeBlobIfAbsent(String hash, List<int> bytes) async {
    if (!CheckpointStore._isHexHash(hash)) return;
    if (await _blobExists(hash)) return;
    await _writeBlob(hash, bytes);
  }

  Future<bool> _blobExists(String hash) async {
    try {
      return await _blobFile(hash).exists();
    } catch (_) {
      return false;
    }
  }

  Future<List<int>?> _readBlobBytes(String hash) async {
    final file = _blobFile(hash);
    if (!await file.exists()) return null;
    try {
      // B2：blob 读有界化——不可信项目拷贝的 crafted blob 经 readAsBytes
      // 直读可 OOM（同 R-SHADOW-CAP 威胁模型）。上限取单文件恢复上限
      // 2MB + 1：正常内容寻址 blob 必小于该值，超限即按损坏拒读。
      const cap = 2 * 1024 * 1024;
      final chunks = await file.openRead().take(cap + 1).toList();
      final total = chunks.fold<int>(0, (n, c) => n + c.length);
      if (total > cap) return null;
      return chunks.expand((c) => c).toList(growable: false);
    } catch (_) {
      return null;
    }
  }

  String? _decodeText(List<int> bytes) {
    if (bytes.isEmpty) return '';
    var nullCount = 0;
    var controlCount = 0;
    for (final b in bytes) {
      if (b == 0) {
        nullCount++;
        continue;
      }
      final allowed = b == 9 || b == 10 || b == 13;
      if (b < 32 && !allowed) controlCount++;
    }
    if (nullCount > bytes.length * 0.01) return null;
    if (controlCount > bytes.length * 0.02) return null;
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return null;
    }
  }
  bool _isTempSidecar(String rel) {
    final base = p.basename(rel);
    // R4-05：commit.json 同样排除——事务 journal 属版本库元数据，此前落快照
    // 致每轮版本 diff 含 commit.json 噪音。正常文件名含该段概率极低。
    if (base == 'commit.json') return true;
    // 唯一侧车名形如 `a.txt.<micros>.myide-new` / 恢复侧 `*.myide-restore` /
    // `f.<micros>-<h>.tmp`：后缀匹配会漏掉中间段，改含段匹配；正常文件名含该段概率极低。
    // 落盘侧车形如 `f.<micros>-<h>.tmp` / `.myide-new`：后缀兜底，
    // 避免并发两写的侧车污染 touchedFiles/快照。
    // C6：Windows _replaceOver 三步覆盖的中间态侧车 `*.myide-bak`
    //（target→.myide-bak→tmp→target→删 bak）同样排除——崩溃残留若进
    // 快照会被当工作区文件收录，下次 restore 再把旧内容当用户文件写回。
    // bindProject 经 _reconcileBakResidue 回迁/清理残留，此处兜底排除。
    // B6：`.myide-orig`（回滚原件 sidecar）同列——崩溃残留/提交窗口内
    // 不得进快照树，三后缀（-orig/-restore/-bak）与 AgentTools 快照
    // 排除清单同口径。
    return base.contains('.myide-new') ||
        base.contains('.myide-restore') ||
        base.contains('.myide-bak') ||
        base.contains('.myide-orig') ||
        base.endsWith('.tmp');
  }
  Future<void> _writeTree(String id, Map<String, String> files) async {
    if (!CheckpointStore._isSafeVersionId(id)) throw StateError('非法版本 id');
    final versions = _versionsDir!;
    final file = File(p.join(versions.path, 'trees', '$id.json'));
    final sorted = Map.fromEntries(
      files.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
    );
    await _writeFileAtomic(file, jsonEncode({'id': id, 'files': sorted}));
    _treeCache[id] = Map<String, String>.from(sorted);
    _boundVersionCaches();
    // 影子仓：落 tree 成功后顺手写本地第二副本，失败吞错不阻塞。
    unawaited(ShadowStore.writeShadow(versions.path, id, sorted));
  }
  /// B5：缓存复检词法门禁——_isSafeRestoreRel 的词法子集（无任何 IO）：
  /// 空路径/绝对路径/侧车/`..` 越界/.my_ide（trash 豁免）/根越界。仅用于
  /// _loadTree 缓存命中后的逐 key 复检（防旧 snapshots 兼容分支回写的
  /// 毒化 key 进恢复 ops）；链接类逃逸（目标/父链 symlink）不在本检——
  /// 由写侧 _commitOps 门禁 + rename 前双检与 _filePayload 读侧把守。
  bool _isLexicallySafeRel(String root, String rel) {
    if (rel.isEmpty) return false;
    if (p.isAbsolute(rel)) return false;
    if (_isTempSidecar(rel)) return false;
    final normalized = p.normalize(rel);
    if (normalized == '.' || normalized.startsWith('..')) return false;
    if (normalized.split(p.separator).contains('..')) return false;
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
    return true;
  }

  /// tree 文件缺失时抛错，不静默返回空。
  /// 空 tree 意味着"删光工作区"，静默会让版本库损坏时 restore 误删全部文件。
  /// 调用方需区分：全新空仓库走 `_checkpoints.isEmpty` 判断，不调本方法。
  Future<Map<String, String>> _loadTree(String id) async {
    if (!CheckpointStore._isSafeVersionId(id)) {
      throw StateError('非法版本 id：$id');
    }
    // 缓存与落盘一致性：旧 snapshots 兼容分支回写缓存时可能滞留毒化 key，
    // 每次命中先复检门禁，脏 key 即清缓存重读落盘，不展示毒化路径。
    if (_treeCache.containsKey(id)) {
      final cached = Map<String, String>.from(_treeCache[id]!);
      final rootPath = _rootPath;
      if (rootPath == null) return cached;
      var dirty = false;
      for (final k in cached.keys) {
        // B5：复检词法化——原每-key 完整恢复门禁含大量 typeSync，
        // 大仓 restore 链读取可卡秒级；复检只需拦毒化 key，改纯词法
        //（链接级检查仍由写侧门禁与提交期复检把守）。
        if (!_isLexicallySafeRel(rootPath, k)) {
          dirty = true;
          break;
        }
      }
      if (!dirty) return cached;
      _treeCache.remove(id);
    }
    final versions = _versionsDir;
    if (versions == null) {
      throw StateError('版本库不可用，无法读取版本 $id');
    }

    final treeFile = File(p.join(versions.path, 'trees', '$id.json'));
    if (await treeFile.exists()) {
      // B40：tree JSON 改走 B3 有界读（8MB）——此前 readAsString 无
      // 上限（自述"JSON 元数据统一走本入口"的口径遗漏），crafted/拷贝
      // 不可信项目里超大 trees/<id>.json 会全量进内存同步 jsonDecode，
      // checkpoint/restore/revert/redo 全链路可达。null（超限/读失败）
      // 落下方损坏分支：snapshots 兼容也没有时抛"版本数据缺失"。
      final treeRaw = await CheckpointStore.readMetadataBounded(treeFile);
      if (treeRaw != null) {
      try {
        final data = jsonDecode(treeRaw) as Map<String, dynamic>;
        final files = <String, String>{};
        final raw = data['files'];
        if (raw is Map) {
          // 毒化 tree 过滤：crafted key（如 ../../x、绝对路径）在落盘成
          // ops 前各处虽有 _isSafeRestoreRel 复检，但 _loadTree 缓存污染后
          // diffTextOf/fileContentAt 会展示毒化路径内容。此处加载即清洗，
          // 脏 key 不进内存 tree/diff 缓存。
          final rootPath = _rootPath;
          raw.forEach((k, v) {
            final key = '$k';
            if (rootPath != null && !_isSafeRestoreRel(rootPath, key)) return;
            files[key] = '$v';
          });
        }
        _treeCache[id] = files;
        _boundVersionCaches();
        return Map<String, String>.from(files);
      } catch (_) {}
    }
    }

    // 兼容旧 snapshots/<id>/：现算 hash，不回写 blob（避免悄悄占空间）
    final dir = Directory(p.join(versions.path, 'snapshots', id));
    if (!await dir.exists()) {
      throw StateError('版本数据缺失：找不到版本 $id 的 tree 记录');
    }
    final result = <String, String>{};
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = p.relative(entity.path, from: dir.path);
      // 兼容分支同样清洗：snapshots 下 crafted 文件名不进 tree，防缓存污染。
      final rootPath = _rootPath;
      if (rootPath != null && !_isSafeRestoreRel(rootPath, rel)) continue;
      try {
        // R9-A2 兼容分支同样2MB门禁：主分支_capture/_filePayload有门禁，
        // 旧snapshots兼容分支此前直读，大文件即OOM。
        // A14：length 预检后裸 readAsBytes 有界读缺口——length→read 窗口
        // 文件被外部涨大即全量进内存，与 R7-A2/R9-A2 主链路口径对齐改
        // readFileBounded，null（超限/不可读）即跳过。
        try {
          if (await entity.length() > 2 * 1024 * 1024) continue;
        } catch (_) {}
        final bytes = await CheckpointStore.readFileBounded(
          entity,
          2 * 1024 * 1024,
        );
        if (bytes == null) continue;
        result[rel] = sha1.convert(bytes).toString();
      } catch (_) {}
    }
    _treeCache[id] = result;
    _boundVersionCaches();
    return Map<String, String>.from(result);
  }
}
