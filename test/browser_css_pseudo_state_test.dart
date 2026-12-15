// E6 伪类态样式读取（CDP CSS.forcePseudoState，实验性）：
// - pseudo 归一化（:hover / ::before / 裸名 hover / 空值）；
// - CDP 信封参数（CSS.forcePseudoState 的 forcedPseudoClasses + nodeId，
//   CSS.getComputedStyleForNode 的 nodeId）；
// - pseudo 存在走 CDP mock（记录调用序：DOM.getDocument → DOM.querySelector
//   → CSS.forcePseudoState → CSS.getComputedStyleForNode）；
// - CDP 失败/experimental 不支持自动降级 Runtime.evaluate 路径；
// - 无 pseudo 维持原 Runtime.evaluate 路径（不触发 CDP）；
// - schema 的 browser_css 带 pseudo 参数说明。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tool_schemas.dart';
import 'package:my_ide/ai/browser_css_tool.dart';

void main() {
  group('E6 pseudo 归一化与判定', () {
    test('各类书写形态归一，空值视为无 pseudo', () {
      expect(BrowserCssTool.normalizePseudo(':hover'), ':hover');
      expect(BrowserCssTool.normalizePseudo('hover'), ':hover');
      expect(BrowserCssTool.normalizePseudo('::before'), '::before');
      expect(BrowserCssTool.normalizePseudo('  :focus  '), ':focus');
      expect(BrowserCssTool.normalizePseudo(null), isNull);
      expect(BrowserCssTool.normalizePseudo(''), isNull);
      expect(BrowserCssTool.normalizePseudo('   '), isNull);
      expect(BrowserCssTool.hasPseudoForTest(':hover'), isTrue);
      expect(BrowserCssTool.hasPseudoForTest(''), isFalse);
      expect(BrowserCssTool.shouldUseCdpPseudoPathForTest('hover'), isTrue);
      expect(BrowserCssTool.shouldUseCdpPseudoPathForTest(null), isFalse);
    });

    test('CDP 信封参数：forcedPseudoClasses + nodeId', () {
      final force = BrowserCssTool.forcePseudoStateEnvelopeForTest(
        ':hover',
        nodeId: 42,
      );
      expect(force['method'], 'CSS.forcePseudoState');
      expect((force['params'] as Map)['nodeId'], 42);
      expect((force['params'] as Map)['forcedPseudoClasses'], [':hover']);
      // 裸名 hover 同样归一为 :hover。
      final bare = BrowserCssTool.forcePseudoStateEnvelopeForTest(
        'hover',
        nodeId: 7,
      );
      expect((bare['params'] as Map)['forcedPseudoClasses'], [':hover']);
      // 伪元素双冒号保留两个。
      final el = BrowserCssTool.forcePseudoStateEnvelopeForTest(
        '::before',
        nodeId: 7,
      );
      expect((el['params'] as Map)['forcedPseudoClasses'], ['::before']);

      final computed = BrowserCssTool.computedStyleEnvelopeForTest(42);
      expect(computed['method'], 'CSS.getComputedStyleForNode');
      expect((computed['params'] as Map)['nodeId'], 42);
    });
  });

  group('E6 CDP 伪类态读路径', () {
    test('pseudo 存在：按序调用 DOM/CSS 域并读回 computed', () async {
      final calls = <String>[];
      final args = <Map<String, dynamic>?>[];
      final result = await BrowserCssTool.readStyles(
        selector: 'button.cta',
        pseudo: ':hover',
        cdp: (method, params) async {
          calls.add(method);
          args.add(params);
          switch (method) {
            case 'DOM.getDocument':
              return {'root': {'nodeId': 1}};
            case 'DOM.querySelector':
              return {'nodeId': 42};
            case 'CSS.forcePseudoState':
              return const {};
            case 'CSS.getComputedStyleForNode':
              return {
                'computedStyle': [
                  {'name': 'display', 'value': 'flex'},
                  {'name': 'color', 'value': 'rgb(255, 0, 0)'},
                ],
              };
            default:
              return const {};
          }
        },
        evaluateScript: (js) async =>
            throw StateError('伪类态路径不应回落 evaluate'),
      );
      expect(calls, [
        'DOM.getDocument',
        'DOM.querySelector',
        'CSS.forcePseudoState',
        'CSS.getComputedStyleForNode',
        // B1：finally 清理强制态并关 CSS 域（成功路径同样执行）。
        'CSS.forcePseudoState',
        'CSS.disable',
      ]);
      // DOM.querySelector 带 selector 与 root nodeId。
      expect(args[1]!['selector'], 'button.cta');
      expect(args[1]!['nodeId'], 1);
      // forcePseudoState 带归一化 pseudo 与目标 nodeId。
      expect(args[2]!['forcedPseudoClasses'], [':hover']);
      expect(args[2]!['nodeId'], 42);
      // 结果信封与 Runtime 路径同构（format 可统一格式化）。
      final decoded = jsonDecode(result) as Map<String, dynamic>;
      expect(decoded['found'], isTrue);
      expect(decoded['pseudo'], isTrue);
      expect(decoded['nodeId'], 42);
      expect((decoded['styles'] as Map)['display'], 'flex');
      // 格式化输出含伪类态来源标注与样式行。
      final text = BrowserCssTool.format(result)!;
      expect(text, contains('伪类态读取'));
      expect(text, contains('display=flex'));
      expect(text, contains('color=rgb(255, 0, 0)'));
    });

    test('CDP 失败（experimental 不支持）自动降级 evaluate 路径', () async {
      var evaluateCalls = 0;
      final result = await BrowserCssTool.readStyles(
        selector: 'button.cta',
        pseudo: ':hover',
        cdp: (method, params) async {
          if (method == 'CSS.forcePseudoState') {
            // 老内核/experimental 不支持：CDP 侧报错。
            throw StateError('CSS.forcePseudoState was not found');
          }
          if (method == 'DOM.getDocument') {
            return {'root': {'nodeId': 1}};
          }
          if (method == 'DOM.querySelector') return {'nodeId': 42};
          return const {};
        },
        evaluateScript: (js) async {
          evaluateCalls++;
          // 原 Runtime.evaluate 脚本口径。
          expect(js, contains('getComputedStyle'));
          return jsonEncode({
            'found': true,
            'tag': 'button',
            'rect': {'x': 1, 'y': 2, 'w': 3, 'h': 4},
            'styles': {'display': 'block'},
          });
        },
      );
      expect(evaluateCalls, 1, reason: 'CDP 失败必须回落到 evaluate');
      final decoded = jsonDecode(result) as Map<String, dynamic>;
      expect(decoded['pseudo'], isNull, reason: '降级后走原路径信封');
      final text = BrowserCssTool.format(result)!;
      expect(text, contains('display=block'));
    });

    test('querySelector 未命中元素即降级 evaluate 路径', () async {
      var evaluateCalls = 0;
      await BrowserCssTool.readStyles(
        selector: 'button.missing',
        pseudo: ':hover',
        cdp: (method, params) async {
          if (method == 'DOM.getDocument') {
            return {'root': {'nodeId': 1}};
          }
          if (method == 'DOM.querySelector') return {'nodeId': 0};
          return const {};
        },
        evaluateScript: (js) async {
          evaluateCalls++;
          return jsonEncode({'found': false});
        },
      );
      expect(evaluateCalls, 1, reason: 'nodeId 未命中同样降级');
    });

    test('无 pseudo：直接走 Runtime.evaluate 路径，不触发 CDP', () async {
      var cdpCalls = 0;
      var evaluateCalls = 0;
      final result = await BrowserCssTool.readStyles(
        selector: 'a',
        pseudo: null,
        cdp: (method, params) async {
          cdpCalls++;
          return const {};
        },
        evaluateScript: (js) async {
          evaluateCalls++;
          expect(js, contains('document.querySelector("a")'));
          return jsonEncode({
            'found': true,
            'tag': 'a',
            'rect': {'x': 0, 'y': 0, 'w': 1, 'h': 1},
            'styles': {'display': 'inline'},
          });
        },
      );
      expect(cdpCalls, 0, reason: '无 pseudo 不得触发任何 CDP 调用');
      expect(evaluateCalls, 1);
      expect(jsonDecode(result)['found'], isTrue);
    });
  });

  group('E6 schema pseudo 参数', () {
    test('browser_css schema 含 pseudo 参数与降级说明', () {
      final tools = AgentToolSchemas.base();
      final css = tools.firstWhere(
        (t) => '${(t['function'] as Map)['name']}' == 'browser_css',
      );
      final props = (css['function'] as Map)['parameters']
          as Map<String, dynamic>;
      final pseudo = props['properties']!['pseudo'];
      expect(pseudo, isNotNull, reason: 'schema 必须补 pseudo 参数');
      final desc = '${(pseudo as Map)['description']}';
      expect(desc, contains(':hover'));
      expect(desc, contains('CSS.forcePseudoState'));
      expect(desc, contains('降级'), reason: 'schema 需说明降级路径');
      // selector 仍是唯一必填（pseudo 可选）。
      final required = props['required'] as List;
      expect(required, ['selector']);
    });
  });
}