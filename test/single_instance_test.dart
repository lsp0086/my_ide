import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/single_instance.dart';
import 'support/safe_delete.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('单实例闸门', () {
    test('启动目标归一化：空目标统一 default，路径去尾斜杠并绝对化', () {
      expect(SingleInstanceGuard.keyOf(null), 'default');
      expect(SingleInstanceGuard.keyOf('   '), 'default');
      // 使用系统临时目录而不是硬编码 /tmp：Windows 下根路径的盘符/当前盘
      // 语义与 POSIX 不同，跨平台用例只验证“尾部分隔符 + 绝对化”归一化。
      final dir = Directory.systemTemp.createTempSync('single_instance_key_');
      addTearDown(() => safeDeleteDir(dir));
      final withSep = '${dir.path}${Platform.pathSeparator}';
      final abs = SingleInstanceGuard.keyOf(withSep);
      final expected = Directory(dir.path).absolute.path;
      expect(abs, expected);
      expect(SingleInstanceGuard.keyOf(dir.path), abs);
      // 不同项目键不同：多窗口各开自己项目仍允许并存。
      final other = Directory.systemTemp.createTempSync('single_instance_other_');
      addTearDown(() => safeDeleteDir(other));
      expect(SingleInstanceGuard.keyOf(other.path), isNot(abs));
    });

    test('同一进程的第二个引擎放行，不抢也不删已有监听', () async {
      final target = '/tmp/my_ide_single_${DateTime.now().microsecondsSinceEpoch}';
      final first = await SingleInstanceGuard.acquire(target);
      expect(first, isTrue, reason: '首次启动应拿到锁');
      final socketPath = SingleInstanceGuard.currentSocketPath!;

      // 多窗口各自是一个 Flutter 引擎、都会跑一遍 main，静态状态互不可见，
      // 用子 isolate 精确模拟"同进程第二个引擎"。
      final second = await Isolate.run(() => SingleInstanceGuard.acquire(target));
      expect(second, isTrue,
          reason: '同进程第二个引擎必须放行，否则新窗口的引擎 exit(0) 会把整个进程带走');
      expect(File(socketPath).existsSync(), isTrue,
          reason: '放行方不能替换/删除首个引擎的监听文件');

      // 首个引擎释放后清理，重启能重新拿到锁。
      await SingleInstanceGuard.release();
      expect(File(socketPath).existsSync(), isFalse);
      final third = await SingleInstanceGuard.acquire(target);
      expect(third, isTrue);
      expect(SingleInstanceGuard.currentSocketPath, socketPath);
      await SingleInstanceGuard.release();
    },
        skip: Platform.isWindows
            ? 'Unix domain socket 单实例闸门仅用于 POSIX 实现'
            : false);

    test('别的进程在监听时拦下（跨进程单实例语义不变）', () async {
      final target = '/tmp/my_ide_single_${DateTime.now().microsecondsSinceEpoch}';
      final socketPath = SingleInstanceGuard.socketPathOf(target);
      // 手工扮演"另一个进程"的监听者：报文只回自己的 pid。
      final foreign = await ServerSocket.bind(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
      );
      addTearDown(() async {
        await foreign.close();
        try {
          await File(socketPath).delete();
        } catch (_) {}
      });
      foreign.listen((socket) {
        socket.write('${pid + 1}\n');
        socket.destroy();
      });

      final acquired = await SingleInstanceGuard.acquire(target);
      expect(acquired, isFalse, reason: '别的进程在跑时必须拦下');
    },
        skip: Platform.isWindows
            ? 'Unix domain socket 单实例闸门仅用于 POSIX 实现'
            : false);
  });
}
