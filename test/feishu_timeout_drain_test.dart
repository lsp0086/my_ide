// 飞书一次性 GET/POST 超时排干回归（D59/E4）：
// - pollOnce 分页 GET、长连接 endpoint 申请 POST 超时后，底层 future 仍
//   无人消费即悬挂 keep-alive 连接（连接池泄漏）。修复后统一挂后续排干
//   （吞错，与钉钉 _drainLateResponse / 飞书发送面同款口径）。
// 复现方式：15s 超时常量硬编码，用 fake_async 虚拟时钟跨过超时边界；
// 排干与否以「虚拟时钟上仍持有一个等待底层响应的上限定时器 + 迟到
// 响应到达后排干即撤」为行为判据（迟到响应不得二次入账）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:my_ide/ai/feishu_connector.dart';
import 'package:my_ide/ai/feishu_ws_client.dart';
import 'package:my_ide/ai/remote_channel.dart';

/// 假 http client：token 申请即时应答；list 分页 GET 挂起直到测试放行，
/// 之后完成控制器里那个"迟到响应"。
class _LateGetHttp implements http.Client {
  _LateGetHttp(this.lateGet);

  final Completer<http.Response> lateGet;
  int gets = 0;

  @override
  Future<http.Response> get(
    Uri url, {
    Map<String, String>? headers,
  }) {
    gets++;
    return lateGet.future;
  }

  @override
  Future<http.Response> post(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
  }) async =>
      http.Response(
        jsonEncode({
          'code': 0,
          'tenant_access_token': 'tk-1',
          'expire': 7200,
        }),
        200,
        headers: const {'content-type': 'application/json'},
      );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('测试桩未实现：${invocation.memberName}');
}

/// 假 http client：endpoint 申请 POST 挂起直到测试放行迟到响应。
class _LatePostHttp implements http.Client {
  _LatePostHttp(this.latePost);

  final Completer<http.Response> latePost;
  int posts = 0;

  @override
  Future<http.Response> post(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
  }) {
    posts++;
    return latePost.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('测试桩未实现：${invocation.memberName}');
}

void main() {
  test('pollOnce 分页 GET 超时：迟到响应被排干（连接不悬挂）', () async {
    final lateGet = Completer<http.Response>();
    final fake = _LateGetHttp(lateGet);
    final received = <RemoteInbound>[];
    final conn = FeishuConnector(
      appId: 'a',
      appSecret: 'b',
      onMessage: received.add,
      host: 'http://127.0.0.1:0',
      httpClient: fake,
    );
    addTearDown(conn.close);
    // 先在真实时钟建连（token 缓存起来，fakeAsync 内不再发 token 请求）。
    await conn.connect(() {});

    Object? pollError;
    fakeAsync((async) {
      unawaited(
        conn.pollOnce(chatId: 'oc_1').then(
          (_) {},
          onError: (Object e, StackTrace s) => pollError = e,
        ),
      );
      // 跨过 15s 超时边界：轮询须按 TimeoutException 上抛（收集阶段异常
      // 回滚 _seen，下轮重拉不丢消息——见 feishu_connector_poll_test）。
      async.elapse(const Duration(seconds: 16));
      async.flushMicrotasks();
      expect(pollError, isA<TimeoutException>(),
          reason: 'D59：分页 GET 15s 超时仍须上抛，未吞成静默成功');
      expect(fake.gets, 1, reason: '超时边界内只发出一次分页请求');

      // 排干后续消费仍持底层 future：虚拟时钟上留有一个等待上限定时器
      //（旧实现超时后即弃，底层响应无人认领、连接悬挂）。
      expect(async.pendingTimers, isNotEmpty,
          reason: 'D59：超时后必须挂后续排干，等待底层迟到响应');

      // 迟到响应到达：被排干消费，不得二次入账派发。
      lateGet.complete(
        http.Response(
          jsonEncode({
            'code': 0,
            'data': {'items': [], 'has_more': false, 'page_token': ''},
          }),
          200,
          headers: const {'content-type': 'application/json'},
        ),
      );
      async.flushMicrotasks();
      // 排干一路自行走完（迟到响应被读到完成，无二次派发/补发请求）。
      async.elapse(const Duration(seconds: 31));
      expect(received, isEmpty, reason: '超时轮空转，不得从迟到响应补派发');
      expect(fake.gets, 1, reason: '超时后不自动补发请求，等下一轮轮询');
    });
  });

  test('长连接 endpoint 申请 POST 超时：迟到响应被排干（连接不悬挂）',
      () async {
    final latePost = Completer<http.Response>();
    final fake = _LatePostHttp(latePost);
    final states = <FeishuWsState>[];
    final client = FeishuWsClient(
      appId: 'a',
      appSecret: 'b',
      onEvent: (_) {},
      onState: (state, detail) => states.add(state),
      host: 'http://127.0.0.1:0',
      httpClient: fake,
    );
    addTearDown(client.dispose);

    fakeAsync((async) {
      unawaited(client.start());
      // 跨过 15s 超时边界（重连退避 2s，未到首次重试点）。
      async.elapse(const Duration(seconds: 16));
      async.flushMicrotasks();
      expect(fake.posts, 1, reason: '超时边界内只申请一次 endpoint');
      expect(states, contains(FeishuWsState.error),
          reason: 'endpoint 申请 15s 超时须以 error 态上报，退避重连');
      // 排干后续消费仍持底层 future（与 pollOnce 同款判据）。
      expect(async.pendingTimers, isNotEmpty,
          reason: 'D59：endpoint 申请超时后同样必须挂后续排干');

      // 迟到响应到达后排干消费，不会用来建连（超时即失败）——申请次数
      // 停在超时边界内那一次。
      latePost.complete(
        http.Response(
          jsonEncode({
            'code': 0,
            'data': {'URL': 'ws://127.0.0.1:1/x', 'ClientConfig': {}},
          }),
          200,
          headers: const {'content-type': 'application/json'},
        ),
      );
      async.flushMicrotasks();
      async.elapse(Duration.zero);
      expect(fake.posts, 1,
          reason: '迟到 endpoint 被排干丢弃，不会用来建连（超时即失败）');
    });
  });

  test('源码口径：轮询 GET 与 endpoint POST 均持 future 挂排干', () {
    // 15s 超时常量硬编码，行为级复现已由上面两条覆盖；此处按本仓既有
    // 「源码口径」模式锁两处调用点确实持有底层 future 并交给排干 helper。
    final feishu = File('lib/ai/feishu_connector.dart').readAsStringSync();
    final ws = File('lib/ai/feishu_ws_client.dart').readAsStringSync();
    expect(
      feishu.contains('final getFuture = _http.get(uri, headers: _auth(token))'),
      isTrue,
      reason: 'D59：pollOnce 分页 GET 必须先持 future 再 await 超时',
    );
    expect(
      feishu.contains('unawaited(_drainLateFeishuResponse(getFuture))'),
      isTrue,
      reason: 'D59：轮询 GET 超时后挂排干后续消费（与发送面同款）',
    );
    expect(
      ws.contains('final postFuture = _http.post('),
      isTrue,
      reason: 'D59：endpoint 申请 POST 必须先持 future',
    );
    expect(
      ws.contains('unawaited(_drainLateWsResponse(postFuture))'),
      isTrue,
      reason: 'D59：endpoint 申请超时后挂排干后续消费',
    );
  });
}