import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// 单实例守护：同一个「启动目标」只允许一个 my_ide 进程占前台。
///
/// 背景：Flutter macOS 默认允许多实例。用户两次点图标、或 `open -a` 与
/// 冷启动命令叠加时，会出现两个 my_ide 窗口（实测崩溃日志里两次 `启动开始`
/// 相隔 6 秒），第二个实例还会跟第一个抢同一份设置/会话文件。
///
/// 口径：
/// - 键 = 启动目标（`--open=<path>` 归一化后）；无显式目标时用 `default`。
///   不同项目仍允许并存（多窗口各开自己的项目，与项目锁口径一致）。
/// - 用本地 Unix domain socket 作为「在跑」信号：第二个实例能连上就说明
///   已有实例，发一条 `activate` 后退出。相比 flock，socket 还能顺带承担
///   「激活已有窗口」通道，且同进程/跨进程都能可靠判定。
/// - 崩溃残留的 socket 文件连不上 → 视为陈旧，删掉重新 bind（不需要 pid
///   探活，也无需用户手动清理）。
/// 敲门结果：别的进程在跑 / 本进程的另一个引擎在跑 / 没人。
enum _ServeState { servingOther, servingSelf, none }

class SingleInstanceGuard {
  SingleInstanceGuard._();

  static ServerSocket? _server;
  static String? _socketPath;

  /// 状态目录：与崩溃日志/管道同源（`~/.my_ide/`），便于一起查看与清理。
  static Directory get _dir {
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    final base = (home == null || home.isEmpty)
        ? Directory.systemTemp.path
        : home;
    return Directory(p.join(base, '.my_ide'));
  }

  /// 启动目标归一化键：显式路径按绝对路径（不 realpath，避免符号链接下
  /// 两次启动算出不同键），空目标统一 `default`。
  static String keyOf(String? openPath) {
    final raw = (openPath ?? '').trim();
    if (raw.isEmpty) return 'default';
    var abs = p.normalize(p.absolute(raw));
    if (abs.length > 1) abs = abs.replaceFirst(RegExp(r'[/\\]+$'), '');
    return abs;
  }

  /// 该启动目标对应的 socket 路径（长度受 macOS sun_path 104 字节限制，
  /// 故键做 sha1 截断）。
  static String socketPathOf(String? openPath) {
    final digest = sha1
        .convert(utf8.encode(keyOf(openPath)))
        .toString()
        .substring(0, 16);
    return p.join(_dir.path, 'instance_$digest.sock');
  }

  /// 尝试成为该启动目标的唯一实例。
  ///
  /// 返回 true = 抢到（本进程继续启动）；false = 已有实例在跑（调用方应
  /// 激活已有窗口后退出）。
  static Future<bool> acquire(String? openPath) async {
    final path = socketPathOf(openPath);
    try {
      await _dir.create(recursive: true);
    } catch (_) {
      // 无 HOME/只读盘：不能拦住用户启动。
      return true;
    }
    switch (await _probe(path)) {
      case _ServeState.servingOther:
        return false;
      case _ServeState.servingSelf:
        // 同进程的第二个引擎（多窗口）：放行，但**不能**去删 socket 文件或
        // 重新 bind——那会把第一个引擎的监听文件替换掉，之后真正的第二个
        // 进程就会误判成"同进程"而放行，双实例又回来了。
        return true;
      case _ServeState.none:
        break;
    }
    // 陈旧 socket 文件（上次崩溃留下）：连不上就清掉重来。
    try {
      final stale = File(path);
      if (await stale.exists()) await stale.delete();
    } catch (_) {}
    try {
      final server = await ServerSocket.bind(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
      );
      _server = server;
      _socketPath = path;
      server.listen(
        (socket) {
          // 敲门应答：先报本进程 pid，再断开。对面据此区分「真的另一个
          // 进程」和「同进程的第二个 Flutter 引擎」（新窗口各起一个引擎、
          // 都会跑一遍 main，若不区分会让新窗口的引擎把整个进程 exit 掉，
          // 表现成"拖目录到 Dock 图标 → 应用直接消失"）。
          try {
            socket.write('$pid\n');
          } catch (_) {}
          socket.destroy();
        },
        onError: (_) {},
        cancelOnError: false,
      );
      return true;
    } catch (_) {
      // bind 失败（路径过长/权限）：放行启动，不因闸门故障挡住用户。
      return true;
    }
  }

  /// 探测 path 上是否已有**其它进程**在监听。
  ///
  /// 只读不写（写入会以异步 broken pipe 冒到 zone，曾把结论翻成 false 又起
  /// 第二个窗口）：对面 accept 后主动报一行 pid 再断开。
  /// - 读到 pid 且等于本进程：同进程的第二个 Flutter 引擎（多窗口），
  ///   放行 —— 它必须继续跑 main 去建自己的窗口，绝不能 exit(0)。
  /// - 读到别的 pid / 读不到：判定已有实例。
  static Future<_ServeState> _probe(String path) async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
        timeout: const Duration(milliseconds: 400),
      );
      String? peer;
      try {
        final line = await socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(milliseconds: 400));
        peer = line.trim();
      } catch (_) {
        peer = null;
      }
      if (peer != null && int.tryParse(peer) == pid) return _ServeState.servingSelf;
      return _ServeState.servingOther;
    } catch (_) {
      return _ServeState.none;
    } finally {
      try {
        socket?.destroy();
      } catch (_) {}
    }
  }

  /// 释放监听并删除 socket 文件（正常退出路径；进程被杀时文件残留由下次
  /// 启动的陈旧清理兜底）。
  static Future<void> release() async {
    final server = _server;
    final path = _socketPath;
    _server = null;
    _socketPath = null;
    if (server != null) {
      try {
        await server.close();
      } catch (_) {}
    }
    if (path != null) {
      try {
        final f = File(path);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  /// 第二实例：把已在前台的同 bundle 实例激活到最前。
  ///
  /// macOS 走 AppleScript `activate`（按 bundle id，避免同名多拷贝误激活）；
  /// 其它平台没有等价的无依赖手段，直接返回（第二实例仍然退出）。
  static Future<void> activateExisting() async {
    if (!Platform.isMacOS) return;
    try {
      await Process.run('osascript', [
        '-e',
        'tell application id "com.example.myIde" to activate',
      ]).timeout(const Duration(seconds: 3));
    } catch (_) {
      // 激活失败不影响「不弹第二个窗口」这个核心行为。
    }
  }

  /// 当前占用的 socket 路径（诊断/测试用）。
  static String? get currentSocketPath => _socketPath;
}
