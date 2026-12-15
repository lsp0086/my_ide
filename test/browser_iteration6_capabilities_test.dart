// 迭代规则3 六个能力缺口行为单测：F1 断言 / F2 高亮 / F3 emulate 扩展 /
// F4 操作录制 / F5 trace 洞察 / F6 source-map 栈映射。
// fake CDP 注入机制与 browser_flow_recorder_test 同口径（本机回环 fake
// DevTools，recorder 观测 CDP method/params）。
// ignore_for_file: unused_element_parameter
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_console.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';
import 'package:path/path.dart' as p;

import 'support/safe_delete.dart';

class _FakeEmbedded implements EmbeddedView {
  @override
  Future<void> open(String url) async {}

  @override
  Future<String> eval(String js) async =>
      'e1 [button] Go :: button#go\u00003:1:1';

  @override
  Future<String> renderedText(int maxChars) async => 'hello world page text';

  @override
  Stream<BrowserConsoleEntry> get onConsole => const Stream.empty();

  @override
  Future<void> dispose() async {}
}

/// 门禁全放行（含字面量闸——F6 抓 .map 走回环 fake HTTP 端点）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  String? rejectLiteral(Uri uri) => null;
}

/// 本机回环 fake DevTools（与 browser_flow_recorder_test 同机制独立副本）。
class _FakeDevTools {
  late HttpServer server;
  WebSocket? sock;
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
          final resp = onMessage(msg);
          if (resp != null) ws.add(jsonEncode(resp));
        },
        onError: (_) {},
        onDone: () {},
      );
    });
  }

  Uri get httpUri => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> stop() async {
    try {
      await sock?.close();
    } catch (_) {}
    await server.close(force: true);
  }
}

/// fake CDP rig：recorder 观测 CDP 命令 + evaluate 按 JS 特征分支回值。
class _Rig {
  final List<Map<String, dynamic>> sent = [];
  late _FakeDevTools srv;
  late BrowserService svc;
  late AgentBrowserTools tools;

  /// F1 断言探针回值（JS 路由标记：断言 IIFE 内含 `a.m===`）。
  String assertOut = '{"found":true,"visible":true,"actual":"提交成功"}';

  Future<_Rig> start() async {
    srv = _FakeDevTools();
    srv.onMessage = (msg) {
      if (msg['id'] is int) sent.add(msg);
      final id = msg['id'];
      final method = '${msg['method']}';
      if (method == 'Runtime.evaluate') {
        final params = (msg['params'] as Map?) ?? const {};
        final expr = '${params['expression'] ?? ''}';
        return {
          'id': id,
          'result': {
            'result': {'type': 'string', 'value': _eval(expr)},
          },
        };
      }
      switch (method) {
        case 'DOM.getDocument':
          return {
            'id': id,
            'result': {
              'root': {'nodeId': 1, 'nodeName': '#document'},
            },
          };
        case 'DOM.querySelector':
          return {
            'id': id,
            'result': {'nodeId': 2},
          };
      }
      // Tracing.start 流式档回错误 → service 回落 ReportEvents（F5 行为链）。
      if (method == 'Tracing.start' &&
          '${(msg['params'] as Map?)?['transferMode'] ?? ''}' ==
              'ReturnAsStream') {
        return {
          'id': id,
          'error': {'message': 'no stream support'},
        };
      }
      return {'id': id, 'result': {}};
    };
    await srv.start();
    svc = BrowserService(embedded: _FakeEmbedded(), policy: _AllowAllPolicy());
    final via = await svc.open('https://a.test/');
    expect(via, 'embedded');
    final c = await CdpClient.connect(srv.httpUri);
    svc.attachCdpForTest(c);
    tools = AgentBrowserTools(service: svc);
    return this;
  }

  String _eval(String expr) {
    if (expr.contains('a.m===')) return assertOut;
    if (expr.contains('getElementsByTagName')) return '3:1:1';
    return '1';
  }

  Future<void> stop() async {
    await tools.dispose();
    await svc.dispose();
    await srv.stop();
  }
}

/// 同一 genLine 5 放两个 segment：col 10 → src/app.ts 20:7，
/// col 20 → src/app.ts 30:17（均 0-based）。第二段相对增量均为 10，
/// 用来锁定 Runtime.CallFrame.columnNumber 不得被丢弃。
const _fakeMapJson =
    '{"version":3,"file":"app.js","sources":["src/app.ts"],'
    '"names":[],"mappings":";;;;;UAoBO,UAUU"}';

void main() {
  group('迭代规则3 F1 browser_assert', () {
    test('真断言：visible/text PASS 且 ok:true', () async {
      final rig = await _Rig().start();
      try {
        final visible = await rig.tools.execute('browser_assert', {
          'mode': 'visible',
          'selector': 'button#go',
        });
        expect(visible.ok, isTrue, reason: visible.output);
        expect(visible.output, contains('PASS'));
        final text = await rig.tools.execute('browser_assert', {
          'mode': 'text',
          'selector': 'button#go',
          'expected': '提交成功',
        });
        expect(text.ok, isTrue, reason: text.output);
        expect(text.output, contains('PASS'));
      } finally {
        await rig.stop();
      }
    });

    test('假断言：FAIL 附实际值摘要，ok 仍为 true（不算工具异常）', () async {
      final rig = await _Rig().start();
      try {
        rig.assertOut = '{"found":true,"actual":"按钮不存在文案"}';
        final r = await rig.tools.execute('browser_assert', {
          'mode': 'text',
          'selector': 'button#go',
          'expected': '期望片段',
        });
        expect(r.ok, isTrue, reason: '断言不成立不是工具异常');
        expect(r.output, contains('FAIL'));
        expect(r.output, contains('按钮不存在文案'));
        // 元素不存在同样 FAIL 不抛错。
        rig.assertOut = '{"found":false}';
        final missing = await rig.tools.execute('browser_assert', {
          'mode': 'exists',
          'selector': '#nope',
        });
        expect(missing.ok, isTrue);
        expect(missing.output, contains('FAIL'));
      } finally {
        await rig.stop();
      }
    });
  });

  group('迭代规则3 F2 browser_highlight', () {
    test('Overlay.highlightNode 参数正确；clear 走 hideHighlight', () async {
      final rig = await _Rig().start();
      try {
        final r = await rig.tools.execute('browser_highlight', {
          'selector': 'button#go',
        });
        expect(r.ok, isTrue, reason: r.output);
        final hl = rig.sent
            .where((m) => m['method'] == 'Overlay.highlightNode')
            .toList();
        expect(hl, hasLength(1));
        final params = hl.single['params'] as Map;
        expect(params['nodeId'], 2, reason: '经 DOM.querySelector 解析的 nodeId');
        final cfg = params['highlightConfig'] as Map;
        expect(cfg['showInfo'], isTrue);
        // 只读低扰动：不发 DOM 改写命令；evaluate 仅限健康 ping（'1'），
        // 不注入样式/DOM 改写脚本。
        expect(
          rig.sent.any(
            (m) =>
                '${m['method']}'.startsWith('DOM.setAttribute') ||
                '${m['method']}'.startsWith('DOM.setOuterHTML') ||
                '${m['method']}'.startsWith('DOM.insertBefore'),
          ),
          isFalse,
          reason: '高亮不得改 DOM',
        );
        final evaluates = rig.sent
            .where((m) => m['method'] == 'Runtime.evaluate')
            .map((m) => '${((m['params'] as Map?)?['expression'] ?? '')}')
            .toList();
        expect(
          evaluates.every((e) => e == '1'),
          isTrue,
          reason: '高亮路径除健康 ping 外不应有页内 JS 注入（style 节点等）',
        );
        // 清除。
        final cleared = await rig.tools.execute('browser_highlight', {
          'clear': true,
        });
        expect(cleared.ok, isTrue);
        expect(
          rig.sent.any((m) => m['method'] == 'Overlay.hideHighlight'),
          isTrue,
        );
      } finally {
        await rig.stop();
      }
    });
  });

  group('迭代规则3 F3 browser_emulate vision/virtualTime', () {
    test('两种 kind 的 CDP 参数正确', () async {
      final rig = await _Rig().start();
      try {
        final vision = await rig.tools.execute('browser_emulate', {
          'kind': 'vision',
          'type': 'deuteranopia',
        });
        expect(vision.ok, isTrue, reason: vision.output);
        final vSent = rig.sent
            .where(
              (m) => m['method'] == 'Emulation.setEmulatedVisionDeficiency',
            )
            .toList();
        expect(vSent, hasLength(1));
        expect((vSent.single['params'] as Map)['type'], 'deuteranopia');

        final vt = await rig.tools.execute('browser_emulate', {
          'kind': 'virtualTime',
          'virtualTimePolicy': 'advance',
          'budget': 5000,
        });
        expect(vt.ok, isTrue, reason: vt.output);
        final vtSent = rig.sent
            .where((m) => m['method'] == 'Emulation.setVirtualTimePolicy')
            .toList();
        expect(vtSent, hasLength(1));
        final vp = vtSent.single['params'] as Map;
        expect(vp['policy'], 'advance');
        expect(vp['budget'], 5000);

        final pause = await rig.tools.execute('browser_emulate', {
          'kind': 'virtualTime',
          'virtualTimePolicy': 'pause',
        });
        expect(pause.ok, isTrue);
        expect(
          ((rig.sent
                      .where(
                        (m) => m['method'] == 'Emulation.setVirtualTimePolicy',
                      )
                      .toList()
                      .last['params'])
                  as Map)
              .containsKey('budget'),
          isFalse,
          reason: 'pause 不应携带 budget',
        );
        // 非法 type 拒绝不发 CDP。
        final bad = await rig.tools.execute('browser_emulate', {
          'kind': 'vision',
          'type': 'xray',
        });
        expect(bad.ok, isFalse);
      } finally {
        await rig.stop();
      }
    });
  });

  group('迭代规则3 F4 browser_record', () {
    test('落盘产物（帧 jpg + manifest.json）与路径门禁拒绝', () async {
      final root = await Directory.systemTemp.createTemp('f4-record-');
      final srv = _FakeDevTools();
      srv.onMessage = (msg) =>
          msg['id'] is int ? {'id': msg['id'], 'result': {}} : null;
      await srv.start();
      final svc = BrowserService(
        embedded: _FakeEmbedded(),
        policy: _AllowAllPolicy(),
      );
      await svc.open('https://a.test/');
      final c = await CdpClient.connect(srv.httpUri);
      svc.attachCdpForTest(c);
      final tools = AgentBrowserTools(service: svc, rootPath: root.path);
      try {
        final started = await tools.execute('browser_record', {
          'action': 'start',
        });
        expect(started.ok, isTrue, reason: started.output);
        // 直灌帧流（与事件分支同源通道）：2 个真帧 + 1 个 loading 占位。
        svc.addScreencastFrameForTest(
          base64Encode(utf8.encode('fake-jpeg-bytes-1')),
        );
        svc.addScreencastFrameForTest('loading:1700000000');
        svc.addScreencastFrameForTest(
          base64Encode(utf8.encode('fake-jpeg-bytes-2')),
        );
        await pumpEventQueue();
        final stopped = await tools.execute('browser_record', {
          'action': 'stop',
        });
        expect(stopped.ok, isTrue, reason: stopped.output);
        // 消息内路径为 p.relative 产物（Windows 下分隔符为 \），断言前
        // 统一成正斜杠再 contains。
        expect(
          stopped.output.replaceAll(r'\', '/'),
          contains('.my_ide/browser_record'),
        );
        // 产物：2 帧 jpg（占位帧不入盘）+ manifest。
        final recRoot = Directory(
          p.join(root.path, '.my_ide', 'browser_record'),
        );
        final sessions = recRoot.listSync().whereType<Directory>().toList();
        expect(sessions, hasLength(1));
        final f1 = File(p.join(sessions.single.path, 'frame-0001.jpg'));
        final f2 = File(p.join(sessions.single.path, 'frame-0002.jpg'));
        expect(await f1.readAsString(), 'fake-jpeg-bytes-1');
        expect(await f2.readAsString(), 'fake-jpeg-bytes-2');
        final manifest =
            jsonDecode(
                  await File(
                    p.join(sessions.single.path, 'manifest.json'),
                  ).readAsString(),
                )
                as Map<String, dynamic>;
        expect(manifest['url'], 'https://a.test/');
        expect(manifest['frameCount'], 2);
        expect(manifest['startedAt'], isNotEmpty);
      } finally {
        await tools.dispose();
        await svc.dispose();
        await srv.stop();
        await root.delete(recursive: true);
      }

      // 路径门禁：.my_ide/browser_record 预置为区外链接 → start 拒绝
      //（outside 建在工作区根之外，链接指向即真"区外"）。
      final root2 = await Directory.systemTemp.createTemp('f4-gate-');
      final outsideRoot = await Directory.systemTemp.createTemp('f4-gate-out-');
      final outside = Directory(p.join(outsideRoot.path, 'outside'))
        ..createSync();
      await Directory(p.join(root2.path, '.my_ide')).create();
      await Link(
        p.join(root2.path, '.my_ide', 'browser_record'),
      ).create(outside.path);
      final svc2 = BrowserService(
        embedded: _FakeEmbedded(),
        policy: _AllowAllPolicy(),
      );
      await svc2.open('https://a.test/');
      final tools2 = AgentBrowserTools(service: svc2, rootPath: root2.path);
      try {
        final r = await tools2.execute('browser_record', {'action': 'start'});
        expect(r.ok, isFalse);
        expect(r.output, contains('已拒绝'));
        expect(
          await File(p.join(outside.path, 'rec-anything')).exists(),
          isFalse,
        );
      } finally {
        await tools2.dispose();
        await svc2.dispose();
        await root2.delete(recursive: true);
        await outsideRoot.delete(recursive: true);
      }
    });

    test('帧上限：600 帧后截断并摘订阅', () async {
      final dir = await Directory.systemTemp.createTemp('f4-cap-');
      final ctrl = StreamController<String>();
      final sub = ctrl.stream.listen(null);
      final rec = BrowserFrameRecorder(dir: dir, url: '', sub: sub);
      try {
        for (var i = 0; i < BrowserFrameRecorder.maxFrames + 1; i++) {
          rec.accept(base64Encode(utf8.encode('f$i')));
        }
        expect(rec.frames.length, BrowserFrameRecorder.maxFrames);
        expect(rec.capped, isTrue, reason: '达上限须标记截断');
      } finally {
        await sub.cancel();
        await ctrl.close();
        await safeDeleteDir(dir);
      }
      // 601 次真实同步落盘在 Windows CI（杀软实时扫描）远超默认 30s 用例
      // 超时——本用例语义与耗时无关，显式放宽超时（与孤儿进程用例同惯例）。
    }, timeout: const Timeout(Duration(seconds: 120)));
  });

  group('迭代规则3 F5 trace 性能洞察', () {
    test('注入 traceEvents 产出非空 insight（LCP + 长任务归因 + 建议）', () {
      final insight = AgentBrowserToolsCapture.traceInsight([
        {
          'name': 'largestContentfulPaint::Candidate',
          'cat': 'loading,rail,devtools.timeline',
          'ts': 2800000,
          'dur': 0,
        },
        {
          'name': 'RunTask',
          'cat': 'devtools.timeline',
          'ts': 3000000,
          'dur': 120000,
        },
        {
          'name': 'FunctionCall',
          'cat': 'devtools.timeline',
          'ts': 3050000,
          'dur': 100000,
          'data': {'url': 'https://a.test/app.js', 'functionName': 'heavy'},
        },
      ]);
      expect(insight, isNotEmpty);
      final lcp = insight.firstWhere((e) => e['type'] == 'lcp');
      expect('${lcp['atMs']}', '0.0');
      final lt = insight.firstWhere((e) => e['type'] == 'longTasks');
      expect(lt['count'], 1);
      expect('${lt['longest']}', contains('app.js'));
      expect('${lt['longest']}', contains('heavy'));
      expect(
        insight.any(
          (e) => e['type'] == 'advice' && '${e['text']}'.contains('长任务'),
        ),
        isTrue,
      );
      // 无数据：空数组不报错。
      expect(AgentBrowserToolsCapture.traceInsight(const []), isEmpty);
      expect(
        AgentBrowserToolsCapture.traceInsightFromContentForTest('not json{'),
        isEmpty,
      );
    });

    test('行为链：browser_trace end 输出追加 insight 段', () async {
      final rig = await _Rig().start();
      try {
        final s = await rig.tools.execute('browser_trace', {'action': 'start'});
        expect(s.ok, isTrue, reason: s.output);
        rig.svc.traceCollectForTest({
          'value': [
            {
              'name': 'RunTask',
              'cat': 'devtools.timeline',
              'ts': 1000,
              'dur': 90000,
            },
          ],
        });
        final e = await rig.tools.execute('browser_trace', {'action': 'end'});
        expect(e.ok, isTrue, reason: e.output);
        expect(e.output, contains('insight:'));
        expect(e.output, contains('"type":"longTasks"'));
        expect(e.output, contains('"count":1'));
      } finally {
        await rig.stop();
      }
    });
  });

  group('迭代规则3 F6 source-map 栈映射', () {
    test('VLQ 解析：手工映射（gen 5:10 → src/app.ts 21:8）', () {
      final segs = decodeSourceMapMappingsForTest(';;;;;UAoBO');
      expect(segs, hasLength(1));
      expect(segs.single.genLine, 5);
      expect(segs.single.genCol, 10);
      expect(segs.single.srcLine, 20);
      expect(segs.single.srcCol, 7);
      final orig = sourceMapOriginalPosForTest(
        mapJson: _fakeMapJson,
        line: 5,
        col: 0,
      );
      expect(orig, 'src/app.ts:21:8');
      expect(
        sourceMapOriginalPosForTest(mapJson: _fakeMapJson, line: 5, col: 20),
        'src/app.ts:31:18',
        reason: '同一行第二 segment 必须由真实列号选中',
      );
      expect(
        formatCdpCallFrameForTest(const {
          'functionName': 'foo',
          'url': 'https://a.test/app.js',
          'lineNumber': 5,
          'columnNumber': 20,
        }),
        '  at foo https://a.test/app.js:5:20',
      );
      expect(
        formatCdpCallFrameForTest(const {
          'functionName': 'bar',
          'url': 'https://a.test/app.js',
          'lineNumber': 6,
        }),
        '  at bar https://a.test/app.js:6',
        reason: '旧事件缺列不伪造 :0',
      );
    });

    test('mapStack：报错栈顶帧映射回源文件；坏 .map 回退原始栈', () async {
      // fake HTTP 端点供 .map 抓取（好/坏两种内容）。
      final mapServer = await HttpServer.bind('127.0.0.1', 0);
      var badMap = false;
      mapServer.listen((req) async {
        req.response.headers.contentType = ContentType.json;
        req.response.write(badMap ? 'not-json{' : _fakeMapJson);
        await req.response.close();
      });
      final mapUrl = 'http://127.0.0.1:${mapServer.port}/app.js.map';
      final rig = await _Rig().start();
      try {
        // 伪造 exceptionThrown：栈帧 url=app.js line=5（0-based）。
        rig.svc.handleExceptionThrownForTest({
          'params': {
            'exceptionDetails': {
              'text': 'Uncaught',
              'exception': {'description': 'TypeError: boom'},
              'stackTrace': {
                'callFrames': [
                  {
                    'functionName': 'foo',
                    'url': 'https://a.test/app.js',
                    'lineNumber': 5,
                    'columnNumber': 20,
                  },
                ],
              },
            },
          },
        });
        rig.svc.registerScriptSourceMapForTest('https://a.test/app.js', mapUrl);
        final r = await rig.tools.execute('browser_console', {
          'mapStack': true,
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('  at foo https://a.test/app.js:5:20'));
        expect(
          r.output,
          contains('→ original: src/app.ts:31:18'),
          reason: '真实列 20 应选第二 segment，而不是回退第一段',
        );
        // 坏 .map：fail-soft 回退原始栈（无 original 注记，不报工具异常）。
        badMap = true;
        rig.svc.handleExceptionThrownForTest({
          'params': {
            'exceptionDetails': {
              'text': 'Uncaught',
              'exception': {'description': 'TypeError: boom2'},
              'stackTrace': {
                'callFrames': [
                  {
                    'functionName': 'bar',
                    'url': 'https://a.test/app.js',
                    'lineNumber': 6,
                  },
                ],
              },
            },
          },
        });
        final r2 = await rig.tools.execute('browser_console', {
          'mapStack': true,
        });
        expect(r2.ok, isTrue, reason: r2.output);
        expect(r2.output, contains('at bar https://a.test/app.js:6'));
        expect(r2.output, isNot(contains('→ original:')));
      } finally {
        await rig.stop();
        await mapServer.close(force: true);
      }
    });
  });
}
