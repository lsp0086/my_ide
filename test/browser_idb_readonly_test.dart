// C2 browser_storage_export includeIdb=true 只读 IndexedDB 盘点回归：
// 列库（≤20）→ 每库 objectStores → 前 50 条记录（skipCount/pageSize 分页），
// 单值 ≤2KB 截断、总输出 64KB 预算截断、experimental 域不可用优雅降级、
// 配额 meta（Storage.getUsageAndQuota）随盘输出、只读不写。
// 走本机回环 fake DevTools（与 browser_storage_state_test 同机制独立副本），
// 不启动真实 Chrome。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 门禁恒放行策略（不触真实 DNS）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// 本机回环 fake DevTools：/json/list + ws 信令桩。带 id 请求记录到 [sent]
/// 并按 [onMessage] 回包，供断言发出的 CDP method/params。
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

  List<Map<String, dynamic>> allOf(String method) =>
      sent.where((m) => m['method'] == method).toList();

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

/// 导出主链路回包：cookie 两条 + ls/ss 各一条（登录态导出本身不回归，
/// 与 browser_storage_state_test 同 fixture 口径）。
Map<String, dynamic>? exportChainResponse(Map<String, dynamic> msg) {
  final method = '${msg['method'] ?? ''}';
  final expr = method == 'Runtime.evaluate'
      ? '${(msg['params'] as Map)['expression']}'
      : '';
  if (method == 'Storage.getCookies') {
    return {
      'id': msg['id'],
      'result': {
        'cookies': [
          {'name': 'sid', 'value': 'v1', 'domain': '.a.test', 'path': '/'},
        ],
      },
    };
  }
  if (method == 'Runtime.evaluate' && expr.contains('Object.entries')) {
    return {
      'id': msg['id'],
      'result': {
        'result': {
          'type': 'string',
          'value': jsonEncode({
            'origin': 'https://a.test',
            'ls': [
              ['k', 'v'],
            ],
            'ss': const [],
          }),
        },
      },
    };
  }
  return null;
}

void main() {
  group('C2 IndexedDB 只读盘点（browser_storage_export includeIdb）', () {
    test('列库/每库 objectStores/读前 N 条/配额 meta，库名上限 20', () async {
      final idbDbs = [for (var i = 1; i <= 25; i++) 'db$i'];
      Map<String, dynamic>? requestDataParams;
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        final params = (msg['params'] as Map?) ?? const {};
        final chained = exportChainResponse(msg);
        if (chained != null) return chained;
        if (method == 'Runtime.evaluate' &&
            '${params['expression']}'.trim() == 'location.origin') {
          return {
            'id': msg['id'],
            'result': {
              'result': {'type': 'string', 'value': 'https://a.test'},
            },
          };
        }
        if (method == 'Storage.getUsageAndQuota') {
          return {
            'id': msg['id'],
            'result': {'usage': 12345, 'quota': 500000000},
          };
        }
        if (method == 'IndexedDB.requestDatabaseNames') {
          // securityOrigin 取当前页 origin（P5：配额与库均按 origin 定域）。
          expect(params['securityOrigin'], 'https://a.test');
          return {
            'id': msg['id'],
            'result': {'databaseNames': idbDbs},
          };
        }
        if (method == 'IndexedDB.requestDatabase') {
          final name = '${params['databaseName']}';
          return {
            'id': msg['id'],
            'result': {
              'database': {
                'name': name,
                'version': 1,
                'objectStores': [
                  {'name': 'users', 'keyPath': {'type': 'string'}},
                  {'name': 'logs'},
                ],
              },
            },
          };
        }
        if (method == 'IndexedDB.requestData') {
          requestDataParams = Map<String, dynamic>.from(params);
          final store = '${params['objectStoreName']}';
          return {
            'id': msg['id'],
            'result': {
              'objectStoreDataEntries': [
                {
                  'key': {'type': 'number', 'value': 1},
                  'primaryKey': {'type': 'number', 'value': 1},
                  'value': {
                    'type': 'object',
                    'value': {'id': 1, 'store': store, 'name': '张三'},
                  },
                },
                {
                  'key': {'type': 'number', 'value': 2},
                  'value': {
                    'type': 'object',
                    'value': {'id': 2, 'store': store},
                  },
                },
              ],
              'hasMore': true,
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        final r = await rig.tools.execute('browser_storage_export', {
          'includeIdb': true,
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('登录态已导出'));
        // 列库：25 库仅列前 20（上限 20 库）。
        expect(r.output, contains('IndexedDB 盘点（只读）：库 25 个（仅列前 20）'));
        expect(r.output, contains('[1] db1：objectStores 2 个（users, logs）'));
        expect(r.output, contains('[20] db20'));
        expect(r.output, isNot(contains('[21] db21')));
        // 每库 objectStores 与前 N=50 条记录。
        expect(r.output, contains('users（前 2 条）：'));
        expect(r.output, contains('"name":"张三"'));
        expect(r.output, contains('hasMore，未拉全量'));
        // 分页参数：skipCount=0 / pageSize=50。
        expect(requestDataParams!['skipCount'], 0);
        expect(requestDataParams!['pageSize'], 50);
        // 配额 meta（P5 并入）。
        expect(r.output, contains('配额 meta：usage 12345 B / quota 500000000 B'));
        // 库数上限：requestDatabase 恰 20 次。
        expect(rig.srv.allOf('IndexedDB.requestDatabase'), hasLength(20));
        // 只读不写：IndexedDB 域仅三类读命令。
        final idbMethods =
            rig.srv.sent.map((m) => '${m['method'] ?? ''}').where((m) => m.startsWith('IndexedDB.')).toSet();
        expect(
          idbMethods.difference({
            'IndexedDB.requestDatabaseNames',
            'IndexedDB.requestDatabase',
            'IndexedDB.requestData',
          }),
          isEmpty,
        );
      } finally {
        await rig.stop();
      }
    });

    test('单值序列化 ≤2KB 截断（超长记录不整包进输出）', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        final chained = exportChainResponse(msg);
        if (chained != null) return chained;
        final expr = method == 'Runtime.evaluate'
            ? '${(msg['params'] as Map)['expression'] ?? ''}'
            : '';
        if (method == 'Runtime.evaluate' && expr.trim() == 'location.origin') {
          return {
            'id': msg['id'],
            'result': {
              'result': {'type': 'string', 'value': 'https://a.test'},
            },
          };
        }
        if (method == 'Storage.getUsageAndQuota') {
          return {'id': msg['id'], 'result': const {}};
        }
        if (method == 'IndexedDB.requestDatabaseNames') {
          return {
            'id': msg['id'],
            'result': {'databaseNames': ['big']},
          };
        }
        if (method == 'IndexedDB.requestDatabase') {
          return {
            'id': msg['id'],
            'result': {
              'database': {
                'name': 'big',
                'objectStores': [
                  {'name': 'blobs'},
                ],
              },
            },
          };
        }
        if (method == 'IndexedDB.requestData') {
          return {
            'id': msg['id'],
            'result': {
              'objectStoreDataEntries': [
                {
                  'key': {'type': 'number', 'value': 1},
                  'value': {
                    'type': 'string',
                    'value': 'A' * 3000,
                  },
                },
              ],
              'hasMore': false,
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        final r = await rig.tools.execute('browser_storage_export', {
          'includeIdb': true,
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('…（已截断）'));
        // 超长尾巴不进输出（2KB 截断口径）。
        expect(r.output, isNot(contains('A' * 2500)));
      } finally {
        await rig.stop();
      }
    });

    test('总输出 64KB 预算截断并标注（ok 不回退）', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        final chained = exportChainResponse(msg);
        if (chained != null) return chained;
        final expr = method == 'Runtime.evaluate'
            ? '${(msg['params'] as Map)['expression'] ?? ''}'
            : '';
        if (method == 'Runtime.evaluate' && expr.trim() == 'location.origin') {
          return {
            'id': msg['id'],
            'result': {
              'result': {'type': 'string', 'value': 'https://a.test'},
            },
          };
        }
        if (method == 'Storage.getUsageAndQuota') {
          return {'id': msg['id'], 'result': const {}};
        }
        if (method == 'IndexedDB.requestDatabaseNames') {
          return {
            'id': msg['id'],
            'result': {'databaseNames': ['d1', 'd2']},
          };
        }
        if (method == 'IndexedDB.requestDatabase') {
          return {
            'id': msg['id'],
            'result': {
              'database': {
                'name': 'd',
                'objectStores': [
                  {'name': 's'},
                ],
              },
            },
          };
        }
        if (method == 'IndexedDB.requestData') {
          return {
            'id': msg['id'],
            'result': {
              'objectStoreDataEntries': [
                {
                  'key': {'type': 'number', 'value': 1},
                  'value': {'type': 'string', 'value': 'x' * 500},
                },
              ],
              'hasMore': false,
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      // 预算注入缩小值（默认 64KB 不便造满），同 storageStateMaxBytes 先例。
      rig.svc.idbOutputMaxBytes = 600;
      try {
        final r = await rig.tools.execute('browser_storage_export', {
          'includeIdb': true,
        });
        expect(r.ok, isTrue, reason: '截断不回退 ok（登录态导出主结果已成功）');
        expect(r.output, contains('超出 64KB 输出预算已截断'));
        // 导出文件本体不受盘点截断影响。
        expect(r.output, contains('登录态已导出'));
      } finally {
        await rig.stop();
      }
    });

    test('experimental 域不可用优雅降级（不抛错，配额 meta 仍在）', () async {
      final rig = await _Rig().start((msg) {
        final method = '${msg['method'] ?? ''}';
        final chained = exportChainResponse(msg);
        if (chained != null) return chained;
        final expr = method == 'Runtime.evaluate'
            ? '${(msg['params'] as Map)['expression'] ?? ''}'
            : '';
        if (method == 'Runtime.evaluate' && expr.trim() == 'location.origin') {
          return {
            'id': msg['id'],
            'result': {
              'result': {'type': 'string', 'value': 'https://a.test'},
            },
          };
        }
        if (method == 'Storage.getUsageAndQuota') {
          return {
            'id': msg['id'],
            'result': {'usage': 7, 'quota': 99},
          };
        }
        if (method == 'IndexedDB.requestDatabaseNames') {
          // 老内核/未开放 experimental 域：方法不存在。
          return {
            'id': msg['id'],
            'error': {
              'code': -32601,
              'message': "'IndexedDB.requestDatabaseNames' wasn't found",
            },
          };
        }
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        final r = await rig.tools.execute('browser_storage_export', {
          'includeIdb': true,
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('该页面/内核不支持 IndexedDB 域'));
        expect(r.output, contains('配额 meta：usage 7 B / quota 99 B'));
        // 降级不再逐库拉取。
        expect(rig.srv.allOf('IndexedDB.requestDatabase'), isEmpty);
      } finally {
        await rig.stop();
      }
    });

    test('默认不采：includeIdb 缺省无 IndexedDB 命令、无盘点段', () async {
      final rig = await _Rig().start((msg) {
        final chained = exportChainResponse(msg);
        if (chained != null) return chained;
        return {'id': msg['id'], 'result': const {}};
      });
      try {
        final r = await rig.tools.execute('browser_storage_export', const {});
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, isNot(contains('IndexedDB')));
        expect(
          rig.srv.sent
              .where((m) => '${m['method'] ?? ''}'.startsWith('IndexedDB.')),
          isEmpty,
        );
      } finally {
        await rig.stop();
      }
    });
  });
}
