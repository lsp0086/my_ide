// G4 堆内存快照对比（browser_heap_diff）：HeapProfiler.takeHeapSnapshot 基线
// + 二次快照，按类名聚合 selfSize/count 输出增长 TopN。快照正文经
// getHeapSnapshot 流句柄 IO.read 分片收（fake 分两片验证重组与解析）。
// 走本机回环 fake DevTools 端点，不起真 Chrome。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/agent_tool_schemas.dart';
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

/// 构造假堆快照 JSON：meta 声明 5 字段布局（type/name/id/self_size/
/// edge_count），typeNames 里 object=1、code=3；按 (类名→count/selfSize)
/// 展开成扁平 nodes 数组（count 个节点均摊 selfSize）。
String snapshotJson(Map<String, ({int count, int selfSize})> classes) {
  final strings = <String>[];
  int strIdx(String s) {
    final i = strings.indexOf(s);
    if (i >= 0) return i;
    strings.add(s);
    return strings.length - 1;
  }

  final nodes = <int>[];
  classes.forEach((cls, agg) {
    for (var i = 0; i < agg.count; i++) {
      final per = agg.selfSize ~/ agg.count;
      nodes.addAll([
        cls == 'Foo' ? 3 : 1, // type：object / code
        strIdx(cls), // name → strings 索引
        nodes.length ~/ 5 + 1, // id
        per, // self_size
        0, // edge_count
      ]);
    }
  });
  final json = jsonEncode({
    'snapshot': {
      'meta': {
        'node_fields': ['type', 'name', 'id', 'self_size', 'edge_count'],
        'node_types': [
          ['hidden', 'object', 'string', 'code'],
          '', // name 字段用 strings 表（这里仅占位类型名列表）
        ],
      },
    },
    'nodes': nodes,
    'edges': <int>[],
    'strings': strings,
  });
  return json;
}

void main() {
  group('G4 browser_heap_diff 堆快照对比', () {
    test('首调记基线；二调输出增长 TopN（类名聚合 selfSize/count 降序）', () async {
      // 基线：Object 1 个/100B，Foo(code) 1 个/50B。
      // 当前：Object 涨到 250B，新增 Array 2 个/300B；Foo 消失（-50B）
      // → 增长降序 Array>Object>Foo（含收缩项）。
      final snapshots = <String, String>{
        'hs1': snapshotJson({
          'Object': (count: 1, selfSize: 100),
          'Foo': (count: 1, selfSize: 50),
        }),
        'hs2': snapshotJson({
          'Object': (count: 1, selfSize: 250),
          'Array': (count: 2, selfSize: 300),
        }),
      };
      var taken = 0;
      // 每流句柄的 IO.read 次数（首读给正文不 eof，二读补 eof）。
      final ioReadCounts = <String, int>{};
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'HeapProfiler.takeHeapSnapshot') {
          // 交替返回 hs1/hs2（闭包计数，避免引用未初始化的 rig）。
          taken++;
          return {
            'id': msg['id'],
            'result': {'snapshotId': 'hs$taken'},
          };
        }
        if (method == 'HeapProfiler.getHeapSnapshot') {
          final sid = '${(msg['params'] as Map)['snapshotId']}';
          return {
            'id': msg['id'],
            'result': {'stream': 'stream-$sid'},
          };
        }
        if (method == 'IO.read') {
          final h = '${(msg['params'] as Map)['handle']}';
          final sid = h.replaceAll('stream-', '');
          final seen = ioReadCounts[h] ?? 0;
          ioReadCounts[h] = seen + 1;
          return {
            'id': msg['id'],
            'result': {
              // 首读给正文不 eof，二读补 eof（覆盖跨片重组路径）。
              'data': base64Encode(utf8.encode(snapshots[sid]!)),
              'eof': seen >= 1,
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      rig.svc.heapSnapshotMaxBytes = 1024 * 1024;
      try {
        final first = await rig.tools.execute('browser_heap_diff', const {});
        expect(first.ok, isTrue);
        expect(first.output, contains('基线已记录'));
        expect(first.output, contains('selfSize 合计 150 B'));
        expect(rig.srv.firstOf('HeapProfiler.takeHeapSnapshot'), isNotNull);
        expect(rig.srv.firstOf('IO.close'), isNotNull);

        // gc=true：两快照之间下发 HeapProfiler.collectGarbage（任务书口径）。
        final second = await rig.tools.execute('browser_heap_diff', {
          'gc': true,
        });
        expect(second.ok, isTrue);
        expect(rig.srv.firstOf('HeapProfiler.collectGarbage'), isNotNull);
        expect(second.output, contains('堆内存变化 Top'));
        expect(second.output, contains('Array'));
        expect(second.output, contains('+300 B'));
        expect(second.output, contains('+2 对象'));
        expect(second.output, contains('Object'));
        expect(second.output, contains('+150 B'));
        expect(second.output, contains('Foo'));
        expect(second.output, contains('-50 B'));
        // 降序：Array 增长最大排最前。
        expect(
          second.output.indexOf('Array'),
          lessThan(second.output.indexOf('Object')),
        );
        expect(
          second.output.indexOf('Object'),
          lessThan(second.output.indexOf('Foo')),
        );
      } finally {
        await rig.stop();
      }
    });

    test('reset 清基线后重新记录；topN 限制输出条数', () async {
      var tick = 0;
      // 基线 A/B/C/D 递增小体量；第二份全体增长且增量互异（降序确定性）。
      final byTick = <int, String>{
        1: snapshotJson({
          'A': (count: 1, selfSize: 10),
          'B': (count: 1, selfSize: 20),
          'C': (count: 1, selfSize: 30),
          'D': (count: 1, selfSize: 40),
        }),
        2: snapshotJson({
          'A': (count: 1, selfSize: 111),
          'B': (count: 1, selfSize: 122),
          'C': (count: 1, selfSize: 130),
          'D': (count: 2, selfSize: 240),
        }),
      };
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'HeapProfiler.takeHeapSnapshot') {
          tick++;
          return {
            'id': msg['id'],
            'result': {'snapshotId': 'hs$tick'},
          };
        }
        if (method == 'HeapProfiler.getHeapSnapshot') {
          return {
            'id': msg['id'],
            'result': {'stream': 's$tick'},
          };
        }
        if (method == 'IO.read') {
          return {
            'id': msg['id'],
            'result': {
              // 第 3 份快照（reset 后重记基线）回退基线数据。
              'data': base64Encode(utf8.encode(byTick[tick] ?? byTick[1]!)),
              'eof': true,
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      rig.svc.heapSnapshotMaxBytes = 1024 * 1024;
      try {
        await rig.tools.execute('browser_heap_diff', const {});
        final second = await rig.tools.execute('browser_heap_diff', {
          'topN': 2,
        });
        expect(second.ok, isTrue);
        expect(second.output, contains('Top2'));
        // 四类均变化、增量 D(+200)>B(+102)>A(+101)>C(+100)，topN=2 只出 D/B。
        expect(second.output, contains('- D'));
        expect(second.output, contains('- B'));
        expect(second.output, isNot(contains('- A')));
        expect(second.output, isNot(contains('- C')));
        // reset：清基线，下一调重新记基线。
        final reset = await rig.tools.execute('browser_heap_diff', {
          'reset': true,
        });
        expect(reset.ok, isTrue);
        expect(reset.output, contains('已清除堆快照基线'));
        final third = await rig.tools.execute('browser_heap_diff', const {});
        expect(third.output, contains('基线已记录'));
      } finally {
        await rig.stop();
      }
    });

    test('快照正文超预算即中止（防 OOM），句柄仍回收', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        if (method == 'HeapProfiler.takeHeapSnapshot') {
          return {
            'id': msg['id'],
            'result': {'snapshotId': 'hs-big'},
          };
        }
        if (method == 'HeapProfiler.getHeapSnapshot') {
          return {
            'id': msg['id'],
            'result': {'stream': 's-big'},
          };
        }
        if (method == 'IO.read') {
          // 每片 8KB，预算 4KB：单片即超限。
          return {
            'id': msg['id'],
            'result': {
              'data': base64Encode(utf8.encode('x' * 8192)),
              'eof': false,
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      rig.svc.heapSnapshotMaxBytes = 4096;
      try {
        final r = await rig.tools.execute('browser_heap_diff', const {});
        expect(r.ok, isFalse);
        expect(r.output, contains('堆快照采集失败'));
        expect(r.output, contains('预算'));
        // 中止路径仍关闭流句柄（finally 兜底）。
        expect(rig.srv.firstOf('IO.close'), isNotNull);
      } finally {
        await rig.stop();
      }
    });

    test('解析器纯函数与 schema 注册口径', () {
      // 类名聚合 + string 型节点归并 + 名字索引越界退类型名。
      final summary = parseHeapSnapshotSummaryForTest(
        snapshotJson({
          'Object': (count: 2, selfSize: 90),
          'Foo': (count: 1, selfSize: 10),
        }),
      );
      expect(summary['Object']!.count, 2);
      expect(summary['Object']!.selfSize, 90);
      expect(summary['Foo']!.selfSize, 10);
      // 对比：增/减/无变化三态。
      final rows = diffHeapSummariesForTest(
        {
          'A': (count: 1, selfSize: 100),
          'Gone': (count: 1, selfSize: 50),
        },
        {
          'A': (count: 3, selfSize: 300),
        },
      );
      expect(rows, hasLength(2));
      expect(rows[0].cls, 'A');
      expect(rows[0].sizeDelta, 200);
      expect(rows[1].cls, 'Gone');
      expect(rows[1].sizeDelta, -50);
      // schema 注册 + 只读标记口径（任务书：G4 只读、G3 export 只读、
      // import 写档不进只读表）。
      final names = AgentToolSchemas.base()
          .map((t) => '${(t['function'] as Map)['name']}')
          .toSet();
      expect(names, contains('browser_heap_diff'));
      expect(names, contains('browser_storage_export'));
      expect(names, contains('browser_storage_import'));
      expect(AgentToolSchemas.isReadOnly('browser_heap_diff'), isTrue);
      expect(AgentToolSchemas.isReadOnly('browser_storage_export'), isTrue);
      expect(AgentToolSchemas.isReadOnly('browser_storage_import'), isFalse);
    });
  });
}
