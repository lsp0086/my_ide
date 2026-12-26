part of 'workspace_controller.dart';

/// 跨窗口项目锁域：PID 锁写入/复检/释放。
extension WorkspaceControllerLocks on WorkspaceController {
  /// B4：锁文件有界读上限——内容只有 PID（几十字节），恶意/损坏的超大
  /// lock 不得整体载入。超限返回 null，调用方按“无法解析=保守占用”处理。
  static const int _lockFileMaxBytes = 1024;

  Future<String?> _readLockFileBounded(File lockFile) async {
    final bytes = <int>[];
    var total = 0;
    await for (final chunk in lockFile.openRead(0, _lockFileMaxBytes + 1)) {
      bytes.addAll(chunk);
      total += chunk.length;
      if (total > _lockFileMaxBytes) return null;
    }
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return null;
    }
  }

  /// 跨窗口项目锁：`.my_ide/project.lock` 写入 PID。
  /// 若锁进程仍存活则拒绝打开；陈旧锁（进程已死）可覆盖。
  /// 探测失败保守视为占用，避免误开双窗口。

  Future<String?> _acquireProjectLock(String rootPath) async {
    final lockPath = _lockFilePath(rootPath);
    final lockFile = File(lockPath);
    final myPid = pid;
    try {
      await Directory(p.dirname(lockPath)).create(recursive: true);
      // S5-2：消除 create(exclusive)+writeAsString 两步竞态——旧逻辑 create
      // 成功后写 pid 前，对端读到空锁文件判 ownerPid=null 直接覆盖写导致双开。
      // 修法：独占创建后立即经 tmp+rename 原子写入 pid（rename 同目录原子，
      // 无空文件窗口）；陈旧锁覆盖走"double-check + tmp + rename"，rename
      // 前重读仍是同一陈旧 pid 才替换，任一步失败即放弃。
      Future<bool> writePidAtomically() async {
        final tmp = File('$lockPath.$myPid.tmp');
        try {
          await tmp.writeAsString('$myPid\n', flush: true);
          await tmp.rename(lockPath);
          // 有界读：.my_ide/project.lock 可被植入巨型文件，此前 readAsString
          // 全量进内存；超 4KB 按读取失败处理（catch 分支口径不变）。
          final checkText =
              CheckpointStore.readTextBoundedSync(lockFile, 4 * 1024) ?? '';
          final check = checkText.trim();
          return check.split(RegExp(r'\s+')).first == '$myPid';
        } catch (_) {
          try {
            if (await tmp.exists()) await tmp.delete();
          } catch (_) {}
          return false;
        }
      }

      var created = false;
      try {
        // 第6轮-F10：create 包超时——网络盘/挂起卷上 create(exclusive)
        // 可能永不返回，此前无超时上限时 openFolder 无限卡死无提示。
        // 超时按未创建处理（保守走占用/陈旧判定路径），错误可见可恢复。
        await lockFile
            .create(exclusive: true)
            .timeout(const Duration(seconds: 5));
        created = true;
      } catch (_) {
        created = false;
      }
      if (created) {
        if (await writePidAtomically()) {
          _heldLockPath = lockPath;
          return null;
        }
        // D5：抢锁成功但写 pid 失败——清掉自己刚创建的空锁再返回错误。
        // 否则空锁在 10s 陈旧窗口内让项目打不开，且"该项目已经打开"
        // 的提示误导（实为自己残留的空文件）。
        await _deleteLockFileIfOwned(lockPath);
        return '项目锁写入失败，请重试';
      }
      // B3：rename 后读回校验非原子——两进程同时通过 double-check 时先后
      // rename，可双双读到自己的 pid 而双开。现 rename 成功后延迟 ~100ms
      // 二次复检，两次一致才判持锁；发现被对端接管即重走获取流程
      // （有限重试，耗尽保守按占用拒绝）。
      Future<bool> lockStillOursAfterDelay() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        try {
          await debugLockPeerOverrideForTest?.call(lockPath);
        } catch (_) {}
        try {
          // 同上：复检读亦有界（植入巨型锁文件不 OOM）。
          final raw = (CheckpointStore.readTextBoundedSync(lockFile, 4 * 1024) ?? '')
              .trim();
          return raw.split(RegExp(r'\s+')).first == '$myPid';
        } catch (_) {
          return false;
        }
      }

      var acquired = false;
      // 有限重试：单次尝试失败（被对端抢先/覆盖）后重走获取流程。
      for (var attempt = 0; attempt < 3 && !acquired; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        if (!await lockFile.exists()) {
          // 锁文件消失（对端释放）：回到独占创建口径。
          try {
            await lockFile.create(exclusive: true);
          } catch (_) {
            continue; // 被对端抢先创建，下一轮按已存在处理
          }
          if (await writePidAtomically()) {
            acquired = true;
          } else {
            await _deleteLockFileIfOwned(lockPath);
            return '项目锁写入失败，请重试';
          }
          break;
        }
        // B4：有界读；超限/不可解码按“有主且不可判”保守拒绝（不覆盖）。
        final rawBounded = await _readLockFileBounded(lockFile);
        if (rawBounded == null) break;
        final raw = rawBounded.trim();
        final parts = raw.split(RegExp(r'\s+'));
        final ownerPid = int.tryParse(parts.first);
        if (ownerPid != null && ownerPid > 0) {
          if (ownerPid == myPid) break;
          // B10：只用存活判定占用，不再用“自身启动时间”比对 owner 启动时间
          // （旧逻辑两进程该值必不同，他人持锁必被判陈旧覆盖导致双开）。
          // PID 复用残留风险由“探测失败保守视为占用”兜底。
          if (_isProcessAlive(ownerPid)) break;
          // S5-2：陈旧锁覆盖前 double-check——rename 前重读仍是同一陈旧 pid
          // 才替换，避免覆盖对端新锁。
          final recheckRaw = await _readLockFileBounded(lockFile);
          if (recheckRaw == null) continue;
          final recheck = recheckRaw.trim().split(RegExp(r'\s+')).first;
          if (recheck != '$ownerPid') continue;
          if (!await writePidAtomically()) continue;
          if (await lockStillOursAfterDelay()) {
            acquired = true;
          } else {
            // B6：复检失败不得残留自己刚写入的 pid——读失败路径（返回
            // false 但文件仍是本进程 pid）残留锁会挡住本项目直到本进程
            // 退出且无人释放；对端已接管时 _deleteLockFileIfOwned 按
            // pid 校验自动不动。
            await _deleteLockFileIfOwned(lockPath);
          }
          continue;
        }
        // R17-04（A4-5）：空锁/脏内容按陈旧锁分级处理——此前一律保守
        // 拒绝，create(exclusive) 成功后写 pid 前崩溃残留的空 project.lock
        // 会让项目永久打不开（ownerPid==null 恒拒绝，只能手删文件）。
        // 仅当 mtime 超过"创建中"短窗阈值（见 isEmptyLockStale）才视为
        // 陈旧：double-check 内容仍为空/脏后走 tmp+rename 覆盖写 pid；
        // 窗口内的新锁仍保守拒绝，保留原双开防护语义。
        final stat = await lockFile.stat();
        if (!WorkspaceController.isEmptyLockStale(stat.modified)) {
          break;
        }
        final recheckBounded = await _readLockFileBounded(lockFile);
        if (recheckBounded == null) break; // B4：不可判即保守按占用
        final recheckRaw = recheckBounded.trim();
        final recheckPid = recheckRaw.isEmpty
            ? null
            : int.tryParse(recheckRaw.split(RegExp(r'\s+')).first);
        if (recheckPid != null && recheckPid > 0) {
          // 间隙中对端已写入合法 pid：按占用拒绝，不覆盖。
          break;
        }
        if (!await writePidAtomically()) continue;
        if (await lockStillOursAfterDelay()) {
          acquired = true;
        } else {
          // B6：同上——空锁/脏内容分支复检失败同样清理本进程 pid 残留。
          await _deleteLockFileIfOwned(lockPath);
        }
        continue;
      }
      if (acquired) {
        _heldLockPath = lockPath;
        return null;
      }
      return '该项目已经打开';
    } catch (e) {
      return '获取项目锁失败：$e';
    }
  }

  Future<void> _releaseProjectLock() async {
    final lockPath = _heldLockPath;
    _heldLockPath = null;
    if (lockPath == null) return;
    await _deleteLockFileIfOwned(lockPath);
  }

  Future<void> _deleteLockFileIfOwned(String lockPath) async {
    try {
      final lockFile = File(lockPath);
      if (!await lockFile.exists()) return;
      // B4：有界读；超限/不可解码不删（无法确认归属，避免误删他人锁）。
      final rawBounded = await _readLockFileBounded(lockFile);
      if (rawBounded == null) return;
      final raw = rawBounded.trim();
      final ownerPid = int.tryParse(raw.split(RegExp(r'\s+')).first);
      // 只删自己持有的锁，避免误删其它窗口的锁。
      if (ownerPid != null && ownerPid != pid) return;
      await lockFile.delete();
    } catch (_) {}
  }

}

// ---- 原 WorkspaceController 私有静态成员转同库顶层 ----

/// B3 测试钩子：延迟复检前注入“对端覆盖锁文件”（确定性复现 rename 后
/// 被对端接管的竞态窗口）。生产恒为 null。
Future<void> Function(String lockPath)? debugLockPeerOverrideForTest;

String _lockFilePath(String rootPath) =>
    p.join(rootPath, '.my_ide', 'project.lock');

bool _isProcessAlive(int processId) {
  if (processId <= 0) return false;
  try {
    if (Platform.isWindows) {
      final result = Process.runSync(
        'tasklist',
        ['/FI', 'PID eq $processId', '/NH'],
        runInShell: true,
      );
      final out = (result.stdout ?? '').toString();
      return out.contains(processId.toString());
    }
    // POSIX: kill -0 <pid> 仅探测存活，不发信号。
    final result = Process.runSync('kill', ['-0', '$processId']);
    return result.exitCode == 0;
  } catch (_) {
    // 探测失败时保守视为仍占用，避免误开双窗口。
    return true;
  }
}
