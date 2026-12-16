// 补全增强回归（2026-12）：
// a) FIM 内容缓存——同上下文重复请求零网络直出；
// b) FIM 可恢复熔断——连续失败熔断短路，reset 后复活；
// c) 窗口行边界对齐纯函数；
// d) 跨文件上下文采集——导入行提取（未绑定项目时符号段静默跳过）。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:my_ide/ai/completion_context.dart';
import 'package:my_ide/ai/fim_completion_service.dart';

/// 记录型假 HTTP 客户端：可配置状态码与响应体，记录请求数。
class _FakeClient extends http.BaseClient {
  _FakeClient({this.statusCode = 200, this.body = '{}'});

  final int statusCode;
  final String body;
  final requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    return http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      statusCode,
      headers: const {'content-type': 'application/json'},
    );
  }
}

const _okBody = '{"choices":[{"text":"suggestion text"}]}';

void main() {
  group('FIM 内容缓存', () {
    test('同上下文两次请求只发一次网络；第二次命中缓存', () async {
      final fake = _FakeClient(body: _okBody);
      final svc = FimCompletionService(client: fake);
      addTearDown(svc.dispose);
      const args = (
        prefix: 'int add(int a, int b) {',
        suffix: '\n}',
        endpoint: 'http://127.0.0.1:11434',
        model: 'qwen2.5-coder:1.5b',
      );
      final first = await svc.request(
        prefix: args.prefix,
        suffix: args.suffix,
        endpoint: args.endpoint,
        model: args.model,
      );
      expect(first, 'suggestion text');
      expect(fake.requests, hasLength(1));
      final second = await svc.request(
        prefix: args.prefix,
        suffix: args.suffix,
        endpoint: args.endpoint,
        model: args.model,
      );
      expect(second, 'suggestion text');
      expect(fake.requests, hasLength(1), reason: '缓存命中不再发请求');
      expect(svc.statsForTest['cacheHits'], 1);
      expect(svc.statsForTest['requestsSent'], 1);
    });

    test('上下文不同不命中缓存（key 含前后缀）', () async {
      final fake = _FakeClient(body: _okBody);
      final svc = FimCompletionService(client: fake);
      addTearDown(svc.dispose);
      await svc.request(
        prefix: 'aaa',
        suffix: '',
        endpoint: 'http://127.0.0.1:11434',
        model: 'm',
      );
      await svc.request(
        prefix: 'bbb',
        suffix: '',
        endpoint: 'http://127.0.0.1:11434',
        model: 'm',
      );
      expect(fake.requests, hasLength(2));
      expect(svc.statsForTest['cacheHits'], 0);
    });

    test('空建议不入缓存（瞬时负载不固化）', () async {
      final fake = _FakeClient(body: '{"choices":[{"text":"   "}]}');
      final svc = FimCompletionService(client: fake);
      addTearDown(svc.dispose);
      for (var i = 0; i < 2; i++) {
        await svc.request(
          prefix: 'x',
          suffix: '',
          endpoint: 'http://127.0.0.1:11434',
          model: 'm',
        );
      }
      expect(fake.requests, hasLength(2), reason: '空建议不缓存，两次都发请求');
    });
  });

  group('FIM 可恢复熔断', () {
    test('连续 3 次非 2xx 熔断；熔断期请求短路；reset 后复活', () async {
      final fake = _FakeClient(statusCode: 500);
      final svc = FimCompletionService(client: fake);
      addTearDown(svc.dispose);
      Future<String> call() => svc.request(
        prefix: 'p${fake.requests.length}',
        suffix: '',
        endpoint: 'http://127.0.0.1:11434',
        model: 'm',
      );
      // 每次 prefix 不同避免缓存干扰（空结果本也不缓存）。
      expect(await call(), '');
      expect(await call(), '');
      expect(await call(), '');
      expect(svc.breakerTrippedForTest, isTrue);
      final countAfterTrip = fake.requests.length;
      expect(countAfterTrip, 3);
      // 熔断期：直接短路，不发网络请求。
      expect(await call(), '');
      expect(fake.requests, hasLength(3), reason: '熔断期零请求');
      // reset 后复活：再次发请求。
      svc.resetBreakerForTest();
      expect(svc.breakerTrippedForTest, isFalse);
      await call();
      expect(fake.requests, hasLength(4));
    });

    test('成功响应清零失败计数', () async {
      var fail = true;
      final fake = _StatusToggleClient((_) => fail);
      final svc = FimCompletionService(client: fake);
      addTearDown(svc.dispose);
      Future<String> call() => svc.request(
        prefix: 'p',
        suffix: '',
        endpoint: 'http://127.0.0.1:11434',
        model: 'm${fake.sent}',
      );
      await call(); // 失败 1
      await call(); // 失败 2
      fail = false;
      final ok = await call(); // 成功（新 model 名避开缓存维度）
      expect(ok, 'suggestion text');
      expect(svc.breakerTrippedForTest, isFalse);
      // 再失败两次不应熔断（计数已清零）。
      fail = true;
      await call();
      await call();
      expect(svc.breakerTrippedForTest, isFalse);
    });
  });

  group('窗口行边界对齐', () {
    // 契约：仅对**已截断**的窗口调用——首行（前缀）/尾行（后缀）视为
    // 从中间切入的残行丢弃；无换行或丢弃后全空白时原样返回。
    test('前缀对齐：丢弃截断处的残首行，从完整行开始', () {
      expect(alignPrefixToLineStart('aa\nbb\ncc'), 'bb\ncc');
      // 模拟截断产物：首行是从中间切入的残行。
      expect(alignPrefixToLineStart('partial tail\nfull line'), 'full line');
      // 无换行：原样返回（不为对齐丢光上下文）。
      expect(alignPrefixToLineStart('nosplit'), 'nosplit');
      // 残行后只有空白：保留原截断。
      expect(alignPrefixToLineStart('tail\n   '), 'tail\n   ');
    });

    test('后缀对齐：丢弃残尾行，保留到完整行行尾', () {
      expect(alignSuffixToLineEnd('aa\nbb'), 'aa');
      expect(alignSuffixToLineEnd('full\npartial tail'), 'full');
      expect(alignSuffixToLineEnd('nosplit'), 'nosplit');
      expect(alignSuffixToLineEnd('\n   '), '\n   ');
    });
  });

  group('跨文件上下文采集', () {
    test('导入行提取（未绑定项目时仅导入段，符号段静默跳过）', () async {
      final prefix = '''
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

void main() {
  final widget = SomeClass();
}
''';
      final out = await CompletionContextBuilder.build(
        filePath: '/tmp/not_bound_project/a.dart',
        prefix: prefix,
      );
      // 未绑定 SymbolIndex 项目：无符号段；导入段照常提取。
      expect(out, contains('import \'dart:convert\''));
      expect(out, contains('package:flutter/material.dart'));
      expect(out, contains('当前文件导入'));
      expect(out, isNot(contains('项目符号定义参考')));
    });

    test('无导入且无项目时返回空串', () async {
      final out = await CompletionContextBuilder.build(
        filePath: '/tmp/x/b.dart',
        prefix: 'void main() {\n  print(1);\n}\n',
      );
      expect(out, '');
    });

    test('超长前缀有界视图不炸（头部+尾部拼接采集）', () async {
      final big = '${List.filled(5000, 'x').join()}\n';
      final out = await CompletionContextBuilder.build(
        filePath: '/tmp/x/c.dart',
        prefix: big,
      );
      expect(out, '');
    });
  });
}

/// 状态码可控的假客户端（成功/失败切换用）。
class _StatusToggleClient extends http.BaseClient {
  _StatusToggleClient(this._failFn);

  final bool Function(int sent) _failFn;
  int sent = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final fail = _failFn(sent);
    sent++;
    return http.StreamedResponse(
      Stream.value(utf8.encode(fail ? '{}' : _okBody)),
      fail ? 503 : 200,
      headers: const {'content-type': 'application/json'},
    );
  }
}
