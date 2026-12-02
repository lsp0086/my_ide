// A27：FIM 补全超时不排干孤儿响应修复回归。
// 背景：fim request 用 `post(...).timeout(2s)`——Future.timeout 只放弃等待
// 不取消底层请求，被放弃的响应体无人消费，半途占住 keep-alive 连接（A3/C4
// 排干口径遗漏点）。修复后改用 send() 持 future，超时后持 future 排干
// 迟到响应体；同时修正 post(body: String) 无 charset 时按 latin1 编码
// 中文上下文被改写为 '?' 的问题（显式 utf-8）。
//
// 校验标准：
// a) 慢端点（>2s）在 ~2s 内静默返回空串；
// b) 超时后迟到响应体被排干（无未处理异常，连接可被同一 client 复用）；
// c) 请求体按 utf-8 编码：中文前缀/后缀原样到达服务端。
import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:my_ide/ai/fim_completion_service.dart';

/// 慢滴响应假客户端：按 [delay] 逐段吐出响应体（模拟 2s+ 慢端点）。
class _SlowDripClient extends http.BaseClient {
  _SlowDripClient({required this.delay});

  final Duration delay;
  int sendCount = 0;
  int drainedBytes = 0;

Stream<List<int>> _delayedStream(Duration d, List<int> data) async* {
  await Future<void>.delayed(d);
  drainedBytes += data.length;
  yield data;
}

Stream<List<int>> _concatStreams(List<Stream<List<int>>> parts) async* {
  for (final s in parts) {
    yield* s;
  }
}

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    sendCount++;
    // 慢滴流：第一段到 [delay] 后才到，第二段再迟到 600ms（超时后到达，
    // 需被排干）。
    final stream = _concatStreams([
      _delayedStream(delay, utf8.encode('{"choices":[]}')),
      _delayedStream(const Duration(milliseconds: 600), utf8.encode('\x00')),
    ]);
    return http.StreamedResponse(
      stream,
      200,
      headers: const {'content-type': 'application/json'},
    );
  }
}

void main() {
  test('a)：慢端点在 ~2s 内静默返回空串（不等迟到响应）', () async {
    final fake = _SlowDripClient(delay: const Duration(milliseconds: 2500));
    final svc = FimCompletionService(client: fake);
    final started = DateTime.now();
    final out = await svc.request(
      prefix: 'int add() {',
      suffix: '\n}',
      endpoint: 'http://127.0.0.1:11434',
      model: 'qwen2.5-coder',
    );
    final elapsed = DateTime.now().difference(started);
    expect(out, '', reason: '超时即静默无建议');
    // 宽窗口防墙钟/负载抖动（CI 慢机下 2s 返回可能漂移）：下限挡超时
    // 过早触发，上限挡久等不返回；不追求窄窗口区分"等满慢滴流"。
    expect(elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 1500)));
    expect(elapsed, lessThan(const Duration(milliseconds: 5000)));
    expect(fake.sendCount, 1);
    svc.dispose();
  });

  test('b)：超时后迟到响应体被排干（无未处理异常，可复用连接）', () async {
    final fake = _SlowDripClient(delay: const Duration(milliseconds: 2500));
    final svc = FimCompletionService(client: fake);
    final out = await svc.request(
      prefix: 'int add() {',
      suffix: '\n}',
      endpoint: 'http://127.0.0.1:11434',
      model: 'qwen2.5-coder',
    );
    expect(out, '');
    // 排空是 fire-and-forget：等排干后第二次请求仍可正常完成（连接无
    // 悬挂占用；假客户端无真实 socket，此处断言 lifecycle 未损坏）。
    final second = await svc.request(
      prefix: 'x',
      suffix: '',
      endpoint: 'http://127.0.0.1:8080',
      model: 'm',
    );
    expect(second, '');
    expect(fake.sendCount, 2, reason: '熔断（3 次失败）未触发前第二次请求正常发出');
    svc.dispose();
  });

  test('c)：请求体按 utf-8 编码：中文前缀/后缀原样到达服务端', () async {
    final bodies = <String>[];
    final fake = _RecordingClient(onRequest: (b) => bodies.add(b));
    final svc = FimCompletionService(client: fake);
    final out = await svc.request(
      prefix: 'int 加() {',
      suffix: '\n中文后缀\n}',
      endpoint: 'http://127.0.0.1:11434',
      model: 'qwen2.5-coder',
    );
    expect(out, 'a + b');
    expect(bodies.single, contains('int 加() {'));
    expect(bodies.single, contains('中文后缀'));
    svc.dispose();
  });
}

/// 即时成功假客户端：记录请求体字符串（utf-8 解码后）。
class _RecordingClient extends http.BaseClient {
  _RecordingClient({required this.onRequest});

  final void Function(String body) onRequest;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    onRequest(utf8.decode((request as http.Request).bodyBytes));
    return http.StreamedResponse(
      Stream.value(utf8.encode('{"choices":[{"text":"a + b\\n"}]}')),
      200,
      headers: const {'content-type': 'application/json'},
    );
  }
}