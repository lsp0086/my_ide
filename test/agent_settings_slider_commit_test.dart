import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/main.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A5-1 回归：Agent 设置滑杆拖动过程只更新本地显示值，松手（onChangeEnd）
/// 才走一次 store 写入。此前 onChanged 每帧直写 setInt——串行写队列逐帧
/// 落盘 + notifyListeners，SettingsScope 依赖方（含聊天 ListView）每帧重建。
/// _AgentSlider 为私有 part 类，行为经公开链路（MyIdeApp → 设置 → Agent）
/// 以手势 + SettingsStore notify 计数验证。
void main() {
  Future<void> pumpBounded(WidgetTester tester, {int rounds = 12}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('拖动过程零写入，松手恰好一次提交', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var notifyCount = 0;
    void onNotify() => notifyCount++;
    final store = SettingsStore.instance
      ..addListener(onNotify);

    await tester.pumpWidget(const MyIdeApp());
    await tester.pump();

    // 打开设置 → 进入 Agent 分区。
    await tester.tap(find.byTooltip('设置').first);
    await pumpBounded(tester);
    // 按导航项 key 定位：composer 的紧凑 chip 也会显示「Agent」文本，
    // find.text('Agent').first 会先命中它（第9轮同类回归）。
    await tester.tap(find.byKey(const ValueKey('settingsNav-agent')));
    await pumpBounded(tester);

    // Agent 卡第一个滑杆 = 最大步数（UI 默认 45；mock prefs 空时盘上
    // 键尚不存在，写入前保持 null）。
    final slider = find.byType(Slider).first;
    expect(store.getInt('agentMaxSteps'), isNull);
    final baseline = notifyCount;

    // 手势拖动：down（吸附当前位置）+ 多段 move——期间不得触发 store 写入。
    final gesture = await tester.startGesture(tester.getCenter(slider));
    await tester.pump();
    await gesture.moveBy(const Offset(-120, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(-120, 0));
    await tester.pump();
    // A5-1 核心断言：拖动中 notify（= setInt 落盘）为零。旧实现此处已
    // 每帧 notifyListeners。
    expect(notifyCount - baseline, 0);
    // 拖动中显示值已随手势变化（数值 chip 渲染本地值），但值未写盘。
    expect(store.getInt('agentMaxSteps'), isNull);

    // 松手：onChangeEnd 提交终值——恰好一次写入（一次 notify）。
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(notifyCount - baseline, 1);
    final committed = store.getInt('agentMaxSteps');
    expect(committed, isNotNull, reason: '终值应已落盘（向左拖离默认值）');
    expect(committed, greaterThanOrEqualTo(1));
    expect(committed, lessThanOrEqualTo(100));

    // 再拖一次：仍是每手势一次提交（不为拖动帧累积写入）。
    await gesture.down(tester.getCenter(slider));
    await tester.pump();
    await gesture.moveBy(const Offset(240, 0));
    await tester.pump();
    expect(notifyCount - baseline, 1, reason: '第二段拖动中仍无写入');
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(notifyCount - baseline, 2);
    store.removeListener(onNotify);
  });
}
