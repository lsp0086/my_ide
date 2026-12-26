import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 编辑器缩放（⌘+ / ⌘- / ⌘0）的落盘值：默认 100、钳 80~200、坏值容错。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('默认 100%', () async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    expect(SettingsStore.instance.editorZoomPercent, 100);
  });

  test('写入后读回，且越界值被钳到 80~200', () async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final store = SettingsStore.instance;

    await store.setEditorZoomPercent(150);
    expect(store.editorZoomPercent, 150);

    await store.setEditorZoomPercent(10);
    expect(store.editorZoomPercent, 80, reason: '低于下限钳到 80');

    await store.setEditorZoomPercent(999);
    expect(store.editorZoomPercent, 200, reason: '高于上限钳到 200');
  });

  test('prefs 里存了坏类型按默认 100 处理，不抛异常', () async {
    SharedPreferences.setMockInitialValues({
      'editorZoomPercent': 'not-a-number',
    });
    await SettingsStore.init();
    expect(SettingsStore.instance.editorZoomPercent, 100);
  });

  test('写入会通知监听者（编辑器面板据此重建）', () async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final store = SettingsStore.instance;
    var notified = 0;
    void onNotify() => notified++;
    store.addListener(onNotify);
    addTearDown(() => store.removeListener(onNotify));

    await store.setEditorZoomPercent(120);
    expect(notified, greaterThanOrEqualTo(1));
  });
}
