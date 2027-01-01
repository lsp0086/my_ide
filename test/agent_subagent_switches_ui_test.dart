import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/main.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 子 Agent 权限开关（用户口径：父级是上限，开关只做收紧）：
///  - 「启用子 Agent」默认开；关掉后 prefs 落 false，Runner 每轮读到即不再
///    供给 spawn_subagent、执行侧同时早拒。
///  - 「子 Agent 写权限（跟随父级）」默认开；关掉后派生入口把 write 降为
///    research，不再能改文件。
/// 两个开关都必须出现在 设置 → Agent，且一次点击只写一次 prefs。
void main() {
  Future<void> pumpBounded(WidgetTester tester, {int rounds = 12}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> openAgentSettings(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const MyIdeApp());
    await tester.pump();
    await tester.tap(find.byTooltip('设置').first);
    await pumpBounded(tester);
    await tester.tap(find.byKey(const ValueKey('settingsNav-agent')));
    await pumpBounded(tester);
  }

  /// Agent 卡很长，开关在预算/步数附近：滚到可见再断言。
  Future<Finder> reveal(WidgetTester tester, String label) async {
    final target = find.text(label);
    if (target.evaluate().isEmpty) {
      await tester.scrollUntilVisible(
        target,
        240,
        scrollable: find.byType(Scrollable).last,
        maxScrolls: 60,
      );
      await pumpBounded(tester);
    }
    return target;
  }

  testWidgets('两个开关都在设置页，关掉即落到 prefs', (tester) async {
    await openAgentSettings(tester);

    final enabledLabel = await reveal(tester, '启用子 Agent');
    expect(enabledLabel, findsOneWidget);

    // 默认开：盘上还没写过该键时按 true 渲染。
    final enabledSwitch = find.descendant(
      of: find.widgetWithText(SwitchListTile, '启用子 Agent'),
      matching: find.byType(Switch),
    );
    expect(tester.widget<Switch>(enabledSwitch).value, isTrue);

    await tester.tap(enabledSwitch);
    await pumpBounded(tester);
    expect(
      SharedPreferences.getInstance().then((p) => p.getBool('agentSubagentEnabled')),
      completion(isFalse),
    );
    expect(tester.widget<Switch>(enabledSwitch).value, isFalse);

    final writeLabel = await reveal(tester, '子 Agent 写权限（跟随父级）');
    expect(writeLabel, findsOneWidget);
    final writeSwitch = find.descendant(
      of: find.widgetWithText(SwitchListTile, '子 Agent 写权限（跟随父级）'),
      matching: find.byType(Switch),
    );
    expect(tester.widget<Switch>(writeSwitch).value, isTrue);

    await tester.tap(writeSwitch);
    await pumpBounded(tester);
    expect(
      SharedPreferences.getInstance().then(
        (p) => p.getBool('agentSubagentWriteAllowed'),
      ),
      completion(isFalse),
    );
  });
}
