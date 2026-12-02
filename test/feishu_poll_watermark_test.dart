// A4-1 / A4-7 / A4-10（飞书侧）回归：
// - A4-1 轮询消息双重处理：pollOnce 内部已逐条经 onMessage 派发（面板
//   构造连接器时 onInbound→_processInbound），面板 _pollTick 又对返回
//   列表逐条再派发 → 同一条消息跑两次 Agent 回合。本测试锁 pollOnce
//   「返回列表与 onMessage 各派发一次」的对外行为（去重后不双跑）；
//   面板侧不重复派发的口径以源码断言锁定。
// - A4-7 轮询水位持久化：loadWatermark 注入后首轮恢复水位只拉增量；
//   水位推进后 persistWatermark 异步保存；新进程（新连接器实例）不再
//   重放上一进程已执行消息。
// - A4-10 一次性 POST 不排空迟到响应：超时后底层 future 的错误须被
//   后续消费吸收（吞错），不再炸成未处理异步异常泄漏 keep-alive 连接。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/feishu_connector.dart';

Map<String, dynamic> _feishuMsg(int i) => {
      'message_id': 'om_$i',
      'msg_type': 'text',
      'create_time': '${1700000000000 + i}',
      'sender': {'id': 'ou_u', 'sender_type': 'user'},
      'body': {'content': jsonEncode({'text': 'msg $i'})},
    };

void main() {
  test('A4-7 水位持久化：首轮恢复水位只拉增量；推进后异步保存', () async {
    final all = [_feishuMsg(1), _feishuMsg(2), _feishuMsg(3)];
    final queries = <Map<String, String>>[];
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
      } else if (req.uri.path == '/open-apis/im/v1/messages') {
        queries.add(req.uri.queryParameters);
        final start =
            int.tryParse(req.uri.queryParameters['start_time'] ?? '') ?? -1;
        // 官方 (start_time, end_time] 左开右闭口径。
        final items = all
            .where((m) => int.parse('${m['create_time']}') > start)
            .toList();
        req.response.write(jsonEncode({
          'code': 0,
          'data': {'items': items, 'has_more': false, 'page_token': ''},
        }));
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    addTearDown(() async {
      await server.close(force: true);
    });

    final savedWatermarks = <int>[];
    final received = <String>[];
    final conn = FeishuConnector(
      appId: 'a',
      appSecret: 'b',
      onMessage: (m) => received.add(m.text),
      host: 'http://127.0.0.1:${server.port}',
      // A4-7：注入持久化回调（面板经 SharedPreferences 实现同口径）。
      loadWatermark: () async => 1700000000002,
      persistWatermark: (ms) async => savedWatermarks.add(ms),
    );
    addTearDown(conn.close);
    await conn.connect(() {});

    // 首轮：恢复水位 1700000000002 → 只重拉 om_3，om_1/om_2 不重放。
    final first = await conn.pollOnce(chatId: 'oc_1');
    expect(queries.first['start_time'], '1700000000002',
        reason: 'A4-7：首轮必须以持久化水位作 start_time');
    expect(first.map((m) => m.messageId), ['om_3'],
        reason: 'A4-7：上一进程已执行消息不重放');
    expect(received, ['msg 3']);
    // 水位推进到 om_3 → persistWatermark 异步保存。
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(savedWatermarks, [1700000000003],
        reason: 'A4-7：水位推进后异步持久化');
  });

  test('A4-7 未注入持久化回调时行为不变（构造默认 null 不破坏）', () async {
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
      } else if (req.uri.path == '/open-apis/im/v1/messages') {
        req.response.write(jsonEncode({
          'code': 0,
          'data': {
            'items': [_feishuMsg(1)],
            'has_more': false,
            'page_token': '',
          },
        }));
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    addTearDown(() async {
      await server.close(force: true);
    });
    final received = <String>[];
    final conn = FeishuConnector(
      appId: 'a',
      appSecret: 'b',
      onMessage: (m) => received.add(m.text),
      host: 'http://127.0.0.1:${server.port}',
    );
    addTearDown(conn.close);
    await conn.connect(() {});
    final out = await conn.pollOnce(chatId: 'oc_1');
    expect(out, hasLength(1), reason: 'A4-7：缺省构造行为不变');
    expect(received, ['msg 1']);
  });

  test('A4-1 pollOnce 派发一次：返回列表与 onMessage 同批且不双跑', () async {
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
      } else if (req.uri.path == '/open-apis/im/v1/messages') {
        req.response.write(jsonEncode({
          'code': 0,
          'data': {
            'items': [_feishuMsg(1), _feishuMsg(2)],
            'has_more': false,
            'page_token': '',
          },
        }));
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    addTearDown(() async {
      await server.close(force: true);
    });

    var onMessageCalls = 0;
    final conn = FeishuConnector(
      appId: 'a',
      appSecret: 'b',
      onMessage: (_) => onMessageCalls++,
      host: 'http://127.0.0.1:${server.port}',
    );
    addTearDown(conn.close);
    await conn.connect(() {});
    final out = await conn.pollOnce(chatId: 'oc_1');
    expect(out, hasLength(2));
    // pollOnce 内部逐条 onMessage 派发（面板 onInbound→_processInbound
    // 即经此路径）；面板 _pollTick 若再对返回列表派发即双跑 Agent 回合
    //（A4-1 缺陷）。锁「派发次数 == 消息数」。
    expect(onMessageCalls, 2, reason: 'A4-1：每条消息只经 onMessage 派发一次');

    // 源码口径：面板 _pollTick 不再对 pollOnce 返回列表逐条派发。
    final panel =
        File('lib/ui/ide_shell_panels_remote_body_connection.dart')
            .readAsStringSync();
    final tickIdx = panel.indexOf('Future<void> _pollTick() async {');
    expect(tickIdx, greaterThanOrEqualTo(0));
    final tickEnd = panel.indexOf('Future<void> _startPolling', tickIdx);
    final tickBody = panel.substring(
        tickIdx, tickEnd == -1 ? panel.length : tickEnd);
    expect(tickBody.contains('_processInbound'), isFalse,
        reason: 'A4-1：pollOnce 已经 onMessage 派发，面板循环不得再派发'
            '（同一条消息此前跑两次 Agent 回合）');
  });

  test('A4-10 一次性 POST 超时排空：四处统一挂 E4 后续消费（源码口径）',
      () {
    // 超时常量 15s 硬编码（无测试钩子），行为级复现需等满超时——按本仓
    // 既有「源码口径」模式断言：四处超时分支都持有底层 future 并挂
    // 排空后续消费（吞错），不再「超时即弃、底层悬挂」。
    final ding = File('lib/ai/dingtalk_connector.dart').readAsStringSync();
    final feishu = File('lib/ai/feishu_connector.dart').readAsStringSync();
    // 钉钉四处（endpoint 申请/换 token/REST 发送/webhook 分片发送，后者
    // 为 D59 新增）统一走 _drainLateResponse。
    expect('A4-10'.allMatches(ding).length, 4,
        reason: '钉钉 4 处调用点 + 1 处 helper 定义注释');
    expect(ding.contains('void _drainLateResponse('), isTrue);
    expect('_drainLateResponse(respFuture)'.allMatches(ding).length, 4,
        reason: 'endpoint 申请/换 token/REST 发送/webhook 四处统一排空');
    // 飞书：换 token 一处内联排空（原有）+ D59 后 _create/_reply 两处
    // 走统一 helper _drainLateFeishuResponse。
    expect('A4-10'.allMatches(feishu).length, 1);
    expect(feishu.contains('await respFuture.timeout(const Duration(seconds: 5));'),
        isTrue,
        reason: '飞书换 token 超时后对原 future 有限等待续读（吞错排空）');
    expect(feishu.contains('_drainLateFeishuResponse(postFuture)'),
        isTrue,
        reason: 'D59：飞书发送/回复超时后持原 future 排干');
  });
}
