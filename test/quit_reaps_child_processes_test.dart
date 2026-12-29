import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 源码口径回归：「退出清后台子进程」这条链路不允许被回退。
///
/// 缺陷态（用户实测）：⌘Q / 关窗退出后，后台还挂着 chrome（myide-cdp）、
/// MCP/LSP 的 node/dart、caffeinate 之类子进程——它们都是普通
/// `Process.start` 起的，macOS 上父进程退出不连带杀；只靠各服务 dispose
/// 的异步链，引擎拆毁太快时根本跑不完。
///
/// 修法：登记到 [ChildProcessRegistry]，退出两条路径（`didRequestAppExit`
/// 与 `AppLifecycleState.detached`）各同步收割一次。这里锁死接线，
/// 防止后续重构把某处 register / killAllSync 悄悄删掉。
void main() {
  String read(String rel) => File(rel).readAsStringSync();

  test('退出两条路径都同步收割子进程账本', () {
    final shell = read('lib/ui/ide_shell.dart');
    // detached 兜底里，紧随 agent 命令组杀之后。
    expect(
      shell,
      contains('ChildProcessRegistry.killAllSync();'),
      reason: 'detached / didRequestAppExit 必须调用 ChildProcessRegistry.killAllSync()',
    );
    expect(
      RegExp(r'ChildProcessRegistry\.killAllSync\(\);').allMatches(shell).length,
      greaterThanOrEqualTo(2),
      reason: 'detached 与退出请求两条路径各要一次，少一条就有退出途径漏清',
    );
  });

  test('浏览器 / MCP / LSP / 防休眠 都登记到账本', () {
    expect(
      read('lib/browser/chrome_cdp_launcher.dart'),
      contains("ChildProcessRegistry.register(proc, label: 'chrome')"),
    );
    expect(
      read('lib/mcp/mcp_client_transport.dart'),
      contains('ChildProcessRegistry.register('),
    );
    expect(
      read('lib/lsp/lsp_client.dart'),
      contains('ChildProcessRegistry.register('),
    );
    expect(
      read('lib/ai/agent_runner_caffeinate.dart'),
      contains("ChildProcessRegistry.register(proc, label: 'caffeinate')"),
    );
  });

  test('非独立会话（setsid 回退档）的命令进程也要登记', () {
    final manager = read('lib/ai/command_process_manager.dart');
    expect(manager, contains('OrphanGuard.register('), reason: 'setsid 档组杀账本仍在');
    expect(
      manager,
      contains('ChildProcessRegistry.register('),
      reason: '回退档（无 setsid）不能组杀，必须记普通子进程账本，否则退出后残留',
    );
    // 普通账本绝不按进程组杀：这些进程与 IDE 同组，组杀会杀自己。
    expect(
      read('lib/ai/child_process_registry.dart'),
      isNot(contains('kill -9 -')),
    );
  });
}
