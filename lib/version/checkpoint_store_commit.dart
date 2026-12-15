part of 'checkpoint_store.dart';

/// 工作区树应用与提交事务：暂存-rename 提交、失败回滚
extension CheckpointStoreCommit on CheckpointStore {
  /// 将工作区写成指定 path→hash tree。文本由差量链重建，二进制读 blob。
  /// 新内容只暂存 `.myide-new` 后改名覆盖；删除放到最后。失败用提交前算好的反向差量回滚。
  /// [currentSnapshot]：调用方已持有的工作区快照（restore 漂移复检通过后复用同一份，
  /// 避免二次捕获——两快照之间落盘的 Agent 写入会被目标树覆盖且不在 redo 保险内）。
  /// R1-B2：currentSnapshot 同时作为 baseline 传入 _commitOps——快照阶段
  /// 逐文件比对 hash，复检→快照窗口的外部写不再被静默覆盖。
  Future<void> _applyTreeToWorkspace(
    Map<String, String> desired, {
    String? versionId,
    Map<String, String>? currentSnapshot,
  }) async {
    final root = _rootPath;
    if (root == null) return;
    final current = currentSnapshot ?? await _captureWorkspace(root);
    // B2：逐文件流水线——ops 只记路径与惰性加载器，字节在 _commitOps
    // staging 阶段逐文件 读payload→写侧车→释放，不再为全部 change 预构建
    // bytes 列表全量驻留内存（数千文件恢复峰值从 Σ文件字节 降为单文件字节）。
    final ops = <_WsOp>[];
    for (final entry in desired.entries) {
      if (current[entry.key] == entry.value) continue;
      // R1-T2：大文件直通保留（恢复写侧）——盘上已涨超2MB时跳过覆写，
      // 此前按旧hash重建100B小文件覆盖用户3MB大文件。复现见大文件用例。
      try {
        final f = File(p.join(root, entry.key));
        if (await f.exists() && await f.length() > 2 * 1024 * 1024) {
          continue;
        }
      } catch (_) {}
      ops.add(
        _WsOp.write(entry.key, () async {
          final payload = await _filePayload(
            path: entry.key,
            hash: entry.value,
            versionId: versionId,
          );
          final bytes =
              payload.bytes ??
              (payload.text != null ? utf8.encode(payload.text!) : null);
          if (bytes == null) return null;
          // D5：重建内容先比对 tree 记录 hash——diff 链重建（宽容重试路径）
          // 可产出"通过校验但内容错"的文本，落盘前按 entry.value 重算 sha1，
          // 不符按数据缺失中止恢复（错内容绝不写盘，谎报成功不再可能）。
          if (entry.value.isNotEmpty &&
              sha1.convert(bytes).toString() != entry.value) {
            return null;
          }
          return bytes;
        }),
      );
    }
    // 大文件直通保留（恢复侧）：desired 缺席但盘上仍存在且超限，
    // 说明是 _captureWorkspace 主动跳过而非用户删除，不记 delete，
    // 否则 restore 会删掉用户的大文件。复现：小文件版→涨到3MB→restore旧版。
    for (final rel in current.keys) {
      if (!desired.containsKey(rel)) {
        try {
          final f = File(p.join(root, rel));
          if (await f.exists() && await f.length() > 2 * 1024 * 1024) {
            continue;
          }
        } catch (_) {}
        ops.add(_WsOp.delete(rel));
      }
    }
    await _commitOps(ops, baseline: current);
  }

  Future<void> _commitOps(
    List<_WsOp> ops, {
    Map<String, String>? baseline,
  }) async {
    // R6-1：去死参——失败回滚用提交前字节，不再消费 reverse diff，
    // 保留参数只为调用兼容的历史包袱已清，调用方同步去参。
    if (ops.isEmpty) return;
    final root = _rootPath!;
    // D25：本轮开启父链门禁缓存，收轮清空（仅本轮内复用）。
    // A6：预检抛错发生在主 try 之外——若不清理，缓存恒非 null，
    // 后续所有恢复门禁进入“按轮缓存”模式且该轮永不结束，窗口内换链
    // 会被陈旧缓存放行。现预检中止即清空缓存再上抛。
    CheckpointStore._safeRestoreParentCache = {};
    try {
      // 恢复链统一门禁：tree/diff/manifest 被篡改注入 `../../` 时拒写区外，
      // 与 WorkspaceFs.zoneOf 基准一致（拒绝对路径/越界/敏感路径）。
      for (final op in ops) {
        if (!_isSafeRestoreRel(root, op.rel, allowFinalLink: op.delete)) {
          throw StateError('版本数据含非法路径，已中止恢复：${op.rel}');
        }
      }
    } catch (_) {
      CheckpointStore._safeRestoreParentCache = null;
      rethrow;
    }
    // 预检通过：父链缓存仅服务预检循环，staging/rename 段重新求值
    // （缓存留存会使窗口内换链在 rename 前复检命中旧 true 放行）。
    CheckpointStore._safeRestoreParentCache = null;
    final staged = <File>[];
    final committed = <_WsOp>[];
    // R20-D5：回滚原件落盘（sidecar）不驻留内存——此前 Map<rel, bytes>
    // 全量驻留至整轮提交完成，叠加目标字节与 diff JSON，数千文件恢复
    // 峰值可达数百 MB~GB。现值为 sidecar 文件路径（提交收尾删除）；
    // null=原不存在（回滚删除）；''=超大哨兵（不覆写不回滚）。
    final originals = <String, String?>{};
    // D10：快照阶段记录可执行位——失败回滚走 _writeBytesAtomic（新 tmp
    // 0644 rename 覆盖）会丢 +x；正常提交路径 _replaceOver 有 chmod 补偿，
    // 回滚路径此前未对齐，脚本回退后不可执行。
    final originalsExec = <String, bool>{};
    // R2-2：三分语义——此前over与不存在共用null，回滚prior==null分支
    // 把create残留当大文件跳过不清。现oversized集合隔离：null=原不存在
    // （回滚删除），[]=超大哨兵（回滚保留现场），其余=原字节。
    final oversized = <String>{};
    // B3：写/删循环里按 oversized 集合跳过的目标集合，成功后统一走日志通道
    // 反馈，静默跳过不可观测。
    final skippedOversized = <String>{};
    // A2-9：删除分支被跳过的链接目标（恢复收尾统一留痕）。
    final skippedLinks = <String>{};
    // A2-3：预检循环（baseline 漂移/目标不可读）的异常路径同样清父链缓存
    // ——上方清理只包住第一个门禁循环，本循环位于主 try 之外，StateError
    // 直接 rethrow 时缓存留"开启"态：该轮永不收轮，后续所有恢复门禁按
    // 陈旧缓存放行窗口内换链（逃逸）。与主 try catch/收尾清理同名同口径。
    try {
      for (final op in ops) {
        final target = File(p.join(root, op.rel));
        try {
          // 预检已存在的最终链接：删除操作直接跳过，避免 length/read 跟随
          // 链接读区外内容；写操作仍在统一门禁拒绝。窗口内后换的链接由
          // 删除前第二道门禁放行后，在下方删除分支同样跳过并留痕。
          if (op.delete &&
              FileSystemEntity.typeSync(target.path, followLinks: false) ==
                  FileSystemEntityType.link) {
            skippedLinks.add(op.rel);
            continue;
          }
          // N1大小门禁 + R2-1读后复检：length→read间隙涨大即按超大
          // 处理，不驻留GB。来源Roo Code checkpoints按需读盘口径（采纳大文件
          // 豁免防OOM；不采纳依赖git安装）。
          final over =
              await target.exists() && await target.length() > 2 * 1024 * 1024;
          if (over) {
            oversized.add(op.rel);
            originals[op.rel] = '';
          } else if (await target.exists()) {
            // B1：有界读——"length 门→读取"间隙文件被外部追加到超限
            // （TOCTOU）不再全量进内存；读入超限（null）按超大分档，
            // 与上方 length 门直通同档处理（不覆写、回滚保留现场）。
            if (CheckpointStore.debugModifyAfterLengthGateForTest != null) {
              try {
                await CheckpointStore.debugModifyAfterLengthGateForTest!(
                  op.rel,
                );
              } catch (_) {}
            }
            final snap = await CheckpointStore.readFileBounded(
              target,
              2 * 1024 * 1024,
            );
            if (snap == null) {
              oversized.add(op.rel);
              originals[op.rel] = '';
            } else {
              // R20-D5：原件写 sidecar 落盘（同目录独立后缀，与 AgentTools
              // 侧车互不干扰）；写失败按 oversized 处理（fail-closed：不
              // 覆写目标，回滚原件绝无丢失风险）。
              final nonce =
                  '${DateTime.now().microsecondsSinceEpoch}-${_rng.nextInt(1 << 32).toRadixString(36)}';
              final origSide = File('${target.path}.$nonce.myide-orig');
              try {
                await origSide.writeAsBytes(snap, flush: true);
                originals[op.rel] = origSide.path;
              } catch (_) {
                try {
                  if (await origSide.exists()) await origSide.delete();
                } catch (_) {}
                oversized.add(op.rel);
                originals[op.rel] = '';
              }
            }
            // R1-B2：baseline 比对——调用方复检（B4）通过时的树快照即期望
            // 现场。复检→本快照窗口内的外部写入会让 snap 偏离 baseline hash
            //（或存在性翻转），此时 abort：该写不在 redo 保险内，提交即丢。
            // oversized 直通目标不比对（本就不覆写不删除，写留在盘上）。
            if (baseline != null &&
                snap != null &&
                !oversized.contains(op.rel)) {
              final expect = baseline[op.rel];
              final liveHash = sha1.convert(snap).toString();
              if (expect != liveHash) {
                throw StateError('恢复准备窗内工作区被外部修改，已中止恢复避免丢写：${op.rel}');
              }
            }
            try {
              final mode = (await target.stat()).mode;
              originalsExec[op.rel] = (mode & 0x49) != 0;
            } catch (_) {}
          } else {
            originals[op.rel] = null;
            // R1-B2：baseline 有而盘上无——窗口内被外部删除，同样 abort。
            if (baseline != null && baseline.containsKey(op.rel)) {
              throw StateError('恢复准备窗内工作区被外部修改，已中止恢复避免丢写：${op.rel}');
            }
          }
        } on StateError {
          rethrow;
        } catch (_) {
          // B2c：目标存在但原件读失败（权限/占用等 IO 错）不得映射为
          // oversized 静默直通——原件读不到即无法落回滚 sidecar，静默跳过
          // 会让 redo/restore 误报成功而该条未应用（chmod 000 复现：redo
          // 把"读失败"当"超2MB直通"吞掉并照常返回成功）。此刻尚未提交，
          // fail-closed 中止，由调用方回滚（快照哨兵保留现场）。
          var stillThere = true;
          try {
            stillThere = await target.exists();
          } catch (_) {}
          if (stillThere) {
            throw StateError('恢复目标不可读（权限/占用），已中止避免丢写：${op.rel}');
          }
          oversized.add(op.rel);
          originals[op.rel] = '';
        }
      }
    } catch (_) {
      // A2-3：预检中止即收轮清缓存（D25 缓存只允许在成功进入提交段后
      // 继续存活），再按原样上抛。
      CheckpointStore._safeRestoreParentCache = null;
      rethrow;
    }
    try {
      // B2：数据缺失收集——staging 阶段逐文件加载，缺失（或加载异常）
      // 统一在 rename 前中止；此时无任何提交发生，回滚只清侧车，失败
      // 回滚语义与旧"预检 missing 先抛"一致。
      final missing = <String>[];
      for (final op in ops) {
        if (op.delete) continue;
        // B3：预检已判 oversized 的目标跳过暂存，避免白写侧车（与
        // _applyTreeToWorkspace 直通保护同口径，防旧小内容顶掉涨大的大文件）。
        if (oversized.contains(op.rel)) {
          skippedOversized.add(op.rel);
          continue;
        }
        final target = File(p.join(root, op.rel));
        await target.parent.create(recursive: true);
        // B2：惰性加载——逐文件 读payload→写侧车→释放，字节不跨文件驻留。
        List<int>? bytes;
        try {
          bytes = await op.load?.call();
        } catch (_) {
          bytes = null;
        }
        // B2：loader 内判定的 TOCTOU 直通（预检后文件涨大）——跳过本条
        // 不写不删，不暂存侧车。
        if (op.skip) {
          skippedOversized.add(op.rel);
          continue;
        }
        if (bytes == null) {
          missing.add(op.rel);
          continue;
        }
        // R9-恢复侧车隔离：侧车此前与 AgentTools 同缀 `.myide-new`，
        // 并发恢复+Agent 写同文件可互盖侧车。现恢复侧车独立后缀互不干扰。
        op.stagedTmp = _stagingPath(target.path);
        final tmp = File(op.stagedTmp!);
        await tmp.writeAsBytes(bytes, flush: true);
        staged.add(tmp);
      }
      if (missing.isNotEmpty) {
        throw StateError(
          '版本数据缺失 ${missing.length} 个文件：${missing.take(5).join(', ')}',
        );
      }
      for (final op in ops) {
        if (op.delete) continue;
        // B3：oversized 目标不覆写——暂存→rename 窗口内文件涨大被预检
        // 判入 oversized 时，rename 直接跳过，不覆盖盘上大文件。
        if (oversized.contains(op.rel)) {
          skippedOversized.add(op.rel);
          continue;
        }
        // B2：staging 阶段被 TOCTOU 直通跳过的目标无侧车可 rename。
        if (op.skip) {
          continue;
        }
        final target = File(p.join(root, op.rel));
        // D22：rename 前补一次当前大小复查——预检（小）→rename 窗口内目标
        // 涨大（>2MB）时仅凭预检集合会照常覆盖用户大文件，与 B3 直通保护
        // 语义对齐。
        try {
          if (await target.exists() &&
              await target.length() > 2 * 1024 * 1024) {
            oversized.add(op.rel);
            skippedOversized.add(op.rel);
            continue;
          }
        } catch (_) {}
        // R1-B2 测试钩子：注入"提交窗外部写"（先注入后复检，注入必被
        // 下方漂移复检检出中止）。
        if (CheckpointStore.debugModifyBeforeCommitRename != null) {
          try {
            await CheckpointStore.debugModifyBeforeCommitRename!(op.rel);
          } catch (_) {}
        }
        // R1-B2：提交窗漂移复检——快照（originals sidecar）→rename 之间
        // 外部/Agent 写入会被本次覆盖且不在失败回滚的语义内（回滚会把
        // 它滚回旧值）。rename 前重读目标与 originals sidecar 逐字节比对，
        // 漂移即中止整轮提交（fail-closed，走 catch 回滚已提交项后重抛）。
        // 读失败按漂移处理。sidecar 按需读取（2MB 有界），不常驻内存。
        // B14：mode 并入复检同拍读取（声明在 try 外，供 rename 处传给
        // _replaceOver——见下方 modeAtRecheck 使用点）。
        int? modeAtRecheck;
        try {
          final live = await target.exists()
              ? await CheckpointStore.readFileBounded(target, 2 * 1024 * 1024)
              : null;
          // B14：mode 并入复检同拍读取——复检通过后 gate/debug hook/rename
          // 前仍有 await 点，_replaceOver 内再 stat 属复检后新窗口（窗口内
          // 换文件/换权限即按错误 mode 复原）。复检通过即内容与 sidecar
          // 一致，此刻 mode 即被覆盖文件真实权限，随 rename 传入。
          try {
            if (!Platform.isWindows && await target.exists()) {
              modeAtRecheck = (await target.stat()).mode & 0xFFF;
            }
          } catch (_) {}
          final priorPath = originals[op.rel];
          List<int>? prior;
          if (priorPath != null && priorPath.isNotEmpty) {
            prior = await CheckpointStore.readFileBounded(
              File(priorPath),
              2 * 1024 * 1024,
            );
          }
          final drifted = live == null
              ? prior != null
              : prior == null ||
                    oversized.contains(op.rel) ||
                    !_bytesEqual(live, prior);
          if (drifted) {
            throw StateError('提交窗内工作区被外部修改，已中止恢复避免丢写：${op.rel}');
          }
        } on StateError {
          rethrow;
        } catch (_) {
          throw StateError('提交窗复检失败，已中止恢复避免丢写：${op.rel}');
        }
        // 门禁后复检：parent.create 跟随父链外链，create→rename 窗口换链即写出区外，
        // 落盘前必须二次确认目标仍在区内且非链接。
        if (!_isSafeRestoreRel(root, op.rel)) {
          throw StateError('版本数据含非法路径，已中止恢复：${op.rel}');
        }
        if (CheckpointStore.debugFailBeforeRename?.call(op.rel) == true) {
          throw StateError('测试注入：改名前失败 ${op.rel}');
        }
        await _replaceOver(
          File(op.stagedTmp!),
          target,
          modeAtRecheck: modeAtRecheck,
        );
        committed.add(op);
      }
      for (final op in ops) {
        if (!op.delete) continue;
        // 预检/快照阶段已确认的链接目标：不进入后续删除门禁与漂移复检。
        if (skippedLinks.contains(op.rel)) continue;
        // B3：oversized 目标不删除——防误删用户涨大的大文件（直通保护同口径）。
        if (oversized.contains(op.rel)) {
          skippedOversized.add(op.rel);
          continue;
        }
        if (!_isSafeRestoreRel(root, op.rel, allowFinalLink: true)) {
          throw StateError('版本数据含非法路径，已中止恢复：${op.rel}');
        }
        final target = File(p.join(root, op.rel));
        // 提交窗口内换成链接：跳过删除并留痕，不整轮中止、不触碰链接目标。
        // A2-9：跳过不再静默——计入 skipped 列表并在收尾留痕（对齐
        // oversized 反馈口径），用户可从日志得知该文件未按版本删除。
        try {
          if (FileSystemEntity.typeSync(target.path, followLinks: false) ==
              FileSystemEntityType.link) {
            skippedLinks.add(op.rel);
            continue;
          }
        } catch (_) {}
        // R1-B2：删除同样漂移复检——窗口内被改写的文件不得静默删除。
        try {
          final live = await target.exists()
              ? await CheckpointStore.readFileBounded(target, 2 * 1024 * 1024)
              : null;
          final priorPath = originals[op.rel];
          List<int>? prior;
          if (priorPath != null && priorPath.isNotEmpty) {
            prior = await CheckpointStore.readFileBounded(
              File(priorPath),
              2 * 1024 * 1024,
            );
          }
          final drifted = live == null
              ? prior != null
              : prior == null ||
                    oversized.contains(op.rel) ||
                    !_bytesEqual(live, prior);
          if (drifted) {
            throw StateError('提交窗内工作区被外部修改，已中止恢复避免丢写：${op.rel}');
          }
        } on StateError {
          rethrow;
        } catch (_) {
          throw StateError('提交窗复检失败，已中止恢复避免丢写：${op.rel}');
        }
        // A2-7：删除同样走重试（对齐写分支 _renameWithRetry 口径）——
        // Windows 上单文件被 AV/索引器瞬时占用即整轮恢复失败回滚，
        // 现按 5/25/50ms 退避重试三次，仍失败才上抛回滚。
        if (await target.exists()) {
          Object? lastDeleteError;
          for (final wait in const [
            Duration(milliseconds: 5),
            Duration(milliseconds: 25),
            Duration(milliseconds: 50),
            null,
          ]) {
            if (wait != null) {
              await Future<void>.delayed(wait);
            }
            try {
              await target.delete();
              lastDeleteError = null;
              break;
            } catch (e) {
              lastDeleteError = e;
            }
          }
          if (lastDeleteError != null) {
            throw StateError('恢复删除失败（目标可能被占用）：${target.path}：$lastDeleteError');
          }
        }
        committed.add(op);
      }
      // B3：被跳过的 oversized 目标统一反馈日志通道。
      if (skippedOversized.isNotEmpty) {
        AppLogger.instance.warn(
          'checkpoint',
          '提交跳过超2MB大文件 ${skippedOversized.length} 个：'
              '${skippedOversized.take(5).join(', ')}',
        );
      }
      // A2-9：被跳过的链接目标同样留痕。
      if (skippedLinks.isNotEmpty) {
        AppLogger.instance.warn(
          'checkpoint',
          '提交跳过链接目标 ${skippedLinks.length} 个（未按版本删除）：'
              '${skippedLinks.take(5).join(', ')}',
        );
      }
    } catch (e) {
      CheckpointStore._safeRestoreParentCache = null;
      // A2-3：回滚路径清空权限复原登记——此前 _pendingChmods 仅在提交
      // 收尾 flush（成功路径），中途抛错回滚后残留条目，下一轮任意成功
      // 提交会把上一轮旧 mode 批量套到已回滚/已不存在的文件上（权限错乱）。
      _pendingChmods.clear();
      // B4：仅登记"确认恢复成功"的 sidecar 供清理——读回失败（null）/
      // 写回失败（抛错）时保留 sidecar 并 warn 留痕：被覆盖文件的原件
      // 字节是最后的人工恢复凭据，删掉即永久丢失且整轮已向上报失败。
      final restoredSides = <String>{};
      for (final op in committed.reversed) {
        try {
          final target = File(p.join(root, op.rel));
          final priorPath = originals[op.rel];
          // R2-2续：回滚复检——失败窗口父链被换时回滚写/删即写穿区外。
          if (!_isSafeRestoreRel(root, op.rel)) continue;
          // R20-D5：null=原不存在（回滚删除）；''=超大哨兵（保留现场）；
          // 其余=sidecar 路径（读回原件写回）。
          if (!originals.containsKey(op.rel) || priorPath == null) {
            if (await target.exists()) await target.delete();
          } else if (priorPath.isEmpty && oversized.contains(op.rel)) {
            // 超大哨兵保留现场；正常空文件不在oversized内，走写回分支。
            continue;
          } else {
            // R20-D5：从 sidecar 读回原件（2MB 有界，与快照口径一致）。
            final prior = await CheckpointStore.readFileBounded(
              File(priorPath),
              2 * 1024 * 1024,
            );
            if (prior == null) {
              // B4：读回失败（超限/不可读）——保留 sidecar 并 warn。
              AppLogger.instance.warn(
                'checkpoint',
                '回滚读回原件失败，保留 sidecar 备查：${op.rel}',
              );
              continue;
            }
            await _writeBytesAtomic(target, prior);
            // D10：回滚写回后按快照记录补可执行位（与 B10 补丁回滚同口径）。
            if ((originalsExec[op.rel] ?? false) && !Platform.isWindows) {
              try {
                await Process.run('chmod', ['+x', target.path]);
              } catch (_) {}
            }
            restoredSides.add(priorPath);
          }
        } catch (e) {
          // B4：本项写回失败——保留其 sidecar 并 warn（record above 每条 op）。
          if (originals[op.rel] != null && originals[op.rel]!.isNotEmpty) {
            AppLogger.instance.warn(
              'checkpoint',
              '回滚写回失败，保留 sidecar 备查：${op.rel}（$e）',
            );
          }
        }
      }
      for (final tmp in staged) {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
      }
      // R20-D5：回滚后清理原件 sidecar——仅删确认恢复成功的（B4）。
      for (final side in restoredSides) {
        try {
          final f = File(side);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      rethrow;
    }
    // R3-A4 成功路径清侧车：stage 侧车 rename 后源 tmp 已不在，
    // 此处尽力清残留（_replaceOver 抛错回滚路径的孤儿），不留垃圾。
    CheckpointStore._safeRestoreParentCache = null;
    for (final tmp in staged) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
    // R20-D5：成功路径清理原件 sidecar。
    for (final side in originals.values) {
      if (side == null || side.isEmpty) continue;
      try {
        final f = File(side);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    // R20-D6：提交收尾批量执行 _replaceOver 登记的权限复原（单次/按
    // mode 分组的进程调用），登记表清空防跨轮残留。
    await _flushPendingChmods();
  }
}

class _WsOp {
  /// B2：write 只记路径，内容由 [load] 惰性提供——staging 阶段逐文件
  /// 读→写侧车→释放，全量 bytes 不再驻留内存。返回 null=数据缺失
  /// （missing 中止回滚）；置 [skip]=TOCTOU 直通（文件在预检后涨大）。
  _WsOp.write(this.rel, this.load) : delete = false;
  _WsOp.delete(this.rel) : load = null, delete = true;

  final String rel;
  final Future<List<int>?> Function()? load;
  final bool delete;

  /// B2：loader 内判定的直通跳过信号（如 Redo 回放读入超2MB）——
  /// 跳过本条不写不删，与旧"读入超限按大文件直通跳过"语义一致。
  bool skip = false;

  /// stage 侧车实际路径：唯一名，避免两次 _stagingPath 调用生成不同名。
  String? stagedTmp;
}

/// R1-B2：逐字节比对（flutter foundation 的 listEquals 不经 material 导出）。
bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
