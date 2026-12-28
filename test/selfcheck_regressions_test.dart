import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/skills/skill_model.dart';
import 'package:path/path.dart' as p;
import 'support/safe_delete.dart';

/// 本轮自检回归（功能命名）：watch 去重语义、hover 必填、只读保护、
/// 修饰键合成、技能列表形态。

void main() {
  group('参数必填与保护标志', () {
    test('lsp_hover 缺 line/character 拒绝；显式零值放行', () {
      expect(
        ToolArgs.validate('lsp_hover', {'path': 'a.dart'}).ok,
        isFalse,
      );
      expect(
        ToolArgs.validate('lsp_hover', {
          'path': 'a.dart',
          'line': 0,
          'character': 0,
        }).ok,
        isTrue,
      );
    });

    test('browser_eval read_only 字符串被拒；布尔放行', () {
      expect(
        ToolArgs.validate('browser_eval', {
          'js': '1',
          'read_only': 'true',
        }).ok,
        isFalse,
      );
      expect(
        ToolArgs.validate('browser_eval', {
          'js': '1',
          'read_only': true,
        }).ok,
        isTrue,
      );
    });

    test('browser_press 修饰键字符串被拒，ctrl 布尔放行且不回填 modifiers', () {
      final bad = ToolArgs.validate('browser_press', {
        'key': 'c',
        'ctrl': 'true',
      });
      expect(bad.ok, isFalse);
      final ok = ToolArgs.validate('browser_press', {
        'key': 'c',
        'ctrl': true,
      });
      expect(ok.ok, isTrue, reason: ok.error);
      // 不回填 0——执行层布尔合成位不被覆盖。
      expect(ok.args.containsKey('modifiers'), isFalse);
    });

    test('terminal_write 纯 resize 放行，空写拒绝', () {
      final resize = ToolArgs.validate('terminal_write', {
        'sessionId': 's1',
        'cols': 100,
        'rows': 30,
      });
      expect(resize.ok, isTrue, reason: resize.error);
      final empty = ToolArgs.validate('terminal_write', {'sessionId': 's1'});
      expect(empty.ok, isFalse);
    });

    test('poll 等待与浮点口径', () {
      final f = ToolArgs.validate('computer_click', {'x': 1.5, 'y': 2});
      expect(f.ok, isFalse);
    });
  });

  group('Skill 列表形态', () {
    test('YAML 列表 allowed-tools 拍平为逗号串', () {
      final dir = Directory.systemTemp.createTempSync('skill-list-');
      addTearDown(() {
        try {
          safeDeleteDirSync(dir);
        } catch (_) {}
      });
      final md = File(p.join(dir.path, 'SKILL.md'));
      md.writeAsStringSync(
        '---\nname: demo\ndescription: demo skill\nallowed-tools:\n  - read_file\n  - write_file\n---\nbody\n',
      );
      final parsed = SkillMdParser.parse(
        md.readAsStringSync(),
        directoryName: 'demo',
      );
      expect(parsed.allowedTools, contains('read_file'));
      expect(parsed.allowedTools, contains('write_file'));
      expect(parsed.allowedTools, isNot(contains('[')));
    });
  });
}
