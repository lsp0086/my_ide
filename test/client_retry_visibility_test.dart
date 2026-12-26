import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/ai/provider_config.dart';

AiProviderConfig _provider() => AiProviderConfig(
  id: 'retry-visibility',
  name: 'RetryVisibility',
  baseUrl: 'http://127.0.0.1',
  fullUrl: true,
);

AiModelOption _model() => AiModelOption(id: 'm', contextLength: 32000);

http.StreamedResponse _resp(int status, {Map<String, String> headers = const {}}) =>
    http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode('data: [DONE]\n\n')),
      status,
      headers: headers,
    );

void main() {
  group('请求层重试可见性（429/5xx 退避不再静默）', () {
    test('两次 503 后成功：回调收到 1、2、0，请求共 3 次', () async {
      var calls = 0;
      final seen = <int>[];
      final client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          calls++;
          return calls <= 2 ? _resp(503) : _resp(200);
        }),
        maxRetries: 3,
      )..delayFn = (d) async {};
      addTearDown(client.dispose);
      client.onRetryAttempt = (sessionId, attempt) {
        expect(sessionId, 's1', reason: '回调必须带会话 id，不能只回全局计数');
        seen.add(attempt);
      };

      await client
          .streamChat(
            provider: _provider(),
            model: _model(),
            messages: const [
              {'role': 'user', 'content': 'hi'},
            ],
            sessionId: 's1',
          )
          .drain<void>();

      expect(calls, 3);
      expect(
        seen,
        [1, 2, 0],
        reason: '每次重试前报第 N 次，拿到 2xx 报 0 清标记（进度行不能一直挂重试）',
      );
    });

    test('401 不重试：只收到 0（没有伪造的第 N 次）', () async {
      var calls = 0;
      final seen = <int>[];
      final client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          calls++;
          return _resp(401);
        }),
        maxRetries: 3,
      )..delayFn = (d) async {};
      addTearDown(client.dispose);
      client.onRetryAttempt = (sessionId, attempt) => seen.add(attempt);

      await expectLater(
        client
            .streamChat(
              provider: _provider(),
              model: _model(),
              messages: const [
                {'role': 'user', 'content': 'hi'},
              ],
              sessionId: 's1',
            )
            .drain<void>(),
        throwsA(isA<AgentHttpException>()),
      );

      expect(calls, 1, reason: '401 重试无意义，直接抛');
      expect(seen, [0]);
    });

    test('退避等待可被 abort 唤醒：Retry-After 30s 不白等', () async {
      var calls = 0;
      final client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          calls++;
          return _resp(429, headers: {'Retry-After': '30'});
        }),
        maxRetries: 3,
      );
      addTearDown(client.dispose);
      // 模拟真实 30s 退避：永不自己结束，只有 abort 能唤醒。
      client.delayFn = (d) => Completer<void>().future;

      final run = client
          .streamChat(
            provider: _provider(),
            model: _model(),
            messages: const [
              {'role': 'user', 'content': 'hi'},
            ],
            sessionId: 's2',
          )
          .drain<void>();
      final started = DateTime.now();
      // 让请求先走到退避点，再点停止。
      await Future<void>.delayed(const Duration(milliseconds: 80));
      client.abort(sessionId: 's2');

      await expectLater(run, throwsA(isA<RequestAbortedException>()));
      final elapsed = DateTime.now().difference(started);
      expect(
        elapsed.inMilliseconds,
        lessThan(2000),
        reason: 'abort 必须叫醒退避等待，不能等满 Retry-After 的 30s',
      );
      expect(calls, 1, reason: '取消后不再发下一次请求');
    });

    test('runner 把 client 回调落进同一个重试桶（进度行数据源）', () {
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps);
      addTearDown(() {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });

      runner.handleClientRetryAttempt('s9', 2);
      expect(runner.streamRetryAttemptOf('s9'), 2);
      runner.handleClientRetryAttempt('s9', 3);
      expect(runner.streamRetryAttemptOf('s9'), 3);
      runner.handleClientRetryAttempt('s9', 0);
      expect(
        runner.streamRetryAttemptOf('s9'),
        0,
        reason: '2xx/放弃后必须清标记，进度行不能一直挂「第 N 次重试」',
      );
      // 其它会话不受影响（分桶语义）。
      runner.handleClientRetryAttempt('s10', 1);
      expect(runner.streamRetryAttemptOf('s9'), 0);
      expect(runner.streamRetryAttemptOf('s10'), 1);
    });

    test('runner 已 dispose 后迟到的回调不抛（退出期在途请求）', () {
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps);
      addTearDown(() {
        cps.dispose();
        chats.dispose();
      });
      runner.dispose();
      expect(
        () => runner.handleClientRetryAttempt('sx', 3),
        returnsNormally,
        reason: '退出时 client 在途退避可能晚到，不得打到已释放的 ChangeNotifier 炸日志',
      );
      expect(
        () => runner.handleClientRetryAttempt('sx', 0),
        returnsNormally,
      );
    });

    test('全局 abort 同样唤醒退避等待者', () async {
      final client = AgentClient(
        httpClient: MockClient.streaming(
          (request, bodyStream) async => _resp(429),
        ),
        maxRetries: 3,
      );
      addTearDown(client.dispose);
      client.delayFn = (d) => Completer<void>().future;

      final run = client
          .streamChat(
            provider: _provider(),
            model: _model(),
            messages: const [
              {'role': 'user', 'content': 'hi'},
            ],
            sessionId: 's3',
          )
          .drain<void>();
      final started = DateTime.now();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      client.abort();

      await expectLater(run, throwsA(isA<RequestAbortedException>()));
      expect(DateTime.now().difference(started).inMilliseconds, lessThan(2000));
    });
  });
}
