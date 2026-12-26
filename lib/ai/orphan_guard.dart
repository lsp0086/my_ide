import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 进程级「子进程孤儿收割」登记表。
///
/// 为什么需要它：agent 跑的命令（dev server、flutter build、npm、脚本…）以
/// `setsid` 起独立会话，**父进程死掉它们不会跟着死**。此前只有 agent 主动
/// 停止对话（`registry.cancelCommands`）或窗口正常关闭且 Dart 清理链跑完时
/// 才会被杀；一旦 IDE 崩掉 / 被 SIGKILL / 引擎拆得太快，`shutdown()` 里
/// 那些 `await` 根本来不及执行，命令就留在后台继续跑（用户实测：IDE 闪退
/// 后 agent 还在后台跑，得手动 kill）。
///
/// 这里用三层兜底（对齐 VS Code 的 orphan 清理思路）：
/// 1. 每次 setsid 起进程即登记 pid/pgid（pgid == pid，独立会话）；
/// 2. 退出（Cmd+Q / 关最后一个窗口 / 引擎拆毁）时同步 `kill -9 -pgid`，
///    不等 Dart 的异步清理链；
/// 3. 崩掉的那次没法执行第 2 步——所以登记同时落盘 `~/.my_ide/live_procs.json`，
///    下次启动先扫一遍：owner 进程已不在的条目直接组杀。
class OrphanGuard {
  OrphanGuard._();

  /// 登记项：pgid 与 pid 相同（setsid 起独立会话），另记 owner 便于跨实例判定。
  static final Map<int, Map<String, Object?>> _live = {};

  static File? _file;
  static int _ownerPid = 0;
  static bool _initialized = false;

  /// 测试可见：跳过真实落盘。
  static bool persistEnabled = true;

  /// 初始化：确定 pidfile 位置（`$HOME/.my_ide/live_procs.json`）并记录本进程 pid。
  static void init({String? homeDir}) {
    if (_initialized) return;
    _initialized = true;
    _ownerPid = pid;
    try {
      final home = homeDir ?? Platform.environment['HOME'];
      if (home == null || home.isEmpty) return;
      final dir = Directory(p.join(home, '.my_ide'));
      _file = File(p.join(dir.path, 'live_procs.json'));
    } catch (_) {
      _file = null;
    }
  }

  /// 测试可见：直接注入 pidfile 路径。
  static void initForTest(File file, {int? ownerPid}) {
    _initialized = true;
    _file = file;
    _ownerPid = ownerPid ?? pid;
    _live.clear();
  }

  static int get ownerPid => _ownerPid;

  /// 当前登记数量（测试可见）。
  static int get liveCount => _live.length;

  /// 登记一个 setsid 子进程。非 POSIX / 非独立会话不要登记——组杀会打到
  /// 自己和 IDE 同组，等于自杀。
  ///
  /// 登记前用 `ps -o pgid=` 复核「确实是独立会话组长」：setsid(1) 在调用方
  /// 已是组长时会 fork 一次（此时句柄 pid 只是中间进程），pgid 校验能挡住
  /// 这种情形，避免把 IDE 自己的进程组写进 pidfile 里。
  static void register(int childPid, {required String command}) {
    if (!_initialized || childPid <= 0) return;
    final entry = <String, Object?>{
      'pid': childPid,
      'pgid': childPid,
      'cmd': _truncate(command, 300),
      'owner': _ownerPid,
      'ts': DateTime.now().toIso8601String(),
    };
    // 新进程刚 exec 时 setsid 可能还没生效（python3 包装器要先跑一行代码），
    // 此刻 pgid 仍是父进程组——同步查到不匹配就异步补登，错过窗口就放弃
    // （宁可不登记，也不能把 IDE 自己的进程组写进 pidfile 里被组杀）。
    if (_pgidOfSync(childPid) == childPid) {
      _live[childPid] = entry;
      _flush();
      return;
    }
    unawaited(_registerAfterSettle(childPid, entry));
  }

  static Future<void> _registerAfterSettle(
    int childPid,
    Map<String, Object?> entry,
  ) async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (!_initialized) return;
      if (_pgidOfSync(childPid) == childPid) {
        _live[childPid] = entry;
        _flush();
        return;
      }
      if (!_aliveSync(childPid)) return; // 短命令已退出，无需登记
    }
  }

  /// 进程正常退出后注销（不清盘：pidfile 只在登记/退出时整体重写）。
  static void release(int childPid) {
    if (_live.remove(childPid) != null) _flush();
  }

  /// 退出路径：同步杀掉本实例登记的全部进程组，再清空 pidfile。
  ///
  /// 必须同步：窗口关闭/退出时引擎拆毁就在几十毫秒内，异步链跑不完。
  static int killAllSync() {
    var killed = 0;
    for (final entry in List<Map<String, Object?>>.from(_live.values)) {
      if (_killGroupSync(entry)) killed++;
    }
    _live.clear();
    _flush(force: true);
    return killed;
  }

  /// 启动清理：pidfile 里 owner 已不在的条目全部组杀（上一次崩掉的残留）。
  static int cleanupStaleSync() {
    init();
    final file = _file;
    if (file == null) return 0;
    List<dynamic> rows;
    try {
      if (!file.existsSync()) return 0;
      final raw = file.readAsStringSync();
      if (raw.trim().isEmpty) return 0;
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        file.deleteSync();
        return 0;
      }
      rows = decoded;
    } catch (_) {
      // 半写/损坏：直接丢弃，别让坏文件挡住后续写入。
      try {
        file.deleteSync();
      } catch (_) {}
      return 0;
    }
    var killed = 0;
    final survivors = <Map<String, Object?>>[];
    for (final row in rows) {
      if (row is! Map) continue;
      final entry = <String, Object?>{
        for (final e in row.entries) '${e.key}': e.value,
      };
      final owner = entry['owner'];
      // owner 还活着就保留：可能别的 my_ide 实例正在跑这些命令，误杀就是
      // 跨实例互相残杀。owner 已不在 = 上次崩掉的残留，直接组杀。
      final ownerAlive = owner is int ? _aliveSync(owner) : false;
      // 陈年条目（>7 天）直接丢弃不杀：pid/pgid 早被系统复用，照着旧记录
      // 组杀会打到无关进程。
      if (_isAncient(entry)) continue;
      if (ownerAlive) {
        survivors.add(entry);
        continue;
      }
      if (_killGroupSync(entry)) killed++;
    }
    _live.addAll({
      for (final entry in survivors)
        if (entry['pid'] is int) entry['pid'] as int: entry,
    });
    _flush();
    return killed;
  }

  /// 读当前 pidfile 内容（测试可见）。
  static List<Map<String, Object?>> readPersisted() {
    final file = _file;
    if (file == null || !file.existsSync()) return const [];
    try {
      final raw = file.readAsStringSync();
      if (raw.trim().isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final row in decoded)
          if (row is Map)
            {
              for (final e in row.entries) '${e.key}': e.value,
            },
      ];
    } catch (_) {
      return const [];
    }
  }

  static bool _isAncient(Map<String, Object?> entry) {
    final ts = entry['ts'];
    if (ts is! String) return false;
    final parsed = DateTime.tryParse(ts);
    if (parsed == null) return false;
    return DateTime.now().difference(parsed) > const Duration(days: 7);
  }

  static bool _killGroupSync(Map<String, Object?> entry) {
    final pgid = entry['pgid'];
    final childPid = entry['pid'];
    if (pgid is int && pgid > 1) {
      try {
        final r = Process.runSync('/bin/kill', ['-9', '--', '-$pgid']);
        if (r.exitCode == 0) return true;
      } catch (_) {}
    }
    if (childPid is int && childPid > 1) {
      try {
        final r = Process.runSync('/bin/kill', ['-9', '$childPid']);
        return r.exitCode == 0;
      } catch (_) {}
    }
    return false;
  }

  /// 取进程组 id；查询失败或被沙箱拦截返回 0（调用方据此跳过登记）。
  static int _pgidOfSync(int targetPid) {
    try {
      final r = Process.runSync('/bin/ps', ['-o', 'pgid=', '-p', '$targetPid']);
      if (r.exitCode != 0) return 0;
      final text = '${r.stdout}'.trim();
      return int.tryParse(text.isEmpty ? '' : text.split('\n').first.trim()) ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static bool _aliveSync(int targetPid) {    if (targetPid <= 1) return false;
    try {
      final r = Process.runSync('/bin/kill', ['-0', '$targetPid']);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static void _flush({bool force = false}) {
    if (!persistEnabled && !force) return;
    final file = _file;
    if (file == null) return;
    try {
      final dir = file.parent;
      if (!dir.existsSync()) dir.createSync(recursive: true);
      if (_live.isEmpty) {
        if (file.existsSync()) file.deleteSync();
        return;
      }
      final tmp = File('${file.path}.tmp');
      tmp.writeAsStringSync(
        jsonEncode(_live.values.toList(growable: false)),
        flush: true,
      );
      tmp.renameSync(file.path);
    } catch (_) {}
  }

  static String _truncate(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max)}…';
}
