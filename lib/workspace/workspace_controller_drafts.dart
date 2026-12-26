part of 'workspace_controller.dart';

/// 未挂载草稿域：内存稿与侧车缓冲、save handler 注册。
extension WorkspaceControllerDrafts on WorkspaceController {
  void stashDraft(String path, String text) {
    _draftBuffers[path] = text;
  }

  String? takeDraft(String path) => _draftBuffers.remove(path);

  /// 未挂载脏缓冲侧车目录：`<root>/.my_ide/drafts/`，文件名用 path 的 sha1 hex。
  File? _draftSidecarFileFor(String path) {
    final root = _rootPath;
    if (root == null || path.isEmpty) return null;
    try {
      final hex = crypto.sha1.convert(utf8.encode(path)).toString();
      return File(p.join(root, '.my_ide', 'drafts', '$hex.draft'));
    } catch (_) {
      return null;
    }
  }

  /// 同步判断是否有侧车关联（供 setDirty 同步路径用，不抛错）。
  bool _hasDraftAssociation(String path) {
    if (_draftBuffers.containsKey(path)) return true;
    try {
      return _draftSidecarFileFor(path)?.existsSync() == true;
    } catch (_) {
      return false;
    }
  }

  /// 未挂载缓冲落侧车：返回真实落盘结果，失败留日志且不抛错。
  /// R17-05（A4-9）：tmp+rename 原子写——此前直接 writeAsString，崩溃留
  /// 半写草稿，下次打开即载入截断内容；同目录 rename 原子替换，rename
  /// 失败（目标占用等）清 tmp 不留垃圾，且不降级直写（旧稿完整保留）。
  /// R1-B7：tmp 名加随机 nonce——此前固定 `.$pid.tmp`，同进程内
  /// saveAll 与切项目 flushUnmountedDrafts 并发写同一路径时两个写者
  /// 互盖同一侧车（后写 rename 走在前写 flush 之前即留半写稿）。
  Future<bool> persistDraftSidecar(String path, String text) async {
    final file = _draftSidecarFileFor(path);
    if (file == null) return false;
    File? tmp;
    try {
      await file.parent.create(recursive: true);
      final nonce =
          '${DateTime.now().microsecondsSinceEpoch}-${WorkspaceController._rng.nextInt(1 << 32).toRadixString(36)}';
      tmp = File('${file.path}.$pid-$nonce.tmp');
      await tmp.writeAsString(text, flush: true);
      await tmp.rename(file.path);
      return true;
    } catch (e) {
      AppLogger.instance.warn('workspace', '草稿侧车落盘失败：$path', e);
      return false;
    } finally {
      final pending = tmp;
      if (pending != null) {
        try {
          if (await pending.exists()) await pending.delete();
        } catch (_) {}
      }
    }
  }

  /// 读回侧车缓冲：不存在/失败返回 null，不抛错。
  /// R17-05（A4-9）：大小上限——超限即判损坏（半写/截断/毒稿），
  /// 不把坏稿载入编辑器。
  /// B6：stat 预检后仍按字节有界读（openRead 上限 +1）——检查/读取之间
  /// 文件可被替换膨胀，不能预检通过后裸 readAsString 无界整读。
  Future<String?> readDraftSidecar(String path) async {
    final file = _draftSidecarFileFor(path);
    if (file == null) return null;
    try {
      if (!await file.exists()) return null;
      final max = WorkspaceController._draftSidecarMaxBytes;
      final stat = await file.stat();
      if (stat.size > max) return null;
      final bytes = <int>[];
      var total = 0;
      await for (final chunk in file.openRead(0, max + 1)) {
        bytes.addAll(chunk);
        total += chunk.length;
        if (total > max) return null;
      }
      return utf8.decode(bytes);
    } catch (_) {
      return null;
    }
  }

  /// 保存成功后清侧车：IO 吞错不抛。
  Future<void> clearDraftSidecar(String path) async {
    final file = _draftSidecarFileFor(path);
    if (file == null) return;
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// 把未挂载（无 saveHandler）的脏缓冲落侧车，返回落盘数；任一失败返回 -1。
  /// 切根/关闭工作区据失败结果中止清理，不能再把“未落盘”当成功丢掉内存稿。
  Future<int> flushUnmountedDrafts() async {
    var count = 0;
    var failed = false;
    try {
      for (final path in List.of(_dirtyPaths)) {
        if (_saveHandlers.containsKey(path)) continue;
        final text = _draftBuffers[path];
        if (text == null) continue;
        if (await persistDraftSidecar(path, text)) {
          count++;
        } else {
          failed = true;
        }
      }
    } catch (_) {
      failed = true;
    }
    return failed ? -1 : count;
  }

  void registerSaveHandler(String path, Future<bool> Function() save) {
    _saveHandlers[path] = save;
  }

  void unregisterSaveHandler(String path) {
    _saveHandlers.remove(path);
  }
}
