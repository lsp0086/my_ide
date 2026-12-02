import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/command_process_manager.dart';
import 'package:my_ide/ai/terminal_session.dart';

void main() {
  group('终端配额与退出回收', () {
    late Directory workspace;
    late CommandProcessManager manager;

    setUp(() async {
      workspace = await Directory.systemTemp.createTemp('terminal-quota-');
      manager = CommandProcessManager();
    });

    tearDown(() async {
      await manager.dispose();
      try {
        if (await workspace.exists()) {
          await workspace.delete(recursive: true);
        }
      } catch (_) {}
    });

    test('并发创建恰 8 成功：第 9 起拒绝且不建进程', () async {
      if (Platform.isWindows) return;
      final store = TerminalSessionStore(manager);
      addTearDown(() async {
        for (final id in store.sessions.keys.toList()) {
          final s = store.sessions[id];
          if (s != null) {
            await store.kill(id, ownerSessionId: s.ownerSessionId);
          }
        }
      });
      final results = await Future.wait(
        List.generate(
          20,
          (_) async {
            try {
              await store.create(
                rootPath: workspace.path,
                ownerSessionId: 'quota-owner',
              );
              return true;
            } catch (_) {
              return false;
            }
          },
        ),
        eagerError: false,
      );
      expect(results.where((e) => e).length, 8);
      expect(store.sessions.length, 8);
      expect(manager.activeCount, 8);
    });

    test('自然退出后名额回收：可再建且不泄漏', () async {
      if (Platform.isWindows) return;
      final store = TerminalSessionStore(manager);
      final before = TerminalSessionStore.globalLiveCountForTest();
      // 走 Store 真实路径：create 建常驻 shell，stdin exit 使其自然退出，
      // exitCode 回调经 onNaturalExit 摘表+回补名额（S2-6）。
      final session = await store.create(
        rootPath: workspace.path,
        ownerSessionId: 'quota-owner',
      );
      expect(TerminalSessionStore.globalLiveCountForTest(), before + 1);
      await session.writeStdin('exit');
      var reaped = false;
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (!store.sessions.containsKey(session.id) &&
            TerminalSessionStore.globalLiveCountForTest() == before) {
          reaped = true;
          break;
        }
      }
      expect(reaped, isTrue, reason: '自然退出必须摘表并回补名额');
      // 名额已回收：可再建且计数只 +1，不泄漏。
      final created = await store.create(
        rootPath: workspace.path,
        ownerSessionId: 'quota-owner',
      );
      addTearDown(() async {
        await store.kill(created.id, ownerSessionId: 'quota-owner');
      });
      expect(store.sessions.containsKey(created.id), isTrue);
      expect(
        TerminalSessionStore.globalLiveCountForTest(),
        before + 1,
      );
    });

    test('E18 两个 Store 同毫秒创建 id 不重复（全局自增序号）', () async {
      if (Platform.isWindows) return;
      // 复现：id = term-<时间戳>-<per-Store 序号>，主窗口 + 子 AgentTools
      // 各持独立 Store，同毫秒创建时序号同值 → id 重复串号（sessions 键
      // 覆盖、_reservedIds 预占互吞）。修复：序号提为进程级全局自增。
      final storeA = TerminalSessionStore(manager);
      final storeB = TerminalSessionStore(manager);
      addTearDown(() async {
        for (final st in [storeA, storeB]) {
          for (final id in st.sessions.keys.toList()) {
            final s = st.sessions[id];
            if (s != null) {
              await st.kill(id, ownerSessionId: s.ownerSessionId);
            }
          }
        }
      });
      // 两个 Store 串行同毫秒创建（时间戳段大概率同值，序号必须区分）。
      final a = await storeA.create(
        rootPath: workspace.path,
        ownerSessionId: 'e18-a',
      );
      final b = await storeB.create(
        rootPath: workspace.path,
        ownerSessionId: 'e18-b',
      );
      expect(a.id, isNot(b.id), reason: '两个 Store 同毫秒创建 id 不得重复');
      // 多 Store 交叉并发创建：全部 id 唯一（全局上限 8 内）。
      final crossed = await Future.wait([
        storeA.create(rootPath: workspace.path, ownerSessionId: 'e18-c'),
        storeB.create(rootPath: workspace.path, ownerSessionId: 'e18-c'),
        storeA.create(rootPath: workspace.path, ownerSessionId: 'e18-c'),
        storeB.create(rootPath: workspace.path, ownerSessionId: 'e18-c'),
      ]);
      final ids = [a.id, b.id, ...crossed.map((s) => s.id)];
      expect(ids.toSet().length, ids.length, reason: '多 Store 交叉创建 id 全唯一');
    });
  });

  group('R1-Ex E1 writeStdin flush 超时', () {
    test('前台命令不读 stdin：flush 悬挂被超时兜住，不永久挂死', () async {
      if (Platform.isWindows) return;
      // 真进程复现：sleep 不读 stdin，写入超管道缓冲（64KB）后 flush
      // 永久悬挂——无超时则 writeStdin 永不返回（terminal_write 卡死）。
      // 经 terminalFlushTimeoutForTest 注入 300ms 短值验证收敛路径。
      final proc = await Process.start('sleep', ['30']);
      final session = TerminalSession(
        id: 'r1e1',
        process: proc,
        rootPath: Directory.systemTemp.path,
        ownerSessionId: 'r1e1-owner',
      );
      terminalFlushTimeoutForTest = const Duration(milliseconds: 300);
      addTearDown(() {
        terminalFlushTimeoutForTest = const Duration(seconds: 5);
        try {
          proc.kill();
        } catch (_) {}
      });
      final sw = Stopwatch()..start();
      await expectLater(
        session.writeStdin('x' * (1024 * 1024)),
        throwsA(isA<TimeoutException>()),
      ).timeout(const Duration(seconds: 10));
      sw.stop();
      // 注入的 300ms 超时确实走完才收敛（下界证明 flush 真的悬挂到
      // 超时而非立即返回）；上界证明悬挂被超时兜住，没有拖到 5s/挂死。
      expect(sw.elapsed.inMilliseconds, greaterThanOrEqualTo(200));
      expect(sw.elapsed.inMilliseconds, lessThan(5000));
      // 超时按失败分类：会话输出留诊断行，异常上抛由调用方转失败结果。
      expect(session.poll(), contains('stdin 写入超时'));
    });

    test('源码口径：flush 包可注超时，默认生产口径 5s', () {
      final src = File('lib/ai/terminal_session.dart').readAsStringSync();
      expect(
        src.contains(
            'Duration terminalFlushTimeoutForTest = const Duration(seconds: 5);'),
        isTrue,
        reason: 'flush 超时默认值必须是生产口径 5s（与 MCP 侧同口径）',
      );
      expect(
        src.contains('flush().timeout(terminalFlushTimeoutForTest)'),
        isTrue,
        reason: 'writeStdin 的 flush 必须包超时（否则前台命令不读 stdin 即挂死）',
      );
    });
  });
}
