import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';

/// 「不进设置页就不扫本机 dart」：
/// - 打开 .dart/.py/.go 时，没配置命令且没开自动探测 → 不跑 which / 登录 shell
///   / flutter 兜底，也不写启动失败诊断；
/// - 设置页 initState 不再全量探测（改手动「检测本机」）。
void main() {
  setUp(() async {
    await SettingsStore.init();
  });
  test('自动探测本机语言服务器默认关，可显式开启', () async {
    expect(
      SettingsStore.instance.lspAutoDetectLocal,
      isFalse,
      reason: '默认不扫本机，否则只是打开一个 .dart 就会起一串子进程',
    );
    await SettingsStore.instance.setLspAutoDetectLocal(true);
    expect(SettingsStore.instance.lspAutoDetectLocal, isTrue);
    await SettingsStore.instance.setLspAutoDetectLocal(false);
    expect(SettingsStore.instance.lspAutoDetectLocal, isFalse);
  });

  test('非 autoInstall 类服务器：无命令且未开探测时直接跳过 LSP 启动', () {
    final src = File('lib/ui/code_editor_diagnostics.dart').readAsStringSync();
    final sync = src.indexOf('Future<void> _syncLspDocument');
    expect(sync, greaterThan(0));
    final seg = src.substring(sync, sync + 2600);
    expect(
      seg,
      contains('overrideTrimmed.isEmpty && !spec.autoInstall'),
      reason: '只有「系统命令类」服务器才走跳过判断（可下载包要保留询问下载）',
    );
    expect(seg, contains('if (!settings.lspAutoDetectLocal) return;'));
    // 跳过必须发生在弹窗/启动之前：位置在 _ensureLanguagePackConsent 之前。
    final skipAt = seg.indexOf('if (!settings.lspAutoDetectLocal) return;');
    final consentAt = seg.indexOf('await _ensureLanguagePackConsent(spec)');
    expect(skipAt, greaterThan(0));
    expect(consentAt, greaterThan(skipAt));
  });

  test('语言包询问里的 PATH 探测也受自动探测开关约束', () {
    final src = File('lib/ui/code_editor_diagnostics.dart').readAsStringSync();
    final at = src.indexOf('final onPath = await service.isAvailable');
    expect(at, greaterThan(0));
    final guard = src.lastIndexOf('if (settings.lspAutoDetectLocal) {', at);
    expect(guard, greaterThan(0));
    expect(
      src.substring(guard, at + 80).contains('service.isAvailable'),
      isTrue,
      reason: 'isAvailable 必须在开关分支内调用',
    );
  });

  test('设置页 initState 不再自动 _refreshStatus', () {
    final src = File(
      'lib/ui/ide_shell_settings_agent_lsp.dart',
    ).readAsStringSync();
    final init = src.indexOf('void initState()');
    expect(init, greaterThan(0));
    // 只取 initState 方法体，别把后面的 _refreshStatus 定义扫进来。
    final bodyEnd = src.indexOf('Future<void> _refreshStatus', init);
    expect(bodyEnd, greaterThan(init));
    final seg = src.substring(init, bodyEnd);
    expect(
      seg.contains('_refreshStatus'),
      isFalse,
      reason: '进设置页就全量探测会弹一串 rc 报错',
    );
  });

  test('设置页提供手动检测与自动探测开关', () {
    final src = File(
      'lib/ui/ide_shell_settings_agent_lsp.dart',
    ).readAsStringSync();
    expect(src, contains('检测本机'));
    expect(src, contains('setLspAutoDetectLocal'));
  });
}
