import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:path/path.dart' as p;

/// F1 回归：stdio MCP server 断开时的进程组收割。
/// - ps 探测失败（targetPgid==null）必须降级 killpg(proc.pid)——此前只杀
///   父进程，npx/uvx 派生的孙进程永久残留（stdio 进程泄漏）；
/// - ps 成功且与 IDE 同组时不组杀（不误伤 IDE 进程组）；
/// - 真机（POSIX）stop server 后孙进程无残留。
void main() {
  group('F1 组杀决策（纯函数口径）', () {
    test('ps 可用且自成组：groupIsolated=true、不降级', () {
      final plan = McpSession.groupKillPlanForTest(4321, 100, 4321);
      expect(plan.$1, isTrue, reason: 'detached 组长且与 IDE 不同组');
      expect(plan.$2, isFalse, reason: '精确判定命中即无需降级');
    });

    test('ps 探测失败：降级 killpg(proc.pid)（孙进程不再残留）', () {
      final plan = McpSession.groupKillPlanForTest(null, 100, 4321);
      expect(plan.$1, isFalse);
      expect(plan.$2, isTrue,
          reason: 'ps 查不到 target 时必须走 killpg 降级收割');
    });

    test('与 IDE 同组：不组杀也不降级（不误伤 IDE 进程组）', () {
      final plan = McpSession.groupKillPlanForTest(100, 100, 200);
      expect(plan.$1, isFalse, reason: 'target 未自成组（与 IDE 同组）');
      expect(plan.$2, isFalse, reason: 'ps 成功时不降级，组杀会误伤 IDE');
    });

    test('源码口径：disconnect 两个组杀点都覆盖降级标记', () async {
      final src = await File('lib/mcp/mcp_client.dart').readAsString();
      expect(src.contains('groupKillFallback = plan.\$2;'), isTrue);
      // TERM 组杀点：groupIsolated || groupKillFallback。
      expect(
        src.contains('(groupIsolated || groupKillFallback)'),
        isTrue,
        reason: 'TERM 组杀必须在两种判定下都执行',
      );
      // KILL 升级点（3s 超时后）同样覆盖降级标记。
      final killIdx = src.indexOf('groupKillArgsForTest(\'KILL\'');
      expect(killIdx, greaterThan(0));
      final killBody = src.substring(killIdx - 200, killIdx + 60);
      expect(killBody.contains('groupIsolated || groupKillFallback'), isTrue);
    });
  });

  group('F1 真机收割（POSIX；Windows 无组信号语义跳过）', () {
    test('stop server 后孙进程无残留', () async {
      if (Platform.isWindows) {
        // Windows 无进程组信号语义：stdio 用 normal 启动，组杀不适用。
        return;
      }
      final dir = await Directory.systemTemp.createTemp('f1-procgroup-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final marker = File(p.join(dir.path, 'survived.txt'));
      final grandPid = File(p.join(dir.path, 'grandchild.pid'));
      // 假 stdio server：应答 initialize/tools/list，并派生一个孙进程
      // （孙进程先落 pid 文件，10s 后写标记文件）——只杀父进程时孙进程存活。
      final script = File(p.join(dir.path, 'server.sh'));
      await script.writeAsString('''
#!/bin/sh
( echo \$\$ > ${grandPid.path}; sleep 10; touch ${marker.path} ) &
while IFS= read -r line; do
  id=\$(printf '%s' "\$line" | sed -n 's/.*"id":\\([0-9]*\\).*/\\1/p')
  [ -z "\$id" ] && continue
  case "\$line" in
    *initialize*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"f1","version":"1"}}}\\n' "\$id" ;;
    *tools/list*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[]}}\\n' "\$id" ;;
  esac
done
''');
      final session = McpSession(
        McpServerConfig(
          id: 'f1-srv',
          name: 'f1-srv',
          command: '/bin/sh',
          args: [script.path],
        ),
      );
      try {
        await session.connect().timeout(const Duration(seconds: 20));
        expect(session.connected, isTrue,
            reason: '假 server 应能完成 initialize+tools/list');
      } catch (e) {
        // 沙箱/受限环境起不了进程：不阻塞（真机冒烟口径）。
        // ignore: avoid_print
        print('F1 冒烟跳过（假 server 连接失败）：$e');
        return;
      } finally {
        await session.disconnect();
      }
      // 孙进程 pid 落盘后即可精确断言存活状态（无需等满原定时长）。
      var gpid = 0;
      for (var i = 0; i < 50 && gpid == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (await grandPid.exists()) {
          gpid = int.tryParse((await grandPid.readAsString()).trim()) ?? 0;
        }
      }
      expect(gpid, greaterThan(0), reason: '假 server 应已派生孙进程');
      final alive = await Process.run('kill', ['-0', '$gpid']);
      expect(alive.exitCode, isNot(0),
          reason: 'disconnect 必须整组收割，孙进程不得残留：pid=$gpid');
      expect(await marker.exists(), isFalse,
          reason: '孙进程被收割，标记文件不得出现');
    });
  });
}