// C3 browser_upload dropzone=true 拖放区上传回归：读本地文件（≤8MB，zone
// 门禁同口径）→ Runtime.evaluate 在页面合成 File+DataTransfer → 对目标元素
// 派发 DragEvent('drop')；evaluate 脚本含 File/DataTransfer/drop 构造、
// 目标元素缺失报错、超限拒绝、未 preventDefault 输出提示。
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
    Map<String, dynamic>? Function(Map<String, dynamic> msg) onMessage, {
    String? rootPath,
  }) async {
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
    tools = AgentBrowserTools(service: svc, rootPath: rootPath);
    return this;
  }

  Future<void> stop() async {
    await tools.dispose();
    await svc.dispose();
    await srv.stop();
  }
}

/// 从 evaluate 表达式还原 b64 meta payload（jsPayloadPrefixForTest 信封：
/// `atob('<b64>')` → JSON）。
Map<dynamic, dynamic> _payloadOf(String expression) {
  final m = RegExp(r"atob\('([A-Za-z0-9+/=]+)'\)").firstMatch(expression);
  expect(m, isNotNull, reason: 'evaluate 须走 b64 信封通道');
  return jsonDecode(utf8.decode(base64.decode(m!.group(1)!))) as Map;
}

void main() {
  group('C3 browser_upload dropzone 拖放区上传', () {
    test('evaluate 脚本含 File/DataTransfer/drop 构造，页面回执 prevented 输出', () async {
      final dir = await Directory.systemTemp.createTemp('dropzone-test');
      final f = File('${dir.path}/note.txt');
      await f.writeAsString('拖放内容 hello');
      Map<String, dynamic>? evalExpr;
      try {
        final rig = await _Rig().start((msg) {
          final method = '${msg['method'] ?? ''}';
          if (method == 'Runtime.evaluate') {
            final expr = '${(msg['params'] as Map)['expression'] ?? ''}';
            if (expr.contains("new DragEvent('drop'")) {
              evalExpr = {'expression': expr};
              return {
                'id': msg['id'],
                'result': {
                  'result': {
                    'type': 'string',
                    'value': jsonEncode({
                      'files': 1,
                      'names': ['note.txt'],
                      'prevented': false,
                    }),
                  },
                },
              };
            }
            // waitForSelector 轮询等探针统一回 yes。
            return {
              'id': msg['id'],
              'result': {
                'result': {'type': 'string', 'value': 'yes'},
              },
            };
          }
          return {'id': msg['id'], 'result': const {}};
        });
        final r = await rig.tools.execute('browser_upload', {
          'selector': '#dropzone',
          'file': f.path,
          'dropzone': true,
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('拖放上传'));
        expect(r.output, contains('文件数 1'));
        // 未 preventDefault → 输出提示（可能未挂 drop 处理器）。
        expect(r.output, contains('未 preventDefault drop'));
        // evaluate 脚本构造断言：File/DataTransfer/DragEvent(drop) + 事件参数。
        final expr = evalExpr!['expression'] as String;
        expect(expr, contains('new File([bytes],a.name,{type:a.type})'));
        expect(expr, contains('new DataTransfer()'));
        expect(expr, contains('dt.items.add(file)'));
        expect(
          expr,
          contains(
            "new DragEvent('drop',{dataTransfer:dt,bubbles:true,cancelable:true})",
          ),
        );
        expect(expr, contains('el.dispatchEvent(ev)'));
        expect(expr, contains('prevented:ev.defaultPrevented'));
        // meta payload：selector/文件名/MIME（txt→text/plain）。
        final payload = _payloadOf(expr);
        expect(payload['s'], '#dropzone');
        expect(payload['name'], 'note.txt');
        expect(payload['type'], 'text/plain');
        // 文件内容经 base64 下发（可解码还原原文）。
        final b64m =
            RegExp(r"var bin=atob\('([A-Za-z0-9+/=]+)'\)").firstMatch(expr);
        expect(b64m, isNotNull);
        expect(
          utf8.decode(base64.decode(b64m!.group(1)!)),
          '拖放内容 hello',
        );
        // 拖放路径不触 DOM.setFileInputFiles。
        expect(rig.srv.allOf('DOM.setFileInputFiles'), isEmpty);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('目标元素缺失报错（页面侧 no such element 显错不谎报成功）', () async {
      final dir = await Directory.systemTemp.createTemp('dropzone-test');
      final f = File('${dir.path}/a.txt');
      await f.writeAsString('x');
      try {
        final rig = await _Rig().start((msg) {
          final method = '${msg['method'] ?? ''}';
          if (method == 'Runtime.evaluate') {
            final expr = '${(msg['params'] as Map)['expression'] ?? ''}';
            if (expr.contains("new DragEvent('drop'")) {
              return {
                'id': msg['id'],
                'result': {
                  'result': {'type': 'string', 'value': 'no such element'},
                },
              };
            }
            return {
              'id': msg['id'],
              'result': {
                'result': {'type': 'string', 'value': 'yes'},
              },
            };
          }
          return {'id': msg['id'], 'result': const {}};
        });
        final r = await rig.tools.execute('browser_upload', {
          'selector': '#missing',
          'file': f.path,
          'dropzone': true,
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('元素未出现'));
        expect(r.output, contains('#missing'));
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('超限拒绝：文件 >8MB（预算注入缩小值）不触达 evaluate', () async {
      final dir = await Directory.systemTemp.createTemp('dropzone-test');
      final f = File('${dir.path}/big.bin');
      await f.writeAsBytes(List<int>.filled(2048, 0x41));
      try {
        final rig = await _Rig().start((msg) {
          final method = '${msg['method'] ?? ''}';
          if (method == 'Runtime.evaluate') {
            return {
              'id': msg['id'],
              'result': {
                'result': {'type': 'string', 'value': 'yes'},
              },
            };
          }
          return {'id': msg['id'], 'result': const {}};
        });
        // 上限注入缩小值（默认 8MB 不便造大文件），同 storageStateMaxBytes 先例。
        rig.svc.dropzoneUploadMaxBytes = 1024;
        final r = await rig.tools.execute('browser_upload', {
          'selector': '#dropzone',
          'file': f.path,
          'dropzone': true,
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('超出拖放上限'));
        expect(r.output, contains('已拒绝'));
        // 拒绝即无 evaluate 拖放脚本发出。
        expect(
          rig.srv
              .allOf('Runtime.evaluate')
              .where(
                (m) =>
                    '${(m['params'] as Map)['expression'] ?? ''}'
                        .contains("new DragEvent('drop'"),
              ),
          isEmpty,
        );
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('zone 门禁：工作区外路径拒绝（rootPath 挂工作区根）', () async {
      final outDir = await Directory.systemTemp.createTemp('dropzone-outside');
      final insideDir =
          await Directory.systemTemp.createTemp('dropzone-inside');
      final outside = File('${outDir.path}/secret.txt');
      await outside.writeAsString('区外内容');
      try {
        final rig = await _Rig().start((msg) {
          final method = '${msg['method'] ?? ''}';
          if (method == 'Runtime.evaluate') {
            return {
              'id': msg['id'],
              'result': {
                'result': {'type': 'string', 'value': 'yes'},
              },
            };
          }
          return {'id': msg['id'], 'result': const {}};
        }, rootPath: insideDir.path);
        final r = await rig.tools.execute('browser_upload', {
          'selector': '#dropzone',
          'file': outside.path,
          'dropzone': true,
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('已拒绝'));
      } finally {
        await outDir.delete(recursive: true);
        await insideDir.delete(recursive: true);
      }
    });
  });
}
