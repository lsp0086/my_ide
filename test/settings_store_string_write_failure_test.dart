// E4 回归：setString 是唯一裸 await 落盘的 setter——setBool/setInt/
// setThemeMode 等均已 D4 口径 try/catch + warn，唯磁盘故障时 setString 的
// 异常直达全部 UI 调用点，且 audit/notifyListeners 一并不执行。修复：对齐
// D4 口径，落盘失败只记 warn，调用方不感知异常。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/diagnostics/app_logger.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

void main() {
  test('E4 setString 写盘失败不抛错：记 warn、notifyListeners 仍执行', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final backing = <String, Object>{};
    var failWrites = false;
    // 实例级替换 prefs 平台：setMockInitialValues 的 InMemory 后端写不会
    // 失败，实例级注入对任一后端都成立（同 settings_store_concurrency_test D4）。
    SharedPreferences.setMockInitialValues({});
    final originalStore = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance =
        _ScriptedPrefsStore(backing, () => failWrites);
    addTearDown(() => SharedPreferencesStorePlatform.instance = originalStore);

    final store = await SettingsStore.init();
    // 排空 init 的 fire-and-forget 后台写，使后续断言只反映本次调用。
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    AppLogger.instance.clearForTest();

    var notified = 0;
    store.addListener(() => notified++);

    failWrites = true;
    // 修复前：PlatformException 从这里直接抛给调用方（面板/IDE 各处未捕获）。
    await store.setString('e4.someKey', 'someValue');
    expect(notified, 1,
        reason: 'E4：失败路径 notifyListeners 仍须执行（UI 内存态同步）');
    expect(backing['flutter.e4.someKey'], isNull, reason: '失败即盘上未写入');
    final warns = AppLogger.instance.recent
        .where((e) => e.tag == 'settings' && e.level == 'W')
        .toList();
    expect(warns, isNotEmpty, reason: 'E4：落盘失败必须记 warn');
    expect(warns.last.message, contains('setString(e4.someKey)'));

    // 写盘恢复后 setString 照常提交（兜底不得留下永久坏状态）。
    failWrites = false;
    await store.setString('e4.someKey', 'again');
    expect(backing['flutter.e4.someKey'], 'again');
    expect(notified, 2);
  });
}

/// 可注入写失败的 SharedPreferencesStorePlatform（legacy setString 前缀
/// 'flutter.' 后调 setValue，键即带前缀落盘）。
class _ScriptedPrefsStore extends SharedPreferencesStorePlatform {
  _ScriptedPrefsStore(this._backing, this._shouldFail);

  final Map<String, Object> _backing;
  final bool Function() _shouldFail;

  @override
  Future<Map<String, Object>> getAll() async => Map.of(_backing);

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (_shouldFail()) {
      throw PlatformException(
        code: 'mock_write_failed',
        message: '模拟写盘失败',
      );
    }
    _backing[key] = value;
    return true;
  }

  @override
  Future<bool> remove(String key) async {
    _backing.remove(key);
    return true;
  }

  @override
  Future<bool> clear() async {
    _backing.clear();
    return true;
  }
}