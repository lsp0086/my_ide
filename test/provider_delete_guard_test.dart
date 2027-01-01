import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/secret_vault.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 「删一个供应商 → 保存被拒」的回归。
///
/// 缺陷态（用户实测）：设置页删掉某条供应商后保存，报
/// `SettingsStoreException: 供应商配置疑似损坏，拒绝覆写（<id> 将丢失）`，
/// 那条永远删不掉。根因是防「prefs 损坏→误判全删→覆写丢钥」的守卫只比较
/// 盘上 id 集合与新表，分不清「用户主动删除」和「加载失败导致的丢条」。
///
/// 修法：设置页把本页主动删除的 id 作为 `removedIds` 传进来，守卫只对
/// 没解释的丢失继续 fail-closed。
void main() {
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('provider-del-');
    SecretVault.setTestSupportDir(dir.path);
    SecretVault.setTestKeychain(available: false);
  });

  tearDown(() {
    SecretVault.setTestSupportDir(null);
    SecretVault.setTestKeychain(available: null);
  });

  Map<String, dynamic> provider(String id, {String token = 'tok'}) => {
    'id': id,
    'name': id,
    'baseUrl': 'https://x.test',
    'fullUrl': false,
    'token': token,
    'apiStyle': 'openaiCompatible',
    'models': [
      {'id': 'm1', 'enabled': true},
    ],
  };

  test('主动删除（removedIds 命中）允许覆写，盘上真的少一条', () async {
    SharedPreferences.setMockInitialValues({});
    final store = await SettingsStore.init();
    await store.saveProviders([provider('a'), provider('b')]);

    // 删掉 b：新表只剩 a，并把 b 声明为主动删除。
    await store.saveProviders([
      provider('a'),
    ], removedIds: {'b'});

    final disk = jsonDecode(store.getString('aiProviders')!) as List;
    expect(disk.map((e) => '${(e as Map)['id']}'), ['a']);
  });

  test('删光全部供应商（空表 + removedIds 齐全）同样允许', () async {
    SharedPreferences.setMockInitialValues({});
    final store = await SettingsStore.init();
    await store.saveProviders([provider('a'), provider('b')]);

    await store.saveProviders(const [], removedIds: {'a', 'b'});

    final disk = jsonDecode(store.getString('aiProviders')!) as List;
    expect(disk, isEmpty);
  });

  test('没解释的丢条仍然 fail-closed（守卫不能被削弱）', () async {
    SharedPreferences.setMockInitialValues({});
    final store = await SettingsStore.init();
    await store.saveProviders([provider('a'), provider('b')]);

    // 不声明 b 被删：模拟"加载失败把 b 读丢了→保存任何改动"，
    // 仍必须拒绝，否则 b 的密文 token 会被永久抹掉。
    expect(
      () => store.saveProviders([provider('a')]),
      throwsA(isA<SettingsStoreException>()),
    );

    final disk = jsonDecode(store.getString('aiProviders')!) as List;
    expect(disk, hasLength(2), reason: '失败的写入不能动盘上数据');
  });

  test('设置页删除链路把 id 交给守卫（源码口径）', () {
    final src = File('lib/ui/provider_settings_card.dart').readAsStringSync();
    expect(
      src,
      contains('_removedProviderIds.add(p.id)'),
      reason: '删除按钮必须登记被删 id',
    );
    expect(
      src,
      contains('removedIds: Set<String>.of(_removedProviderIds)'),
      reason: '保存必须把主动删除集合传给 saveProviders',
    );
    expect(
      src,
      contains('_removedProviderIds.clear()'),
      reason: '保存成功/重新加载后要清空，避免下次误放行',
    );
    expect(
      src,
      contains('if (!_providersLoaded) await _loadProviders()'),
      reason: '加载未回就添加供应商，会用空表覆写并撞守卫',
    );
  });
  test('供应商卡头整行可点（源码口径）', () {
    final src = File(
      'lib/ui/provider_settings_card_editor.dart',
    ).readAsStringSync();
    expect(
      src,
      contains('onTap: _toggleCollapsed'),
      reason: '卡头要有整行 InkWell，不能只靠右侧小按钮',
    );
    expect(
      src,
      contains('void _toggleCollapsed()'),
      reason: '行点击与按钮必须共用同一入口',
    );
    expect(
      src,
      contains('clipBehavior: Clip.antiAlias'),
      reason: '整行 hover 高亮要裁在卡片圆角内',
    );
  });
  test('模型行整行可点（源码口径）', () {
    final src = File(
      'lib/ui/provider_settings_card_models.dart',
    ).readAsStringSync();
    expect(
      src,
      contains('onTap: widget.onToggleExpand'),
      reason: '模型行要整行开合参数，和供应商卡头同一套手型',
    );
    expect(
      src,
      contains('borderRadius: const BorderRadius.vertical('),
      reason: '整行 hover 高亮裁在上圆角内，展开区留在 InkWell 外',
    );
    expect(
      src,
      isNot(contains('行内不再整行可点')),
      reason: '旧的「行内不再整行可点」口径已被否决，注释不得回退',
    );
  });
}
