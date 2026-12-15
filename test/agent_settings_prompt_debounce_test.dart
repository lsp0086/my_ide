import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/main.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A5-2 回归：压缩摘要指令输入走 400ms 尾随防抖——连续 3 键仅 1 次落盘。
/// 此前 onChanged 每键直写 setAgentCompactPrompt（串行写队列落盘 + 全局
/// notify + 2000 rune 裁剪）。_AgentSettingsCard 为私有 part 类，行为经
/// 公开链路（MyIdeApp → 设置 → Agent）以 hint 定位输入框、notify 计数验证。
void main() {
  Future<void> pumpBounded(WidgetTester tester, {int rounds = 12}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('连输 3 键仅防抖窗口到期后写盘一次', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var notifyCount = 0;
    void onNotify() => notifyCount++;
    final store = SettingsStore.instance..addListener(onNotify);

    await tester.pumpWidget(const MyIdeApp());
    await tester.pump();

    // 打开设置 → 进入 Agent 分区 → 定位压缩摘要指令输入框。
    await tester.tap(find.byTooltip('设置').first);
    await pumpBounded(tester);
    // 按导航项 key 定位：composer 紧凑 chip 同样显示「Agent」文本。
    await tester.tap(find.byKey(const ValueKey('settingsNav-agent')));
    await pumpBounded(tester);
    final field = find.byWidgetPredicate(
      (w) =>
          w is TextField &&
          (w.decoration?.hintText ?? '').contains('自定义压缩摘要指令'),
    );
    expect(field, findsOneWidget);

    final baseline = notifyCount;
    expect(store.agentCompactPrompt, isNull);

    // 连续 3 键（每次重置防抖窗口）。
    await tester.enterText(field, 'a');
    await tester.pump();
    await tester.enterText(field, 'ab');
    await tester.pump();
    await tester.enterText(field, 'abc');
    await tester.pump();

    // 防抖窗口内（<400ms）：零写入、零 notify，盘上值未动。
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(notifyCount - baseline, 0, reason: '防抖窗口内不得触发 store 写入');
    expect(store.agentCompactPrompt, isNull);

    // 推过 400ms 窗口：恰好一次落盘。
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(notifyCount - baseline, 1);
    expect(store.agentCompactPrompt, 'abc');
    store.removeListener(onNotify);
  });
}
