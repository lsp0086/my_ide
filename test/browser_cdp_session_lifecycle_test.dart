// 自研 CDP 连接/会话生命周期缺陷回归：握手超时底层 socket 泄漏（C4）、
// 退出回调幂等闩（C8）、残留临时 userDir 待清理登记（C19）。
// 不启动真实 Chrome（fake Process / 纯文件系统 / 源码口径）。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（库拆分后按整库断言）。
Future<String> readLibSource(String relPath) async {
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

/// dart:io Process 桩：exitCode 可编程完成（C8 退出回调触发）。
class _FakeProcess implements Process {
  final _exit = Completer<int>();

  void exit(int code) {
    if (!_exit.isCompleted) _exit.complete(code);
  }

  @override
  Future<int> get exitCode => _exit.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;

  @override
  int get pid => 424242;

  @override
  IOSink get stdin => throw UnimplementedError();

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();
}

void main() {
  group('C8 Chrome 退出回调幂等闩', () {
    test('构造回调触发后补查再触发不双发', () async {
      final proc = _FakeProcess();
      final dir = await Directory.systemTemp.createTemp('myide-cdp-latch-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final session = ChromeSession.exitLatchForTest(
        proc,
        Uri.parse('http://127.0.0.1:1'),
        dir,
      );
      var fired = 0;
      session.onExit = (code) => fired++;
      proc.exit(1); // 构造回调（exitCode.then）先触发。
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(fired, 1);
      expect(session.exitedCode, 1);
      // 挂接方补查（exitedCode 已置）再触发：闩住不双发。
      session.notifyExitOnce(session.exitedCode!);
      expect(fired, 1, reason: 'C8：构造回调与补查竞争只触发一次');
    });

    test('未挂接时构造回调不闩，挂接方补查仍可触发（Fix-N2 语义保持）', () async {
      final proc = _FakeProcess();
      final dir = await Directory.systemTemp.createTemp('myide-cdp-latch-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final session = ChromeSession.exitLatchForTest(
        proc,
        Uri.parse('http://127.0.0.1:1'),
        dir,
      );
      var fired = 0;
      proc.exit(1); // 构造回调时 onExit==null：不触发也不闩。
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(session.exitedCode, 1);
      session.onExit = (code) => fired++;
      session.notifyExitOnce(session.exitedCode!); // 补查触发。
      expect(fired, 1, reason: '未挂接路径不得被闩吞掉（补查语义）');
      session.notifyExitOnce(session.exitedCode!);
      expect(fired, 1, reason: '闩后补查仍不双发');
    });
  });

  group('C19 残留临时 userDir 待清理清单', () {
    test('登记去重落盘，启动清理补删并移除清单', () async {
      final support = await Directory.systemTemp.createTemp('myide-janitor-');
      addTearDown(() async {
        StaleUserDirJanitor.supportDirForTest = null;
        try {
          await support.delete(recursive: true);
        } catch (_) {}
      });
      StaleUserDirJanitor.supportDirForTest = support;
      final stale = Directory('${support.path}/stale-user');
      await stale.create(recursive: true);
      await StaleUserDirJanitor.register(stale.path);
      await StaleUserDirJanitor.register(stale.path); // 去重。
      final pending = File('${support.path}/${StaleUserDirJanitor.fileName}');
      expect(await pending.exists(), isTrue, reason: '清单须落盘设置目录');
      final lines = (await pending.readAsString())
          .split('\n')
          .where((l) => l.trim().isNotEmpty)
          .toList();
      expect(lines, [stale.path], reason: '同路径重复登记去重为一条');
      await StaleUserDirJanitor.cleanupPending();
      expect(await stale.exists(), isFalse, reason: '启动清理须补删残留目录');
      expect(await pending.exists(), isFalse, reason: '清单清空后移除 pending 文件');
    });

    test('已不存在的登记路径清理时移出清单，空路径忽略', () async {
      final support = await Directory.systemTemp.createTemp('myide-janitor-');
      addTearDown(() async {
        StaleUserDirJanitor.supportDirForTest = null;
        try {
          await support.delete(recursive: true);
        } catch (_) {}
      });
      StaleUserDirJanitor.supportDirForTest = support;
      await StaleUserDirJanitor.register('  '); // 空路径忽略不落盘。
      expect(
        await File('${support.path}/${StaleUserDirJanitor.fileName}').exists(),
        isFalse,
      );
      final gone = Directory('${support.path}/never-existed');
      await StaleUserDirJanitor.register(gone.path);
      await StaleUserDirJanitor.cleanupPending();
      expect(
        await File('${support.path}/${StaleUserDirJanitor.fileName}').exists(),
        isFalse,
        reason: '失效登记（目录已不存在）移出清单',
      );
    });

    test('launch 启动即触发清理（源码口径）', () async {
      final src = await readLibSource('browser/chrome_cdp.dart');
      final i = src.indexOf('static Future<ChromeSession> launch(');
      expect(i, greaterThanOrEqualTo(0));
      final seg = src.substring(i, i + 900);
      expect(seg.contains('StaleUserDirJanitor.cleanupPending()'), isTrue,
          reason: 'session 启动时清理上次残留清单');
    });
  });

  group('C4 dispose 僵尸进程可重试', () {
    test('进程永不退出：首次 dispose 后仍保留可重试，第二次仍尝试终止', () async {
      // 复现：SIGTERM/SIGKILL 与两段等待都失败时，旧实现 finally 仍置
      // _disposeDone=true，后续 dispose 直接短路，孤儿 Chrome 永不再处理。
      final proc = _FakeProcess(); // exitCode 永不完成。
      final dir = await Directory.systemTemp.createTemp('myide-cdp-zombie-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final session = ChromeSession.exitLatchForTest(
        proc,
        Uri.parse('http://127.0.0.1:1'),
        dir,
      );
      await session.dispose();
      expect(session.processGoneForTest, isFalse,
          reason: 'C4：进程未退出不得谎报完成');
      // 第二次 dispose 不得短路，仍尝试终止（kill 被再次调用）。
      await session.dispose();
      expect(session.processGoneForTest, isFalse);
      // 进程最终退出后，dispose 收敛为幂等完成。
      proc.exit(0);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await session.dispose();
      expect(session.processGoneForTest, isTrue, reason: 'C4：进程退出后才算完成');
    });
  });

  group('C4 WebSocket 握手超时底层 socket 泄漏', () {
    test('超时/失败路径补收晚到 socket 并关闭（源码口径）', () async {
      final src = await readLibSource('browser/chrome_cdp.dart');
      final i = src.indexOf('final connectFuture = WebSocket.connect(');
      expect(i, greaterThanOrEqualTo(0), reason: '底层 connect future 须被持有');
      final seg = src.substring(i, i + 900);
      expect(seg.contains('.timeout(const Duration(seconds: 10))'), isTrue);
      expect(seg.contains('rethrow'), isTrue, reason: '超时错误原样透出');
      expect(seg.contains('stray.close()'), isTrue,
          reason: '晚到完成的 socket 须补关闭防泄漏');
    });
  });
}
