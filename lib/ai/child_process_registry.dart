import 'dart:async';
import 'dart:io';

/// 退出时同步收割「非独立会话」的子进程（Chrome / MCP server / LSP server /
/// 防休眠 caffeinate 等）。
///
/// 为什么需要第二本账：agent 跑的命令以 `setsid` 起独立会话，由
/// [OrphanGuard] 组杀；但浏览器、MCP server、LSP server、caffeinate 都是普通
/// `Process.start` 起的子进程——macOS 上父进程退出**不会**连带杀它们。正常
/// 退出时各自 dispose 会杀，一旦引擎拆毁太快（Dart 的异步清理链来不及 await）
/// 或退出走的是同步路径，这些进程就留在后台（用户实测：IDE 已退出，后台还有
/// 一堆 chrome / node / dart 之类的子程序）。
///
/// 这里只登记 pid、只杀登记的 pid 及其直接子孙，**绝不按进程组杀**：这些进程
/// 与 IDE 同组，组杀等于自杀。窗口关闭/引擎拆毁时由
/// `ide_shell` 的 prepareEngineShutdown / detached 兜底各调一次
/// [killAllSync]（同步 `kill -9`，不等任何 await）。
class ChildProcessRegistry {
  ChildProcessRegistry._();

  /// pid → 标签（日志/测试可见，便于事后确认残留来源）。
  static final Map<int, String> _live = {};

  /// 当前在册数量。
  static int get liveCount => _live.length;

  /// 在册快照（pid → 标签）。
  static Map<int, String> get liveSnapshot => Map<int, String>.unmodifiable(_live);

  /// 登记一个子进程：进程自然退出即自动销账，不需要调用方再 release。
  static void register(Process proc, {required String label}) {
    final childPid = proc.pid;
    if (childPid <= 0) return;
    _live[childPid] = label;
    // detached 模式进程的 exitCode 会同步抛 StateError，这里只做尽力销账。
    try {
      unawaited(
        proc.exitCode.then<void>(
          (_) => _live.remove(childPid),
          onError: (Object _) => _live.remove(childPid),
        ),
      );
    } catch (_) {
      // exitCode 不可观测（detached）：保留在册，退出时统一收割。
    }
  }

  /// 主动销账（正常 dispose 杀掉进程后调用，避免残留条目）。
  static void release(int childPid) => _live.remove(childPid);

  /// 同步收割全部在册子进程：先杀直接子孙（浏览器 helper / server 子进程），
  /// 再杀本体。返回成功发出 kill 的条数。
  static int killAllSync() {
    final pids = List<int>.from(_live.keys);
    var killed = 0;
    for (final childPid in pids) {
      if (_killTreeSync(childPid)) killed++;
    }
    _live.clear();
    return killed;
  }

  /// 测试可见：跳过真杀，只看会不会被杀。
  static bool killDryRunForTest = false;

  static bool _killTreeSync(int childPid) {
    if (childPid <= 0 || childPid == pid) return false;
    if (killDryRunForTest) return true;
    try {
      if (Platform.isWindows) {
        final r = Process.runSync('taskkill', ['/PID', '$childPid', '/T', '/F']);
        return r.exitCode == 0;
      }
      // 直接子孙先清（Chrome renderer/GPU helper、node/dart 的 wrapper 子进程）。
      try {
        Process.runSync('pkill', ['-9', '-P', '$childPid']);
      } catch (_) {}
      final r = Process.runSync('kill', ['-9', '$childPid']);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }
}
