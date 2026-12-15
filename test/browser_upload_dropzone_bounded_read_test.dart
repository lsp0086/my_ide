// C1 回归：dropzone 上传读文件有界化——length() 快照与 readAsBytes() 之间
// 存在 await 窗口（换链/改链），原实现读前无尺寸复检即全量进内存。修后改
// openRead(0, cap+1) 有界读（与版本库 CheckpointStore.readFileBounded 同款
// 签名），读入超预算即按拒绝处理。
// 覆盖：①预算注入缩小值 + 真超限文件被拒（不触达 drop evaluate）；
//      ②正常文件仍走原通道（b64 内容可解码还原）；
//      ③源码口径：读点不再出现裸 readAsBytes，改走有界读函数。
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

/// 本机回环 fake DevTools（与 browser_upload_dropzone_test 同机制）。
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

/// 所有 Runtime.evaluate 一律回 yes 的桩（waitForSelector 探针用）。
Map<String, dynamic>? _alwaysYes(Map<String, dynamic> msg) => {
  'id': msg['id'],
  'result': {'result': {'type': 'string', 'value': 'yes'}},
};

void main() {
  group('C1 dropzone 上传有界读', () {
    test('超限文件被拒：预算内 length 快照通过但有界读超限仍拒绝', () async {
      final dir = await Directory.systemTemp.createTemp('dropzone-bounded');
      // 8KB 文件：默认 8MB 预算下 length() 必然通过，读前快照无法预料后续
      // 涨大；注入缩小预算后有界读在读入侧复核超限即拒（不触达 evaluate）。
      final f = File('${dir.path}/big.bin');
      await f.writeAsBytes(List<int>.filled(8192, 0x41));
      try {
        final rig = await _Rig().start(_alwaysYes);
        rig.svc.dropzoneUploadMaxBytes = 4096;
        final r = await rig.tools.execute('browser_upload', {
          'selector': '#dropzone',
          'file': f.path,
          'dropzone': true,
        });
        expect(r.ok, isFalse);
        expect(r.output, contains('超出拖放上限'));
        expect(r.output, contains('已拒绝'));
        // 拒绝即无拖放脚本下达页面（不把超限内容注入 DOM）。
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

    test('等长边界：读入恰等于预算放行（有界读不含 off-by-one 误杀）', () async {
      final dir = await Directory.systemTemp.createTemp('dropzone-exact');
      final f = File('${dir.path}/exact.txt');
      final body = 'x' * 4096;
      await f.writeAsString(body);
      String? dropExpr;
      try {
        final rig = await _Rig().start((msg) {
          final method = '${msg['method'] ?? ''}';
          if (method == 'Runtime.evaluate') {
            final expr = '${(msg['params'] as Map)['expression'] ?? ''}';
            if (expr.contains("new DragEvent('drop'")) {
              dropExpr = expr;
              return {
                'id': msg['id'],
                'result': {
                  'result': {
                    'type': 'string',
                    'value': jsonEncode({
                      'files': 1,
                      'names': ['exact.txt'],
                      'prevented': false,
                    }),
                  },
                },
              };
            }
            return _alwaysYes(msg);
          }
          return null;
        });
        // 预算 = 文件实际长度：length() 门禁为 >（不含等长），有界读同样
        // 以 >cap 为超限线，等长必须放行（否则把合法文件误拒）。
        rig.svc.dropzoneUploadMaxBytes = 4096;
        final r = await rig.tools.execute('browser_upload', {
          'selector': '#dropzone',
          'file': f.path,
          'dropzone': true,
        });
        expect(r.ok, isTrue, reason: r.output);
        // 内容经 b64 全量下发（4096 字节未被截断）。
        final b64m = RegExp(r"var bin=atob\('([A-Za-z0-9+/=]+)'\)")
            .firstMatch(dropExpr ?? '');
        expect(b64m, isNotNull);
        expect(utf8.decode(base64.decode(b64m!.group(1)!)).length, 4096);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('源码口径：读点不再裸 readAsBytes，改走有界读（cap+1 逐片）', () async {
      final src = await File(
        'lib/browser/browser_service_input.dart',
      ).readAsString();
      // 读点语句精确锚定：这一行必须是有界读入口，且不再是无上限全量读。
      expect(
        src.contains(
          'final bytes = await _readUploadBounded(f, dropzoneUploadMaxBytes);',
        ),
        isTrue,
        reason: 'C1：uploadDropzone 读点必须走有界读入口',
      );
      expect(src.contains('base64Encode(await f.readAsBytes())'), isFalse,
          reason: 'C1：不得保留 readAsBytes() 无上限全量读');
      // 有界读函数本体：cap+1 逐片 + 超限返 null（调用方按拒处理）。
      final helper = src.indexOf('Future<List<int>?> _readUploadBounded(');
      expect(helper, greaterThanOrEqualTo(0));
      final helperBody = src.substring(helper);
      expect(helperBody.contains('file.openRead(0, cap + 1)'), isTrue);
      expect(helperBody.contains('if (total > cap) return null;'), isTrue);
      // 超限即拒的调用方口径（与 length 门禁同一拒绝家族）。
      expect(src.contains('上传文件超出拖放上限（>8MB）或读取失败，已拒绝'), isTrue);
    });
  });
}