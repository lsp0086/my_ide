part of 'checkpoint_store.dart';

/// 规则2 #3：系统自动 kind 豁免集——这些 kind 的 message 由系统生成
/// （用户编辑/外部改动/AI 改动摘要/自动备份/重写/影子恢复），不由用户
/// 或 AI 书写规范命名，不受 Conventional 门禁约束；手动及未来手写命名
/// kind 不在此列，一律强制（见 checkpoint() 入口门禁）。
const Set<String> _kSystemGeneratedKinds = <String>{
  'auto',
  'auto-backup',
  'rewrite',
  'shadow',
  'user-edit',
  'ai-edit',
  'ai-edit-step',
  'chat',
  // 打开项目时的首个基线快照：全量现状（首次全是"新增"），
  // 后续所有外部改动都相对它算净差异。
  'baseline',
  // 外部改动自动记录（拖入/删除/外部编辑器/命令行，按净差异自动落节点）。
  'auto-external',
};

/// D3：受自动开关 `checkpointAutoEnabled` 门禁的 AI 写链 kind——写盘成功后
/// 逐工具落的单步节点 `ai-edit-step` 与一轮结束无单步节点时补的兜底
/// `ai-edit`。开关关闭后这两类在 checkpoint 入口直接跳过、节点数不增长；
/// `manual`（用户显式建版）、`user-edit`（用户编辑/外部改动）、
/// `auto-backup`/`shadow`（回退/恢复安全备份）等显式或安全内部 kind 不在
/// 此列，自动开关不关闭它们。
const Set<String> _kAutoSwitchGatedKinds = <String>{'ai-edit-step', 'ai-edit'};

/// checkpoint 记录与工作区快照：版本节点落盘、上限 GC、工作区扫描
extension CheckpointStoreCapture on CheckpointStore {
  /// 记录一次 checkpoint：内容寻址写 blob，tree 只记 path→hash。
  ///
  /// kind 约定：
  /// - `user-edit`：用户编辑（下一轮发送前落盘）
  /// - `ai-edit` / `chat`：一轮 AI 对话结束时的唯一节点
  /// 不再写 chat-before 空节点；一轮对话最多一个版本。
  Future<CheckpointInfo?> checkpoint({
    required String message,
    String kind = 'auto',
    String? chatId,
    String? toolCallId,
    bool allowEmpty = false,
  }) async {
    final root = _rootPath;
    final versions = _versionsDir;
    if (root == null || versions == null) return null;
    // D3：细粒度自动 checkpoint 开关——关闭后 AI 写链自动节点（单步
    // ai-edit-step 与轮末兜底 ai-edit）在入口直接跳过，不排队、不抓快照、
    // 节点数不增长。缺省（D8 未写键 / 读取失败）默认 true，行为同旧版；
    // 手动与安全内部 kind 不在 _kAutoSwitchGatedKinds，不受影响。
    if (_kAutoSwitchGatedKinds.contains(kind) &&
        !await CheckpointStore.autoCheckpointEnabled()) {
      return null;
    }
    // 规则2 #3：手动/AI 命名入口的 Conventional 门禁——此前非规范命名
    // 一律被 git_anchor 侧 'chore:' 静默兜底，空消息/随手中文照样入库。
    // 系统自动 kind（message 由系统生成，不由用户/AI 书写规范）豁免；
    // 其余 kind（manual 及未来手写命名 kind）不合规直接拒绝创建。
    if (!_kSystemGeneratedKinds.contains(kind) &&
        !CheckpointInfo.isConventionalMessage(message)) {
      final brief = message.trim();
      throw StateError(
        '版本消息需符合 Conventional Commits 规范（type: subject，type 限 '
        'feat/fix/refactor/perf/test/docs/chore/revert），已拒绝创建：'
        '${brief.length > 60 ? '${brief.substring(0, 60)}…' : brief}',
      );
    }
    // 4.2 并发排队替代抛错：_busy 时等待前一个版本操作完成（最多 30s），
    // 此前直接抛错，AI 单步与手动版本并发必掉一端节点。
    // B1：公共入口不再凭 _busyBorrow>0 借位放行——借位窗口（revert*/清库
    // 内层安全检查点）由私有 _checkpointBorrowed 承接；本入口在 _busy 期间
    // 一律排队，消除"外部 checkpoint 与内层 capture 并发落盘致版本链分叉"。
    if (_busy) {
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (_busy && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (_busy) {
        throw StateError('版本操作进行中，请稍后再试');
      }
      // D21：排队唤醒后复查绑定——等待期间 bindProject 可能恰在 _busy=false
      // 间隙切换项目，进入时捕获的局部 root/versions 已过期，旧项目扫描
      // 结果会写进旧版本库。失配即放弃本次 checkpoint。
      if (_rootPath != root || _versionsDir?.path != versions.path) {
        throw StateError('项目已在排队期间切换，本次 checkpoint 已取消');
      }
    }
    _busy = true;
    notifyVersionChanged();
    try {
      return await _runCheckpoint(
        message: message,
        kind: kind,
        chatId: chatId,
        toolCallId: toolCallId,
        allowEmpty: allowEmpty,
      );
    } finally {
      _busy = false;
      notifyVersionChanged();
      // 新节点落盘＝基线前移，未记录变更清单要重算（否则面板上刚记录掉
      // 的那些还挂着）。这里只排一次延迟重算、不在收尾同步扫描：同步扫
      // 会把一次额外广播塞进 restore/回退的通知序列里，也会撞上半提交现场。
      schedulePendingRefresh();
    }
  }

  /// B1：内部借位 checkpoint 入口——外层版本操作（revert*/清库）已占 _busy
  /// 时由内部经本入口重入执行，_busy 全程不动（锁归外层持有）。私有方法即
  /// 身份校验：外部调用者只能走公共 checkpoint()（借位期间按 _busy 排队），
  /// 与内层 capture 不再并发。未持外层锁时等价转公共入口。对照 dropVersions
  /// 的 _dropReentrancy 借位模式。
  Future<CheckpointInfo?> _checkpointBorrowed({
    required Object owner,
    required String message,
    String kind = 'auto',
    String? chatId,
    bool allowEmpty = false,
  }) async {
    assert(identical(owner, this), '借位入口仅限本 store 内部调用');
    if (!_busy) {
      return checkpoint(
        message: message,
        kind: kind,
        chatId: chatId,
        allowEmpty: allowEmpty,
      );
    }
    return _runCheckpoint(
      message: message,
      kind: kind,
      chatId: chatId,
      allowEmpty: allowEmpty,
    );
  }

  /// checkpoint 主体（B1 拆分）：公共入口持锁后与本借位入口共用。
  Future<CheckpointInfo?> _runCheckpoint({
    required String message,
    String kind = 'auto',
    String? chatId,
    String? toolCallId,
    bool allowEmpty = false,
  }) async {
    final root = _rootPath;
    final versions = _versionsDir;
    if (root == null || versions == null) return null;
    {
      final id = _newVersionId();
      final currentFiles = await _captureWorkspace(root);
      final prevId = _checkpoints.isEmpty ? null : _checkpoints.first.id;
      final prevFiles = prevId == null
          ? <String, String>{}
          : await _loadTree(prevId);
      // 大文件直通 + 截断保护：与 pending 预览共用同一口径，
      // 保证面板上看到的未记录变更就是记录时会落下的差异。
      await _reconcileCapturedTrees(
        root: root,
        prevFiles: prevFiles,
        currentFiles: currentFiles,
      );

      var changes = _diffTrees(prevFiles, currentFiles);
      // 生成文件不进变更列表：本节点起不再收录（_isSnapshotSkipped），旧节点
      // 已收录的也要从 diff 里滤掉——否则"新快照少了这些 key"会被判成
      // deleted，版本面板反而冒出「删除了 macos/Flutter/ephemeral/…」，用户
      // 只是跑了一次 `flutter pub get`。
      changes = changes
          .where((c) => !CheckpointStore._isSnapshotSkipped(c.path))
          .toList(growable: false);
      // 默认无变化不记节点；user-edit / ai-edit 有真实 diff 才落盘。
      final keepEmpty = allowEmpty || kind == 'manual';
      if (changes.isEmpty && !keepEmpty) {
        return null;
      }

      await _writeTree(id, currentFiles);
      // 测试钩子：capture→materialize 窗口注入工作区改动（重读失配窗口）。
      if (CheckpointStore.debugBeforeCheckpointMaterialize != null) {
        try {
          await CheckpointStore.debugBeforeCheckpointMaterialize!();
        } catch (_) {}
      }
      changes = await _materializeDiffs(
        changes: changes,
        prevFiles: prevFiles,
        currentFiles: currentFiles,
        prevId: prevId,
        currentFromWorkspace: true,
        // 采集路径 fail-soft：历史链缺文本只让该文件 diff 落占位，
        // 不让整节点失败波及后续所有节点（恢复/重做仍 fail-closed）。
        failSoft: true,
      );

      final diffFile = File(p.join(versions.path, 'diffs', '$id.json'));
      // R3-03：先记 journal 再落 tree/diff/manifest，崩溃可重放收尾或清孤儿。
      // R2-CK2注：tree落盘早于journal是既有顺序（tree需先算diff链），
      // 崩在tree/journal之间留孤儿tree由_gcOrphanArtifacts清，不静默丢节点。
      await _writeCommitJournal(id, prevId);
      await _writeFileAtomic(
        diffFile,
        jsonEncode({
          'id': id,
          'prevId': prevId,
          'changes': changes.map((e) => e.toJson()).toList(),
        }),
      );
      _diffCache[id] = changes;
      _boundVersionCaches();

      // R3：顺手记录 git 元信息（失败/无仓库则全空，不阻塞落盘）。
      final git = await GitSnapshot.capture(root);
      final info = CheckpointInfo(
        id: id,
        message: message,
        createdAt: DateTime.now(),
        kind: kind,
        files: changes.map((e) => e.path).toList(),
        chatId: chatId,
        toolCallId: toolCallId,
        gitBranch: git.branch,
        gitCommit: git.commit,
        gitDirty: git.dirty,
      );
      _checkpoints.insert(0, info);
      // R3-04/B6：合并已下沉 _saveManifest，保存前不再单独合并。
      // S4-11：旧"防重复插入"分支恒 false（上一行刚 insert 同一 info），
      // 死代码已删。
      await _saveManifest();
      await _clearCommitJournal();
      // R20-D1：capture 收尾同跑一次 versions 树权限收紧——本轮新写入的
      // diffs/blobs 不再以 0644 裸奔至下次 bind。
      _hardenVersionsPerms();
      // git 锚点：成功落盘后 fire-and-forget 记命名 commit，不阻塞返回。
      // A4-12：传入锁内已捕获的 git 快照——maybeAnchorCommit 复用其仓库
      // 判定与 status 输出，不再重复 rev-parse/status 子进程。
      // D7：锚点前探测在途回退/恢复——checkpoint 返回后用户立即回退时，
      // anchor 的 git add -A 可把回退中间态编入用户 git 历史。捕获此刻的
      // 全局恢复世代，锚点执行时世代已前进（回退/恢复开始会 bump）或
      // _busy 仍被占（本窗后续操作在途）即跳过本轮锚点（漏记一次命名
      // commit 可接受，历史污染不可接受）。
      final anchorGen = CheckpointStore.currentRestoreGen;
      try {
        unawaited(() async {
          // 锚点排队窗口：让出事件循环后复检——紧随其后的 revert/restore
          // 在此窗口启动即可被世代探测发现。
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (_busy || CheckpointStore.currentRestoreGen != anchorGen) {
            return;
          }
          await GitAnchor.maybeAnchorCommit(
            root,
            info.message,
            snapshot: git,
            // R20-D4：add→commit 窗口竞态复检——回退/恢复启动（世代前进或
            // _busy 占用）即放弃本轮锚点，不把回退中间态编入用户 git 历史。
            shouldAbort: () =>
                _busy || CheckpointStore.currentRestoreGen != anchorGen,
          );
        }());
      } catch (_) {}
      // worktree 隔离：变化文件数达阈值且开启时，fire-and-forget 建备份分支。
      unawaited(() async {
        try {
          final threshold = await GitWorktree.prefsThreshold();
          if (changes.length >= threshold &&
              await GitWorktree.prefsAutoIsolate()) {
            await GitWorktree.ensureBackupBranch(root, 'pre-checkpoint');
          }
        } catch (_) {}
      }());
      // 4.4 版本上限：只保留最近 100 个节点，超量删最旧的 ai 单步节点，
      // manual/auto-backup 保留。无上限曾导致每 tool 一节点无限膨胀。
      await _enforceVersionCap();
      notifyVersionChanged();
      // 遥测：checkpoint 成功后记一条（仅数量，不记路径原文）。
      try {
        await Telemetry.record('checkpoint', {
          'kind': kind,
          'files': info.files.length,
        });
      } catch (_) {}
      return info;
      // B1：_busy 的占用/释放上收到公共 checkpoint() 入口；借位入口不动
      // _busy（锁归外层持有），本主体不再重复管理锁。
    }
  }

  /// 版本数上限 GC：超限时只删 ai-edit-step，且每个 chatId 至少保留 1 个；
  /// manual/auto-backup/user-edit/ai-edit 永不淘汰。上限读 prefs versionMaxNodes（默认100，20~500）。
  /// 不可淘汰时直接返回：此前静默超限，多手动/多会话可永久超限，
  /// 此处不再假装回收，调用方靠 manifest 长度可见。
  Future<void> _enforceVersionCap({int? maxVersions}) async {
    final max = maxVersions ?? await CheckpointStore.versionMaxNodes();
    if (_checkpoints.length <= max) return;
    final ordered = _orderedOldToNew();
    // 每个 chatId 至少保留 1 个：先统计各 chat 最新节点（时间线最靠后=数组最靠前）。
    final keepLatestByChat = <String>{};
    final seenChat = <String>{};
    for (final cp in _checkpoints) {
      final chat = cp.chatId;
      if (chat == null || chat.isEmpty) continue;
      if (seenChat.add(chat)) keepLatestByChat.add(cp.id);
    }
    var need = _checkpoints.length - max;
    final evictable = <String>{};
    // 从最旧往新扫描，只淘汰 ai-edit-step，且跳过各 chat 最新保留节点。
    for (final cp in ordered) {
      if (need <= 0) break;
      if (cp.kind != 'ai-edit-step') continue;
      if (keepLatestByChat.contains(cp.id)) continue;
      evictable.add(cp.id);
      need--;
    }
    if (evictable.isEmpty) return;
    // checkpoint() 持 _busy 锁内调用：借位执行，内层 dropVersions 靠
    // _dropReentrancy 通过 _busy 守卫（否则直接抛错被吞，上限永不生效）。
    final borrowed = _busy;
    if (borrowed) _dropReentrancy++;
    try {
      await dropVersions(evictable);
    } catch (e) {
      // B6：淘汰失败必须留痕——此前整段吞掉且照常返回成功，版本数上限
      // 失效时调用方与日志都无痕迹（manifest 只增不减无从推断）。记
      // warn 不阻断 checkpoint 主链（回收失败不应让记版本本身失败）。
      AppLogger.instance.warn(
        'checkpoint',
        '版本上限淘汰失败（将超出上限，需手动清理）：${evictable.length} 个节点：$e',
      );
    } finally {
      if (borrowed) _dropReentrancy--;
    }
  }

  /// 采集树与基线树的口径对齐：大文件直通 + 截断保护。
  ///
  /// checkpoint（记录）与 pending（未记录变更预览）共用这一份口径，
  /// 保证面板上看到的差异就是点「记录」时真正落下的差异；
  /// 任何新增的"不追踪"规则只需改这里，两侧不会各走一套。
  Future<void> _reconcileCapturedTrees({
    required String root,
    required Map<String, String> prevFiles,
    required Map<String, String> currentFiles,
  }) async {
    // 大文件直通保留：_captureWorkspace 跳过 >2MB 文件（防内存爆），
    // 此前缺失即判 deleted，下次 checkpoint 记删除，restore 再覆盖/删除用户大文件。
    // 现盘上仍存在且超限即沿用旧 hash（untracked，不记 deleted、不记 modified）。
    for (final key in prevFiles.keys) {
      if (currentFiles.containsKey(key)) continue;
      try {
        final f = File(p.join(root, key));
        if (await f.exists() && await f.length() > 2 * 1024 * 1024) {
          currentFiles[key] = prevFiles[key]!;
        }
      } catch (_) {}
    }
    // R1-B1：截断保护——capture 触及条目上限时，未扫到的既有文件不得
    // 被记成 deleted（此前 _diffTrees 相对上一版即判删，restore 按期望
    // 缺失物理删除这些文件，且不走回收站）。"未观察即未变更"：prevFiles
    // 中未进 currentFiles 的键按原 hash 并入，diff 不再产生 delete。
    // 代价：未扫到文件的真实改动本节点不追踪（下个未截断节点补记），
    // 截断告警已在 _captureWorkspace 打出。
    if (_lastCaptureTruncated) {
      for (final entry in prevFiles.entries) {
        currentFiles.putIfAbsent(entry.key, () => entry.value);
      }
    }
  }

  Future<Map<String, String>> _captureWorkspace(String root) async {
    final result = <String, String>{};
    _lastCaptureTruncated = false;
    // F7 多根边界：checkpoint 内容寻址快照只扫描主根，附加根不入快照、
    // 不参与回滚（附加根仅参与文件操作与审批）。
    final rootDir = Directory(root);
    // B13：条目上限——超限打截断旗标+告警后停止扫描，扫描有界；
    // 超出部分本节点不追踪（同 >2MB 直通的"不追踪"哲学，防大仓每轮
    // 全量枚举+逐文件读）。
    final cap =
        CheckpointStore.debugCaptureMaxEntriesOverrideForTest ??
        CheckpointStore.captureMaxEntries;
    // C6（2026-12-22 轮）：改手写栈式遍历，目录名命中 _snapshotSkipDirs
    // 即不 descend（跳目录而非跳文件）——此前 rootDir.list(recursive:true)
    // 完整枚举整棵树（含 node_modules/build 数十万 inode），跳过判断发生
    // 在枚举之后，5000 条目 cap 只限收录不限遍历，大仓每轮快照 IO 与
    // 遍历量成正比且无上界（B13 注释自述目标未达成）。枚举成本现与
    // "有效目录树"成比例。
    final pending = <Directory>[rootDir];
    var traversalStopped = false;
    while (pending.isNotEmpty && !traversalStopped) {
      final dir = pending.removeLast();
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is Directory) {
            // 跳目录：忽略名单命中即不 descend（与文件级 _isSnapshotSkipped
            // 任一段命中口径一致——目录段命中后其下全部文件本就跳过）。
            if (CheckpointStore._snapshotSkipDirs.contains(
              p.basename(entity.path),
            )) {
              continue;
            }
            pending.add(entity);
            continue;
          }
          if (entity is! File) continue;
          final rel = p.relative(entity.path, from: root);
          if (CheckpointStore._isSnapshotSkipped(rel)) continue;
          if (p.basename(rel) == '.DS_Store') continue;
          if (_isTempSidecar(rel)) continue;
          if (result.length >= cap) {
            _lastCaptureTruncated = true;
            AppLogger.instance.warn(
              'checkpoint',
              '工作区文件数超 $cap 上限，快照已截断：$root',
            );
            traversalStopped = true;
            break;
          }
          String? hash;
          try {
            // 先判大小再读：此前 readAsBytes 后才判 2MB，大文件照样进内存。
            // R2-1：读后复检+链接复检——length→read间隙外部追加到GB即OOM，
            // 枚举后file→symlink替换即跟随读出区外。读后字节复检超限即跳过，
            // 读前链接复检命中即跳过（枚举到读之间换链）。
            if (FileSystemEntity.typeSync(entity.path, followLinks: false) ==
                FileSystemEntityType.link) {
              continue;
            }
            final size = await entity.length();
            if (size > 2 * 1024 * 1024) continue;
            // B1：有界读——"length 门→读取"间隙文件被外部追加到超限（TOCTOU）
            // 不再全量进内存；读入超限（null）按超大分档跳过，不进快照。
            if (CheckpointStore.debugModifyAfterLengthGateForTest != null) {
              try {
                await CheckpointStore.debugModifyAfterLengthGateForTest!(rel);
              } catch (_) {}
            }
            final bytes = await CheckpointStore.readFileBounded(
              entity,
              2 * 1024 * 1024,
            );
            if (bytes == null) continue;
            // B14：读后类型复检——枚举到读之间文件被替换为目录/链接时，
            // readAsBytes 拿到的已非原文件内容，非 file 即丢弃该条目不进快照。
            if (FileSystemEntity.typeSync(entity.path, followLinks: false) !=
                FileSystemEntityType.file) {
              continue;
            }
            hash = sha1.convert(bytes).toString();
            if (_decodeText(bytes) == null) {
              try {
                await _writeBlob(hash, bytes);
              } catch (_) {
                // blob 落盘失败仍保留 hash：后续读取走 missing 报错路径，
                // 不让文件从快照里静默消失导致差量算错。
              }
            }
            result[rel] = hash;
          } catch (_) {
            // B11：读失败才跳过——hash 已算出后不可能再抛（_decodeText 不抛、
            // _writeBlob 内部已吞错、map 赋值不抛），旧"hash!=null 回填"分支
            // 恒不可达，属死代码已删除。
          }
        }
      } catch (_) {
        // 目录枚举失败（权限/竞态删除）跳过该目录，不阻断整轮快照。
      }
    }
    return result;
  }
}
