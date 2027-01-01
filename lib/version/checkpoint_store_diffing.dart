part of 'checkpoint_store.dart';

/// diff 文本里是否有真实增删。
///
/// 不能简单判 `'\n+'`/`'-'`：`+++ b/path`、`--- a/path` 这两行文件头自带
/// `+`/`-` 前缀，只有文件头的 diff 会被误判成"有改动"（此前正是这样导致
/// 回溯一步都没走、气泡里始终只剩两行文件头）。逐行跳过文件头后再判。
bool _diffHasRealChange(String diff) {
  if (diff.isEmpty) return false;
  for (final line in diff.split('\n')) {
    if (line.startsWith('@@ ')) return true;
    if (line.startsWith('--- ') || line.startsWith('+++ ')) continue;
    if (line.startsWith('+') || line.startsWith('-')) return true;
  }
  return false;
}

/// 差量计算、文本重建与行级 diff（changesOf/fileContentAt/lineDiff）
extension CheckpointStoreDiffing on CheckpointStore {
  Future<List<FileChange>> changesOf(String id) async {
    if (!CheckpointStore._isSafeVersionId(id)) return [];
    // D7-5：缓存命中的内部 List 不得外泄（调用方 mutate 会污染差量缓存）。
    if (_diffCache.containsKey(id)) return List.unmodifiable(_diffCache[id]!);
    final versions = _versionsDir;
    if (versions == null) return [];
    final file = File(p.join(versions.path, 'diffs', '$id.json'));
    if (!await file.exists()) return [];
    try {
      // B3：有界读（8MB）——超限/读失败按损坏丢弃（返回空差量，既有
      // catch 口径），不再 readAsString 无上限进内存。
      final raw = await CheckpointStore.readMetadataBounded(file);
      if (raw == null) return [];
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final changes = ((data['changes'] as List?) ?? [])
          .whereType<Map>()
          .map((e) => FileChange.fromJson(Map<String, dynamic>.from(e)))
          // 旧节点可能存过生成文件（ephemeral / .flutter-plugins-dependencies
          // 等）：读的时候也滤掉，用户不必等一次新版本才看到干净列表。
          .where((c) => !CheckpointStore._isSnapshotSkipped(c.path))
          .toList();
      _diffCache[id] = changes;
      _boundVersionCaches();
      return List.unmodifiable(changes);
    } catch (_) {
      return [];
    }
  }

  /// 取某版本某文件的文本：差量链重建；旧 blob / snapshots 仅兼容。
  Future<String?> fileContentAt(String id, String relPath) async {
    final versions = _versionsDir;
    final root = _rootPath;
    // B8+门禁前置：非法 id/越界 rel 不得触发 _loadTree/diff 重建，
    // 否则 crafted 输入先走全链 IO 再被拒，且失败路径不一致。
    if (versions == null ||
        root == null ||
        !_isSafeRestoreRel(root, relPath) ||
        !CheckpointStore._isSafeVersionId(id)) {
      return null;
    }
    final payload = await _filePayload(
      path: relPath,
      hash: (await _loadTree(id))[relPath],
      versionId: id,
    );
    if (payload.binary) return null;
    if (payload.text != null) return payload.text;
    final file = File(p.join(versions.path, 'snapshots', id, relPath));
    if (!await file.exists()) return null;
    // B41：旧 snapshots 兼容分支直读无上限——R7-A1/R9-A2 主链已有 2MB
    // 门禁，此分支（revertSingleFile/lineDiff/差异页可达）此前
    // readAsString 全量进内存。与 R9-A2 同口径：length 预检 + 读期
    // readFileBounded 双闸（防 length→read 窗口被外部涨大），超限/
    // 不可读按 null（调用方按无内容处理）。
    try {
      if (await file.length() > 2 * 1024 * 1024) return null;
    } catch (_) {}
    try {
      final bytes = await CheckpointStore.readFileBounded(
        file,
        2 * 1024 * 1024,
      );
      return bytes == null ? null : utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  Future<_FilePayload> _filePayload({
    required String path,
    required String? hash,
    String? versionId,
    bool fromWorkspace = false,
    String? knownText,
  }) async {
    if (knownText != null) {
      return _FilePayload(text: knownText, binary: false);
    }
    if (hash == null) {
      return const _FilePayload(text: '', binary: false);
    }
    if (fromWorkspace && _rootPath != null) {
      // 投毒 tree 防护：crafted relPath（如 ../../etc/passwd）不得读出区外，
      // 此前直拼 root+path 把区外内容读进 redo/diff 持久化。
      if (!_isSafeRestoreRel(_rootPath!, path)) {
        return const _FilePayload(text: '', binary: false);
      }
      final file = File(p.join(_rootPath!, path));
      if (!await file.exists()) {
        return const _FilePayload(text: '', binary: false);
      }
      try {
        // R7-A1 恢复侧同样2MB门禁：_captureWorkspace快照侧有2MB上限，
        // 恢复侧此前直读，大文件恢复即OOM。现先length预检超限拒读。
        try {
          if (await file.length() > 2 * 1024 * 1024) {
            return const _FilePayload(text: '', binary: false);
          }
        } catch (_) {}
        // B1 补漏：length 预检后裸 readAsBytes 仍有 TOCTOU（门→读间隙被
        // 涨大全量进内存），改 readFileBounded 单次有界读（超限/不可读
        // 返回 null，按超大分档）。
        final bytes = await CheckpointStore.readFileBounded(
          file,
          2 * 1024 * 1024,
        );
        if (bytes == null) {
          return const _FilePayload(text: '', binary: false);
        }
        // B14：读后类型复检——读间隙被替换为链接/目录时内容不可信，
        // 非 file 即丢弃该条目（同 catch 分支返回空载荷，不采用读到的一半）。
        if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
          return const _FilePayload(binary: false);
        }
        final text = _decodeText(bytes);
        if (text == null) {
          return _FilePayload(binary: true, bytes: bytes);
        }
        return _FilePayload(text: text, binary: false, bytes: bytes);
      } catch (_) {
        return const _FilePayload(binary: false);
      }
    }
    if (await _blobExists(hash)) {
      final bytes = await _readBlobBytes(hash);
      if (bytes != null) {
        final text = _decodeText(bytes);
        if (text == null) {
          return _FilePayload(binary: true, bytes: bytes);
        }
        return _FilePayload(text: text, binary: false, bytes: bytes);
      }
    }
    final reconstructed = await _textForHash(path, hash, hintId: versionId);
    if (reconstructed != null) {
      return _FilePayload(text: reconstructed, binary: false);
    }
    return const _FilePayload(binary: false);
  }

  Future<String?> _textForHash(
    String path,
    String hash, {
    String? hintId,
  }) async {
    final ordered = _orderedOldToNew();
    var hint = hintId == null
        ? ordered.length - 1
        : ordered.indexWhere((e) => e.id == hintId);
    if (hint < 0) hint = ordered.length - 1;
    for (var i = hint; i >= 0; i--) {
      final tree = await _loadTree(ordered[i].id);
      if (tree[path] != hash) continue;
      return _reconstructText(ordered[i].id, path);
    }
    return null;
  }

  /// 从最旧版本正向套用 unified diff，重建文本。二进制返回 null。
  Future<String?> _reconstructText(String id, String relPath) async {
    final ordered = _orderedOldToNew();
    final end = ordered.indexWhere((e) => e.id == id);
    if (end < 0) return null;
    // R9-A3 原固定回溯 50 窗口：版本上限 100 时，文件在第 51~100 个节点前
    // added 的链无法重建，content ?? '' 会把 modified diff 硬套空串产出
    // 垃圾正文。现反向找该路径最近一次事件：命中 added 即从全量内容起算；
    // 命中 deleted 说明该版本文件不存在；全链无 added（截断链）返回 null，
    // 绝不用空串兜底。
    var start = -1;
    for (var i = end; i >= 0; i--) {
      final changes = await changesOf(ordered[i].id);
      FileChange? hit;
      for (final c in changes) {
        if (c.path == relPath) {
          hit = c;
          break;
        }
      }
      if (hit == null) continue;
      if (hit.type == 'deleted') return null;
      if (hit.type == 'added') {
        start = i;
        break;
      }
    }
    if (start < 0) return null;
    String? content;
    var present = false;
    for (var i = start; i <= end; i++) {
      final changes = await changesOf(ordered[i].id);
      FileChange? hit;
      for (final c in changes) {
        if (c.path == relPath) {
          hit = c;
          break;
        }
      }
      if (hit == null) continue;
      if (hit.binary) return null;
      if (hit.type == 'deleted') {
        present = false;
        content = null;
        continue;
      }
      try {
        // R3-V1：重建开校验——此前硬套漂移diff产垃圾错文误导回滚。
        // added不校验（全量新内容无上下文可验，与redo路径同口径），
        // 否则创世added重建即抛错（D3回归）。
        // R3-V1e：校验失败允许形态迁移——relink删中间节点后，
        // 旧差量形状兼容但上下文对不上（如base→user链），硬返null会
        // 把current判空致备份diff坏掉（D3：backup diff丢+行）。
        // 现先校验，StateError则无校验再套一次；形态兼容即自愈，
        // 结构性失败（binary/截断）仍抛错返null。
        try {
          content = _applyUnifiedDiff(
            content ?? '',
            hit.diff,
            validateContext: hit.type != 'added',
          );
        } on StateError {
          content = _applyUnifiedDiff(content ?? '', hit.diff);
        }
        present = true;
      } catch (_) {
        return null;
      }
    }
    return present ? content : null;
  }

  /// [validateContext] 为 true 时校验上下文/删除行与当前内容一致，
  /// 防止把旧基线的差量硬套到已漂移的文件上（Redo 路径必须开启）。
  String _applyUnifiedDiff(
    String oldText,
    String diff, {
    bool validateContext = false,
  }) {
    if (diff.isEmpty) return oldText;
    if (diff.startsWith('@@ binary') || diff.contains('\n@@ binary')) {
      throw StateError('binary diff cannot apply as text');
    }
    final oldLines = oldText.split('\n');
    final out = <String>[];
    var oldIndex = 0;
    final lines = diff.split('\n');
    var i = 0;
    // R3-V1b：跳过 unified diff 文件头 `--- a/…` / `+++ b/…`——
    // 此前头行 `--- a/path` 被误判为删除行（`-` 前缀）、`+++ b/path`
    // 被误判为新增行；不开校验时重建多出垃圾行，开校验即误抛错
    // 致合法链重建返 null（D3 回归：auto-backup 内容读不出）。
    // 只跳过紧随开头的标准头行，内容行 `-`/`+` 不受影响。
    if (i < lines.length && lines[i].startsWith('--- ')) i++;
    if (i < lines.length && lines[i].startsWith('+++ ')) i++;
    while (i < lines.length) {
      final line = lines[i];
      if (line.startsWith('@@ ')) {
        final match = RegExp(
          r'^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@',
        ).firstMatch(line);
        if (match == null) {
          i++;
          continue;
        }
        final oldStart = int.parse(match.group(1)!);
        final target = oldStart <= 1 ? 0 : oldStart - 1;
        while (oldIndex < target && oldIndex < oldLines.length) {
          out.add(oldLines[oldIndex]);
          oldIndex++;
        }
        i++;
        while (i < lines.length && !lines[i].startsWith('@@ ')) {
          final l = lines[i];
          if (l.startsWith('…')) {
            throw StateError('truncated diff');
          }
          if (l.startsWith('+')) {
            out.add(l.substring(1));
          } else if (l.startsWith('-')) {
            if (validateContext) {
              _expectLine(oldLines, oldIndex, l.substring(1));
            }
            oldIndex++;
          } else if (l.startsWith(' ')) {
            if (validateContext) {
              _expectLine(oldLines, oldIndex, l.substring(1));
            }
            out.add(l.substring(1));
            oldIndex++;
          }
          i++;
        }
        continue;
      }
      i++;
    }
    while (oldIndex < oldLines.length) {
      out.add(oldLines[oldIndex]);
      oldIndex++;
    }
    return out.join('\n');
  }

  void _expectLine(List<String> lines, int index, String expected) {
    // R3-V1c：越界按空行比对——空文本split得['']，生成器对幽灵空行
    // 会产出`-`(删空)+尾部` `(上下文)；合法链尾部上下文越界时
    // expected必为空，此时放行；非空期望越界仍抛错（真漂移）。
    // R3-V1d：空白对空白放行——生成器尾部幽灵` `(上下文) vs
    // 实际串尾`''`，strip后皆空不算漂移（D3回归：backup生成时
    // prev重建被尾部幽灵行杀掉致prev成空，备份diff坏掉）。
    // 真漂移（内容行对不上）仍然抛错。
    final actual = index < lines.length ? lines[index] : '';
    if (actual != expected) {
      if (actual.trim().isEmpty && expected.trim().isEmpty) return;
      throw StateError('差量与工作区内容不匹配：文件在回退后被修改过，请重新检查后再操作');
    }
  }

  List<FileChange> _diffTrees(
    Map<String, String> prev,
    Map<String, String> current,
  ) {
    final changes = <FileChange>[];
    final allKeys = {...prev.keys, ...current.keys}.toList()..sort();
    for (final key in allKeys) {
      final inPrev = prev.containsKey(key);
      final inCurrent = current.containsKey(key);
      if (!inPrev && inCurrent) {
        changes.add(FileChange(path: key, type: 'added', hash: current[key]));
      } else if (inPrev && !inCurrent) {
        changes.add(FileChange(path: key, type: 'deleted', hash: prev[key]));
      } else if (prev[key] != current[key]) {
        changes.add(
          FileChange(path: key, type: 'modified', hash: current[key]),
        );
      }
    }
    return changes;
  }

  Future<void> _persistBinaryPayload(String? hash, _FilePayload payload) async {
    if (hash == null || payload.bytes == null) return;
    // E7：收敛到 blob 落盘单一入口（_storeBlobIfAbsent）——此前此处自带
    // 一份 _blobExists+_writeBlob 组合且不经 hex 校验：crafted/被篡改的
    // tree hash（非 hex 形态）会让 _blobFile 抛 StateError 冒到调用方，
    // checkpoint 链中断。现 hex 不合规明确跳过（不落盘也不抛）。
    await _storeBlobIfAbsent(hash, payload.bytes!);
  }

  Future<String> lineDiff(String id, String relPath) async {
    if (!CheckpointStore._isSafeVersionId(id)) return '';
    final changes = await changesOf(id);
    for (final c in changes) {
      if (c.path == relPath &&
          c.diff.isNotEmpty &&
          !c.diff.endsWith('+++ b/$relPath')) {
        // 已有真实 diff（不是旧占位头）
        if (c.diff.contains('\n@@ ') ||
            c.diff.contains('\n+') ||
            c.diff.contains('\n-')) {
          return c.diff;
        }
      }
    }

    final versions = _versionsDir;
    if (versions == null) return '';
    final diffFile = File(p.join(versions.path, 'diffs', '$id.json'));
    String? prevId;
    try {
      // B3：有界读（8MB）——超限/读失败按损坏处理（prevId 置空走重算）。
      final raw = await CheckpointStore.readMetadataBounded(diffFile);
      if (raw != null) {
        final data = jsonDecode(raw) as Map<String, dynamic>;
        prevId = data['prevId'] as String?;
      }
    } catch (_) {}
    final newContent = await fileContentAt(id, relPath) ?? '';
    final oldContent = prevId == null
        ? ''
        : await fileContentAt(prevId, relPath) ?? '';
    return _lineDiffText(oldContent, newContent, relPath);
  }

  /// 读节点 diff 元数据里的 prevId（不存在/损坏返回 null）。
  Future<String?> _prevIdOfVersion(String id) async {
    final versions = _versionsDir;
    if (versions == null) return null;
    final diffFile = File(p.join(versions.path, 'diffs', '$id.json'));
    try {
      final raw = await CheckpointStore.readMetadataBounded(diffFile);
      if (raw == null) return null;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      return data['prevId'] as String?;
    } catch (_) {
      return null;
    }
  }

  String? _kindOfVersion(String id) {
    for (final info in _checkpoints) {
      if (info.id == id) return info.kind;
    }
    return null;
  }

  /// 读节点创建时间（内存 manifest 即有，无需读 diff json）；未知 id 返回 null。
  DateTime? _createdAtOfVersion(String id) {
    for (final info in _checkpoints) {
      if (info.id == id) return info.createdAt;
    }
    return null;
  }

  /// 对话气泡「已更改 x」专用：从 [id] 起沿 prev 链回溯本轮节点，返回最近一次
  /// **对这个文件真有增删**的差异。
  ///
  /// 为什么不能直接用 [lineDiff]：一轮里每次工具写盘先落 `ai-edit-step`，轮末
  /// 再落 `ai-edit`；末步之后文件不再变化，`ai-edit` 相对上一个 step 节点是零
  /// 差异，于是 `lineDiff` 只剩 `---/+++` 两行文件头，用户看到"说改了却没内容"。
  /// 只在同一轮内回溯，避免把上一轮的改动误当本轮。轮次边界有两道：
  /// 1. 节点 kind 跨过 `auto-backup`/手动等非 AI 编辑节点即停；
  /// 2. 可选 [since]（本轮起始时间）硬边界——轮首工作区干净时
  ///    `safetyCheckpointBeforeAiEdit` 会短路、不建 auto-backup 节点，且本轮
  ///    对该文件若是幂等/净零写也不会产生新节点，此时 `checkpoints.first`
  ///    仍指向上一轮轮末的 `ai-edit`（kind 同样是 ai-edit，第一道挡不住），
  ///    必须用时间戳在取 diff 前截断，否则会把上一轮同文件增删当本轮展开。
  ///
  /// [maxWalk] 仅用于在 prev 链损坏成环/异常长时兜底（正常一轮的 step 节点
  /// 远少于此），不再用小上限截断长轮里较早改动的回溯。
  Future<String> lineDiffForTurn(
    String id,
    String relPath, {
    int maxWalk = 256,
    DateTime? since,
  }) async {
    if (!CheckpointStore._isSafeVersionId(id)) return '';
    String? cursor = id;
    var walked = 0;
    String? headerOnly;
    // prev 链理论上是单向链；损坏/手工篡改的 manifest 可能成环，visited 防死循环。
    final visited = <String>{};
    // 落盘时间与轮起始时间可能有毫秒级时钟/记录差，给一个小宽限，避免误杀
    // 本轮最早的节点；真正的上一轮节点通常早于轮起点数秒以上。
    final sinceFloor = since?.subtract(const Duration(milliseconds: 500));
    while (cursor != null && CheckpointStore._isSafeVersionId(cursor)) {
      if (!visited.add(cursor)) break;
      if (sinceFloor != null) {
        final createdAt = _createdAtOfVersion(cursor);
        if (createdAt != null && createdAt.isBefore(sinceFloor)) break;
      }
      final diff = await lineDiff(cursor, relPath);
      if (_diffHasRealChange(diff)) return diff;
      if (headerOnly == null && diff.isNotEmpty) headerOnly = diff;
      final kind = _kindOfVersion(cursor);
      if (kind != null && kind != 'ai-edit' && kind != 'ai-edit-step') break;
      walked++;
      if (walked > maxWalk) break;
      cursor = await _prevIdOfVersion(cursor);
    }
    return headerOnly ?? '';
  }

  String _lineDiffText(
    String oldText,
    String newText,
    String path, {
    bool lossy = true,
  }) {
    final a = oldText.split('\n');
    final b = newText.split('\n');
    final buf = StringBuffer('--- a/$path\n+++ b/$path\n');
    const maxLines = 2000;
    final truncated = lossy && (a.length > maxLines || b.length > maxLines);
    final aa = truncated && a.length > maxLines ? a.sublist(0, maxLines) : a;
    final bb = truncated && b.length > maxLines ? b.sublist(0, maxLines) : b;
    if (aa.length * bb.length > 4 * 1000 * 1000) {
      if (!lossy) return _lineDiffGreedy(a, b, path);
      buf.writeln('@@ 文件过大（${a.length}/${b.length} 行，仅对比前 $maxLines 行） @@');
      final n = aa.length < bb.length ? aa.length : bb.length;
      for (var i = 0; i < n; i++) {
        if (aa[i] == bb[i]) continue;
        buf.writeln('-${aa[i]}');
        buf.writeln('+${bb[i]}');
        if (buf.length > 20000) {
          buf.writeln('…（diff 过长已截断，请直接查看文件）');
          break;
        }
      }
      if (truncated) buf.writeln('…（超出 $maxLines 行部分未对比）');
      return buf.toString();
    }
    final lcs = _lcsTable(aa, bb);
    var i = aa.length;
    var j = bb.length;
    final ops = <String>[];
    while (i > 0 || j > 0) {
      if (i > 0 && j > 0 && aa[i - 1] == bb[j - 1]) {
        ops.add(' ${aa[i - 1]}');
        i--;
        j--;
      } else if (j > 0 && (i == 0 || lcs[i][j - 1] >= lcs[i - 1][j])) {
        ops.add('+${bb[j - 1]}');
        j--;
      } else if (i > 0) {
        ops.add('-${aa[i - 1]}');
        i--;
      } else {
        break;
      }
    }
    final ordered = ops.reversed.toList();
    var oldLine = 1;
    var newLine = 1;
    var idx = 0;
    while (idx < ordered.length) {
      while (idx < ordered.length && ordered[idx].startsWith(' ')) {
        oldLine++;
        newLine++;
        idx++;
      }
      if (idx >= ordered.length) break;
      final hunkStart = idx;
      var oldCount = 0;
      var newCount = 0;
      final hunkOldStart = oldLine;
      final hunkNewStart = newLine;
      final ctxBefore = <String>[];
      var back = hunkStart - 1;
      while (back >= 0 &&
          ordered[back].startsWith(' ') &&
          ctxBefore.length < 3) {
        ctxBefore.insert(0, ordered[back]);
        back--;
      }
      final emit = <String>[...ctxBefore];
      oldCount += ctxBefore.length;
      newCount += ctxBefore.length;
      final adjustedOldStart = hunkOldStart - ctxBefore.length;
      final adjustedNewStart = hunkNewStart - ctxBefore.length;

      while (idx < ordered.length) {
        final op = ordered[idx];
        if (op.startsWith(' ')) {
          var look = idx;
          var spaces = 0;
          while (look < ordered.length &&
              ordered[look].startsWith(' ') &&
              spaces < 7) {
            spaces++;
            look++;
          }
          if (spaces >= 7) {
            for (var k = 0; k < 3 && idx < ordered.length; k++) {
              emit.add(ordered[idx]);
              oldCount++;
              newCount++;
              oldLine++;
              newLine++;
              idx++;
            }
            break;
          }
          emit.add(op);
          oldCount++;
          newCount++;
          oldLine++;
          newLine++;
          idx++;
        } else if (op.startsWith('+')) {
          emit.add(op);
          newCount++;
          newLine++;
          idx++;
        } else if (op.startsWith('-')) {
          emit.add(op);
          oldCount++;
          oldLine++;
          idx++;
        } else {
          idx++;
        }
      }
      buf.writeln(
        '@@ -$adjustedOldStart,$oldCount +$adjustedNewStart,$newCount @@',
      );
      for (final line in emit) {
        buf.writeln(line);
      }
    }
    if (ordered.isEmpty) {
      buf.writeln('@@ -1,0 +1,0 @@');
    }
    return buf.toString();
  }

  List<List<int>> _lcsTable(List<String> a, List<String> b) {
    // R3-1：超限抛错不再分配。
    if (a.length * b.length > 4 * 1000 * 1000) {
      throw StateError('diff过大已转贪心路径');
    }
    // R20-D8：扁平 Int32List 矩阵替代 List<List<int>>——4M 格此前为
    // ~2000 个独立 List + 装箱 int（32MB+ 对象图，分配/GC 秒级卡 UI）。
    // 扁平连续 16MB 一次分配，计算 ~4M 次整数比较毫秒级收口；对外仍
    // 以 List<List<int>> 视图返回（回溯代码与测试零改动）。
    final w = b.length + 1;
    final flat = Int32List((a.length + 1) * w);
    for (var x = 1; x <= a.length; x++) {
      final prevRow = (x - 1) * w;
      final row = x * w;
      final ax = a[x - 1];
      for (var y = 1; y <= b.length; y++) {
        flat[row + y] = ax == b[y - 1]
            ? flat[prevRow + y - 1] + 1
            : (flat[prevRow + y] >= flat[row + y - 1]
                  ? flat[prevRow + y]
                  : flat[row + y - 1]);
      }
    }
    return List.generate(a.length + 1, (x) {
      final start = x * w;
      return Int32List.sublistView(flat, start, start + w);
    });
  }

  /// R3-1测试钩子：超限抛错口径（不分配矩阵）。
  List<List<int>> debugLcsTableForTest(List<String> a, List<String> b) =>
      _lcsTable(a, b);

  /// 大文件无损差量：线性扫一遍找同步点，不截断、不建 LCS 矩阵。
  String _lineDiffGreedy(List<String> a, List<String> b, String path) {
    final buf = StringBuffer('--- a/$path\n+++ b/$path\n');
    var i = 0;
    var j = 0;
    var emitted = false;
    while (i < a.length || j < b.length) {
      if (i < a.length && j < b.length && a[i] == b[j]) {
        i++;
        j++;
        continue;
      }
      final oldStart = i + 1;
      final newStart = j + 1;
      final dels = <String>[];
      final adds = <String>[];
      var found = false;
      for (var ni = i; ni < a.length && !found; ni++) {
        final limit = j + 256 < b.length ? j + 256 : b.length;
        for (var nj = j; nj < limit; nj++) {
          if (a[ni] == b[nj]) {
            dels.addAll(a.sublist(i, ni));
            adds.addAll(b.sublist(j, nj));
            i = ni;
            j = nj;
            found = true;
            break;
          }
        }
      }
      if (!found) {
        dels.addAll(a.sublist(i));
        adds.addAll(b.sublist(j));
        i = a.length;
        j = b.length;
      }
      buf.writeln('@@ -$oldStart,${dels.length} +$newStart,${adds.length} @@');
      for (final line in dels) {
        buf.writeln('-$line');
      }
      for (final line in adds) {
        buf.writeln('+$line');
      }
      emitted = true;
    }
    if (!emitted) buf.writeln('@@ -1,0 +1,0 @@');
    return buf.toString();
  }

  Future<List<FileChange>> _materializeDiffs({
    required List<FileChange> changes,
    required Map<String, String> prevFiles,
    required Map<String, String> currentFiles,
    String? prevId,
    String? currentId,
    bool currentFromWorkspace = false,
    Map<String, String>? currentTexts,
    bool failSoft = false,
  }) async {
    final out = <FileChange>[];
    for (final c in changes) {
      final prev = await _filePayload(
        path: c.path,
        hash: prevFiles[c.path],
        versionId: prevId,
      );
      final current = await _filePayload(
        path: c.path,
        hash: currentFiles[c.path],
        fromWorkspace: currentFromWorkspace,
        versionId: currentFromWorkspace ? null : currentId,
        knownText: currentTexts?[c.path],
      );
      // C2：fromWorkspace 重读 sha1 复核——捕获→重读窗口内文件被外部改动
      // 时，重读内容与 tree 记录的捕获 hash 失配：diff 与 tree hash 失配成
      // 节点，二进制还会把新字节写进旧 hash 的 blob（内容寻址被污染）。
      // 失配按未观察处理（同 R1-B1 截断口径）：剔除该 change 不落 diff，
      // tree 保持捕获现场，未记录的改动留给下个节点补记。knownText 路径
      //（revert 单块回退）无重读，不适用。
      if (currentFromWorkspace &&
          currentTexts?[c.path] == null &&
          currentFiles[c.path] != null) {
        final live = current.bytes;
        if (live == null ||
            sha1.convert(live).toString() != currentFiles[c.path]) {
          continue;
        }
      }
      final binary = prev.binary || current.binary;
      if (binary) {
        await _persistBinaryPayload(prevFiles[c.path], prev);
        await _persistBinaryPayload(currentFiles[c.path], current);
        out.add(
          FileChange(
            path: c.path,
            type: c.type,
            hash: c.hash,
            binary: true,
            diff: '@@ binary ${c.type} ${c.path} @@',
          ),
        );
        continue;
      }
      // A11：重建失败的 text null 不得用 '' 兜底生成"从空串改为现内容"的
      // 错误 diff 落盘（_reconstructText 注释承诺"null 走 missing 路径不产
      // 垃圾"）——缺数据即抛错中止重链，不重写该 diff；调用方（恢复/提交）
      // 已有 fail-closed 中止通道。
      if (prev.text == null || current.text == null) {
        if (!failSoft) {
          throw StateError(
            '版本数据缺失：${c.path} 文本不可重建（prevId=$prevId currentId=$currentId），'
            '已中止生成 diff，不落盘错误链',
          );
        }
        // 采集路径 fail-soft：历史链缺文本（如基线节点采集后被并发改动，
        // 该文件 diff 缺失、tree 留 hash）时，此前整节点抛错 → 节点失败 →
        // 后续每个节点取旧文本都失败 → afterVersionId 恒 null，气泡里
        // "改动文件"行点了没反应。现改为：本节点照常落盘，写明确标注的
        // 占位 diff（不伪造"从空串改起"的假差异）；恢复/重做路径仍
        // fail-closed（failSoft=false）。
        //
        // 缺链时把当前能读到的全文（current.text）按本节点 tree hash
        // （currentFiles[path]）补一份内容寻址 blob。读取方不是
        // _reconstructText（它只走差量链），而是 _filePayload 的 blob 快
        // 路径：下一节点把本节点当 prev 物化时，_filePayload 先
        // _blobExists/_readBlobBytes 命中这份全文（在 _textForHash 差量
        // 重建之前），缺链不会向后续节点连锁——否则下一版 prev 重建仍返
        // null，只能继续落占位 diff、单文件回退/差异也拿不到真实文本。
        // 仅在缺链分支精准补这一份；正常 diff 路径不写全文 blob（文本仍
        // 只记差量，避免每个改动文件每版多一份全文快照膨胀版本库）。
        // blob 写失败（磁盘满/权限）不得拖垮 fail-soft 采集，吞错后照常
        // 落占位 diff。
        if (current.text != null && currentFiles[c.path] != null) {
          try {
            await _storeBlobIfAbsent(
              currentFiles[c.path]!,
              utf8.encode(current.text!),
            );
          } catch (blobErr) {
            try {
              AppLogger.instance.warn(
                'checkpoint',
                '缺链补全文 blob 失败（不影响占位 diff）：${c.path} $blobErr',
              );
            } catch (_) {}
          }
        }
        try {
          AppLogger.instance.warn(
            'checkpoint',
            '版本数据缺失，diff 落占位：${c.path}'
                '（prevId=$prevId currentId=$currentId）',
          );
        } catch (_) {}
        out.add(
          FileChange(
            path: c.path,
            type: c.type,
            hash: c.hash,
            diff: '@@ 版本数据缺失 ${c.path} @@',
          ),
        );
        continue;
      }
      out.add(
        FileChange(
          path: c.path,
          type: c.type,
          hash: c.hash,
          diff: _lineDiffText(prev.text!, current.text!, c.path, lossy: false),
        ),
      );
    }
    return out;
  }
}
