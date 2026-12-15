import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/tool_registry.dart' show ToolArgs;

void main() {
  void expectRejected(String tool, Map<String, dynamic> args) {
    dynamic checked;
    expect(
      () => checked = ToolArgs.validate(tool, args),
      returnsNormally,
      reason: '$tool 非有限数值必须转成校验失败，不得抛异常',
    );
    expect(checked.ok, isFalse, reason: '$tool 应拒绝 $args');
    expect(checked.error, isNotEmpty);
  }

  group('工具数值参数非有限值统一拒绝', () {
    test('通用整数与屏幕坐标不抛 UnsupportedError', () {
      for (final value in [
        double.nan,
        double.infinity,
        double.negativeInfinity,
      ]) {
        expectRejected('read_file', {'path': 'a.dart', 'offset': value});
        expectRejected('read_file', {'path': 'a.dart', 'limit': value});
        expectRejected('computer_click', {'x': value, 'y': 0});
        expectRejected('browser_touch', {'action': 'tap', 'x': value, 'y': 0});
      }
    });

    test('浏览器与计算机手工数值转换同样拒绝', () {
      expectRejected('browser_eval', {'js': '1', 'contextId': double.nan});
      expectRejected('browser_pdf', {'scale': double.nan});
      expectRejected('browser_pdf', {'scale': double.infinity});
      expectRejected('browser_pdf', {'scale': 3.0});
      expectRejected('browser_pdf', {'marginTop': double.negativeInfinity});
      expectRejected('browser_screenshot', {'quality': double.nan});
      expectRejected('browser_heap_diff', {
        'action': 'start',
        'topN': double.nan,
      });
      expectRejected('computer_click', {
        'x': 0,
        'y': 0,
        'times': double.infinity,
      });
      expectRejected('computer_key', {'keys': 'a', 'holdMs': double.nan});
      expectRejected('computer_wait', {'ms': double.infinity});
      expectRejected('browser_cookies', {
        'action': 'set',
        'name': 'n',
        'value': 'v',
        'url': 'https://example.com',
        'expires': double.nan,
      });
      expectRejected('browser_route', {
        'action': 'add',
        'pattern': '*',
        'ruleAction': 'fulfill',
        'status': double.infinity,
      });
    });

    test('合法有限值保持原有通过行为', () {
      expect(
        ToolArgs.validate('read_file', {'path': 'a.dart', 'offset': 2}).ok,
        isTrue,
      );
      expect(
        ToolArgs.validate('computer_click', {'x': 100, 'y': 200}).ok,
        isTrue,
      );
      expect(
        ToolArgs.validate('browser_pdf', {'scale': 1.5, 'marginTop': 0.2}).ok,
        isTrue,
      );
      expect(
        ToolArgs.validate('browser_touch', {
          'action': 'tap',
          'x': 1.5,
          'y': 2,
        }).ok,
        isTrue,
      );
    });
  });
}
