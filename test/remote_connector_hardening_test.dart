// 远程/连接器加固回归：
// - 飞书轮询水位：50 页上限只按已派发消息推进（下轮续拉积压不重复
//   派发）；缺 create_time 的已派发消息借同批最小已知 ct 兜底推进；
// - webhook intake：启动窗口内 stop 冲突复查（关闭即停）；
// - watch 模式：回写失败指纹回滚（同指令可重试）、防抖最大等待强制
//   冲刷；
// - 钉钉 Stream：dispose→start 复用实例重建自建 http client；
// - /running 帮助文本、死代码清理锁。
// 测试不写轮次标签（迭代规则），按能力命名。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/dingtalk_connector.dart';
import 'package:my_ide/ai/feishu_connector.dart';
import 'package:my_ide/ai/remote_channel.dart';
import 'package:my_ide/ai/watch_mode.dart';
import 'package:my_ide/ai/webhook_intake.dart';
import 'package:path/path.dart' as p;

/// 构造一条飞书历史消息（ct=null 表示服务端未返回 create_time）。
Map<String, dynamic> _feishuMsg(
  int i, {
  String? ct,
  String senderType = 'user',
}) =>
    {
      'message_id': 'om_$i',
      'msg_type': 'text',
      'create_time': ?ct,
      'sender': {'id': 'ou_u', 'sender_type': senderType},
      'body': {'content': jsonEncode({'text': 'msg $i'})},
    };

/// 飞书 list 接口分页 mock：按官方 (start_time, end_time] 左开右闭窗口
/// 过滤、create_time 升序分页（无时间戳条目不参与时间过滤、排最前）。
/// 每轮（无 page_token 的请求）的 start_time 记入 roundStartTimes。
Future<(HttpServer, List<String>)> _startFeishuPagedMock(
  List<Map<String, dynamic>> backlog, {
  List<String>? pageSizeLog,
}) async {
  final roundStartTimes = <String>[];
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    await utf8.decoder.bind(req).join();
    req.response.headers.contentType = ContentType.json;
    if (req.uri.path.endsWith('tenant_access_token/internal')) {
      req.response.write(jsonEncode({
        'code': 0,
        'tenant_access_token': 'tk-1',
        'expire': 7200,
      }));
      await req.response.close();
      return;
    }
    if (req.uri.path == '/open-apis/im/v1/messages') {
      final q = req.uri.queryParameters;
      final pageSize = int.parse(q['page_size'] ?? '20');
      final token = int.tryParse(q['page_token'] ?? '') ?? 0;
      if (!q.containsKey('page_token')) {
        roundStartTimes.add(q['start_time'] ?? '');
        pageSizeLog?.add(q['page_size'] ?? '');
      }
      final start = int.tryParse(q['start_time'] ?? '');
      final inWindow = backlog.where((m) {
        if (start == null) return true;
        final ct = int.tryParse('${m['create_time'] ?? ''}');
        return ct == null || ct > start;
      }).toList()
        ..sort((a, b) => (int.tryParse('${a['create_time'] ?? ''}') ?? 0)
            .compareTo(int.tryParse('${b['create_time'] ?? ''}') ?? 0));
      final from = token * pageSize;
      final pageItems = inWindow.skip(from).take(pageSize).toList();
      final hasMore = from + pageSize < inWindow.length;
      req.response.write(jsonEncode({
        'code': 0,
        'data': {
          'items': pageItems,
          'has_more': hasMore,
          'page_token': hasMore ? '${token + 1}' : '',
        },
      }));
      await req.response.close();
      return;
    }
    req.response.statusCode = 404;
    await req.response.close();
  });
  return (server, roundStartTimes);
}

/// 轮询等待条件成立（本地端口 IO，秒级 deadline 足够）。
Future<void> _waitFor(bool Function() cond, {String? reason}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!cond() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  expect(cond(), isTrue, reason: reason);
}

void main() {
  group('飞书轮询水位加固', () {
    test('命中50页上限：水位只按已派发推进，下轮续拉积压不重复派发', () async {
      const base = 1700000000000;
      // 102 条积压（pageSize=2 → 51 页）：ct 99/100（第 50 页尾）为应用
      // 消息（被过滤），其余为用户文本——被过滤消息的 ct 不得进水位。
      final backlog = <Map<String, dynamic>>[
        for (var i = 1; i <= 102; i++)
          _feishuMsg(
            i,
            ct: '${base + i}',
            senderType: (i == 99 || i == 100) ? 'app' : 'user',
          ),
      ];
      final (server, roundStartTimes) = await _startFeishuPagedMock(backlog);
      addTearDown(() async {
        await server.close(force: true);
      });
      final received = <String>[];
      final conn = FeishuConnector(
        appId: 'a',
        appSecret: 'b',
        onMessage: (m) => received.add(m.messageId),
        host: 'http://127.0.0.1:${server.port}',
      );
      addTearDown(conn.close);
      await conn.connect(() {});

      final first = await conn.pollOnce(chatId: 'oc_1', pageSize: 2);
      expect(first.map((m) => m.messageId),
          List.generate(98, (i) => 'om_${i + 1}'),
          reason: '50 页上限内收集 ct 1..100，应用消息过滤后派发 1..98');
      expect(roundStartTimes.first, '', reason: '首轮无水位');

      final second = await conn.pollOnce(chatId: 'oc_1', pageSize: 2);
      expect(roundStartTimes[1], '${base + 98}',
          reason: '命中上限后水位只反映已派发事实：被过滤的 ct 99/100 '
              '不推进（旧实现整体覆盖到 base+100）');
      // 下轮续拉剩余积压：新派发 101/102，已派发的不重复。
      expect(second.map((m) => m.messageId), ['om_101', 'om_102']);
      expect(received.toSet().length, received.length,
          reason: '全程无重复派发');
    });

    test('缺 create_time 已派发消息：借同批最小已知 ct 推进，窗口不冻结', () async {
      const base = 1700000000000;
      // om_1 无 create_time（用户文本，会被派发）；om_2..om_51 全为应用
      // 消息（过滤，含已知 ct）——水位唯一推进来源即"借同批最小已知 ct"。
      final backlog = <Map<String, dynamic>>[
        _feishuMsg(1),
        for (var i = 2; i <= 51; i++)
          _feishuMsg(i, ct: '${base + i}', senderType: 'app'),
      ];
      final (server, roundStartTimes) = await _startFeishuPagedMock(backlog);
      addTearDown(() async {
        await server.close(force: true);
      });
      final received = <String>[];
      final conn = FeishuConnector(
        appId: 'a',
        appSecret: 'b',
        onMessage: (m) => received.add(m.messageId),
        host: 'http://127.0.0.1:${server.port}',
      );
      addTearDown(conn.close);
      await conn.connect(() {});

      final first = await conn.pollOnce(chatId: 'oc_1', pageSize: 1);
      expect(first.map((m) => m.messageId), ['om_1'],
          reason: '仅无时间戳用户消息派发');
      final second = await conn.pollOnce(chatId: 'oc_1', pageSize: 1);
      expect(roundStartTimes[1], '${base + 2}',
          reason: '缺 create_time 的已派发消息按已派发事实借同批最小已知 '
              'ct（om_2）推进，start_time 越过原窗口而非冻结空转');
      expect(second, isEmpty, reason: '已派发消息不重复派发');
    });

    test('连续命中页数上限：第3轮请求前把 page_size 收敛到 5', () async {
      const base = 1700000000000;
      // 1200 条应用消息（过滤、不派发、不推进水位）——服务端恒有下一页，
      // 每轮都真实命中 50 页上限（page 50 时 has_more 仍为 true）。
      final backlog = <Map<String, dynamic>>[
        for (var i = 1; i <= 1200; i++)
          _feishuMsg(i, ct: '${base + i}', senderType: 'app'),
        _feishuMsg(1201, ct: '${base + 1201}'),
      ];
      final pageSizeLog = <String>[];
      final (server, _) = await _startFeishuPagedMock(
        backlog,
        pageSizeLog: pageSizeLog,
      );
      addTearDown(() async {
        await server.close(force: true);
      });
      final received = <String>[];
      final conn = FeishuConnector(
        appId: 'a',
        appSecret: 'b',
        onMessage: (m) => received.add(m.messageId),
        host: 'http://127.0.0.1:${server.port}',
      );
      addTearDown(conn.close);
      await conn.connect(() {});

      // 前两轮按调用方 pageSize=20 请求并各自命中上限（计数 1→2）。
      await conn.pollOnce(chatId: 'oc_1', pageSize: 20);
      await conn.pollOnce(chatId: 'oc_1', pageSize: 20);
      // 第三轮请求前即按连续命中计数收敛到 5（只收窄：20>5）。
      await conn.pollOnce(chatId: 'oc_1', pageSize: 20);

      expect(pageSizeLog, ['20', '20', '5'],
          reason: '连续 2 轮命中 50 页上限后，第 3 轮首页请求即带 page_size=5'
              '（旧实现只在收尾回写局部变量，下轮仍从 20 重新开始=空转不收敛）');
      expect(received, isEmpty, reason: '应用消息全程过滤，不误派发');
    });

    test('pageSize 本就不大于 5：连续命中上限也不放大页尺寸', () async {
      const base = 1700000000000;
      final backlog = <Map<String, dynamic>>[
        for (var i = 1; i <= 400; i++)
          _feishuMsg(i, ct: '${base + i}', senderType: 'app'),
      ];
      final pageSizeLog = <String>[];
      final (server, _) = await _startFeishuPagedMock(
        backlog,
        pageSizeLog: pageSizeLog,
      );
      addTearDown(() async {
        await server.close(force: true);
      });
      final conn = FeishuConnector(
        appId: 'a',
        appSecret: 'b',
        onMessage: (_) {},
        host: 'http://127.0.0.1:${server.port}',
      );
      addTearDown(conn.close);
      await conn.connect(() {});

      await conn.pollOnce(chatId: 'oc_1', pageSize: 2);
      await conn.pollOnce(chatId: 'oc_1', pageSize: 2);
      await conn.pollOnce(chatId: 'oc_1', pageSize: 2);

      expect(pageSizeLog, ['2', '2', '2'],
          reason: '收敛只收窄不放宽：pageSize=2 时不得被放大成 5');
    });
  });

  group('webhook intake 启动窗口 stop 冲突', () {
    test('bind 完成后复查 _stopping：冲突即关闭上抛且 running 为 false', () async {
      final intake = WebhookIntake(token: 't');
      addTearDown(() => intake.stop());
      final starting = intake.start(port: 0); // bind 在途
      await intake.stop(); // 同步置位 _stopping（此刻 _server 尚为 null）
      await expectLater(starting, throwsStateError,
          reason: 'bind 完成后复查到 stop 置位必须关闭新 server 并上抛');
      expect(intake.running, isFalse, reason: '关闭即停不得留监听');
      // 冲突清理后可正常重启。
      final port = await intake.start(port: 0);
      expect(port, greaterThan(0));
      expect(intake.running, isTrue);
      await intake.stop();
      expect(intake.running, isFalse);
    });
  });

  group('watch 模式回写与防抖加固', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('watch-hardening-');
    });

    tearDown(() async {
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    });

    test('回写失败：指纹回滚并留痕，同指令后续保存仍触发', () async {
      final triggers = <WatchAiTrigger>[];
      final svc = WatchModeService(
        rootPath: root.path,
        onTrigger: triggers.add,
        debounce: const Duration(milliseconds: 10),
      );
      addTearDown(svc.dispose);
      final f = File(p.join(root.path, 'a.dart'));
      await f.writeAsString('x = 1\n// AI! 修复循环\n');
      // 注入回写障碍：预置同名 tmp 目录 → tmp 落盘必抛（与 rename 异常
      // 同一 catch 作用域）。
      final tmpDir = Directory('${f.path}.aiwatch.tmp');
      await tmpDir.create();
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 1,
          reason: '回写失败不拦截本次触发（指令不丢失的既有派发语义）');
      expect(await f.readAsString(), 'x = 1\n// AI! 修复循环\n',
          reason: '回写失败文件内容不变');
      // 障碍清除后再次保存：指纹已回滚，同指令可再次触发（修复前被
      // _firedFingerprints 永久拦截）。
      await tmpDir.delete();
      svc.handleEventForTest(f.path);
      await svc.processPendingForTest();
      expect(triggers.length, 2, reason: '写失败回滚指纹，第二次保存仍触发');
      expect(await f.readAsString(), 'x = 1\n', reason: '重试成功后注释被移除');
    });

    test('持续灌事件：maxWait 内强制冲刷，不无限顺延', () async {
      final triggers = <WatchAiTrigger>[];
      final svc = WatchModeService(
        rootPath: root.path,
        onTrigger: triggers.add,
        debounce: const Duration(milliseconds: 400),
        maxWait: const Duration(milliseconds: 200),
      );
      addTearDown(svc.dispose);
      final f = File(p.join(root.path, 'b.dart'));
      await f.writeAsString('// AI! 高频任务\n');
      // 每 40ms 灌一次事件：纯防抖（400ms 反复重置）永不执行；
      // maxWait=200ms 硬截止到点必须冲刷。
      for (var i = 0; i < 25; i++) {
        svc.handleEventForTest(f.path);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        if (triggers.isNotEmpty) break;
      }
      expect(triggers, isNotEmpty, reason: '高频事件不得无限顺延，maxWait 内冲刷');
      expect(triggers.single.task, '高频任务');
      expect(await f.readAsString(), '', reason: '冲刷即正常走回写移除注释');
    });
  });

  group('钉钉 Stream dispose→start 自愈', () {
    test('dispose 后复用实例 start：自建 client 重建，endpoint 可重新申请',
        () async {
      final gatewayRequests = <int>[];
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((req) async {
        await utf8.decoder.bind(req).join();
        req.response.headers.contentType = ContentType.json;
        if (req.uri.path == '/v1/gateway/connections/open') {
          gatewayRequests.add(gatewayRequests.length + 1);
          // endpoint 指向未监听端口：WS 拨号失败走退避重连（每轮重新
          // 申请），本测试只关心 HTTP 申请本身可达。
          req.response.write(jsonEncode({
            'code': 0,
            'message': 'ok',
            'data': {'endpoint': 'ws://127.0.0.1:1', 'ticket': 'tk-f6'},
          }));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });
      addTearDown(() async {
        await server.close(force: true);
      });

      final client = DingTalkStreamClient(
        clientId: 'ck',
        clientSecret: 'cs',
        apiHost: 'http://127.0.0.1:${server.port}',
        onEvent: (_) {},
      );
      await client.start();
      await _waitFor(() => gatewayRequests.isNotEmpty,
          reason: '首次 start 应申请 endpoint');
      await client.dispose();
      expect(client.httpClosedForTest, isTrue, reason: 'dispose 关闭自建 client');
      await client.start();
      await _waitFor(() => gatewayRequests.length >= 2,
          reason: 'dispose→start 必须重建自建 client：endpoint 重新申请可达'
              '（修复前 client 已关闭，申请永久抛错失联）');
      await client.dispose();
    });
  });

  group('命令帮助与死代码清理锁', () {
    test('/help 帮助文本列出 /running（已实现命令不得漏列）', () {
      expect(RemoteCommands.isKnown('/running'), isTrue);
      expect(RemoteCommands.helpText(), contains('/running'));
    });

    test('emitBye 与 exitCodeCompleter 死代码零残留', () {
      final events = File(
        'lib/ai/mobile_bridge/mobile_bridge_events.dart',
      ).readAsStringSync();
      expect(events.contains('emitBye'), isFalse,
          reason: 'emitBye 全库零调用已删除（bye 帧由 server 直接构造下发）');
      final tunnel = File(
        'lib/ai/mobile_bridge/mobile_tunnel.dart',
      ).readAsStringSync();
      expect(tunnel.contains('exitCodeCompleter'), isFalse,
          reason: 'exitCodeCompleter 生产代码只写不读已删除（早退失效走 onLost）');
    });
  });
}
