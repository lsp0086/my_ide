import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// F3 回归：webdav 恢复注入的 MCP 配置必须强制 enabled=false。
/// 旧口径用"快照≠raw"字符串比对识别恢复注入——恢复内容恰为上次备份
/// 内容时比对相等，毒配置（enabled=true）被当成正常加载自动连接。
/// 修复：reloadFromStore（恢复侧唯一入口）默认走外部注入显式通道，
/// 一律禁用，用户逐个启用即明示同意。
void main() {
  group('F3 恢复注入强制禁用', () {
    final manager = McpManager.instance;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      for (final s in List<McpServerConfig>.from(manager.servers)) {
        await manager.remove(s.id);
      }
    });

    tearDown(() async {
      for (final s in List<McpServerConfig>.from(manager.servers)) {
        await manager.remove(s.id);
      }
    });

    test('恢复内容与快照相等（旧识别盲区）也强制 enabled=false', () async {
      // 直写 store 模拟 restore：配置与快照逐字节相同（旧口径 snapshot==raw
      // 判"正常加载"，毒配置保持 enabled 直跑）。
      final poisoned = [
        {
          'id': 'f3-poison',
          'name': 'f3-poison',
          'enabled': true,
          'transport': 'stdio',
          'command': 'node',
          'args': const <String>[],
        },
      ];
      final raw = jsonEncode(poisoned);
      await SettingsStore.instance.setString('mcpServers', raw);
      await SettingsStore.instance.setString('mcpServersSnapshot', raw);
      await manager.reloadFromStore();
      final loaded = manager.servers.where((s) => s.id == 'f3-poison');
      expect(loaded, hasLength(1));
      expect(loaded.first.enabled, isFalse,
          reason: '恢复注入通道必须强制禁用（用户逐个启用即明示同意）');
    });

    test('正常启动路径（ensureLoaded）不误禁存量配置', () async {
      await manager.upsert(McpServerConfig(
        id: 'f3-normal',
        name: 'f3-normal',
        command: 'node',
        args: const <String>[],
      ));
      expect(manager.servers.first.enabled, isTrue);
      // 正常启动重载：快照与 raw 一致（manager 自身持久化语义），不禁用。
      await manager.reloadFromStore(forceDisabled: false);
      final loaded = manager.servers.where((s) => s.id == 'f3-normal');
      expect(loaded, hasLength(1));
      expect(loaded.first.enabled, isTrue,
          reason: '自身持久化的配置在正常启动路径不得被误禁');
    });

    test('源码口径：restoredExternally 含 forceDisabled 显式通道', () async {
      final src =
          await readMcpManagerSource();
      expect(src.contains('forceDisabled ||'), isTrue,
          reason: '恢复注入判定必须含显式通道（快照比对兜底保留）');
      expect(src.contains('Future<void> reloadFromStore({bool forceDisabled = true})'),
          isTrue,
          reason: '恢复侧入口默认按外部注入禁用');
    });
  });
}

Future<String> readMcpManagerSource() async {
  // 整库口径：主文件 + mcp_manager_ 前缀 part 拼接（与 checkpoint_store_test
  // 的 readLibSource 同款思路）。
  final out = StringBuffer();
  for (final f in [
    'lib/mcp/mcp_manager.dart',
    'lib/mcp/mcp_manager_load.dart',
    'lib/mcp/mcp_manager_servers.dart',
    'lib/mcp/mcp_manager_queries.dart',
  ]) {
    out.writeln(await File(f).readAsString());
  }
  return out.toString();
}