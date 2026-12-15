// E4 route mock 大 body 流式分块（CDP Fetch.fulfillRequest body 单串下发的
// 体积风险，对齐 browser_service_heapprofile 的 IO 分块链路）：
// - 分块切片/拼回互为逆运算：跨块拼接后必须逐字还原原 base64；
// - 小块/非 fulfill 维持原整传路径（routeDecision 决策不回归）；
// - 大 body 流式装配：内存分块 join 校验一致后下发 fulfill（第6轮-C8
//   删除磁盘中转——base64 整串本就在内存，写临时文件→读回→拼接→逐字
//   校验再下发纯增 IO 与故障面，且双路径下发内容相同）；
// - 装配校验不一致/抛错时回落原整传路径（保留降级路径）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_service.dart';

void main() {
  group('E4 mock body 分块切片', () {
    test('切片/拼回互为逆运算：跨块拼接逐字还原', () {
      // 非 4 倍数长度也覆盖到（末块允许不足一组）。
      for (final len in [1, 3, 4, 5, 7, 48 * 1024, 48 * 1024 + 1, 200000]) {
        final b64 = List.generate(len, (i) => 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'[i % 64]).join();
        final chunks = splitMockBodyChunksForTest(b64);
        expect(chunks.join(), b64, reason: '长度 $len 必须逐字还原');
        // 中间块收尾对齐 4 字符组（末块除外）。
        for (var i = 0; i < chunks.length - 1; i++) {
          expect(chunks[i].length % 4, 0,
              reason: '第 $i 中间块必须为 4 字符组倍数');
        }
      }
      expect(splitMockBodyChunksForTest(''), isEmpty);
    });

    test('小块走原整传路径，大块才走流式分块', () {
      expect(routeMockShouldStreamForTest(null), isFalse);
      expect(routeMockShouldStreamForTest(''), isFalse);
      expect(routeMockShouldStreamForTest('A' * (192 * 1024 - 1)), isFalse,
          reason: '阈值以下维持整传');
      expect(routeMockShouldStreamForTest('A' * (192 * 1024)), isTrue,
          reason: '达到阈值走流式分块');
    });
  });

  group('E4 routeDecision 原整传路径不回归', () {
    test('小 body/二进制 body 的 fulfill 决策保持单串 body', () {
      final rules = [
        BrowserRouteRule(
          id: 'r1',
          pattern: 'https://x.test/*',
          action: 'fulfill',
          fulfillBody: 'hello',
        ),
      ];
      final d = routeDecisionForTest(rules, {
        'requestId': 'req-1',
        'url': 'https://x.test/api',
      });
      expect(d['method'], 'Fetch.fulfillRequest');
      expect((d['params'] as Map)['body'], 'hello');
      expect((d['params'] as Map)['responseCode'], 200);
    });
  });

  group('E4 大 body 流式装配', () {
    test('分块写盘+分片读回后按拼装结果下发 fulfill', () async {
      final svc = BrowserService();
      addTearDown(() async {
        try {
          await svc.dispose();
        } catch (_) {}
      });
      final b64 = base64Encode(
        List<int>.generate(300 * 1024, (i) => i % 256),
      );
      expect(routeMockShouldStreamForTest(b64), isTrue,
          reason: '300KB 解码 body 的 base64 必达流式阈值');
      final sent = <Map<String, dynamic>>[];
      await svc.fulfillMockBodyStreamedForTest(
        requestId: 'req-big',
        base64: b64,
        decisionParams: {'responseCode': 201},
        send: (m, ps) async {
          sent.add({
            'method': m,
            ...?ps,
          });
        },
      );
      expect(sent, hasLength(1));
      expect(sent.first['method'], 'Fetch.fulfillRequest');
      expect(sent.first['requestId'], 'req-big');
      expect(sent.first['responseCode'], 201);
      expect(sent.first['body'], b64,
          reason: '拼装结果必须与原始 base64 逐字一致');
    });

    test('装配超预算时回落原整传路径（不读回）', () async {
      final svc = BrowserService();
      addTearDown(() async {
        try {
          await svc.dispose();
        } catch (_) {}
      });
      final b64 = 'A' * (200 * 1024);
      final sent = <Map<String, dynamic>>[];
      await svc.fulfillMockBodyStreamedForTest(
        requestId: 'req-budget',
        base64: b64,
        // 决策参数带原始 body：回落路径必须原样整传。
        decisionParams: {'responseCode': 200, 'body': b64},
        send: (m, ps) async {
          sent.add({
            'method': m,
            ...?ps,
          });
        },
        maxBytes: 1024,
      );
      expect(sent, hasLength(1));
      expect(sent.first['method'], 'Fetch.fulfillRequest');
      expect(sent.first['body'], b64, reason: '超预算回落整传');
    });

    test('小块直接走整传：不建临时文件也下发原参数', () async {
      final svc = BrowserService();
      addTearDown(() async {
        try {
          await svc.dispose();
        } catch (_) {}
      });
      final sent = <Map<String, dynamic>>[];
      await svc.fulfillMockBodyStreamedForTest(
        requestId: 'req-small',
        base64: 'aGVsbG8=',
        decisionParams: {'responseCode': 200, 'body': 'aGVsbG8='},
        send: (m, ps) async {
          sent.add({
            'method': m,
            ...?ps,
          });
        },
      );
      expect(sent, hasLength(1));
      expect(sent.first['body'], 'aGVsbG8=');
    });

    test('第6轮-C8：流式装配全程不建临时文件（磁盘中转已删除）', () async {
      final svc = BrowserService();
      addTearDown(() async {
        try {
          await svc.dispose();
        } catch (_) {}
      });
      final before = Directory.systemTemp
          .listSync()
          .whereType<File>()
          .where((f) => f.uri.pathSegments.last.startsWith('my-ide-route-mock-'))
          .toSet();
      final b64 = base64Encode(List<int>.generate(200 * 1024, (i) => i % 251));
      await svc.fulfillMockBodyStreamedForTest(
        requestId: 'req-nofile',
        base64: b64,
        decisionParams: {'responseCode': 200},
        send: (m, ps) async {},
      );
      final after = Directory.systemTemp
          .listSync()
          .whereType<File>()
          .where((f) => f.uri.pathSegments.last.startsWith('my-ide-route-mock-'))
          .toSet();
      expect(after.difference(before), isEmpty,
          reason: '第6轮-C8：流式装配不得再写临时文件中转');
    });
  });
}