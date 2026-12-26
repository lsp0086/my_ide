part of 'chrome_cdp.dart';

/// C19：残留临时 userDir 待清理登记——dispose 分级 kill 后目录重试删除
/// 仍失败（进程句柄未释放/文件占用）时，路径落盘设置目录 pending 文件，
/// 下次 ChromeLauncher.launch 启动时统一补删（此前日志称"稍后重试"但无
/// 实现，每次失败残留一个 myide-cdp-* 临时目录）。路径一行一条，失败
/// 静默（清理尽力而为，不阻断启动/释放）。
class StaleUserDirJanitor {
  StaleUserDirJanitor._();

  /// 测试可见：覆盖设置目录（默认 getApplicationSupportDirectory()/my_ide，
  /// 与 SecretVault 支持目录同口径）。
  static Directory? supportDirForTest;

  static const fileName = 'cdp-pending-userdirs.txt';

  static Future<Directory> _resolveDir() async {
    final override = supportDirForTest;
    if (override != null) return override;
    final base = await getApplicationSupportDirectory();
    return Directory(p.join(base.path, 'my_ide'));
  }

  static Future<Set<String>> _readPending(File f) async {
    if (!await f.exists()) return <String>{};
    final raw = await f.readAsString();
    return {
      for (final line in raw.split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    };
  }

  // B5（2026-12-22 轮）：串行写链——register 是"读→加行→整体重写"、
  // cleanupPending 是"读→逐条删→重写剩余"，此前均无锁：两个 register
  // 并发后写覆盖先写丢一条登记；launch 的 unawaited cleanupPending 与
  // 并发 register 交错时 cleanup 末尾重写会抹掉刚登记的条目——janitor
  // "下次启动补删"兜底自身不可靠，残留目录漏删。与 RemoteSeenLog.
  // _writeChain 同范式串行化。
  static Future<void> _writeChain = Future<void>.value();

  static Future<void> _enqueueWrite(Future<void> Function() op) {
    final next = _writeChain.then((_) => op());
    // 链上错误只由当前 op 内部吞并；这里保证链不断。
    _writeChain = next.catchError((_) {});
    return next;
  }

  /// 等待在途写盘完成（测试断言前收敛用）。
  static Future<void> flush() => _writeChain;

  /// 登记一条待清理路径（去重，失败静默）。
  static Future<void> register(String path) {
    final raw = path.trim();
    if (raw.isEmpty) return Future<void>.value();
    final done = Completer<void>();
    _enqueueWrite(() async {
      try {
        final dir = await _resolveDir();
        await dir.create(recursive: true);
        final f = File(p.join(dir.path, fileName));
        final lines = await _readPending(f);
        if (!lines.contains(raw)) {
          lines.add(raw);
          await f.writeAsString(lines.join('\n'));
        }
      } catch (_) {}
    }).whenComplete(() => done.complete());
    return done.future;
  }

  /// 启动清理：逐条补删，成功的（或已不存在的）移出清单，仍失败的保留
  /// 下次再试。清单不存在时 no-op。
  static Future<void> cleanupPending() {
    final done = Completer<void>();
    _enqueueWrite(() async {
      File f;
      Set<String> pending;
      try {
        final dir = await _resolveDir();
        f = File(p.join(dir.path, fileName));
        pending = await _readPending(f);
      } catch (_) {
        return;
      }
      if (pending.isEmpty) return;
      final remaining = <String>[];
      for (final path in pending) {
        var ok = false;
        try {
          final d = Directory(path);
          if (!await d.exists()) {
            ok = true; // 已不存在：登记失效，移出清单。
          } else {
            await d.delete(recursive: true);
            ok = !await d.exists();
          }
        } catch (_) {}
        if (!ok) remaining.add(path);
      }
      try {
        if (remaining.isEmpty) {
          await f.delete();
        } else {
          await f.writeAsString(remaining.join('\n'));
        }
      } catch (_) {}
    }).whenComplete(() => done.complete());
    return done.future;
  }
}

/// Chrome 进程会话：退出回调、崩溃观测、分级 kill（SIGTERM→SIGKILL/taskkill）
/// 与临时用户目录清理。
class ChromeSession {
  ChromeSession._(this.process, this.debuggerHttp, this.userDir) {
    process.exitCode
        .then((code) {
          exitedCode = code;
          exitedAt = DateTime.now();
          // Fix-N2：退出回调挂接方（BrowserService）复位 _cdp/_chrome 并经
          // console 通知 UI——此前只写 stderr，半死连接残留、screencastActive
          // 假 true、UI 无感知。未挂接（纯 launch 冒烟）仍只记日志，行为不变。
          notifyExitOnce(code);
          if (code != 0) {
            try {
              stderr.writeln('my_ide: Chrome 异常退出（code=$code）：${userDir.path}');
            } catch (_) {}
          }
        })
        .catchError((_) {});
  }

  /// C8（测试可见）：注入 Process 构造会话——验证退出回调幂等闩，
  /// 免起真实 Chrome（测试以 fake Process 实现 dart:io Process）。
  ChromeSession.exitLatchForTest(
    Process process,
    Uri debuggerHttp,
    Directory userDir,
  ) : this._(process, debuggerHttp, userDir);

  // C7：dispose 幂等闩——二次 dispose 会重做 kill/删目录/pending 登记
  // （世代守卫修复前，复用路径误 dispose 后再走正常 dispose 即双杀）。
  // 并发两个 dispose 也共享同一次运行（首到者执行，后来者等待其完成）。
  bool _disposing = false;
  bool _disposeDone = false;
  // C4：进程是否确认退出。dispose 未杀掉进程时不置 _disposeDone，
  // 保留后续 dispose 重试终止的机会（目录清理另有 janitor，可独立完成）。
  bool _processGone = false;

  /// C4（测试可见）：进程是否已确认退出（未退出时 dispose 可重试）。
  bool get processGoneForTest => _processGone;

  // C8：退出回调一次性闩——构造回调（process.exitCode.then）与挂接方补查
  // （exitedCode 非空即触发）竞争时（挂接窗口内退出）只触发一次；未挂接
  // 不闩不触发（留给挂接方补查，Fix-N2 补查语义保持）。
  bool _exitCbFired = false;

  /// C8：幂等触发退出回调（至多一次）。构造回调与 _buildCdpLocked 补查共用。
  void notifyExitOnce(int code) {
    if (_exitCbFired) return;
    final cb = onExit;
    if (cb == null) return;
    _exitCbFired = true;
    try {
      cb(code);
    } catch (_) {}
  }

  /// Fix-N2：进程退出回调（正常/异常退出均触发；dispose 主动杀进程由
  /// 挂接方凭世代+句柄一致性去重，不影响现有重连逻辑）。null 即未挂接。
  void Function(int exitCode)? onExit;

  // R2-BR1：launch期管道订阅句柄——成功路径持有，dispose先cancel再杀进程。
  StreamSubscription<dynamic>? _launchErrSub;
  StreamSubscription<dynamic>? _launchOutSub;

  void bindLaunchSubs(
    StreamSubscription<dynamic> errSub,
    StreamSubscription<dynamic>? outSub,
  ) {
    _launchErrSub = errSub;
    _launchOutSub = outSub;
  }

  /// R2-C1测试可见：崩溃码与时刻，null即未退出。
  int? exitedCode;
  DateTime? exitedAt;

  /// 是否已崩溃退出（非0码）。
  bool get crashed => exitedCode != null && exitedCode != 0;

  /// B6：进程关闭宽限——SIGTERM→SIGKILL（Windows: 默认 kill+taskkill 兜底）
  /// 两段各 3s，超时升级强杀防顽固进程残留双杀竞态；dispose 触发的进程
  /// 退出经 onExit 回调由挂接方凭 exitGen 世代+句柄一致性去重，不重复复位
  /// （与崩溃看门狗 Fix-N2 兼容）。
  static const killGracePeriod = Duration(seconds: 3);

  /// B6（测试可见）：kill 升级判定纯函数——SIGTERM 宽限未退即升 SIGKILL；
  /// SIGKILL 后仍未退记僵尸不再重试（幂等防双杀）。
  static String killEscalationForTest({
    required bool exited,
    required bool escalated,
  }) {
    if (exited) return 'exited';
    return escalated ? 'zombie' : 'escalate';
  }

  final Process process;
  final Uri debuggerHttp;
  final Directory userDir;

  Future<CdpClient> connect({String? targetId, String? targetUrl}) =>
      CdpClient.connect(debuggerHttp, targetId: targetId, targetUrl: targetUrl);

  /// 快照当前可连接 page 列表：经 selectPageTarget 同口径过滤，
  /// 仅用于多 target 枚举/切换，不做 ws 连接。
  /// 复现：真浏览器开 A/B 两页，listTargets 应同时看到 A 与 B。
  Future<List<Map<String, String>>> listTargets({String? typeFilter}) =>
      CdpClient.listTargets(debuggerHttp, typeFilter: typeFilter);

  Future<void> dispose() async {
    // C7：幂等闩——已释放过直接返回；并发调用共享首到者的执行。
    if (_disposeDone) return;
    if (_disposing) {
      while (_disposing && !_disposeDone) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      return;
    }
    _disposing = true;
    try {
      await _disposeInner();
    } finally {
      _disposing = false;
      // C4：只有进程确认退出才算彻底完成；僵尸进程保留可重试状态，
      // 下次 dispose 会再次 SIGTERM/SIGKILL 并等待，而不是永远短路。
      _disposeDone = _processGone;
    }
  }

  Future<void> _disposeInner() async {
    var killed = false;
    // R2-BR1：先cancel管道订阅再杀进程——此前成功路径订阅句柄丢失，
    // dispose只杀进程不cancel致订阅+闭包常驻。现断onExit环+清订阅。
    onExit = null;
    try {
      await _launchErrSub?.cancel();
    } catch (_) {}
    try {
      await _launchOutSub?.cancel();
    } catch (_) {}
    _launchErrSub = null;
    _launchOutSub = null;
    // R4-T1：Windows用默认kill+taskkill兜底——SIGTERM/SIGKILL在Windows抛错，
    // 此前catch吞掉后exitCode等3s超时，删目录残留myide-cdp-*。
    if (Platform.isWindows) {
      try {
        process.kill();
      } catch (_) {}
      try {
        await Process.run('taskkill', [
          '/PID',
          '${process.pid}',
          '/T',
          '/F',
        ]).timeout(const Duration(seconds: 5));
      } catch (_) {}
    } else {
      try {
        // SIGTERM→3s→SIGKILL 升级：顽固子进程不再残留（CommandProcessManager 同口径）。
        process.kill(ProcessSignal.sigterm);
      } catch (_) {}
    }
    var exited = false;
    try {
      await process.exitCode.timeout(killGracePeriod);
      exited = true;
    } catch (_) {}
    if (!exited && !Platform.isWindows) {
      try {
        process.kill(ProcessSignal.sigkill);
        killed = true;
      } catch (_) {}
      try {
        await process.exitCode.timeout(killGracePeriod);
        exited = true;
      } catch (_) {}
    }
    if (!exited && Platform.isWindows) {
      // Windows二段同样taskkill兜底：process.kill()默认即SIGKILL语义，
      // 此前二段仍调sigkill抛错，exited永false。
      try {
        await Process.run('taskkill', [
          '/PID',
          '${process.pid}',
          '/T',
          '/F',
        ]).timeout(const Duration(seconds: 5));
      } catch (_) {}
      try {
        await process.exitCode.timeout(killGracePeriod);
        exited = true;
      } catch (_) {}
    }
    // C4：记录进程是否确认退出，供 dispose 决定是否可重试。
    _processGone = exited;
    if (!exited) {
      // R12R2：僵尸可观测——此前静默返回，调用方以为已释放。
      // 不抛错（退出路径不应因杀不掉崩），只记 stderr 留排查线索。
      try {
        stderr.writeln(
          'my_ide: Chrome 进程退出超时未释放（pid=${process.pid}，'
          'sigkill=${killed ? '已发' : '失败'}），用户目录稍后重试清理：${userDir.path}',
        );
      } catch (_) {}
    }
    // 占位重试：Windows 下 Chrome 退出慢，句柄占位即删目录失败残留 myide-cdp-*。
    var deleted = false;
    for (var i = 0; i < 3; i++) {
      try {
        await userDir.delete(recursive: true);
        deleted = true;
        break;
      } catch (_) {
        if (i < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
      }
    }
    // C19：重试耗尽仍删不掉——登记待清理清单，下次 session 启动补删
    //（此前日志称"稍后重试"但无实现，每次残留一个 myide-cdp-* 目录）。
    if (!deleted) {
      try {
        if (await userDir.exists()) {
          await StaleUserDirJanitor.register(userDir.path);
        }
      } catch (_) {}
    }
  }
}
