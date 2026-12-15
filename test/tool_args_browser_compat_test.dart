// A3：schema↔ToolArgs 不一致回归——ToolArgs.validate 此前比 schema/工具层
// 严苛，合法调用形态被 Registry 误拒（调用即"未知/缺参"，模型收到误导性
// 报错后重试或放弃）。本文件按子项锁定"合法新形态放行 + 旧非法形态仍拒"：
// a) browser_fill fields 批量（selector 非必需）；
// b) browser_click/scroll/hover/select/upload 的 ref 二选一（selector 非必需）；
// c) browser_drag fromRef/toRef 双端二选一；
// d) browser_emulate kind 补齐 idle/csp/cache/script/orientation/vision/virtualTime；
// e) browser_screenshot format 放行 webp。
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/tool_registry.dart';

void main() {
  group('A3-a browser_fill fields 批量', () {
    test('fields 非空数组时 selector 非必需（批量放行）', () {
      final r = ToolArgs.validate('browser_fill', {
        'fields': [
          {'selector': '#user', 'text': 'alice'},
          {'ref': 'e12', 'text': 'secret'},
        ],
      });
      expect(r.ok, isTrue, reason: r.error);
    });

    test('缺 selector 又缺 fields 仍拒（单字段必须有定位）', () {
      final r = ToolArgs.validate('browser_fill', {'text': 'alice'});
      expect(r.ok, isFalse);
      expect(r.error, contains('selector'));
    });

    test('空 fields 数组不豁免 selector（无定位仍拒）', () {
      final r = ToolArgs.validate('browser_fill', {
        'fields': <dynamic>[],
        'text': 'alice',
      });
      expect(r.ok, isFalse);
      expect(r.error, contains('selector'));
    });
  });

  group('A3-b ref 与 selector 二选一', () {
    test('browser_click 仅 ref 放行；两者全缺仍拒', () {
      expect(ToolArgs.validate('browser_click', {'ref': 'e7'}).ok, isTrue);
      expect(ToolArgs.validate('browser_click', {'selector': '#ok'}).ok, isTrue);
      final bad = ToolArgs.validate('browser_click', {'force': true});
      expect(bad.ok, isFalse);
      expect(bad.error, contains('selector'));
    });

    test('browser_select 仅 ref 放行；两者全缺仍拒', () {
      expect(ToolArgs.validate('browser_select', {'ref': 'e7'}).ok, isTrue);
      final bad = ToolArgs.validate('browser_select', {'value': 'v'});
      expect(bad.ok, isFalse);
      expect(bad.error, contains('selector'));
    });

    test('browser_upload 仅 ref 放行；两者全缺仍拒，file 恒必需', () {
      expect(
        ToolArgs.validate('browser_upload', {'ref': 'e7', 'file': 'a.png'}).ok,
        isTrue,
      );
      final missingSel =
          ToolArgs.validate('browser_upload', {'file': 'a.png'});
      expect(missingSel.ok, isFalse);
      expect(missingSel.error, contains('selector'));
      final missingFile = ToolArgs.validate('browser_upload', {'ref': 'e7'});
      expect(missingFile.ok, isFalse);
      expect(missingFile.error, contains('file'));
    });

    test('browser_scroll/browser_hover 仅 ref 放行；两者全缺仍拒', () {
      expect(ToolArgs.validate('browser_scroll', {'ref': 'e7'}).ok, isTrue);
      expect(ToolArgs.validate('browser_hover', {'ref': 'e7'}).ok, isTrue);
      expect(ToolArgs.validate('browser_scroll', {}).ok, isFalse);
      expect(ToolArgs.validate('browser_hover', {}).ok, isFalse);
      final bad = ToolArgs.validate('browser_hover', {});
      expect(bad.error, contains('selector'));
    });
  });

  group('A3-c browser_drag 双端 ref/selector 二选一', () {
    test('from/to 与 fromRef/toRef 均放行（含混合形态）', () {
      expect(
        ToolArgs.validate('browser_drag', {'from': '#a', 'to': '#b'}).ok,
        isTrue,
      );
      expect(
        ToolArgs.validate('browser_drag', {'fromRef': 'e1', 'toRef': 'e2'}).ok,
        isTrue,
      );
      expect(
        ToolArgs.validate('browser_drag', {'from': '#a', 'toRef': 'e2'}).ok,
        isTrue,
        reason: '工具层按端覆盖（from|fromRef），混合形态同样有效',
      );
    });

    test('任一端无定位仍拒', () {
      final onlyStart = ToolArgs.validate('browser_drag', {'fromRef': 'e1'});
      expect(onlyStart.ok, isFalse);
      expect(onlyStart.error, contains('browser_drag'));
      final nothing = ToolArgs.validate('browser_drag', {});
      expect(nothing.ok, isFalse);
      expect(nothing.error, contains('browser_drag'));
    });
  });

  group('A3-d browser_emulate kind 补齐', () {
    test('新增 7 档 kind 放行（与 schema/工具层一致）', () {
      for (final kind in const [
        'idle',
        'csp',
        'cache',
        'script',
        'orientation',
        'vision',
        'virtualTime',
      ]) {
        final r = ToolArgs.validate('browser_emulate', {'kind': kind});
        expect(r.ok, isTrue, reason: '$kind 应放行：${r.error}');
      }
    });

    test('未知 kind 仍拒', () {
      final r = ToolArgs.validate('browser_emulate', {'kind': 'bogus'});
      expect(r.ok, isFalse);
      expect(r.error, contains('kind 非法'));
    });
  });

  group('A3-e browser_screenshot webp', () {
    test('format=webp 放行；未知格式仍拒', () {
      expect(ToolArgs.validate('browser_screenshot', {'format': 'webp'}).ok,
          isTrue);
      expect(ToolArgs.validate('browser_screenshot', {'format': 'jpeg'}).ok,
          isTrue);
      final bad = ToolArgs.validate('browser_screenshot', {'format': 'gif'});
      expect(bad.ok, isFalse);
      expect(bad.error, contains('webp'));
    });
  });
}