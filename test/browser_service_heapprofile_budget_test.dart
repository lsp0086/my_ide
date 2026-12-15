// C3 回归：堆快照预算前置校验——修前 chunks.addAll 落地后才判 >budget，
// 超限分片已整段驻留（utf8.decode 再翻一份），预算形同虚设。修后追加前预判
// chunks.length + part.length > budget 即抛，杜绝超预算驻留。
// 覆盖：①默认 64MB 预算下单片即超限被拒（分片 8KB×9 + 缺口构造超 64MB）；
//      ②累加型超限（首片近满 + 次片越界）同样在读入前拒绝；
//      ③正常体量快照不受影响（解析聚合照常）；
//      ④源码口径：预算判定出现在 addAll 之前。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage = (_) =>
      null;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      if (req.uri.path == '/json/list') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode([
            {
              'id': 't1',
              'type': 'page',
              'url': 'https://a.test/',
              'webSocketDebuggerUrl':
                  'ws://127.0.0.1:${server.port}/devtools/page/t1',
            },
          ]),
        );
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      sock = ws;
      ws.listen(
        (data) {
          final Map<String, dynamic> msg;
          try {
            msg = jsonDecode('$data') as Map<String, dynamic>;
          } catch (_) {
            return;
          }
          sent.add(msg);
          final resp = onMessage(msg);
          if (resp != null) ws.add(jsonEncode(resp));
        },
        onError: (_) {},
        onDone: () {},
      );
    });
  }

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  Map<String, dynamic>? firstOf(String method) {
    for (final m in sent) {
      if (m['method'] == method) return m;
    }
    return null;
  }

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

class _Rig {
  late _FakeDevTools srv;
  late BrowserService svc;
  late AgentBrowserTools tools;

  Future<_Rig> start(
    Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage,
  ) async {
    srv = _FakeDevTools();
    srv.onMessage = onMessage;
    await srv.start();
    final c = await CdpClient.connect(srv.httpUri);
    svc = BrowserService(policy: _AllowAllPolicy());
    svc.attachCdpForTest(c);
    svc.handleMainNavEventForTest('Page.frameNavigated', {
      'frame': {'id': 'main', 'url': 'https://a.test/'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    tools = AgentBrowserTools(service: svc);
    return this;
  }

  Future<void> stop() async {
    await tools.dispose();
    await svc.dispose();
    await srv.stop();
  }
}

/// 构造一份小体量合法堆快照 JSON（含 meta/strings/nodes 三段）。
String _smallSnapshot() => jsonEncode({
  'snapshot': {
    'meta': {
      'node_fields': ['type', 'name', 'id', 'self_size', 'edge_count'],
      'node_types': [
        ['hidden', 'object', 'string', 'code'],
        '',
      ],
    },
  },
  'nodes': [1, 0, 1, 100, 0],
  'edges': <int>[],
  'strings': ['Object'],
});

/// 分片大小 [size] 的 IO.read 回调（[firstEof] 控制首片是否即 EOF）。
Map<String, dynamic>? Function(Map<String, dynamic>) _chunkFeeder(
  List<int> chunkSizes,
) {
  var idx = 0;
  return (msg) {
    final i = idx;
    idx++;
    return {
      'id': msg['id'],
      'result': {
        'data': base64Encode(List<int>.filled(chunkSizes[i], 0x41)),
        'eof': i >= chunkSizes.length - 1,
      },
    };
  };
}

void main() {
  group('C3 堆快照预算前置校验', () {
    test('默认 64MB 预算下单片即超限：读入前即拒且句柄回收', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'HeapProfiler.takeHeapSnapshot') {
          return {'id': msg['id'], 'result': {'snapshotId': 'hs-big'}};
        }
        if (method == 'HeapProfiler.getHeapSnapshot') {
          return {'id': msg['id'], 'result': {'stream': 's-big'}};
        }
        if (method == 'IO.read') {
          // 单片 70MB > 64MB 预算：修前 addAll 落地后才判（已驻留 70MB），
          // 修后追加前预判即抛。
          return {
            'id': msg['id'],
            'result': {
              'data': base64Encode(List<int>.filled(70 * 1024 * 1024, 0x42)),
              'eof': false,
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      // 显式确认默认预算（不注入缩小值）：64MB。
      expect(rig.svc.heapSnapshotMaxBytes, 64 * 1024 * 1024);
      try {
        final r = await rig.tools.execute('browser_heap_diff', const {});
        expect(r.ok, isFalse);
        expect(r.output, contains('堆快照采集失败'));
        expect(r.output, contains('预算'));
        // 拒绝路径仍关闭流句柄（finally 兜底）。
        expect(rig.srv.firstOf('IO.close'), isNotNull);
      } finally {
        await rig.stop();
      }
    });

    test('累加型超限：首片近满 + 次片越界同样在读入前拒绝', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'HeapProfiler.takeHeapSnapshot') {
          return {'id': msg['id'], 'result': {'snapshotId': 'hs-acc'}};
        }
        if (method == 'HeapProfiler.getHeapSnapshot') {
          return {'id': msg['id'], 'result': {'stream': 's-acc'}};
        }
        if (method == 'IO.read') {
          // 预算 4096：首片 4096（恰满，放行）+ 次片 1（越界即拒）。
          return _chunkFeeder([4096, 1])(msg);
        }
        return {'id': msg['id'], 'result': const {}};
      });
      rig.svc.heapSnapshotMaxBytes = 4096;
      try {
        final r = await rig.tools.execute('browser_heap_diff', const {});
        expect(r.ok, isFalse);
        expect(r.output, contains('预算'));
        expect(rig.srv.firstOf('IO.close'), isNotNull);
      } finally {
        await rig.stop();
      }
    });

    test('预算内正常快照不受影响：基线记录 + 类名聚合照常', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'HeapProfiler.takeHeapSnapshot') {
          return {'id': msg['id'], 'result': {'snapshotId': 'hs-ok'}};
        }
        if (method == 'HeapProfiler.getHeapSnapshot') {
          return {'id': msg['id'], 'result': {'stream': 's-ok'}};
        }
        if (method == 'IO.read') {
          return {
            'id': msg['id'],
            'result': {
              'data': base64Encode(utf8.encode(_smallSnapshot())),
              'eof': true,
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      rig.svc.heapSnapshotMaxBytes = 1024 * 1024;
      try {
        final r = await rig.tools.execute('browser_heap_diff', const {});
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('基线已记录'));
        // 聚合口径：1 类 / 1 对象 / selfSize 合计 100 B（节点解析未受
        // 前置校验影响）。
        expect(r.output, contains('selfSize 合计 100 B'));
        expect(r.output, contains('对象 1 个'));
      } finally {
        await rig.stop();
      }
    });

    test('源码口径：预算判定出现在 chunks.addAll 之前', () async {
      final src = await File(
        'lib/browser/browser_service_heapprofile.dart',
      ).readAsString();
      final checkIdx = src.indexOf('chunks.length + part.length > heapSnapshotMaxBytes');
      expect(checkIdx, greaterThanOrEqualTo(0),
          reason: 'C3：追加前预判必须存在');
      // 判越界点必须早于同片段的 addAll（同一次读入内）。
      final addIdx = src.indexOf('chunks.addAll(part);');
      expect(addIdx, greaterThan(checkIdx),
          reason: 'C3：预算判定须在 addAll 之前，杜绝超预算驻留');
      // 复用既有异常类型与文案（调用方 catch 兼容）。
      expect(
        src.contains(
          "throw StateError(\n              '堆快照超出 \${_fmtHeapBytes(heapSnapshotMaxBytes)} 预算，已中止',",
        ),
        isTrue,
        reason: 'C3：异常类型/文案保持既有口径',
      );
    });
  });
}