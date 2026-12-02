import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// C6 回归：browser_* 已实现参数必须入 schema（模型唯一可见契约）。
/// 此前五处「实现有、schema 无」的参数面漂移：能力空转且回归时易被误删。
/// 校验方式：schema 声明 ⊇ 工具层读取的关键参数（源码口径对照）。

String _read(String rel) => File('lib/ai/$rel').readAsStringSync();

void main() {
  final schemas =
      '${_read('agent_tool_schemas_browser.dart')}${_read('agent_tool_schemas_browser_interact.dart')}';

  test('browser_wait：waitMode/urlPattern 已入 schema', () {
    final impl = _read('agent_browser_tools_nav.dart');
    expect(impl.contains("args['waitMode']"), isTrue);
    expect(impl.contains("args['urlPattern']"), isTrue);
    expect(schemas.contains("'waitMode'"), isTrue);
    expect(schemas.contains("'urlPattern'"), isTrue);
    expect(schemas.contains("'networkIdleEvent'"), isTrue);
  });

  test('browser_snapshot：full/query/regex/boxes 已入 schema', () {
    final impl = _read('agent_browser_tools_read.dart');
    expect(impl.contains("args['full']"), isTrue);
    expect(impl.contains("args['query']"), isTrue);
    expect(impl.contains("args['regex']"), isTrue);
    expect(impl.contains("args['boxes']"), isTrue);
    for (final key in ['full', 'query', 'regex', 'boxes']) {
      expect(schemas.contains("'$key'"), isTrue, reason: '$key 未入 schema');
    }
  });

  test('browser_press：修饰键 ctrl/meta/shift/alt/modifiers 已入 schema', () {
    final impl = _read('agent_browser_tools_interact.dart');
    for (final key in ['ctrl', 'meta', 'shift', 'alt', 'modifiers']) {
      expect(impl.contains("args['$key']"), isTrue, reason: '$key 实现缺失');
      expect(schemas.contains("'$key'"), isTrue, reason: '$key 未入 schema');
    }
  });

  test('browser_fill：sensitive 占位符表（顶层与 fields 项）已入 schema', () {
    final impl = _read('agent_browser_tools_interact.dart');
    expect(impl.contains("args['sensitive']"), isTrue);
    // schema：顶层 sensitive + fields items sensitive。
    final fillBlock = schemas.substring(
      schemas.indexOf("'name': 'browser_fill'"),
      schemas.indexOf("'name': 'browser_press'") > 0
          ? schemas.indexOf("'name': 'browser_fill'") + 6000
          : schemas.length,
    );
    expect(fillBlock.contains("'sensitive'"), isTrue);
  });

  test('browser_emulate：idle/csp/cache/script/orientation 已入 enum', () {
    final impl = _read('agent_browser_tools_emulate.dart');
    for (final kind in ['idle', 'csp', 'cache', 'script', 'orientation']) {
      expect(impl.contains("kind == '$kind'"), isTrue, reason: '$kind 实现缺失');
      expect(schemas.contains("'$kind'"), isTrue, reason: '$kind 未入 schema');
    }
  });
}
