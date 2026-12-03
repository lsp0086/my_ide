// F4 回归：browser_read output_schema 结构化抽取（来源 browser-use
// web-scraping：给定 JSON Schema → 客户端校验 → 落盘 artifacts 并标
// untrusted）。覆盖：schema 非法/越界字段明确错误且仅重试一次；合法
// schema 产物为通过校验的 JSON；回归该工具仍走只读审批档与 untrusted
// 围栏；与 view=ax/帧寻址组合明确拒绝。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/json_schema_validator.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';
import 'package:path/path.dart' as p;

class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

/// 本机回环 fake DevTools：DOMSnapshot 快照 + outerHtml 降级都可控。
class _FakeDevTools {
  _FakeDevTools({this.snapshot = const {}});

  late HttpServer server;
  final List<WebSocket> _socks = [];
  final List<Map<String, dynamic>> sent = [];
  Map<String, dynamic> snapshot;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    final wsBase = 'ws://127.0.0.1:${server.port}';
    server.listen((req) async {
      if (req.uri.path == '/json/version') {
        req.response.headers.contentType = ContentType.json;
        req.response
            .write(jsonEncode({'webSocketDebuggerUrl': '$wsBase/devtools/page/t1'}));
        await req.response.close();
        return;
      }
      if (req.uri.path == '/json/list') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode([
            {
              'id': 't1',
              'type': 'page',
              'url': 'https://a.test/',
              'webSocketDebuggerUrl': '$wsBase/devtools/page/t1',
            },
          ]),
        );
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      _socks.add(ws);
      ws.listen(
        (data) {
          final Map<String, dynamic> msg;
          try {
            msg = jsonDecode('$data') as Map<String, dynamic>;
          } catch (_) {
            return;
          }
          if (msg['id'] != null) sent.add(msg);
          final resp = _respond(msg);
          if (resp != null) {
            try {
              ws.add(jsonEncode(resp));
            } catch (_) {}
          }
        },
        onError: (_) {},
        onDone: () => _socks.remove(ws),
      );
    });
  }

  Map<String, dynamic>? _respond(Map msg) {
    final method = '${msg['method'] ?? ''}';
    final params = (msg['params'] as Map?) ?? const {};
    Map<String, dynamic> ok() => {'id': msg['id'], 'result': const {}};
    switch (method) {
      case 'DOMSnapshot.captureSnapshot':
        return {'id': msg['id'], 'result': Map<String, dynamic>.from(snapshot)};
      case 'Runtime.evaluate':
        final expr = '${params['expression'] ?? ''}';
        if (expr.contains('outerHTML')) {
          return _value(
            msg,
            '<html><body><h1>商品标题</h1><p class="price">19.9</p></body></html>',
          );
        }
        return _value(msg, '1');
      case 'Page.getFrameTree':
        return {
          'id': msg['id'],
          'result': {
            'frameTree': {
              'frame': {'id': 'f1', 'url': 'https://a.test/'},
            },
          },
        };
      default:
        return ok();
    }
  }

  Map<String, dynamic> _value(Map msg, Object? v) => {
        'id': msg['id'],
        'result': {
          'result': {'type': 'string', 'value': v},
        },
      };

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> stop() async {
    for (final s in List.of(_socks)) {
      try {
        await s.close();
      } catch (_) {}
    }
    await server.close(force: true);
  }
}

Map<String, dynamic> _readSnapshot() => {
      'domNodes': [
        {'nodeType': 9, 'nodeName': '#document', 'childNodeIndexes': [1]},
        {'nodeType': 1, 'nodeName': 'HTML', 'childNodeIndexes': [2]},
        {
          'nodeType': 1,
          'nodeName': 'BODY',
          'childNodeIndexes': [3, 5],
        },
        {
          'nodeType': 1,
          'nodeName': 'H1',
          'childNodeIndexes': [4],
        },
        {'nodeType': 3, 'nodeName': '#text', 'nodeValue': '商品标题'},
        {
          'nodeType': 1,
          'nodeName': 'P',
          'attributes': {'class': 'price'},
          'childNodeIndexes': [6],
        },
        {'nodeType': 3, 'nodeName': '#text', 'nodeValue': '19.9'},
      ],
      'layoutTreeNodes': const [],
    };

/// 合法抽取 schema：名称（必填，≤32 字）+ 价格（数值 0~1000）+ 上架（布尔）。
const String kGoodSchemaJson =
    '{"type":"object","properties":{"name":{"type":"string","maxLength":32},'
    '"price":{"type":"number","minimum":0,"maximum":1000},'
    '"listed":{"type":"boolean"}},"required":["name"],'
    '"additionalProperties":false}';

void main() {
  late Directory root;
  late _FakeDevTools srv;
  late BrowserService svc;
  late CdpClient c;
  late AgentBrowserTools tools;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('browser-extract-');
    srv = _FakeDevTools(snapshot: _readSnapshot());
    await srv.start();
    svc = BrowserService(policy: _AllowAllPolicy());
    c = await CdpClient.connect(srv.httpUri);
    svc.attachCdpForTest(c);
    svc.handleMainNavEventForTest('Page.frameNavigated', {
      'frame': {'id': 'main', 'url': 'https://a.test/'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    tools = AgentBrowserTools(service: svc, rootPath: root.path);
  });

  tearDown(() async {
    await tools.dispose();
    await c.close();
    await srv.stop();
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  group('F4 schema 非法 → 明确错误且不读页不落盘', () {
    test('非 JSON 字符串明确拒绝', () async {
      final r = await tools.execute('browser_read', {
        'output_schema': '{not json',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('output_schema 不是合法 JSON'));
    });

    test('根类型非 object/array 明确拒绝', () async {
      final r = await tools.execute('browser_read', {
        'output_schema': '{"type":"string"}',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('output_schema 非法'));
      expect(r.output, contains('根 type 必须是 object 或 array'));
    });

    test('schema 超 8000 字符明确拒绝', () async {
      final r = await tools.execute('browser_read', {
        'output_schema': '{"type":"object","properties":{"x${'y' * 9000}":{"type":"string"}}}',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('output_schema 过长'));
    });

    test('与 view=ax 组合明确拒绝（契约只挂默认文本读）', () async {
      final r = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'view': 'ax',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('暂不支持 view=ax'));
    });

    test('与帧寻址组合明确拒绝', () async {
      final r = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'frameId': 'f1',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('暂不支持 view=ax'));
    });
  });

  group('F4 抽取契约路径（不带 data）', () {
    test('回传 schema + 契约指令 + 页文本，且保持 untrusted 围栏', () async {
      final r = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
      });
      expect(r.ok, isTrue);
      expect(r.untrusted, isTrue, reason: '外部页数据必须标不可信');
      expect(r.output, contains('【结构化抽取契约】'));
      expect(r.output, contains('JSON Schema'));
      expect(r.output, contains('商品标题'), reason: '页文本随契约回传');
      expect(r.output, contains('data'), reason: '契约须指明提交方式');
    });
  });

  group('F4 data 校验路径', () {
    test('合法 data → 产物为通过 schema 校验的 JSON（落盘 artifacts）', () async {
      final data = {
        'name': '商品标题',
        'price': 19.9,
        'listed': true,
      };
      final r = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': data,
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(r.untrusted, isTrue);
      // 产物路径为 p.relative 产物（Windows 下 \），断言前统一分隔符。
      expect(r.output.replaceAll(r'\', '/'), contains('.my_ide/artifacts/'));
      expect(r.output, contains('通过 output_schema 校验'));
      // 产物存在且为通过校验的 JSON。
      final dir = Directory(p.join(root.path, '.my_ide', 'artifacts'));
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).startsWith('extract-'))
          .toList();
      expect(files, hasLength(1));
      final decoded = jsonDecode(files.single.readAsStringSync());
      expect(
        JsonSchemaValidator.validate(
          jsonDecode(kGoodSchemaJson) as Map<String, dynamic>,
          decoded,
        ),
        isEmpty,
        reason: '产物必须通过 schema 校验',
      );
    });

    test('data 为 JSON 字符串同样受理', () async {
      final r = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': '{"name":"商品标题"}',
      });
      expect(r.ok, isTrue, reason: r.output);
    });

    test('缺必填字段 → 明确违规且仅重试一次', () async {
      final first = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': {'price': 1},
      });
      expect(first.ok, isFalse);
      expect(first.output, contains('缺少必填字段：name'));
      expect(first.output, contains('可修正后重试一次'));
      // 第二次仍不合法：明确拒绝并不再受理。
      final second = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': {'price': 1},
      });
      expect(second.ok, isFalse);
      expect(second.output, contains('已重试一次，不再重试'));
      // 第三次同样不再受理（不再空转烧 token）。
      final third = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': {'price': 1},
      });
      expect(third.ok, isFalse);
      expect(third.output, contains('已重试一次，不再重试'));
      // 未落任何产物。
      final dir = Directory(p.join(root.path, '.my_ide', 'artifacts'));
      expect(dir.existsSync(), isFalse, reason: '校验不通过不得落盘');
    });

    test('重试后合法 → 恢复受理并落盘', () async {
      final bad = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': {'price': 1},
      });
      expect(bad.ok, isFalse);
      final good = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': {'name': '商品标题'},
      });
      expect(good.ok, isTrue, reason: good.output);
      final dir = Directory(p.join(root.path, '.my_ide', 'artifacts'));
      expect(
        dir.listSync().whereType<File>().length,
        1,
        reason: '仅合法提交落盘一次',
      );
    });

    test('越界字段（未声明/additionalProperties=false）明确报告', () async {
      final r = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': {
          'name': '商品标题',
          'secret': 'x',
        },
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('含未声明字段（越界字段）：secret'));
    });

    test('数值越界（maximum）明确报告', () async {
      final r = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': {
          'name': '商品标题',
          'price': 9999,
        },
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('不得大于 1000'));
    });

    test('非 JSON 字符串 data 计入重试预算（仅一次）', () async {
      final first = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': 'not-json',
      });
      expect(first.ok, isFalse);
      expect(first.output, contains('不是合法 JSON'));
      final second = await tools.execute('browser_read', {
        'output_schema': kGoodSchemaJson,
        'data': 'not-json',
      });
      expect(second.output, contains('已重试一次，不再重试'));
    });
  });

  group('F4 回归：只读审批档与 untrusted 围栏不变', () {
    test('普通 browser_read（无 schema）仍走快照通道+untrusted 围栏', () async {
      final r = await tools.execute('browser_read', {});
      expect(r.ok, isTrue);
      expect(r.untrusted, isTrue);
      expect(r.output, contains('DOMSnapshot 快照'));
      expect(r.output, contains('商品标题'));
    });

    test('执行入口对失败输出统一包 untrusted 围栏', () async {
      // 不泡页面：当前页未打开时失败同样应被 execute 包围栏。
      final svc2 = BrowserService(policy: _AllowAllPolicy());
      final tools2 = AgentBrowserTools(service: svc2, rootPath: root.path);
      try {
        final r = await tools2.execute('browser_read', {
          'output_schema': kGoodSchemaJson,
          'data': {'price': 1},
        });
        expect(r.ok, isFalse);
        expect(r.untrusted, isTrue, reason: '失败输出同样进 untrusted 围栏');
      } finally {
        await tools2.dispose();
      }
    });

    test('源码口径：browser_read 仍在 registry 只读直达集；schema 已声明新参数', () {
      final exec = File('lib/ai/tool_registry_execute.dart').readAsStringSync();
      expect(exec.contains("case 'browser_read':"), isTrue,
          reason: 'browser_read 必须仍在 registry 只读直达集（无新增审批面）');
      final schemas = File('lib/ai/agent_tool_schemas_browser.dart')
          .readAsStringSync();
      final block = schemas.substring(
        schemas.indexOf("'name': 'browser_read'"),
        schemas.indexOf("'name': 'browser_snapshot'"),
      );
      expect(block.contains("'output_schema'"), isTrue);
      expect(block.contains("'data'"), isTrue);
    });
  });
}