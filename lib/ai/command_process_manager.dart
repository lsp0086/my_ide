import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../workspace/spawn_env.dart';
import 'child_process_registry.dart';
import 'orphan_guard.dart';

/// Runner 级命令进程管理器。持有所有命令句柄，并负责终止完整进程树。
class ProcessTerminateReport {
  ProcessTerminateReport({
    required this.pid,
    required this.exited,
    this.remainingPids = const [],
  });

  final int pid;
  final bool exited;
  final List<int> remainingPids;
}

class CommandProcessManager {
  final Map<int, Process> _active = {};
  final Map<int, Set<int>> _descendants = {};
  final Map<int, Timer> _trackers = {};
  final Map<int, Future<void>> _terminating = {};
  // R1-02：前台进程按会话归属——pid→sessionId，取消只杀本会话，
  // 此前前台只按pid登记，requestCancel(session)杀不到前台致孤儿常驻。
  final Map<int, String> _sessionOf = {};
  bool _disposed = false;

  /// start 后是否同步等待首轮 pgrep 后代扫描。默认 true 保持 agent 命令进程
  /// 既有口径；面板常驻交互 shell 刚 fork 还没有子进程，首轮扫描可后台跑
  /// （kill 路径另有 SIGSTOP 冻结 + unionOnly 新鲜扫描与 1s 周期追踪兜底），
  /// 面板专用管理器置 false 以省掉一次 Process.run 启动往返。
  final bool awaitInitialDescendantScan;

  CommandProcessManager({this.awaitInitialDescendantScan = true});

  /// B9：Windows exe 劫持防护（cline §4.1.19 口径）——工作区内植入
  /// rg.exe/git.exe 时，默认当前目录优先解析即被劫持。合并父环境后注入
  /// NoDefaultCurrentDirectoryInExePath=1 关闭该解析路径。
  /// 非 Windows 传 null 才继承环境（Dart 传空表反而丢失），故调用处
  /// 非 Windows 保持传 null。
  static Map<String, String> childEnvironment(
    Map<String, String> parent, {
    bool? windowsOverrideForTest,
  }) {
    // GUI 启动 IDE 时父进程 PATH 偏窄，非 Windows 也补齐 Homebrew / 语言 SDK
    // / 用户开发 bin；Windows 叠加 NoDefaultCurrentDirectoryInExePath 防护。
    return buildSpawnEnvironment(
      base: parent,
      windowsOverrideForTest: windowsOverrideForTest,
    );
  }

  int get activeCount => _active.length;

  Future<Process> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
    // 真独立进程会话（POSIX）：经 `/usr/bin/setsid` 新起会话，子进程
    // pgid==pid，超时/取消时 `kill -- -pgid` 整组终止不留孤儿
    // （daemon 双 fork 仍可能逃逸，见 terminateWithReport）。
    // 关键：必须用 normal 模式——detached/detachedWithStdio 的 exitCode
    // getter 会抛 StateError（dart:io 明确文档），而管理器生命周期结算
    // （exitCode.whenComplete/terminate 等待退出）全部依赖 exitCode。
    // normal 模式下 setsid 子进程不是组长，setsid(1) 不会 fork，
    // stdio/exitCode 全可用且子进程自成一_session。
    // 失败回退普通启动（macOS 无 setsid/沙箱拦截），调用方靠 pgrep
    // 精确路径兜底。Windows：dart:io 无法 CREATE_NEW_PROCESS_GROUP 且
    // detached 同样无 exitCode；taskkill /T 整树终止不依赖新组，直接
    // 普通启动。
    bool startNewSession = false,
    String? sessionLabel,
    String sessionId = '',
  }) async {
    if (_disposed) throw StateError('命令进程管理器已关闭');
    Process? trackedProcess;
    var newSession = false;
    if (startNewSession && !Platform.isWindows) {
      // macOS 沙箱可能无 setsid：缺失即回退普通启动，不抛错阻断命令。
      try {
        trackedProcess = await _startNewSessionPosix(
          executable,
          arguments,
          workingDirectory: workingDirectory,
        );
        newSession = true;
      } catch (_) {
        trackedProcess = null;
      }
    }
    trackedProcess ??= await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      runInShell: false,
      // B9：Windows exe 劫持防护（cline §4.1.19 口径）——工作区内植入
      // rg.exe/git.exe 时，默认当前目录优先解析即被劫持。传合并表
      // （childEnvironment 在父环境上注入 NoDefaultCurrentDirectoryInExePath=1）。
      // 非 Windows 同样传合并表：补齐 GUI 父进程窄 PATH 缺失的 Homebrew/SDK bin。
      environment: childEnvironment(Platform.environment),
    );
    final proc = trackedProcess;
    // R-START-DISPOSE：dispose 与本方法 await start 存在竞态窗口——
    // 窗口内 dispose/terminateAll 已完成，晚注册的 pid 否则永挂
    // periodic Timer 失管。复检已关闭即杀新进程并抛错。
    if (_disposed) {
      try {
        proc.kill(ProcessSignal.sigkill);
      } catch (_) {}
      throw StateError('命令进程管理器已关闭');
    }
    _active[proc.pid] = proc;
    _sessionOf[proc.pid] = sessionId;
    _descendants[proc.pid] = <int>{};
    // 孤儿兜底：setsid 起的独立会话不随 IDE 死亡——登记 pid/pgid，IDE 崩溃
    // 后由下次启动的 OrphanGuard.cleanupStaleSync 组杀（退出路径另有同步收割）。
    if (newSession) {
      OrphanGuard.register(
        proc.pid,
        command: [executable, ...arguments].join(' '),
      );
    } else {
      // 回退档（macOS 沙箱无 setsid / Windows）不是独立会话，不能组杀
      // （会打到 IDE 自己），但同样是 IDE 的子进程：IDE 退出不连带死，
      // 记到普通子进程账本，退出时按 pid+子孙同步收割。
      ChildProcessRegistry.register(
        proc,
        label: 'cmd:${[executable, ...arguments].join(' ')}'.length > 80
            ? 'cmd:${p.basename(executable)}'
            : 'cmd:${[executable, ...arguments].join(' ')}',
      );
    }
    if (!Platform.isWindows) {
      // 降频到 1s：此前 100ms + 每次 pgrep，常驻 dev server 每秒 10 次建进程。
      _trackers[proc.pid] = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(_recordDescendants(proc.pid)),
      );
      // 面板交互 shell 刚起无子进程：首轮扫描后台立即跑、不阻塞 start 返回；
      // 默认仍 await，保持 agent 命令进程的后代快照时序不变。
      final initialScan = _recordDescendants(proc.pid);
      if (awaitInitialDescendantScan) {
        await initialScan;
      } else {
        unawaited(initialScan);
      }
    }
    unawaited(
      proc.exitCode.whenComplete(() async {
        _trackers.remove(proc.pid)?.cancel();
        _sessionOf.remove(proc.pid);
        // 独立快照：进程终止快照不得与在途 _recordDescendants 共享集合——
        // 退出瞬间 pgrep 漏枚举触发的 retainAll 会把待杀孤儿洗出快照。
        final descendants =
            Set<int>.of(_descendants.remove(proc.pid) ?? const <int>{});
        if (!Platform.isWindows && descendants.isNotEmpty) {
          // R1-Ex E12：_signalAll 改异步后逐处 await。
          await _signalAll(descendants, ProcessSignal.sigterm);
          await Future<void>.delayed(const Duration(milliseconds: 200));
          await _signalAll(descendants, ProcessSignal.sigkill);
        }
        _active.remove(proc.pid);
        OrphanGuard.release(proc.pid);
      }),
    );
    return proc;
  }

  /// POSIX 独立会话启动：经 setsid 新起会话，子进程 getpgid/getsid 与父不同。
  /// 必须 normal 模式：detachedWithStdio 无 exitCode（getter 抛 StateError），
  /// 管理器靠 exitCode 结算生命周期；normal 下 setsid 子进程非组长不 fork，
  /// stdio/exitCode 全可用。setsid 缺失/被沙箱拦截即抛，由 start() 回退普通启动。
  Future<Process> _startNewSessionPosix(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
  }) async {
    final env = childEnvironment(Platform.environment);
    // macOS 自 10.13 起不再随系统提供 setsid(1)——此前只在 Linux 生效，
    // macOS 上每次都抛异常静默回退普通启动：pgid 与 IDE 同组，组杀不可用
    // （只能退化成 pgrep 后代扫描），IDE 崩掉后命令无从回收（用户实测：
    // 闪退后 agent 还在后台跑）。没有 setsid 时用系统自带 python3 起新会话
    // 再 exec，pid 不变、pgid==pid，语义与 setsid(1) 一致。
    final hasSetsid = _setsidAvailable ??=
        File('/usr/bin/setsid').existsSync();
    if (hasSetsid) {
      return Process.start(
        '/usr/bin/setsid',
        [executable, ...arguments],
        workingDirectory: workingDirectory,
        runInShell: false,
        mode: ProcessStartMode.normal,
        environment: env,
      );
    }
    final hasPython = _python3Available ??=
        File('/usr/bin/python3').existsSync();
    if (!hasPython) {
      throw StateError('无 setsid / python3：无法起独立会话');
    }
    return Process.start(
      '/usr/bin/python3',
      ['-c', _kPythonSetsidExec, executable, ...arguments],
      workingDirectory: workingDirectory,
      runInShell: false,
      mode: ProcessStartMode.normal,
      environment: env,
    );
  }

  static bool? _setsidAvailable;
  static bool? _python3Available;

  /// `os.setsid()` 后 `execvp`：新会话组长 + pid 不变 + stdio 原样透传。
  static const String _kPythonSetsidExec =
      'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])';

  Future<void> terminate(
    Process process, {
    Duration gracePeriod = const Duration(seconds: 2),
  }) {
    final existing = _terminating[process.pid];
    // S2-8：命中旧 future 时校验活跃注册表——pid 复用/句柄更替后旧 future
    // 绑定的是另一句柄，沿用会等错对象。失配则重入 _terminateOnce 并替换表项。
    if (existing != null && _active[process.pid] == process) return existing;
    final next = _terminateOnce(process, gracePeriod);
    _terminating[process.pid] = next;
    // 老 future 的 finally 不得误删新表项：仅 identical 时摘队。
    // （_terminateOnce 内部不再碰 _terminating 表，摘队统一在此。）
    unawaited(
      next
          .whenComplete(() {
            if (identical(_terminating[process.pid], next)) {
              _terminating.remove(process.pid);
            }
          })
          .catchError((_) {}),
    );
    return next;
  }

  Future<void> _terminateOnce(Process process, Duration gracePeriod) async {
    // 终止全程要杀的后代 pid 并集：中途 _recordDescendants 的 retainAll
    // 会把已孤儿化（被 init 收养、ppid 不再是目标）的存活子进程洗掉，
    // 后续 SIGKILL 若只用当前集会杀空。并集保证孤儿仍被追杀。
    final doomed = <int>{};
    try {
      if (Platform.isWindows) {
        await _taskkill(process.pid, force: false);
      } else {
        // E9：POSIX 分支整体 try/finally——STOP 冻结后任一步抛错
        //（后代快照/组杀/信号收尾）此前直接外跳，STOPPED 的父/子进程
        // 收不到 CONT（SIGTERM 对冻结进程挂起不送达），IDE 侧异常路径
        // 残留 STOPPED 子进程。finally 兜底补 CONT + SIGKILL；正常路径
        // 经 posixStageDone 标志跳过兜底，SIGKILL 时序不受影响。
        var posixStageDone = false;
        try {
          // 先冻结再快照：kill 紧跟 start 时子进程可能尚未 fork，
          // 父 shell 先被 SIGTERM 后子进程被 init 收养，事后 pgrep -P
          // 再也找不到；`sleep 2; echo ...` 的 echo 就会在 grace 期内
          // 照样落盘（CI macOS 偶发失败即此）。STOP 冻住父 shell 使其
          // 不能再 fork/推进到下一条命令，快照才准确。
          // 注意 STOP 的进程收到的 TERM 会挂起，TERM 后必须 CONT 才送达。
          await _stopPid(process.pid);
          await _recordDescendants(process.pid, unionOnly: true);
          doomed.addAll(_descendants[process.pid] ?? const <int>{});
          if (doomed.isNotEmpty) {
            await _stopAll(doomed);
            await _recordDescendants(process.pid, unionOnly: true);
            doomed.addAll(_descendants[process.pid] ?? const <int>{});
          }
          await _killProcessGroup(process.pid, force: false);
          await _signalAll(doomed, ProcessSignal.sigterm);
          try {
            process.kill(ProcessSignal.sigterm);
          } catch (_) {}
          await _contAll({...doomed, process.pid});
          await Future<void>.delayed(const Duration(milliseconds: 300));
          await _recordDescendants(process.pid, unionOnly: true);
          doomed.addAll(_descendants[process.pid] ?? const <int>{});
          await _signalAll(doomed, ProcessSignal.sigterm);
          try {
            process.kill(ProcessSignal.sigterm);
          } catch (_) {}
          await _contAll({...doomed, process.pid});
          posixStageDone = true;
        } finally {
          if (!posixStageDone) {
            // E9 兜底：先 CONT 解冻（否则 TERM/KILL 不送达），再 SIGKILL
            // 收尾——异常路径不走下方 grace 段，此处补杀防 STOPPED 残留。
            await _contAll({...doomed, process.pid});
            await _signalAll(doomed, ProcessSignal.sigkill);
            try {
              process.kill(ProcessSignal.sigkill);
            } catch (_) {}
          }
        }
      }
      await Future<void>.delayed(gracePeriod);
      if (Platform.isWindows) {
        await _taskkill(process.pid, force: true);
      } else {
        doomed.addAll(_descendants[process.pid] ?? const <int>{});
        await _signalAll(doomed, ProcessSignal.sigkill);
        try {
          process.kill(ProcessSignal.sigkill);
        } catch (_) {}
        await _killProcessGroup(process.pid, force: true);
      }
      try {
        await process.exitCode.timeout(const Duration(seconds: 2));
      } catch (_) {}
    } finally {
      // S2-8：pid 复用守卫——若 _active[pid] 已是新句柄（重入替换后），
      // 不得清掉新进程的注册表/追踪器/后代集/会话归属；_terminating 摘队
      // 统一由 terminate() 的 whenComplete identical 检查负责。
      if (identical(_active[process.pid], process)) {
        _trackers.remove(process.pid)?.cancel();
        _descendants.remove(process.pid);
        _sessionOf.remove(process.pid);
        _active.remove(process.pid);
      }
    }
  }

  /// 冻结指定 pid（SIGSTOP），失败忽略（进程已退出等）。
  /// terminate 开头的冻结专用：先冻父 shell，阻止其继续 fork/推进命令。
  Future<void> _stopPid(int pid) async {
    try {
      await Process.run('kill', ['-STOP', '$pid'])
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  Future<void> _contPid(int pid) async {
    try {
      await Process.run('kill', ['-CONT', '$pid'])
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  Future<void> _stopAll(Iterable<int> pids) async {
    try {
      await Future.wait(
        pids.map(_stopPid),
        eagerError: false,
      ).timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  Future<void> _contAll(Iterable<int> pids) async {
    try {
      await Future.wait(
        pids.map(_contPid),
        eagerError: false,
      ).timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  Future<ProcessTerminateReport> terminateWithReport(
    Process process, {
    Duration gracePeriod = const Duration(seconds: 2),
  }) async {
    // R3-F2：先快照后代再终止——此前_terminateOnce的finally已remove，
    // 再读_descendants恒空，daemon逃逸报告说谎。现快照用于报告。
    final snapshot = Set<int>.of(_descendants[process.pid] ?? const <int>{});
    await terminate(process, gracePeriod: gracePeriod);
    var alive = false;
    List<int> remaining = const [];
    // B3：terminate 返回后慢退出进程可能尚未 settle；采样窗口从 200ms 延长
    // 至 5s，避免把慢退出误报为"已退出/仍存活"反转。grace 已在 terminate
    // 内等待，此处再给慢退出进程充分 settle 时间。
    try {
      await process.exitCode.timeout(const Duration(seconds: 5));
    } catch (_) {
      alive = true;
    }
    if (alive) {
      remaining = <int>[
        process.pid,
        ...snapshot,
      ];
    }
    return ProcessTerminateReport(
      pid: process.pid,
      exited: !alive,
      remainingPids: remaining,
    );
  }

  // A22：terminateAllWithReport 零调用已删除（关窗清理走 terminateAll）。

  /// R1-02：按会话终止前台进程——只杀归属 sessionId 的进程，
  /// 他会话/后台不受影响。空 sessionId 走 terminateAll 兼容旧路径。
  Future<void> terminateSession(String sessionId) async {
    if (sessionId.isEmpty) return terminateAll();
    final pids = _sessionOf.entries
        .where((e) => e.value == sessionId)
        .map((e) => e.key)
        .toList();
    for (final pid in pids) {
      final proc = _active[pid];
      if (proc == null) {
        _sessionOf.remove(pid);
        continue;
      }
      try {
        await terminate(proc);
      } catch (_) {}
    }
  }

  Future<void> terminateAll() async {
    // 总超时兜底：此前 Future.wait 无超时，N 个常驻进程串行 2s grace 最长卡 4s+，
    // 关窗时系统杀窗口会残留子进程。这里 8 秒整体超时，超时即走不阻塞退出。
    final processes = List<Process>.from(_active.values);
    try {
      await Future.wait(
        processes.map(terminate),
        eagerError: false,
      ).timeout(const Duration(seconds: 8));
    } catch (_) {}
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await terminateAll();
    for (final timer in _trackers.values) {
      timer.cancel();
    }
    _trackers.clear();
  }

  Future<void> _recordDescendants(int rootPid, {bool unionOnly = false}) async {
    final tracked = _descendants[rootPid];
    if (tracked == null) return;
    // A9：在途去重——周期定时器不检查上一轮是否完成，深进程树单轮
    // pgrep 未收完时下一拍又开（深度×轮数叠加建子进程）。在途即跳过本拍。
    // 但 terminate 路径（unionOnly）的快照必须新鲜：1s 周期 tick 与超时
    // terminate 几乎同时触发时，在途守卫会把 terminate 的首次快照整次
    // 吞掉——若建立时的初始记录早于孙进程 fork（集合为空）且未 setsid
    // （_killProcessGroup 跳过组杀），孙进程直接逃逸继续写盘（CI macOS
    // 偶发失败即此）。unionOnly 忽略在途守卫，并发多跑一次 pgrep 无副作用。
    if (!unionOnly && _recordingDescendants.contains(rootPid)) return;
    _recordingDescendants.add(rootPid);
    try {
      final found = await _descendantPids(rootPid);
      // R3-F1：求交集收敛——此前只addAll不剔除，已退出pid常驻，
      // PID复用后_signalAll误杀无关进程。现已消失即删。
      // terminate 路径 unionOnly：只并集不回写剔除——terminate 期间
      // pgrep 瞬时未枚举到的存活后代（孤儿化瞬间）不得被洗出 tracked，
      // 否则后续快照读空、SIGKILL 杀空、孤儿漏杀。
      if (!unionOnly) tracked.retainAll(found);
      tracked.addAll(found);
    } finally {
      _recordingDescendants.remove(rootPid);
    }
  }

  /// A9：正在执行后代扫描的 rootPid 集合（在途去重标记）。
  final Set<int> _recordingDescendants = {};

  Future<Set<int>> _descendantPids(int rootPid) async {
    final found = <int>{};

    Future<void> collect(int parentPid) async {
      try {
        final result = await Process.run(
          'pgrep',
          ['-P', '$parentPid'],
        ).timeout(const Duration(seconds: 2));
        if (result.exitCode != 0) return;
        for (final line in '${result.stdout}'.split(RegExp(r'\s+'))) {
          final pid = int.tryParse(line);
          if (pid == null || !found.add(pid)) continue;
          await collect(pid);
        }
      } catch (_) {}
    }

    await collect(rootPid);
    return found;
  }

  Future<void> _signalAll(Iterable<int> pids, ProcessSignal signal) async {
    // S2-12：批量一次 `ps` 取存活集内存判定——此前逐 pid
    // Process.runSync('kill',['-0']) spawn，N 个后代即 N 次建进程。
    // 现单次 `ps -e -o pid=` 取全量存活集，内存 contains 判定。
    // R1-Ex E12：ps 取存活集改异步（Process.run + await）——此前
    // Process.runSync 同步起子进程会阻塞 UI isolate（ps 全表枚举在
    // 进程多时可达几十 ms）。调用方（exitCode.whenComplete 回调与
    // _terminateOnce）均为 async 上下文，可安全等待。
    final alive = await _alivePidSet();
    for (final pid in pids) {
      // R3-F1：发信号前验活——存活集里找不到即已退出，
      // 跳过不发，避免PID复用后杀到无关新进程。ps 不可用（null）
      // 时回退全发（保守，不漏杀）。
      if (alive != null && !alive.contains(pid)) continue;
      try {
        Process.killPid(pid, signal);
      } catch (_) {}
    }
  }

  /// 单次 `ps` 取全量存活 pid 集；失败返回 null（调用方回退全发）。
  /// R1-Ex E12：与 _signalAll 同步改异步，3s 超时兜底（ps 卡死不再阻塞）。
  Future<Set<int>?> _alivePidSet() async {
    if (Platform.isWindows) return null;
    try {
      final result = await Process.run('ps', ['-e', '-o', 'pid='])
          .timeout(const Duration(seconds: 3));
      if (result.exitCode != 0) return null;
      final alive = <int>{};
      for (final token in '${result.stdout}'.split(RegExp(r'\s+'))) {
        final pid = int.tryParse(token);
        if (pid != null) alive.add(pid);
      }
      return alive;
    } catch (_) {
      return null;
    }
  }

  Future<void> _taskkill(int pid, {required bool force}) async {
    try {
      await Process.run('taskkill', [
        '/PID',
        '$pid',
        '/T',
        if (force) '/F',
      ]).timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  Future<void> _killProcessGroup(int targetPid, {required bool force}) async {
    if (Platform.isWindows) return;
    // 安全进程组终止：必须先确认目标 pgid 与 IDE 自身进程组不同，
    // 否则 `kill -- -pid` 在子进程未独立成组时会误伤整个 IDE 进程组。
    // 子进程未 setsid 时 pgid == IDE pgid，此时跳过组杀，仅靠 pgrep 逐进程路径。
    try {
      final targetPgid = await _pgidOf(targetPid);
      if (targetPgid == null || targetPgid <= 1) return;
      // R6：仅组长才组杀——targetPgid==targetPid 说明目标是进程组长，
      // 组杀只杀其组。PID 退出复用后 pgid≠pid，此时组杀会误杀他人组，
      // 只走逐 pid 精确补杀（_signalAll 路径）。
      if (targetPgid != targetPid) return;
      // dart:io 的顶层 pid 即 IDE 自身 pid：方法参数已改名，避免遮蔽。
      final myPgid = await _pgidOf(pid);
      // 与 IDE 同组：跳过组杀，只走 pgrep 精确路径，避免误伤 IDE 自身。
      if (myPgid != null && targetPgid == myPgid) return;
      await Process.run('kill', [
        force ? '-KILL' : '-TERM',
        '--',
        '-$targetPgid',
      ]).timeout(const Duration(seconds: 3));
    } catch (_) {}
    // R3-F3：删按pid组杀兼容分支——此前targetPgid==null已return，
    // 该分支永不可达；且targetPid≠pgid时`kill -- -pid`可误伤复用
    // 进程组。现只按已校验pgid组杀，逐pid精确补杀由_signalAll承担。
  }

  /// 查询指定 pid 的进程组 id，失败返回 null（ps 不可用时调用方回退旧路径）。
  Future<int?> _pgidOf(int queryPid) async {
    try {
      final result = await Process.run(
        'ps',
        ['-o', 'pgid=', '-p', '$queryPid'],
      ).timeout(const Duration(seconds: 2));
      if (result.exitCode != 0) return null;
      final raw = '${result.stdout}'.trim().split(RegExp(r'\s+')).firstWhere(
            (e) => e.isNotEmpty,
            orElse: () => '',
          );
      return int.tryParse(raw);
    } catch (_) {
      return null;
    }
  }
}
