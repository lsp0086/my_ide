part of 'workspace_controller.dart';

/// 文件操作域：新建/重命名/删除（回收站）/拖入导入与 realpath 围栏。
extension WorkspaceControllerFiles on WorkspaceController {
  /// 切回应用时：刷新树，检测已打开文件的外部覆盖/删除。
  /// 脏 tab 磁盘变了只记冲突并返回 conflicts，不静默覆盖；干净 tab 才重载。
  /// 返回发生外部改动的绝对路径（可用于记版本）。
  Future<List<String>> scanExternalChangesOnResume() async {
    if (!_hasWorkspaceSafe || _scanningExternal) return const [];
    _scanningExternal = true;
    try {
      await loadTree();
      final changed = <String>[];
      final deleted = <String>[];
      final conflicts = <String>[];
      for (final tab in List<OpenEditorTab>.from(_tabs)) {
        final path = tab.path;
        if (_conflictPaths.contains(path)) continue;
        final now = _currentMtimeMs(path);
        // 文件已不存在：视为外部删除，需要记变更。
        if (now == null) {
          // D23 同口径：stat 瞬时失败（网络盘/AV 占用，文件仍在）与"确认
          // 不存在"都返回 null——先 existsSync 复检，文件仍在即跳过该 tab，
          // 不误判外部删除误关干净标签（与 _handleWatchBurst 复检一致）。
          if (File(path).existsSync()) continue;
          if (_diskMtimeUs.containsKey(path)) {
            if (_dirtyPaths.contains(path)) {
              if (_conflictPaths.add(path)) conflicts.add(path);
            } else {
              deleted.add(path);
              _diskMtimeUs.remove(path);
            }
          } else {
            // 从未记过 mtime 且文件确不存在：按外部删除记（原口径保留）。
            deleted.add(path);
          }
          continue;
        }
        final known = _diskMtimeUs[path];
        if (known == null) {
          _diskMtimeUs[path] = now;
          continue;
        }
        if (now != known) {
          if (_dirtyPaths.contains(path)) {
            if (_conflictPaths.add(path)) conflicts.add(path);
          } else {
            changed.add(path);
            _diskMtimeUs[path] = now;
          }
        }
      }
      final all = [...changed, ...deleted];
      if (all.isNotEmpty || conflicts.isNotEmpty) {
        // 先关已删标签，再刷新其余内容。
        for (final path in deleted) {
          closeTab(path);
        }
        if (changed.isNotEmpty) {
          await notifyExternalChanges(changed);
          for (final path in changed) {
            rememberDiskStamp(path);
          }
        } else if (deleted.isNotEmpty) {
          await loadTree();
        }
        if (conflicts.isNotEmpty) {
          try {
            onExternalConflict?.call(conflicts);
          } catch (_) {}
          // A13：await 间隙 dispose 后不再 notify。
          if (_disposed) return [...all, ...conflicts];
          notifyWorkspaceChanged();
        }
      }
      return [...all, ...conflicts];
    } finally {
      _scanningExternal = false;
      // R20-D9：resume 扫描期间被置脏的 watch 事件同口径补跑——此前仅
      // _handleWatchBurst 消费该标志，resume 扫描窗口内的唯一事件被丢弃，
      // 外部改动要等下一个事件/下次 resume 才可见。
      if (_watchDirtyDuringScan && !_disposed && _hasWorkspaceSafe) {
        _watchDirtyDuringScan = false;
        // ignore: unawaited_futures
        _handleWatchBurst();
      }
    }
  }

  /// 在指定目录（或工作区根）新建文件。空名拒绝。返回绝对路径。
  /// 同 AgentTools 写侧口径：父目录外链此前词法在区内但落盘跟随到区外。
  /// 敏感路径同样拦截：UI/拖拽此前可新建覆盖 .git/hooks 等，绕过 Agent 门禁。
  Future<String?> createFile(String parentDir, String name) async {
    final root = _rootPath;
    if (root == null) return null;
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') return null;
    if (trimmed.contains('/') || trimmed.contains('\\')) return null;
    final parent = Directory(parentDir);
    if (!await parent.exists()) return null;
    final abs = p.normalize(p.join(parent.path, trimmed));
    // F7：附加根内新建同样放行；词法归属 + realpath 围栏收敛判定。
    final ownerRoot = _containingRootOf(abs);
    if (ownerRoot == null) return null;
    if (!_insideAnyRootAfterRealpath(abs)) return null;
    if (WorkspaceFs.isSensitiveRelative(p.relative(abs, from: ownerRoot))) {
      return null;
    }
    final file = File(abs);
    if (await file.exists()) return null;
    // D19：exists→create 非 exclusive 竞态——窗口内他人创建则调用方误报
    // 成功并打开他人文件。改 exclusive create，撞名即返回 null。
    try {
      await file.create(recursive: true, exclusive: true);
    } catch (_) {
      return null;
    }
    // R2-UI1 同口径（renamePath 已有建后复检）：create(recursive:true) 会
    // 跟随"检查后"被替换成外链的父目录在区外落盘——建后对最终路径再做
    // 一次 realpath 围栏 + 父目录归属复检，不过即自删并返回 null。
    if (!_insideAnyRootAfterRealpath(abs)) {
      try {
        await file.delete();
      } catch (_) {}
      return null;
    }
    await loadTree();
    this.openFile(abs);
    return abs;
  }

  /// 在指定目录（或工作区根）新建文件夹。空名拒绝。返回绝对路径。
  Future<String?> createFolder(String parentDir, String name) async {
    final root = _rootPath;
    if (root == null) return null;
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') return null;
    if (trimmed.contains('/') || trimmed.contains('\\')) return null;
    final parent = Directory(parentDir);
    if (!await parent.exists()) return null;
    final abs = p.normalize(p.join(parent.path, trimmed));
    // F7：附加根内新建同样放行；词法归属 + realpath 围栏收敛判定。
    final ownerRoot = _containingRootOf(abs);
    if (ownerRoot == null) return null;
    if (!_insideAnyRootAfterRealpath(abs)) return null;
    if (WorkspaceFs.isSensitiveRelative(p.relative(abs, from: ownerRoot))) {
      return null;
    }
    final dir = Directory(abs);
    if (await dir.exists()) return null;
    await dir.create(recursive: true);
    // R2-UI1 同口径（createFile 同批补齐）：建后对最终路径再做一次
    // realpath 围栏复检，父链换链落到区外即自删并返回 null。
    if (!_insideAnyRootAfterRealpath(abs)) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
      return null;
    }
    await loadTree();
    selectInTree(abs, isDirectory: true);
    return abs;
  }

  /// 在系统文件管理器中显示路径（macOS Finder / Windows 资源管理器 / Linux）。
  Future<void> revealInFileManager(String path) async {
    try {
      if (Platform.isMacOS) {
        await Process.run('open', ['-R', path]);
      } else if (Platform.isWindows) {
        await Process.run('explorer', ['/select,', path]);
      } else {
        final dir = FileSystemEntity.isDirectorySync(path)
            ? path
            : p.dirname(path);
        await Process.run('xdg-open', [dir]);
      }
    } catch (_) {}
  }

  /// 重命名/移动工作区内文件或文件夹。返回新绝对路径，失败返回 null。
  /// 同名目标直接拒绝，不覆盖；成功后迁移 tab/dirty/磁盘戳并刷新树。
  /// [newNameOrRelativePath] 可为同目录新名，也可为相对根的跨目录路径（实现 move）。
  Future<String?> renamePath(
    String oldAbsolutePath,
    String newNameOrRelativePath,
  ) async =>
      (await renamePathDetailed(oldAbsolutePath, newNameOrRelativePath)).path;

  /// H18：重命名/移动的明细版——失败原因显式分类（来源：VS Code 1.145 /
  /// Lapce CHANGELOG 的"移动重名冲突明确报错"）。[error] 非空时区分
  /// 「目标已存在：<名>」与其它失败（无效名称/越界/敏感路径/IO 异常）。
  Future<({String? path, String? error})> renamePathDetailed(
    String oldAbsolutePath,
    String newNameOrRelativePath,
  ) async {
    final root = _rootPath;
    if (root == null) return (path: null, error: '未打开项目');
    final oldAbs = p.normalize(oldAbsolutePath);
    // F7：附加根内重命名同样放行；禁止改任一根自身。
    final oldOwner = _containingRootOf(oldAbs);
    if (oldOwner == null || oldAbs == p.normalize(oldOwner)) {
      return (path: null, error: '路径不在工作区内');
    }
    final trimmed = newNameOrRelativePath.trim();
    if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') {
      return (path: null, error: '名称无效');
    }
    final String newAbs;
    if (trimmed.contains('/') || trimmed.contains('\\')) {
      newAbs = p.normalize(p.join(root, trimmed));
    } else {
      newAbs = p.normalize(p.join(p.dirname(oldAbs), trimmed));
    }
    if (newAbs == oldAbs) return (path: oldAbs, error: null);
    final newOwner = _containingRootOf(newAbs);
    if (newOwner == null) return (path: null, error: '目标路径不在工作区内');
    // 两端 realpath 复检：父目录外链此前可经 rename 移出区外。
    // 敏感路径同样拦截：重命名覆盖 .git/hooks 等此前可绕过 Agent 门禁。
    if (!_insideAnyRootAfterRealpath(oldAbs) ||
        !_insideAnyRootAfterRealpath(newAbs) ||
        WorkspaceFs.isSensitiveRelative(p.relative(newAbs, from: newOwner))) {
      return (path: null, error: '目标路径越界或命中敏感路径');
    }
    try {
      final type = FileSystemEntity.typeSync(oldAbs, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        return (path: null, error: '源文件不存在');
      }
      if (FileSystemEntity.typeSync(newAbs, followLinks: false) !=
          FileSystemEntityType.notFound) {
        // H18：重名冲突显式报错且指明冲突路径（相对所属根，附加根内同样
        // 可读），不再与其它失败混为一句、也不只报基名（跨目录 move 时
        // 基名定位不到冲突位置）。
        return (
          path: null,
          error: '目标已存在：${p.relative(newAbs, from: newOwner)}',
        );
      }
      // 跨目录 move 时自动建父目录；同目录 rename 不需要。
      await Directory(p.dirname(newAbs)).create(recursive: true);
      // R2-UI1：建后二次复检——检查→create窗口父链被换成外链时，
      // create在区外建目录且rename移出区外。现不通过即中止。
      if (!_insideAnyRootAfterRealpath(newAbs)) {
        return (path: null, error: '目标路径越界或命中敏感路径');
      }
      if (type == FileSystemEntityType.directory) {
        // B44 修订：原设计在 newAbs 内放 exclusive 占位文件
        // （createSync recursive:true）防外部并发占位——但 recursive
        // 创建会把目标目录整个预建出来，Directory.rename 对非空目标
        // 恒报 ENOTEMPTY，一切目录重命名/移动必然失败并遗留空目录
        // （实测复现，文件树 rename 对该分支零回归保护）。POSIX rename
        // 语义本身已 fail-safe：目标为外部新建的非空目录时 ENOTEMPTY、
        // 为文件时 ENOTDIR，均不覆盖外部内容；故改为 rename 前一刻
        // 复检目标缺席 + 直接 rename，残留窗口最坏只涉及空目录。
        if (FileSystemEntity.typeSync(newAbs, followLinks: false) !=
            FileSystemEntityType.notFound) {
          return (
            path: null,
            error: '目标已存在：${p.relative(newAbs, from: newOwner)}',
          );
        }
        await Directory(oldAbs).rename(newAbs);
      } else if (type == FileSystemEntityType.file) {
        // R1-B9：exclusive 占位两步提交——预检与 rename 之间的替换窗口
        // 此前被 POSIX rename 静默顶掉目标位新文件（外部并发新建不进
        // 回收站即丢失）。先 O_EXCL 占位：占位失败即目标已被外部占用，
        // 中止不覆盖；占位成功后 rename 只替换我们自己的占位，外部
        // 并发新建不再被顶掉。
        final placeholder = File(newAbs);
        try {
          placeholder.createSync(exclusive: true);
        } on FileSystemException {
          // H18：与预检同文案——指明冲突路径。
          return (
            path: null,
            error: '目标已存在：${p.relative(newAbs, from: newOwner)}',
          );
        }
        try {
          await File(oldAbs).rename(newAbs);
        } catch (_) {
          try {
            placeholder.deleteSync();
          } catch (_) {}
          rethrow;
        }
      } else {
        return (path: null, error: '不支持的文件类型');
      }
      _retargetTabs(oldAbs, newAbs);
      _diskMtimeUs.remove(oldAbs);
      _conflictPaths.remove(oldAbs);
      rememberDiskStamp(newAbs);
      await loadTree();
      return (path: newAbs, error: null);
    } catch (e) {
      return (path: null, error: '移动失败：$e');
    }
  }

  /// 重命名时侧车跟随新路径：读旧稿写新稿后删旧稿，IO 吞错不抛。
  Future<void> _moveDraftSidecar(String oldPath, String newPath) async {
    try {
      String hexOf(String s) => crypto.sha1.convert(utf8.encode(s)).toString();
      final root = _rootPath;
      if (root == null) return;
      final oldFile = File(p.join(root, '.my_ide', 'drafts', '${hexOf(oldPath)}.draft'));
      if (!await oldFile.exists()) return;
      // B6：有界读旧稿——超限/不可解码按损坏跳过迁移并保留原文件，
      // 不把巨型/毒稿继续写成新侧车。
      final max = WorkspaceController._draftSidecarMaxBytes;
      final oldBytes = <int>[];
      var oldTotal = 0;
      var oldTooBig = false;
      await for (final chunk in oldFile.openRead(0, max + 1)) {
        oldBytes.addAll(chunk);
        oldTotal += chunk.length;
        if (oldTotal > max) {
          oldTooBig = true;
          break;
        }
      }
      if (oldTooBig) return;
      final String text;
      try {
        text = utf8.decode(oldBytes);
      } catch (_) {
        return;
      }
      final newFile = File(p.join(root, '.my_ide', 'drafts', '${hexOf(newPath)}.draft'));
      await newFile.parent.create(recursive: true);
      // R1-B7：与 persistDraftSidecar 同口径 tmp+rename——此前直写
      // writeAsString，rename/崩溃窗口内断电即留半写新稿。
      final nonce =
          '${DateTime.now().microsecondsSinceEpoch}-${WorkspaceController._rng.nextInt(1 << 32).toRadixString(36)}';
      final tmp = File('${newFile.path}.$pid-$nonce.tmp');
      await tmp.writeAsString(text, flush: true);
      try {
        await tmp.rename(newFile.path);
      } catch (_) {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
        rethrow;
      }
      await oldFile.delete();
    } catch (_) {}
  }

  void _retargetTabs(String oldAbs, String newAbs) {
    final isDirRename = _tabs.any((t) => p.isWithin(oldAbs, t.path));
    for (var i = 0; i < _tabs.length; i++) {
      final tab = _tabs[i];
      String? next;
      if (tab.path == oldAbs) {
        next = newAbs;
      } else if (p.isWithin(oldAbs, tab.path)) {
        next = p.join(newAbs, p.relative(tab.path, from: oldAbs));
      }
      if (next == null) continue;
      _tabs[i] = OpenEditorTab(
        path: next,
        name: p.basename(next),
        kind: tab.kind,
        isDirty: tab.isDirty,
      );
      if (_dirtyPaths.remove(tab.path)) _dirtyPaths.add(next);
      // 重命名时内存稿随路径迁移；旧侧车异步清掉，避免旧名残留误恢复。
      final draft = _draftBuffers.remove(tab.path);
      if (draft != null) _draftBuffers[next] = draft;
      unawaited(_moveDraftSidecar(tab.path, next));
      if (_conflictPaths.remove(tab.path)) _conflictPaths.add(next);
      final stamp = _diskMtimeUs.remove(tab.path);
      if (stamp != null) _diskMtimeUs[next] = stamp;
      final epoch = _pathContentEpoch.remove(tab.path);
      if (epoch != null) _pathContentEpoch[next] = epoch;
      if (_activePath == tab.path) _activePath = next;
      if (_selectedPath == tab.path) _selectedPath = next;
    }
    // 目录重命名：未挂载脏稿（无 tab 但 dirty 保留）随目录迁移，避免残留旧路径。
    for (final path in List.of(_dirtyPaths)) {
      if (path == oldAbs || p.isWithin(oldAbs, path)) {
        final next = path == oldAbs
            ? newAbs
            : p.join(newAbs, p.relative(path, from: oldAbs));
        _dirtyPaths.remove(path);
        _dirtyPaths.add(next);
        final draft = _draftBuffers.remove(path);
        if (draft != null) _draftBuffers[next] = draft;
        unawaited(_moveDraftSidecar(path, next));
      }
    }
    if (isDirRename) notifyWorkspaceChanged();
  }

  /// 删除工作区内文件/文件夹，并关闭相关标签。返回相对路径列表。
  Future<List<String>> deletePaths(List<String> absolutePaths) async {
    final root = _rootPath;
    if (root == null || absolutePaths.isEmpty) return const [];
    final deletedRel = <String>[];
    // R3-03：UI 删除同样走回收站。此前 Directory.delete(recursive:true) 永久删除，
    // 与 AgentTools._delete（回收站）口径不一致，误删不可恢复。
    final trashDir = Directory(p.join(root, '.my_ide', 'trash'));
    try {
      await trashDir.create(recursive: true);
    } catch (_) {}
    final stamp = DateTime.now().millisecondsSinceEpoch;
    for (final raw in absolutePaths) {
      final abs = p.normalize(raw);
      // F7：附加根内删除同样放行（回收站仍在主根 .my_ide/trash）。
      final ownerRoot = _containingRootOf(abs);
      if (ownerRoot == null) continue;
      // 禁止直接删任一根
      if (abs == p.normalize(ownerRoot)) continue;
      // 父链外链复检：区内链接本身此前按 type 区分，父目录外链可删区外。
      if (!_insideAnyRootAfterRealpath(abs)) continue;
      // UI 删除同样拦敏感路径：与 create/rename 对齐，此前可直删 .git/hooks 等。
      if (WorkspaceFs.isSensitiveRelative(p.relative(abs, from: ownerRoot))) {
        continue;
      }
      try {
        final type = FileSystemEntity.typeSync(abs, followLinks: false);
        // D2：回收站命名必须与 AgentTools._moveToTrash 的生态格式一致
        // `<stamp>_<pid-rand>_<原名>`（pid-rand 合段、段内连字符）。此前 4 段式
        // `stamp_pid_rand_原名` 被解析器按旧格式剥离，rand 段混入原名：
        // .env 变 `ab3f_.env` 导致 isSensitiveTrashEntry/敏感剥离漏判
        // （回收站中已删密钥可免审批直读），trashRestore 恢复名错位。
        final trashSuffix =
            '$pid-${WorkspaceController._rng.nextInt(1 << 32).toRadixString(36)}';
        Future<String> uniqueDest() async {
          var dest = p.join(trashDir.path, '${stamp}_${trashSuffix}_${p.basename(abs)}');
          var i = 0;
          while (await File(dest).exists() ||
              await Directory(dest).exists() ||
              await Link(dest).exists()) {
            i++;
            // 碰撞后缀保留 pid-rand 段：与 AgentTools 口径一致，避免解析器错位。
            dest = p.join(
              trashDir.path,
              '${stamp}_${trashSuffix}_${i}_${p.basename(abs)}',
            );
          }
          return dest;
        }

        if (type == FileSystemEntityType.directory) {
          // 链接本身不跟随：rename 链接本体进回收站，不删目标。
          // 跨盘 rename 失败回退拷贝+删除（与 AgentTools._moveToTrash 同口径）。
          // R2-A6 回退校验：拷贝不完整即不删源，此前半截亦删源致丢数据。
          final dest = await uniqueDest();
          try {
            await Directory(abs).rename(dest);
          } catch (_) {
            // A2-5：回退拷贝前先做条目/字节预算（与导入 _copyDirectory
            // 同口径 5 万条目 / 512MB）——此前裸递归拷贝无预算，删大目录
            // 即 .my_ide/trash 无界膨胀。超预算抛错（外层 catch 摘除本条，
            // 不进 deletedRel、不关 tab、不删源）。
            var budgetBytes = 0;
            var budgetEntries = 0;
            await for (final e in Directory(abs).list(
              recursive: true,
              followLinks: false,
            )) {
              budgetEntries++;
              if (e is File) {
                try {
                  budgetBytes += await e.length();
                } catch (_) {}
              }
              if (budgetEntries > 50000 ||
                  budgetBytes > 512 * 1024 * 1024) {
                throw StateError(
                  '目录过大（>50000 条目或 >512MB），回收站拷贝已中止，'
                  '未删除：$abs',
                );
              }
            }
            await Directory(dest).create(recursive: true);
            var copyOk = true;
            try {
              await for (final child in Directory(
                abs,
              ).list(recursive: true, followLinks: false)) {
                final rel = p.relative(child.path, from: abs);
                final target = p.join(dest, rel);
                // B7：链接本体按目标重建（对齐 AgentTools._moveToTrash），
                // 此前 continue 丢弃链接后仍删源，回收站备份不完整。
                if (child is Link) {
                  final linkTarget = await child.target();
                  await Link(target).parent.create(recursive: true);
                  await Link(target).create(linkTarget);
                  continue;
                }
                if (child is Directory) {
                  await Directory(target).create(recursive: true);
                } else if (child is File) {
                  await File(target).parent.create(recursive: true);
                  await File(child.path).copy(target);
                }
              }
            } catch (_) {
              copyOk = false;
            }
            if (copyOk) {
              // A2-8：拷贝成功但删源失败必须上浮——此前失败被吞，
              // deletedRel 已含该路径，UI 报已删、关 tab，源目录残留成
              // 双份。抛错后外层 catch 摘除本条（不报已删）。
              await Directory(abs).delete(recursive: true);
            } else {
              // B12：半拷贝清理——拷贝中断不得在回收站留半截目录，
              // 也不得静默滑到下方按"已删除"收口（deletedRel/关 tab，
              // 源目录其实还在）。递归删除半拷贝 dest 后上抛，外层
              // catch 摘除本条（不报已删、不关 tab、源保留）。
              try {
                await Directory(dest).delete(recursive: true);
              } catch (_) {}
              throw StateError(
                '回收站拷贝未完成，已中止删除（保留原目录）：$abs',
              );
            }
          }
        } else if (type == FileSystemEntityType.file) {
          final dest = await uniqueDest();
          var moved = false;
          try {
            await File(abs).rename(dest);
            moved = true;
          } catch (_) {
            // R2-A6 同上：拷贝失败不删源。B7：补拷贝后长度一致性校验
            // （对齐 AgentTools._moveToTrash），半拷贝不删源、不误报已删除。
            try {
              await File(abs).copy(dest);
              final srcLen = await File(abs).length();
              final dstLen = await File(dest).length();
              if (srcLen == dstLen) {
                await File(abs).delete();
                moved = true;
              } else {
                try {
                  await File(dest).delete();
                } catch (_) {}
              }
            } catch (_) {}
          }
          if (!moved) continue;
        } else if (type == FileSystemEntityType.link) {
          // 链接本身进回收站：此前 else 分支直接跳过，UI 删链接无效果。
          // A12：rename 失败（如跨盘）不得永久删除——按回收站口径改拷贝
          // 链接目标串（Link(dest).create），成功后再删源；拷贝也失败则
          // continue（不记入 deletedRel），不再谎报已进回收站。
          final dest = await uniqueDest();
          var moved = false;
          try {
            await Link(abs).rename(dest);
            moved = true;
          } catch (_) {
            try {
              final target = await Link(abs).target();
              await Link(dest).create(target);
              await Link(abs).delete();
              moved = true;
            } catch (_) {
              try {
                final badCopy = Link(dest);
                if (await badCopy.exists()) await badCopy.delete();
              } catch (_) {}
            }
          }
          if (!moved) continue;
        } else {
          continue;
        }
        // F7：附加根条目按所属根取相对路径，主根条目口径不变。
        deletedRel.add(p.relative(abs, from: ownerRoot));
        // 关掉该路径及其子路径标签
        final toClose = _tabs
            .where((t) => t.path == abs || p.isWithin(abs, t.path))
            .map((t) => t.path)
            .toList();
        for (final path in toClose) {
          closeTab(path);
          // 删除文件时脏态与草稿一并清：closeTab 为取回保留脏态，但文件已进回收站，
          // 残留 dirty/侧车会在下次打开时误恢复已删内容。
          _dirtyPaths.remove(path);
          _draftBuffers.remove(path);
          unawaited(clearDraftSidecar(path));
        }
        // 目录删除：未挂载脏稿（tab 已关但 dirty 保留）同样清理，避免已删内容残留。
        for (final path in List.of(_dirtyPaths)) {
          if (path == abs || p.isWithin(abs, path)) {
            _dirtyPaths.remove(path);
            _draftBuffers.remove(path);
            unawaited(clearDraftSidecar(path));
          }
        }
        // B42：冲突标记一并清（含子路径）——此前只清 tab/dirty/draft，
        // 残留标记使同名路径重建后 watch（_handleWatchBurst）、
        // scanExternalChangesOnResume、autosaveDirtyTabs 对该路径
        // 永久 continue：外部覆盖不可见、脏内容不再自动保存。
        // 与 renamePath 的标记迁移（:338）和 watch 删除分支（:183）同口径。
        for (final path in List.of(_conflictPaths)) {
          if (path == abs || p.isWithin(abs, path)) {
            _conflictPaths.remove(path);
          }
        }
        _conflictPaths.remove(abs);
        _diskMtimeUs.remove(abs);
        _dirtyPaths.remove(abs);
      } catch (_) {}
    }
    if (deletedRel.isNotEmpty) {
      await loadTree();
    }
    return deletedRel;
  }

  bool get _hasWorkspaceSafe => _rootPath != null;

  /// 打开文件并定位到行/列（搜索结果点击复用编辑器）。
  void openFileAt(String path, {int line = 0, int character = 0}) {
    revealPosition(path, line, character);
  }

  /// 将外部文件/文件夹拖入当前工作区根目录；返回写入的相对路径列表。
  /// 同名目标自动加 `-1/-2` 后缀防覆盖，不静默覆盖磁盘文件。
  Future<List<String>> importDroppedPaths(List<String> sourcePaths) async {
    final root = _rootPath;
    if (root == null || sourcePaths.isEmpty) return const [];
    final imported = <String>[];
    for (final raw in sourcePaths) {
      if (raw.isEmpty) continue;
      // 外链入口即跳过：文件/目录 symlink 不跟随，防区外内容落地工作区。
      FileSystemEntityType entityType;
      try {
        entityType = FileSystemEntity.typeSync(raw, followLinks: false);
      } catch (_) {
        continue;
      }
      if (entityType == FileSystemEntityType.link ||
          entityType == FileSystemEntityType.notFound) {
        continue;
      }
      final name = p.basename(raw);
      if (name.isEmpty || name == '.' || name == '..') continue;
      // 拖拽同样拦敏感名：此 dropping .git/hooks/post-checkout 此前可落地执行。
      if (WorkspaceFs.isSensitiveRelative(name)) continue;
      final dest = _nonCollidingPath(p.join(root, name));
      // A22：100 次全碰撞跳过该文件并提示，不静默覆盖。
      if (dest == null) {
        AppLogger.instance.warn('workspace', '导入跳过（同名防覆盖 100 次全碰撞）：$name');
        continue;
      }
      try {
        if (entityType == FileSystemEntityType.directory) {
          await _copyDirectory(Directory(raw), Directory(dest));
          // 敏感子目录被整枝跳过时不记入导入结果。
          if (await Directory(dest).exists()) {
            imported.add(p.relative(dest, from: root));
          }
        } else if (entityType == FileSystemEntityType.file) {
          final src = File(raw);
          // D6（2026-12-22）：单文件拖拽导入大小门禁——目录拷贝有
          // 512MB/5万条目预算，单文件此前漏防，拖入超大文件静默全量 copy。
          // 同口径 512MB，超限跳过 + warn 留痕。
          if (await src.length() > 512 * 1024 * 1024) {
            AppLogger.instance.warn(
              'workspace',
              '导入跳过（单文件超过 512MB 上限）：$name',
            );
            continue;
          }
          var target = File(dest);
          if (p.equals(src.path, target.path)) continue;
          await target.parent.create(recursive: true);
          // D20：防覆盖检查→copy 存在 TOCTOU 窗口（检查后他人创建 dest，
          // copy 静默覆盖）。以 exclusive create 先占位：占位失败即并发
          // 撞名，重算非碰撞名重试；占位成功后 copy 只会覆盖自己刚建的
          // 空占位文件。
          var claimed = false;
          for (var attempt = 0; attempt < 5 && !claimed; attempt++) {
            try {
              await File(target.path).create(exclusive: true);
              claimed = true;
            } catch (_) {
              final next = _nonCollidingPath(p.join(root, name));
              if (next == null) break;
              target = File(next);
            }
          }
          if (!claimed) {
            AppLogger.instance.warn(
              'workspace',
              '导入跳过（并发占位 5 次全碰撞）：$name',
            );
            continue;
          }
          try {
            await src.copy(target.path);
            imported.add(p.relative(target.path, from: root));
          } catch (_) {
            // copy 失败清理空占位，不留 0 字节假文件。
            try {
              await target.delete();
            } catch (_) {}
          }
        } else {
          // 其他类型一律跳过。
          continue;
        }
      } on StateError catch (e) {
        // B13：目录拷贝超预算显式留痕（预算在拷贝前完成，无半拷贝残留）。
        AppLogger.instance.warn('workspace', '导入中止：${e.message}');
      } catch (_) {
        // 单个失败继续
      }
    }
    if (imported.isNotEmpty) {
      await notifyExternalChanges(
        imported.map((rel) => p.join(root, rel)),
      );
    }
    return imported;
  }

  /// 同名防覆盖：存在则追加 `-1/-2`（保留扩展名），最多试 100 次。
  /// A22：100 次全碰撞返回 null（不返回原 dest），调用方跳过并提示——
  /// 此前兜底返回原 dest 被 copy 无条件覆盖，违反"不静默覆盖"承诺。
  String? _nonCollidingPath(String dest) {
    if (FileSystemEntity.typeSync(dest, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return dest;
    }
    final dir = p.dirname(dest);
    final base = p.basename(dest);
    final ext = p.extension(base);
    final stem = ext.isEmpty ? base : base.substring(0, base.length - ext.length);
    for (var i = 1; i <= 100; i++) {
      final candidate = p.join(dir, '$stem-$i$ext');
      if (FileSystemEntity.typeSync(candidate, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return candidate;
      }
    }
    return null;
  }

  /// B13：拷贝前总量预算（对齐 _moveToTrash 的 512MB / 5 万条目）——
  /// 超限直接中止，不做半拷贝。拖入大目录此前无上限可吃满磁盘。
  /// [checkBudget] 仅顶层调用为 true，递归子层不再重复预算遍历。
  Future<void> _copyDirectory(
    Directory src,
    Directory dest, {
    bool checkBudget = true,
  }) async {
    if (p.equals(src.path, dest.path)) return;
    // 递归同样拦敏感名：顶层只拦了入口名，子目录含 .git/hooks 等此前可落地。
    // 外链同样跳过：src 内 symlink 此前跟随复制，/etc 链接文件可落地工作区。
    final root = _rootPath;
    if (root != null) {
      final rel = p.isWithin(root, dest.path)
          ? p.relative(dest.path, from: root)
          : p.basename(dest.path);
      if (WorkspaceFs.isSensitiveRelative(rel)) return;
    }
    if (checkBudget) {
      var budgetBytes = 0;
      var budgetEntries = 0;
      final maxEntries = debugCopyDirMaxEntriesForTest ?? 50000;
      await for (final e in src.list(
        recursive: true,
        followLinks: false,
      )) {
        budgetEntries++;
        if (e is File) {
          try {
            budgetBytes += await e.length();
          } catch (_) {}
        }
        if (budgetEntries > maxEntries ||
            budgetBytes > 512 * 1024 * 1024) {
          throw StateError(
            '目录过大（>$maxEntries 条目或 >512MB），已中止导入拷贝：请手动复制：${src.path}',
          );
        }
      }
    }
    await dest.create(recursive: true);
    await for (final entity in src.list(recursive: false, followLinks: false)) {
      // 外链不跟随：目录/文件 symlink 一律跳过，防区外内容落地工作区。
      try {
        if (FileSystemEntity.typeSync(entity.path, followLinks: false) ==
            FileSystemEntityType.link) {
          continue;
        }
      } catch (_) {
        continue;
      }
      final name = p.basename(entity.path);
      final next = p.join(dest.path, name);
      if (entity is Directory) {
        await _copyDirectory(entity, Directory(next), checkBudget: false);
      } else if (entity is File) {
        // 文件级同样拦敏感名：嵌套 .git/hooks/post-checkout 等此前可落地执行。
        final rootNow = _rootPath;
        final relNow = rootNow != null && p.isWithin(rootNow, next)
            ? p.relative(next, from: rootNow)
            : name;
        if (WorkspaceFs.isSensitiveRelative(relNow)) continue;
        await entity.copy(next);
      }
    }
  }
}

/// B13 测试钩子：目录导入拷贝条目预算覆盖（null = 生产默认 5 万）。
int? debugCopyDirMaxEntriesForTest;
