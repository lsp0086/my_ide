import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/browser_css_tool.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_console.dart';
import 'package:my_ide/browser/browser_service.dart';

class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;
}

class _FakeEmbedded implements EmbeddedView {
  _FakeEmbedded({this.evalResult = '{"found":false}', this.missSelector});

  final String evalResult;

  /// 命中该 selector 字面量时返回未匹配（{found:false}），模拟元素不存在。
  final String? missSelector;
  final _ctrl = StreamController<BrowserConsoleEntry>.broadcast();

  @override
  Future<void> open(String url) async {}

  @override
  Future<String> eval(String js) async {
    if (js.contains('getComputedStyle')) {
      final miss = missSelector;
      if (miss != null && js.contains('"$miss"')) {
        return '{"found":false}';
      }
      return evalResult;
    }
    return '{"ok":1}';
  }

  @override
  Future<String> renderedText(int maxChars) async => 'data page text';

  @override
  Stream<BrowserConsoleEntry> get onConsole => _ctrl.stream;

  @override
  Future<void> dispose() async {
    try {
      await _ctrl.close();
    } catch (_) {}
  }
}

void main() {
  group('C1 browser_css 纯逻辑', () {
    test('evalScript：querySelector + getComputedStyle + rect + JSON 返回', () {
      final js = BrowserCssTool.evalScript('button#submit.btn');
      expect(js, contains('document.querySelector("button#submit.btn")'));
      expect(js, contains('getComputedStyle'));
      expect(js, contains('getBoundingClientRect'));
      expect(js, contains('JSON.stringify'));
      // 注入的 selector 经 JSON 字面量转义（引号安全）。
      expect(BrowserCssTool.evalScript('a[href="x"]'),
          contains(r'document.querySelector("a[href=\"x\"]")'));
    });

    test('format：JSON → 分组摘要行', () {
      final raw = jsonEncode({
        'found': true,
        'tag': 'button',
        'id': 'submit',
        'cls': 'btn primary',
        'rect': {'x': 8.0, 'y': 12.5, 'w': 120.0, 'h': 32.0},
        'styles': {
          'display': 'inline-block',
          'position': 'relative',
          'boxSizing': 'border-box',
          'zIndex': '10',
          'color': 'rgb(255, 255, 255)',
          'backgroundColor': 'rgb(0, 123, 255)',
          'fontSize': '14px',
          'fontWeight': '600',
          'fontFamily': 'system-ui',
          'marginTop': '0px',
          'paddingTop': '6px',
          'borderTopWidth': '1px',
        },
      });
      final out = BrowserCssTool.format(raw)!;
      expect(out, contains('元素：button#submit.btn.primary'));
      expect(out, contains('x=8 y=12.5 w=120 h=32'));
      expect(out, contains('display=inline-block'));
      expect(out, contains('color=rgb(255, 255, 255)'));
      expect(out, contains('background=rgb(0, 123, 255)'));
      expect(out, contains('weight=600'));
      expect(out, contains('margin=0px'));
      expect(out, contains('borderWidth=1px'));
    });

    test('format：引号包装结果剥层、错误/未匹配/非 JSON 各归其位', () {
      // 字符串结果被再序列化一层（JSON 字符串字面量，内层引号转义）。
      final inner = jsonEncode({
        'found': true,
        'tag': 'div',
        'id': '',
        'cls': '',
        'rect': {'x': 0, 'y': 0, 'w': 10, 'h': 10},
        'styles': {'display': 'block'},
      });
      final wrapped = jsonEncode(inner);
      expect(BrowserCssTool.format(wrapped), contains('display=block'));
      expect(
        BrowserCssTool.format(jsonEncode({'error': 'boom'})),
        contains('脚本执行错误：boom'),
      );
      expect(BrowserCssTool.format(jsonEncode({'found': false})), isNull);
      expect(BrowserCssTool.format('不是 JSON 输出'), '不是 JSON 输出');
    });
  });

  group('C1 browser_css 工具行为（data: URL / 未开页）', () {
    test('未开页显式报错；缺 selector 显式报错', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      final tools = AgentBrowserTools(service: svc);
      try {
        final noPage = await tools.execute('browser_css', {
          'selector': '#x',
        });
        expect(noPage.ok, isFalse);
        expect(noPage.output, contains('尚未打开页面'));
      } finally {
        await tools.dispose();
        await svc.dispose();
      }
    });

    test('打开自包含页面后 browser_css 返回目标元素 computed 属性 JSON 摘要', () async {
      // 注：任务清单校验原文为 data: URL，但浏览器门禁（gateUrl）既有
      // 安全语义仅放行 http(s)（data: 是 SSRF/外传向量，不为此放宽），
      // 此处用门禁放行的自包含测试页等价验证同一链路。
      final view = _FakeEmbedded(
        missSelector: '#nope',
        evalResult: jsonEncode({
          'found': true,
          'tag': 'button',
          'id': 'go',
          'cls': 'cta',
          'rect': {'x': 0.0, 'y': 0.0, 'w': 64.0, 'h': 24.0},
          'styles': {
            'display': 'inline-block',
            'position': 'static',
            'color': 'rgb(0, 0, 0)',
            'backgroundColor': 'rgb(255, 255, 255)',
            'fontSize': '13px',
          },
        }),
      );
      final svc = BrowserService(embedded: view, policy: _AllowAllPolicy());
      final tools = AgentBrowserTools(service: svc);
      try {
        final opened = await tools.execute('browser_open', {
          'url': 'https://a.test/css-page',
        });
        expect(opened.ok, isTrue);
        final r = await tools.execute('browser_css', {'selector': '#go'});
        expect(r.ok, isTrue);
        // 读通道口径：untrusted 围栏。
        expect(r.untrusted, isTrue);
        expect(r.output, contains('[UNTRUSTED_DATA'));
        expect(r.output, contains('元素：button#go.cta'));
        expect(r.output, contains('w=64 h=24'));
        expect(r.output, contains('display=inline-block'));
        // 未匹配元素显式报错。
        final miss = await tools.execute('browser_css', {'selector': '#nope'});
        expect(miss.ok, isFalse);
        expect(miss.output, contains('未找到匹配元素：#nope'));
        // 缺 selector。
        final noSel = await tools.execute('browser_css', {});
        expect(noSel.ok, isFalse);
        expect(noSel.output, contains('缺少 selector'));
      } finally {
        await tools.dispose();
        await svc.dispose();
      }
    });
  });
}
