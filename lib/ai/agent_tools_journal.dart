part of 'agent_tools.dart';

/// 补丁 journal 读写
extension AgentToolsJournal on AgentTools {
  /// journal 目录：每补丁一文件（B3）——此前单固定 patch-journal.json 无锁，
  /// 并发两补丁互盖，先完成者的 _clearPatchJournal 还会删走在途证据。
  Directory get _patchJournalDir =>
      Directory(p.join(rootPath, '.my_ide', 'patch-journal'));

  /// R2-F5：补丁提交 journal——提交前记 ops，成功清；残留即上次半落盘证据。
  /// 写盘原子化：唯一 tmp+flush+rename（nonce 用 Random.secure）。
  /// B4：写失败不再 warn 放行——返回 null，调用方必须中止本次补丁
  /// （fail-closed：journal 缺失 = 半落盘无证据，绝不允许带伤提交）。
  Future<File?> _writePatchJournal(List<String> rels) async {
    try {
      final dir = _patchJournalDir;
      // A2-2：符号链接/越界守卫（与版本库 bindProject 同理）——.my_ide 与
      // patch-journal 任一为链接，或 realpath 落到工作区外，即拒绝创建：
      // create(recursive:true) 会跟随链接把在途证据写穿到区外。按 B4 口径
      // 返回 null，调用方中止本次补丁（fail-closed）；探测异常同样拒绝。
      final myIdePath = p.join(rootPath, '.my_ide');
      for (final cand in [myIdePath, dir.path]) {
        if (FileSystemEntity.typeSync(cand, followLinks: false) ==
            FileSystemEntityType.link) {
          AppLogger.instance.warn(
            'patch-journal',
            'journal 路径为符号链接，已拒绝写入：$cand',
          );
          return null;
        }
      }
      final rootReal = WorkspaceFs.realpathOf(p.normalize(rootPath));
      final dirReal = WorkspaceFs.realpathOf(dir.path);
      if (dirReal != rootReal && !p.isWithin(rootReal, dirReal)) {
        AppLogger.instance.warn(
          'patch-journal',
          'journal 目录 realpath 越界，已拒绝写入：$dirReal',
        );
        return null;
      }
      await dir.create(recursive: true);
      final id =
          '${DateTime.now().microsecondsSinceEpoch}-${AgentTools._rng.nextInt(1 << 32).toRadixString(36)}';
      // B11：文件名带创建 pid（`patch-<pid>-<id>.json`）——GC 只清本进程
      // 的 journal，他进程/旧版（无 pid 段）一律不动。
      final f = File(p.join(dir.path, 'patch-$pid-$id.json'));
      await _writeFileAtomic(
        f,
        jsonEncode({
          'at': DateTime.now().toIso8601String(),
          'pid': pid,
          'rels': rels,
        }),
      );
      // B11：登记在途——提交结束（成功/干净回滚）由 _clearPatchJournal 注销，
      // GC 不删在途项，补丁在途超 10min 也不被并发补丁清掉证据。
      AgentTools._activePatchJournals.add(f.path);
      return f;
    } catch (e) {
      AppLogger.instance.warn('patch-journal', '补丁 journal 写入失败：$e');
      return null;
    }
  }

  /// B11：journal 文件名归属判定——`patch-<pid>-<id>.json` 且 pid 段等于
  /// 本进程 pid 才算本进程创建；旧版（`patch-<id>.json` 无 pid 段）与他进程
  /// 文件一律不算，10min GC 不碰。
  bool _isOwnPatchJournalName(String name) {
    final m = RegExp(r'^patch-(\d+)-').firstMatch(name);
    if (m == null) return false;
    return int.tryParse(m.group(1)!) == pid;
  }

  /// B3：只删本次补丁自己的 journal 文件——并发补丁互不误删。
  /// 成功提交时的消费闭环：旧版单文件 patch-journal.json 无归属信息，
  /// 沿用旧语义"成功提交即消费"；新目录内仅清理超过 [staleAfter] 的
  /// 陈旧证据（在途补丁的 journal 刚写几秒，绝不会被他人误删）。
  /// B11：目录 GC 只清"本进程创建且已完结"的——文件名 pid 段比对 +
  /// 在途登记表跳过；他进程与在途（含超 10min 的在途补丁）一律不动。
  Future<void> _clearPatchJournal(
    File? journalFile, {
    Duration staleAfter = const Duration(minutes: 10),
  }) async {
    try {
      if (journalFile != null) {
        AgentTools._activePatchJournals.remove(journalFile.path);
        if (await journalFile.exists()) {
          await journalFile.delete();
        }
      }
      final legacy = File(p.join(rootPath, '.my_ide', 'patch-journal.json'));
      if (await legacy.exists()) {
        await legacy.delete();
      }
      final dir = _patchJournalDir;
      if (await dir.exists()) {
        final cutoff = DateTime.now().subtract(staleAfter);
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File || entity.path == journalFile?.path) continue;
          try {
            if (!_isOwnPatchJournalName(p.basename(entity.path))) continue;
            if (AgentTools._activePatchJournals.contains(entity.path)) continue;
            if ((await entity.stat()).modified.isBefore(cutoff)) {
              await entity.delete();
            }
          } catch (_) {}
        }
      }
    } catch (e) {
      // S1-8：清失败留痕——残留 journal 会被下轮当半落盘证据误报。
      AppLogger.instance.warn('patch-journal', '补丁 journal 清理失败：$e');
    }
  }

  /// R16R1/A6：补丁 journal 生产读取端——聚合目录内全部残留证据
  /// （含旧版单文件 patch-journal.json 兼容迁移），由
  /// ToolRegistry.readPatchJournalResidue 在每轮开始读出受影响文件
  /// 清单注入系统提示，人工核对，不自动重放防二次写。
  /// 附带 GC：30 天前的证据文件视为陈旧删除，防目录无界堆积。
  Future<List<String>> readPatchJournal() async {
    final rels = <String>{};
    try {
      // 旧版单文件兼容：读到即合并（不删，保留证据语义）。
      final legacy = File(p.join(rootPath, '.my_ide', 'patch-journal.json'));
      if (await legacy.exists()) {
        rels.addAll(await _readJournalRels(legacy));
      }
      final dir = _patchJournalDir;
      if (!await dir.exists()) return rels.toList();
      final cutoff = DateTime.now().subtract(const Duration(days: 30));
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        try {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) {
            await entity.delete();
            continue;
          }
          rels.addAll(await _readJournalRels(entity));
        } catch (_) {}
      }
    } catch (_) {}
    return rels.toList();
  }

  Future<List<String>> _readJournalRels(File f) async {
    try {
      // R21-D7：有界读收口——与 CheckpointStore.readMetadataBounded 同口径
      // （openRead(0, cap+1)，读入超过上限即按损坏处理）。此前裸
      // readAsString 无上限：巨型 journal（外部误写/配置错误产物）会在
      // 每轮 readPatchJournalResidue 读取时全量进内存，多轮累积可 OOM。
      // 上限取 1MB（journal 只记 rels 路径清单，正常量级远小于此）；
      // 超限或读失败按损坏跳过并 warn 留痕（读取端 fail-open：单个坏
      // journal 只丢失它自己的残留提示，不影响其它 journal 文件与补丁
      // 主链路，与既有 catch 返回空语义一致）。
      final raw = await _readBoundedText(f, 1024 * 1024);
      if (raw == null) {
        AppLogger.instance.warn(
          'patch-journal',
          'journal 超过 1MB 有界读上限，按损坏跳过：${f.path}',
        );
        return const [];
      }
      final data = jsonDecode(raw);
      if (data is! Map) return const [];
      final list = data['rels'];
      if (list is! List) return const [];
      return list.map((e) => '$e').where((e) => e.isNotEmpty).toList();
    } catch (_) {
      return const [];
    }
  }
}
