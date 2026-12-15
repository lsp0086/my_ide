// S5-11 设置同步去重：纯函数快照用例 + 源码断言。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/main.dart';

void main() {
  group('消费键快照纯函数', () {
    test('相同消费键快照相等，不同键不等', () {
      final a = settingsConsumedForTest(
        themeMode: ThemeMode.dark,
        highlightStyleId: 'atom-one-dark',
      );
      final b = settingsConsumedForTest(
        themeMode: ThemeMode.dark,
        highlightStyleId: 'atom-one-dark',
      );
      expect(a, b);
      final c = settingsConsumedForTest(
        themeMode: ThemeMode.light,
        highlightStyleId: 'atom-one-dark',
      );
      expect(a == c, isFalse);
      final d = settingsConsumedForTest(
        themeMode: ThemeMode.dark,
        highlightStyleId: 'github',
      );
      expect(a == d, isFalse);
    });
  });

  group('设置同步去重源码口径', () {
    test('_syncFromSettings 仅消费键变化才 setState', () async {
      final src = await File('lib/main.dart').readAsString();
      expect(src.contains('_lastConsumedSettings'), isTrue);
      expect(src.contains('settingsConsumedForTest'), isTrue);
      // 旧无条件 setState 已被快照比对守卫。
      final idx = src.indexOf('void _syncFromSettings()');
      expect(idx, greaterThanOrEqualTo(0));
      final body = src.substring(idx, idx + 800);
      expect(body.contains('_lastConsumedSettings'), isTrue);
      expect(body.contains('setState(() {})'), isTrue);
    });
  });

  group('AI 自动快照开关接线', () {
    test('设置项与 CheckpointStore 同键同默认，切换走专用 setter', () async {
      final store = await File(
        'lib/settings/settings_store.dart',
      ).readAsString();
      final getterIdx = store.indexOf('bool get checkpointAutoEnabled');
      expect(getterIdx, greaterThanOrEqualTo(0), reason: '缺同步读 getter');
      final getterBody = store.substring(getterIdx, getterIdx + 300);
      expect(getterBody.contains("'checkpointAutoEnabled'"), isTrue);
      expect(getterBody.contains('?? true'), isTrue, reason: '默认开');

      final setter = await File(
        'lib/settings/settings_store.dart',
      ).readAsString();
      expect(setter.contains('setCheckpointAutoEnabled'), isTrue);

      // 键名与版本库侧常量一致（同一开关两处读，不得分叉）。
      final ckpt = await File(
        'lib/version/checkpoint_store.dart',
      ).readAsString();
      expect(
        ckpt.contains("autoCheckpointPrefsKey = 'checkpointAutoEnabled'"),
        isTrue,
      );

      // 设置页开关：存在 SwitchListTile 行且切换走专用 setter。
      final card = await File(
        'lib/ui/ide_shell_settings_agent_agent_card.dart',
      ).readAsString();
      expect(card.contains("'AI 编辑自动快照'"), isTrue, reason: '缺用户可见开关');
      expect(card.contains("'checkpointAutoEnabled'"), isTrue);
      expect(card.contains('setCheckpointAutoEnabled(value)'), isTrue);
    });
  });
}
