// B6：隧道下载门禁 + 进程启动注入回归。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/mobile_bridge/mobile_tunnel.dart';
import 'package:path/path.dart' as p;

void main() {
  group('下载主机白名单（D2-S3 同口径）', () {
    test('白名单集合覆盖 GitHub/Tailscale 官方源', () {
      expect(mobileTunnelDownloadHosts, contains('github.com'));
      expect(
        mobileTunnelDownloadHosts,
        contains('objects.githubusercontent.com'),
      );
      expect(mobileTunnelDownloadHosts, contains('pkgs.tailscale.com'));
      expect(mobileTunnelDownloadHosts, isNot(contains('evil.example.com')));
    });

    test('非 https / 非白名单主机一律拒', () async {
      final tunnel = MobileTunnel(
        workDir: Directory.systemTemp.path,
        downloader: (url) async => Uint8List.fromList(utf8.encode('x')),
      );
      // 经 ensureBinary 间接触发 _download 前的主机校验：先造一个
      // 本机已有二进制的目录，绕过 findExistingBinary 分支后打私有桩。
      // 此处直接校验 host 白名单函数行为（白名单外抛错）。
      expect(
        () => tunnel.ensureBinaryByUrlForTest(
          'https://evil.example.com/cloudflared',
          expectedSha256: sha256.convert(utf8.encode('x')).toString(),
        ),
        throwsStateError,
      );
      expect(
        () => tunnel.ensureBinaryByUrlForTest(
          'http://github.com/x',
          expectedSha256: sha256.convert(utf8.encode('x')).toString(),
        ),
        throwsStateError,
      );
    });
  });

  group('SHA-256 校验（fail-closed）', () {
    test('缺期望值拒绝；校验不符拒绝；一致放行并落盘', () async {
      final dir = await Directory.systemTemp.createTemp('mobile-tunnel-');
      try {
        final bytes = Uint8List.fromList(utf8.encode('binary-content'));
        final digest = sha256.convert(bytes).toString();
        // 注入可换载荷的下载器：覆盖用例（v2）需要第二次下载返回新字节，
        // 固定载荷会让"一致放行"校验按旧字节失配（下载内容≠期望 digest）。
        var payload = bytes;
        final tunnel = MobileTunnel(
          workDir: dir.path,
          downloader: (_) async => payload,
        );
        // 缺期望值 → fail-closed（异步抛错必须 expectLater 挂起等待，
        // 同步 expect 闭包不等 Future，StateError 会逃逸成未处理异常）。
        await expectLater(
          tunnel.ensureBinaryByUrlForTest(
            'https://github.com/x/cloudflared',
          ),
          throwsStateError,
        );
        // 校验不符 → 拒。
        await expectLater(
          tunnel.ensureBinaryByUrlForTest(
            'https://github.com/x/cloudflared',
            expectedSha256: '0' * 64,
          ),
          throwsStateError,
        );
        // 一致 → 放行落盘（bin 名由调用方给定，便于测试）。
        final out = await tunnel.ensureBinaryByUrlForTest(
          'https://github.com/x/cloudflared',
          expectedSha256: digest,
          binName: 'cloudflared-test',
        );
        expect(File(out).existsSync(), isTrue);
        expect(File(out).readAsBytesSync(), bytes);
        // A6：原子落盘（tmp+flush+rename）——bin 目录不得残留 .tmp /
        // .myide-bak 半写文件（此前 writeAsBytes 直写，崩溃留半写二进制）。
        final binDir = Directory(p.join(dir.path, 'bin'));
        Future<List<String>> residueNames() => binDir
            .list()
            .map((e) => p.basename(e.path))
            .where((n) => n.endsWith('.tmp') || n.endsWith('.myide-bak'))
            .toList();
        expect(await residueNames(), isEmpty, reason: 'A6：原子写不得残留 tmp/bak');
        // 覆盖路径：同 binName 二次落盘（内容不同），rename 覆盖必须成功
        // 且内容为新字节（POSIX rename 直接覆盖；Windows 走 .myide-bak 三步）。
        final bytes2 = Uint8List.fromList(utf8.encode('binary-content-v2'));
        payload = bytes2; // 第二次下载返回新字节（与期望 digest 一致）
        final out2 = await tunnel.ensureBinaryByUrlForTest(
          'https://github.com/x/cloudflared',
          expectedSha256: sha256.convert(bytes2).toString(),
          binName: 'cloudflared-test',
        );
        expect(out2, out);
        expect(File(out2).readAsBytesSync(), bytes2);
        expect(await residueNames(), isEmpty, reason: 'A6：覆盖路径同样无残留');
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('二进制规格', () {
    test('cloudflared 规格按平台给出 https GitHub 下载地址', () {
      final tunnel = MobileTunnel(workDir: Directory.systemTemp.path);
      final spec = tunnel.specFor(MobileTunnelKind.cloudflared);
      expect(spec.url, startsWith('https://github.com/cloudflare/cloudflared/'));
      expect(spec.binName, startsWith('cloudflared'));
    });
  });

  group('本机二进制发现', () {
    test('GUI 应用 PATH 不全时回退目录命中 brew 安装位置', () async {
      // 复现：Finder/IDE 启动的 App 不继承 shell PATH，which 找不到
      // /opt/homebrew/bin/cloudflared → 一键外网三个通道全失败。
      // 修复：注入目录 + 内置回退目录（/opt/homebrew/bin 等）在 which 前扫。
      final workDir = await Directory.systemTemp.createTemp('tunnel-cache-');
      final binDir = await Directory.systemTemp.createTemp('tunnel-bins-');
      try {
        // workDir 无缓存 bin（缓存分支 miss），binDir 放假二进制。
        // Windows 上规格 binName 带 .exe 后缀，按平台取规格名。
        final binName = Platform.isWindows ? 'cloudflared.exe' : 'cloudflared';
        final fake = File(p.join(binDir.path, binName));
        await fake.writeAsString('#!/bin/sh\necho fake\n');
        final tunnel = MobileTunnel(
          workDir: workDir.path,
          searchBinDirs: [binDir.path],
        );
        final found = await tunnel.findExistingBinary(
          MobileTunnelKind.cloudflared,
        );
        // 注入目录优先于 PATH which（本机 brew 真二进制即使存在也不干扰）。
        expect(found, fake.path);
      } finally {
        await workDir.delete(recursive: true);
        await binDir.delete(recursive: true);
      }
    });

    test('startTunnel 全失败时 attemptLog 记录逐通道原因', () async {
      // 复现：旧实现 catch(_) 静默，面板只显示"全部失败"无法定位。
      // 修复：attemptLog 逐条记录（binary missing / 未取得地址 / 异常）。
      final workDir = await Directory.systemTemp.createTemp('tunnel-cache-');
      final binDir = await Directory.systemTemp.createTemp('tunnel-bins-');
      try {
        // cloudflared 假二进制：让 _startKind 走到启动器注入点。
        await File(p.join(binDir.path, 'cloudflared')).writeAsString('fake');
        final tunnel = MobileTunnel(
          workDir: workDir.path,
          searchBinDirs: [binDir.path],
          // 假启动器：直接抛（模拟进程启动失败路径）。
          processStarter: (executable, arguments,
              {mode = ProcessStartMode.normal}) async {
            throw StateError('spawn denied');
          },
        );
        final handle = await tunnel.startTunnel(localPort: 18999);
        expect(handle, isNull);
        // cloudflared 通道记录了异常原因（stdin 桩化场景为模式不可用）；
        // tailscale/frps 通道记为未取得地址。
        expect(tunnel.attemptLog, isNotEmpty);
        expect(
          tunnel.attemptLog.firstWhere((e) => e.startsWith('cloudflared')),
          isNotEmpty,
        );
        expect(
          tunnel.attemptLog.where((e) => e.startsWith('tailscale:')),
          isNotEmpty,
        );
        expect(tunnel.attemptLog.where((e) => e.startsWith('frps:')), isNotEmpty);
      } finally {
        await workDir.delete(recursive: true);
        await binDir.delete(recursive: true);
      }
    });
  });

  group('进程模式与 URL 抓取（stdio 可读）', () {
    test('mode 回归：detachedWithStdio 优先，stdio 不可用回落 normal',
        () async {
      // 复现：macOS/Linux 曾用 ProcessStartMode.detached——该模式不连接
      // stdio，读 stderr 抛 "Bad state: stdio is not connected"，一键外网
      // 全通道必败（真机 screenshot 实锤）。修复：首选 detachedWithStdio
      // （脱离进程组 + stdio 可读），stdio 不可用时回落 normal。本锁是
      // 确定性断言（不依赖真实管道）。
      final workDir = await Directory.systemTemp.createTemp('tunnel-cache-');
      final binDir = await Directory.systemTemp.createTemp('tunnel-bins-');
      try {
        await File(
          p.join(
            binDir.path,
            Platform.isWindows ? 'cloudflared.exe' : 'cloudflared',
          ),
        ).writeAsString('fake');
        final captured = <ProcessStartMode>[];
        final tunnel = MobileTunnel(
          workDir: workDir.path,
          searchBinDirs: [binDir.path],
          processStarter:
              (executable, arguments, {mode = ProcessStartMode.normal}) async {
            captured.add(mode);
            // StateError 镜像真机错误类型（实测 detached 读 stdio 抛
            // StateError("Bad state: stdio is not connected")）。
            throw StateError('stub');
          },
        );
        await tunnel.startTunnel(localPort: 18999);
        expect(captured, isNotEmpty);
        if (Platform.isWindows) {
          expect(captured, [ProcessStartMode.normal]);
        } else {
          // 首选 detachedWithStdio；stdio 不可用（StateException）后回落 normal。
          expect(captured, [
            ProcessStartMode.detachedWithStdio,
            ProcessStartMode.normal,
          ]);
        }
      } finally {
        await workDir.delete(recursive: true);
        await binDir.delete(recursive: true);
      }
    });

    test('detachedWithStdio 下真进程能从 stderr 抓取 quick tunnel URL',
        () async {
      // 端到端：真 Process.start + 假 cloudflared 脚本验证 URL 抓取路径。
      // 脚本打完 URL 即退出（部分沙箱桩化"退出才吐字节"，秒退脚本在真实
      // 管道/桩化管道两种环境都能验证；长驻流行为由上面的 mode 锁覆盖）。
      if (Platform.isWindows) return; // #!/bin/sh 脚本无法在 Windows 执行
      final workDir = await Directory.systemTemp.createTemp('tunnel-cache-');
      final binDir = await Directory.systemTemp.createTemp('tunnel-bins-');
      MobileTunnelHandle? handle;
      try {
        final bin = File(p.join(binDir.path, 'cloudflared'));
        await bin.writeAsString(
          '#!/bin/sh\n'
          'case "\$1" in\n'
          '  --version|version|-v) echo "fake-cloudflared 1.0"; exit 0;;\n'
          'esac\n'
          // 真机复现：cloudflared 横幅先打官网链接（带尾逗号噪声），
          // 随后才打专属隧道域名（也带尾逗号）——必须跳过官网链接、
          // 抓到无标点的 trycloudflare 域名。
          'echo "Terms: https://www.cloudflare.com/website-terms/," 1>&2\n'
          'echo "Tunnel: https://fake-tunnel.trycloudflare.com," 1>&2\n'
          'exit 0\n',
        );
        await Process.run('chmod', ['+x', bin.path]);

        final tunnel = MobileTunnel(
          workDir: workDir.path,
          searchBinDirs: [binDir.path],
          // 不注入 processStarter：走真实 Process.start（mode 由被测代码定）。
        );
        handle = await tunnel.startTunnel(localPort: 18998);
        expect(
          handle,
          isNotNull,
          reason: 'attemptLog=${tunnel.attemptLog}',
        );
        // URL 从 stderr 抓到（旧 detached 模式在此处即抛 Bad state）。
        expect(handle!.publicUrl, 'https://fake-tunnel.trycloudflare.com');
        expect(handle.version, contains('fake-cloudflared'));
        expect(handle.binPath, bin.path);
        expect(tunnel.attemptLog.first, startsWith('cloudflared: ok'));
      } finally {
        // 进程可能已自行退出：stop 幂等，防泄漏。
        await handle?.stop();
        await workDir.delete(recursive: true);
        await binDir.delete(recursive: true);
      }
    }, timeout: const Timeout(Duration(seconds: 40)));
  });

  group('R1-Ex E4 generic fallback 后 stderr 保持常驻排空', () {
    test('兜底 URL 命中后进程可持续写 stderr 不阻塞（订阅未取消）', () async {
      if (Platform.isWindows) return; // #!/bin/sh 脚本无法在 Windows 执行
      // 复现：20s 抓取窗口内只有通用 URL（无 trycloudflare 专属域名）——
      // 旧实现在此分支 await sub.cancel() 后返回兜底 URL，stderr 无人
      // 排空：窗口过后快写 120KB 写满 64KB 管道即阻塞，隧道静默死亡
      // （D7 在兜底分支复发）。修复：兜底命中不取消订阅，仅返回 null
      // 才取消。
      // 断言口径：detachedWithStdio 的 exitCode getter 直接抛
      // StateError（dart:io 文档口径），改用脚本末尾的完成标记文件——
      // stderr 被排空则脚本走完噪声写入并 touch 标记；订阅被取消则
      // 进程写满管道阻塞、标记永不出现。
      final workDir = await Directory.systemTemp.createTemp('tunnel-cache-');
      final binDir = await Directory.systemTemp.createTemp('tunnel-bins-');
      MobileTunnelHandle? handle;
      try {
        final bin = File(p.join(binDir.path, 'cloudflared'));
        final marker = File(p.join(workDir.path, 'drained.marker'));
        // 300B/行 × 400 行 ≈ 120KB > 64KB 管道缓冲（行内容经 Dart 插值
        // 内联进脚本，避免 shell 端空变量展开成空行）。
        final noiseLine = '0123456789' * 30;
        await bin.writeAsString(
          '#!/bin/sh\n'
          'case "\$1" in\n'
          '  --version|version|-v) echo "fake-cloudflared 1.0"; exit 0;;\n'
          'esac\n'
          'echo "Docs: https://www.cloudflare.com/library/," 1>&2\n'
          'sleep 21\n'
          'i=0\n'
          'while [ "\$i" -lt 400 ]; do\n'
          '  echo "$noiseLine" 1>&2\n'
          '  i=\$((i+1))\n'
          'done\n'
          'touch "${marker.path}"\n'
          'exit 0\n',
        );
        await Process.run('chmod', ['+x', bin.path]);
        final tunnel = MobileTunnel(
          workDir: workDir.path,
          searchBinDirs: [binDir.path],
        );
        handle = await tunnel.startTunnel(localPort: 18997);
        expect(handle, isNotNull, reason: 'attemptLog=${tunnel.attemptLog}');
        // 抓取窗口内无专属域名：兜底通用 URL 命中。
        expect(handle!.publicUrl, 'https://www.cloudflare.com/library/');
        // 脚本必须走到末尾：stderr 订阅若被取消，快写 120KB 写满 64KB
        // 管道即阻塞（修复前行为），标记永不出现。
        final deadline = DateTime.now().add(const Duration(seconds: 30));
        while (!marker.existsSync() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        expect(marker.existsSync(), isTrue,
            reason: '兜底命中后 stderr 必须仍被排空（进程不得因管道写满阻塞）');
      } finally {
        await handle?.stop();
        try {
          await workDir.delete(recursive: true);
          await binDir.delete(recursive: true);
        } catch (_) {}
      }
    }, timeout: const Timeout(Duration(seconds: 70)));
  });

  group('R1-Ex E5 进程早退失效接线', () {
    test('进程早退：onLost 失效事件触发', () async {
      final proc = await Process.start('sh', ['-c', 'exit 7']);
      final handle = MobileTunnelHandle(
        kind: MobileTunnelKind.cloudflared,
        publicUrl: 'https://r1e5.trycloudflare.com',
        process: proc,
      );
      var lost = -1;
      handle.onLost = (code) => lost = code;
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (lost == -1 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(lost, 7, reason: '进程早退必须经 onLost 向 bridge/回调发失效事件');
    });

    test('主动 stop 的退出不触发 onLost', () async {
      final proc = await Process.start('sh', ['-c', 'sleep 30']);
      final handle = MobileTunnelHandle(
        kind: MobileTunnelKind.tailscale,
        publicUrl: 'https://r1e5b.example.com',
        process: proc,
      );
      var lostCount = 0;
      handle.onLost = (_) => lostCount++;
      await handle.stop();
      // exitCode then 回调与 stop() 的 await 同轮微任务；稍等确保已执行。
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(lostCount, 0, reason: '主动 stop 触发的退出不算早退失效');
    });

    test('MobileBridge 接线（源码口径）：start/startTunnel 均挂失效回调', () {
      final src = File(
        'lib/ai/mobile_bridge/mobile_bridge_server.dart',
      ).readAsStringSync();
      expect(src.contains('void _watchTunnel(MobileTunnelHandle? handle)'),
          isTrue);
      expect(src.contains('handle.onLost = (code) {'), isTrue);
      // start(withTunnel) 与 startTunnel 两条获取句柄路径都要接线。
      expect('_watchTunnel(_tunnel);'.allMatches(src).length, 2,
          reason: '两条句柄获取路径均须挂接进程早退失效回调');
    });
  });

  group('D1 tailscale stdout 超时转读 stderr 后 stdout 仍常驻排空', () {
    test('stdout 超时后 stderr 命中：句柄存活且进程持续写 stdout 不阻塞',
        () async {
      if (Platform.isWindows) return; // #!/bin/sh 脚本无法在 Windows 执行
      // 复现：stdout 10s 抓取窗口无 URL → 原实现 sub.cancel() 退订
      // stdout；随后 stderr 命中 URL 返回存活句柄——此后进程 stdout 无
      // 任何常驻排空，快写 120KB 写满 64KB 管道即阻塞、隧道静默死亡
      //（D7「订阅必须常驻排空」口径在超时转读路径复发）。
      // 修复：超时未命中也保留订阅常驻排空（失败路径由 kill 后流关闭
      // 自然收尾）。
      // 断言口径（同 R1-Ex E4）：stdout 被排空则脚本走完快写并 touch
      // 标记；订阅被取消则进程写满管道阻塞、标记永不出现。
      final workDir = await Directory.systemTemp.createTemp('tunnel-d1-');
      final binDir = await Directory.systemTemp.createTemp('tunnel-d1-bin-');
      MobileTunnelHandle? handle;
      try {
        final bin = File(p.join(binDir.path, 'tailscale'));
        final marker = File(p.join(workDir.path, 'drained.marker'));
        // 300B/行 × 400 行 ≈ 120KB > 64KB 管道缓冲（行内容经 Dart 插值
        // 内联进脚本，避免 shell 端空变量展开成空行）。
        final noiseLine = '0123456789' * 30;
        await bin.writeAsString(
          '#!/bin/sh\n'
          'case "\$1" in\n'
          '  --version|version|-v) echo "fake-tailscale 1.0"; exit 0;;\n'
          'esac\n'
          // stdout 先打无 URL 噪声（建立 stdout 订阅），11s（>10s 窗口）
          // 后才在 stderr 打 URL——复现「stdout 超时未命中→转读 stderr」
          // 路径；URL 命中后立即快写 stdout。
          'echo "booting funnel (no url on stdout)"\n'
          'sleep 11\n'
          'echo "Tunnel: https://d1-tailscale.example.com" 1>&2\n'
          'i=0\n'
          'while [ "\$i" -lt 400 ]; do\n'
          '  echo "$noiseLine"\n'
          '  i=\$((i+1))\n'
          'done\n'
          'touch "${marker.path}"\n'
          'exit 0\n',
        );
        await Process.run('chmod', ['+x', bin.path]);
        final tunnel = MobileTunnel(
          workDir: workDir.path,
          searchBinDirs: [binDir.path],
        );
        // order 锁定 tailscale 单通道：binDir 只放假 tailscale，若按默认
        // 顺序，装有真 cloudflared 的机器（/opt/homebrew/bin 回退命中）会
        // 先拿到真实 trycloudflare 域名，本测试断言必然失败。
        handle = await tunnel.startTunnel(
          localPort: 18996,
          order: () => [MobileTunnelKind.tailscale],
        );
        expect(handle, isNotNull, reason: 'attemptLog=${tunnel.attemptLog}');
        // URL 从 stderr 抓到（stdout 10s 窗口已超时未命中）。
        expect(handle!.publicUrl, 'https://d1-tailscale.example.com');
        // 修复前：stdout 订阅已退订，快写 120KB 写满 64KB 管道即阻塞、
        // 标记永不出现；修复后 stdout 常驻排空，脚本必须走完。
        final deadline = DateTime.now().add(const Duration(seconds: 30));
        while (!marker.existsSync() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        expect(marker.existsSync(), isTrue,
            reason: 'stdout 超时转读 stderr 命中后 stdout 必须仍被排空'
                '（进程不得因管道写满阻塞）');
      } finally {
        await handle?.stop();
        try {
          await workDir.delete(recursive: true);
          await binDir.delete(recursive: true);
        } catch (_) {}
      }
    }, timeout: const Timeout(Duration(seconds: 90)));
  });
}
