import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/context_compactor.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/stream_budget.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() =>
    AiModelOption(id: 'test-model', contextLength: 16000);

ChatMessage _msg(String id, String text) =>
    ChatMessage(id: id, role: 'user', text: text);

http.StreamedResponse _resp(
  int status, {
  Map<String, String> headers = const {},
  String body = 'data: [DONE]\n\n',
}) =>
    http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(body)),
      status,
      headers: headers,
    );

/// A29：流式字节桩（MockClient.streaming 需要）。
Stream<List<int>> _byteStream(String body) => Stream.value(utf8.encode(body));

/// A4：短预算——错误体静默判定 300ms，免 15s 真实等待。
class _ShortBudgetClient extends AgentClient {
  _ShortBudgetClient({required super.httpClient, super.maxRetries});

  @override
  StreamBudget createStreamBudget() =>
      StreamBudget(connectTimeout: const Duration(milliseconds: 300));
}

/// A3：1s 总 deadline——abort 驱动收尾（约百毫秒）与 deadline 驱动收尾
///（约 1s）拉开量级，竞态断言不因调度抖动误判。
class _SlowDeadlineClient extends AgentClient {
  _SlowDeadlineClient({required super.httpClient, super.maxRetries});

  @override
  StreamBudget createStreamBudget() =>
      StreamBudget(connectTimeout: const Duration(seconds: 1));
}

/// A2：摘要流桩——先产出一段摘要文本，随后等 abort 注入一条后继事件
///（模拟 IOClient abortable 在真实取消路径向在途流注错的语义），验证
/// 摘要循环在中断后立刻停读，不再消费中断后的事件。
class _CancelAwareSummaryClient extends AgentClient {
  _CancelAwareSummaryClient();

  final List<String> consumed = [];

  @override
  Stream<AgentStreamEvent> streamChatWithTools({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String? previousResponseId,
    String sessionId = '',
  }) async* {
    // tools==null 即摘要调用（与生产 _summarize 口径一致）。
    if (tools != null) {
      yield AgentStreamEvent(content: '收到');
      yield AgentStreamEvent(done: true);
      return;
    }
    consumed.add('first');
    yield AgentStreamEvent(content: '【摘要】部分一');
    // 等取消到达（最长 5s 防测试挂死）。
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!isAborted(sessionId)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (DateTime.now().isAfter(deadline)) break;
    }
    // 中断后仍产出事件：修复前该事件会被照常消费进摘要（白烧 token）。
    consumed.add('after-abort');
    yield AgentStreamEvent(content: '【摘要】中断后不应被消费');
    // 只有消费者真正请求下一条事件（即中断后事件被消费）才会执行到这里。
    consumed.add('after-abort-consumed');
    yield AgentStreamEvent(done: true);
  }
}

void main() {
  group('R1-A1 Retry-After 头大小写不敏感', () {
    test('混合大小写 Retry-After 同样命中精确退避', () async {
      final delays = <Duration>[];
      var calls = 0;
      final client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          calls++;
          return calls == 1
              ? _resp(429, headers: {'Retry-After': '7'})
              : _resp(200);
        }),
        maxRetries: 3,
      )..delayFn = (d) async {
          delays.add(d);
        };
      addTearDown(client.dispose);

      await client
          .streamChat(
            provider: _provider(),
            model: _model(),
            messages: const [
              {'role': 'user', 'content': 'hi'},
            ],
          )
          .drain<void>();

      expect(calls, 2);
      expect(delays, [const Duration(seconds: 7)],
          reason: '服务端 Retry-After（原样拼写）必须命中精确退避');
    });
  });

  group('R1-A4 错误体静默超时不顶掉状态码', () {
    test('429 错误体半路停滞：返回部分文本并保留 Retry-After 分类退避', () async {
      final delays = <Duration>[];
      var calls = 0;
      late StreamController<List<int>> stalled;
      final client = _ShortBudgetClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          calls++;
          if (calls == 1) {
            stalled = StreamController<List<int>>();
            stalled.add(utf8.encode('data: {"error":"rate limited slow"}'));
            // 不 close：错误体发一半后上游停滞（慢滴/挂起）。
            return http.StreamedResponse(
              stalled.stream,
              429,
              headers: {'retry-after': '2'},
            );
          }
          return _resp(200);
        }),
        maxRetries: 3,
      )..delayFn = (d) async {
          delays.add(d);
        };
      addTearDown(client.dispose);
      addTearDown(() async {
        try {
          await stalled.close();
        } catch (_) {}
      });

      await client
          .streamChat(
            provider: _provider(),
            model: _model(),
            messages: const [
              {'role': 'user', 'content': 'hi'},
            ],
          )
          .drain<void>();

      expect(calls, 2, reason: '静默超时按流结束处理，重试继续');
      expect(delays, [const Duration(seconds: 2)],
          reason: '退避分类必须保留 429+Retry-After 语义（不被超时异常顶掉）');
    });

    test('错误体完全停滞：300ms 静默即收尾不挂满 connectTimeout 之外', () async {
      late StreamController<List<int>> stalled;
      final client = _ShortBudgetClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          stalled = StreamController<List<int>>();
          stalled.add(utf8.encode('data: {"error":"hang"}'));
          return http.StreamedResponse(stalled.stream, 429);
        }),
        maxRetries: 0,
      );
      addTearDown(client.dispose);
      addTearDown(() async {
        try {
          await stalled.close();
        } catch (_) {}
      });

      final sw = Stopwatch()..start();
      Object? caught;
      try {
        await client
            .streamChat(
              provider: _provider(),
              model: _model(),
              messages: const [
                {'role': 'user', 'content': 'hi'},
              ],
            )
            .drain<void>();
      } catch (e) {
        caught = e;
      }
      sw.stop();
      expect(caught, isNotNull, reason: '429 无重试额度最终必须抛错');
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)),
          reason: '错误体静默 300ms 即收尾，不得挂死');
      expect('$caught', contains('HTTP 429'), reason: '状态码必须保留在错误信息中');
    });
  });

  group('R1-A2 压缩摘要取消感知', () {
    test('会话中断后摘要立即停读：不再消费中断后事件', () async {
      final client = _CancelAwareSummaryClient();
      addTearDown(client.dispose);
      final compactor = ContextCompactor(client: client);
      final history = [
        for (var i = 1; i <= 10; i++) _msg('u$i', '需求$i ' * 1500),
        for (var i = 1; i <= 10; i++) _msg('a$i', '完成$i ' * 1500),
      ];

      final fut = compactor.compact(
        history: history,
        provider: _provider(),
        model: _model(),
        sessionId: 's-a2',
      );
      // 等摘要流产出首段（循环已进入）。
      await Future<void>.delayed(const Duration(milliseconds: 80));
      client.abort(sessionId: 's-a2');

      await expectLater(fut, throwsA(isA<StateError>()),
          reason: '中断后摘要必须快速失败，不把半截摘要当成功');
      // 给异步流一点时间走到"中断后事件"分支。
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(client.consumed.contains('after-abort-consumed'), isFalse,
          reason: '中断后的事件不得再被消费（stop-read 语义生效）');
    });
  });

  group('A3 错误体总时限与 abort 感知', () {
    // 慢滴错误体：每 25ms 一 chunk、永不结束——缺陷形态下 idle 计时器
    // 每收 chunk 即重置（永不触发），且无总时限、不感知 abort。
    Stream<List<int>> slowDrip() async* {
      while (true) {
        yield utf8.encode('{"error":"slow drip"}');
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }

    test('慢滴错误体按固定总 deadline 收尾：不因 chunk 到达重置而永久挂起',
        () async {
      final client = _ShortBudgetClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          return http.StreamedResponse(slowDrip(), 429);
        }),
        maxRetries: 0,
      );
      addTearDown(client.dispose);

      final sw = Stopwatch()..start();
      Object? caught;
      try {
        await client
            .streamChat(
              provider: _provider(),
              model: _model(),
              messages: const [
                {'role': 'user', 'content': 'hi'},
              ],
            )
            .drain<void>();
      } catch (e) {
        caught = e;
      }
      sw.stop();
      expect(caught, isNotNull, reason: 'A3：429 无重试额度最终必须抛错');
      expect('$caught', contains('HTTP 429'),
          reason: 'A3：错误体按部分文本收尾，状态码分类保留');
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)),
          reason: 'A3：总 deadline（300ms）到期即收尾，慢滴不得永久挂起');
    });

    test('慢滴错误体中途 abort：早于总 deadline 提前收尾并落中断语义', () async {
      final client = _SlowDeadlineClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          return http.StreamedResponse(slowDrip(), 429);
        }),
        maxRetries: 3,
      );
      addTearDown(client.dispose);

      final sw = Stopwatch()..start();
      final fut = client
          .streamChat(
            provider: _provider(),
            model: _model(),
            messages: const [
              {'role': 'user', 'content': 'hi'},
            ],
          )
          .drain<void>();
      // 消费约 4 个 chunk 后用户取消（abort 只置标记不关连接）。
      await Future<void>.delayed(const Duration(milliseconds: 100));
      client.abort();
      Object? caught;
      try {
        await fut;
      } catch (e) {
        caught = e;
      }
      sw.stop();
      expect(caught, isNotNull, reason: 'A3：取消后必须以错误收尾，不得永久挂起');
      expect('$caught', contains('中断'),
          reason: 'A3：abort 后错误体读取立即收尾并保留中断语义');
      expect(sw.elapsed, lessThan(const Duration(milliseconds: 800)),
          reason: 'A3：abort 在固定总 deadline（1s）前提前收尾');
    });
  });

  group('A2 abort 断开在途流', () {
    test('服务端静默时 abort：取消后秒级收尾，不挂满 idle 超时', () async {
      // 复现：abort 只置标记不关连接——服务端静默（无事件产出）时流解析
      // 挂满 idle 超时（45s）才退出。现 abort 经在途门断开本会话连接，
      // 取消后百毫秒级收尾。
      late StreamController<List<int>> silent;
      final client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          silent = StreamController<List<int>>();
          // 先产出一块让下游进入 await for，随后彻底静默（不 close）。
          silent.add(utf8.encode(
            'data: {"choices":[{"delta":{"content":"首块"}}]}\n\n',
          ));
          return http.StreamedResponse(silent.stream, 200);
        }),
      );
      addTearDown(client.dispose);
      addTearDown(() async {
        try {
          await silent.close();
        } catch (_) {}
      });

      final sw = Stopwatch()..start();
      final fut = client
          .streamChatWithTools(
            provider: _provider(),
            model: _model(),
            messages: const [
              {'role': 'user', 'content': 'hi'},
            ],
            sessionId: 'sess-a2-silent',
          )
          .drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      client.abort(sessionId: 'sess-a2-silent');
      await fut.timeout(const Duration(seconds: 5),
          onTimeout: () => throw StateError('取消后流未收尾（挂满 idle）'));
      sw.stop();
      expect(sw.elapsed, lessThan(const Duration(seconds: 3)),
          reason: 'A2：abort 后在途连接必须被主动断开，静默流不得挂满 idle');
    });

    test('慢滴流中途 abort：解析循环即时退出，不再消费中断后的事件', () async {
      // 复现：流解析循环不检查 isAborted——服务端持续慢滴时已取消的流
      // 继续被消费（挂满 5min 总时限）。现逐事件检查取消标记即时退出。
      late StreamController<List<int>> dribble;
      var produced = 0;
      late Timer ticker;
      final client = AgentClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          dribble = StreamController<List<int>>();
          ticker = Timer.periodic(const Duration(milliseconds: 25), (t) {
            if (dribble.isClosed) {
              t.cancel();
              return;
            }
            produced++;
            dribble.add(utf8.encode(
              'data: {"choices":[{"delta":{"content":"x"}}]}\n\n',
            ));
          });
          return http.StreamedResponse(dribble.stream, 200);
        }),
      );
      addTearDown(client.dispose);
      // addTearDown 实参立即求值：`ticker.cancel` tear-off 在注册时即读
      // late 局部变量，此刻回调尚未运行必抛 LateInitializationError。
      // 改惰性闭包。
      addTearDown(() => ticker.cancel());
      addTearDown(() async {
        try {
          await dribble.close();
        } catch (_) {}
      });

      final sw = Stopwatch()..start();
      final fut = client
          .streamChatWithTools(
            provider: _provider(),
            model: _model(),
            messages: const [
              {'role': 'user', 'content': 'hi'},
            ],
            sessionId: 'sess-a2-dribble',
          )
          .toList();
      // 消费若干块后取消（此刻服务端仍在持续产出）。
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final producedAtAbort = produced;
      client.abort(sessionId: 'sess-a2-dribble');
      final events = await fut.timeout(const Duration(seconds: 5),
          onTimeout: () => throw StateError('取消后解析循环未即时退出'));
      sw.stop();
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)),
          reason: 'A2：慢滴流取消后解析循环即时退出');
      // 取消后服务端仍会继续产出（ticker 未停），但解析循环已退出：
      // 事件总量应停在 abort 后的首个检查点附近，远小于"继续消费满 2s"。
      expect(produced, greaterThan(producedAtAbort),
          reason: '前置：abort 后服务端仍在产出（缺口形态成立）');
      expect(
        events.where((e) => e.done).length,
        lessThanOrEqualTo(1),
      );
    });
  });
/// A29：取消关门后流尾兜底不得 flush 半截工具调用、不得发 done。
/// 背景：用户取消时 _abortAwareBytes 关闭 abort 门使 await for 正常结束，
/// 此前会继续走到流尾兜底 flush——把取消时刻的半截 tool_call（参数可能
/// 不完整，_parseArgs 打 _parseError 标记）以事件 yield 出来，与三通道
/// 注释声称的"取消即退出、不 flush 工具缓冲也不发 done"不符。
/// 复现路径：半截 tool_call 流（无 [DONE]）→ 流开始前 abort → 消费。
/// 校验标准：
/// a) 不 abort：流尾兜底仍产出 tool_call 与 done（基线行为不变）；
/// b) abort 后：无 tool_call、无 done 事件。
group('A29 abort 关门后流尾兜底不 flush', () {
  const halfToolBody =
      'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1",'
      '"function":{"name":"read_file","arguments":"{\\"pa"}}]}}]}\n\n';

  test('基线：不 abort 时流尾仍产出半截 tool_call 与 done', () async {
    final client = _ShortBudgetClient(
      httpClient: MockClient.streaming(
          (req, _) async => http.StreamedResponse(_byteStream(halfToolBody), 200)),
    );
    final events = await client
        .streamChatWithTools(
          provider: _provider(),
          model: _model(),
          messages: const [
            {'role': 'user', 'content': 'hi'},
          ],
          tools: const [
            {
              'type': 'function',
              'function': {
                'name': 'read_file',
                'parameters': {
                  'type': 'object',
                  'properties': {
                    'path': {'type': 'string'},
                  },
                },
              },
            },
          ],
          sessionId: 's-openai-baseline',
        )
        .toList();
    expect(events.where((e) => e.toolCall != null), isNotEmpty,
        reason: '基线：无取消时流尾兜底仍可恢复半截调用');
    expect(events.any((e) => e.done), isTrue);
  });

  test('abort 后：不 yield tool_call 也不发 done', () async {
    // 桩：立即吐出半截 tool_call 行后挂住（无 [DONE]），等 abort 后关流。
    // 关流使 await for 正常结束 → 走到流尾兜底（修复前此处 yield 半截
    // toolCall 与 done）。
    final ctl = StreamController<List<int>>();
    final client = _ShortBudgetClient(
      httpClient: MockClient.streaming((req, _) async {
        if (!ctl.isClosed) ctl.add(utf8.encode(halfToolBody));
        return http.StreamedResponse(ctl.stream, 200);
      }),
    );
    final fut = client
        .streamChatWithTools(
          provider: _provider(),
          model: _model(),
          messages: const [
            {'role': 'user', 'content': 'hi'},
          ],
          tools: const [
            {
              'type': 'function',
              'function': {
                'name': 'read_file',
                'parameters': {
                  'type': 'object',
                  'properties': {
                    'path': {'type': 'string'},
                  },
                },
              },
            },
          ],
          sessionId: 's-openai-a29',
        )
        .toList();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    client.abort(sessionId: 's-openai-a29');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await ctl.close();
    final events = await fut;
    expect(events.where((e) => e.toolCall != null), isEmpty,
        reason: 'A29：取消后不得 flush 半截工具调用');
    expect(events.any((e) => e.done), isFalse,
        reason: 'A29：取消后不得发 done');
  });
});

}
