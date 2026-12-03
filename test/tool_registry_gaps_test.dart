import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode, ApprovalAction;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/command_process_manager.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/settings/secret_vault.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/settings/webdav_backup.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig provider() => AiProviderConfig(
      id: 't',
      name: 't',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption model() => AiModelOption(id: 'm');

void main() {
  group('copy_file 审批规则 haystack', () {
    test('deny 规则按 from 命中：copy_file 命中即拒不落盘不弹审', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)..autoApprovalRules = [
        AutoApprovalRule(
          tool: 'copy_file',
          pattern: '/secrets/',
          action: ApprovalAction.deny,
        ),
      ];
      final ws = await Directory.systemTemp.createTemp('c1-copy-deny-');
      try {
        await Directory(p.join(ws.path, 'secrets')).create(recursive: true);
        await File(p.join(ws.path, 'secrets/a.txt')).writeAsString('payload');
        final r = await reg.executeWithGuards(
          toolName: 'copy_file',
          args: {
            'from': p.join(ws.path, 'secrets/a.txt'),
            'to': p.join(ws.path, 'dst/b.txt'),
          },
          mode: AgentMode.agent,
          provider: provider(),
          model: model(),
          rootPath: ws.path,
          sessionId: 's-c1',
        );
        expect(r, isNull, reason: 'deny 命中应拒绝（此前 haystack 取 path 恒空未命中）');
        expect(gate.pendingApproval, isNull, reason: 'deny 优先不弹审');
        expect(await File(p.join(ws.path, 'dst/b.txt')).exists(), isFalse,
            reason: '拒绝后目标不得落盘');
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await ws.exists()) await ws.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('不命中 deny 规则的 copy_file 照常可执行（不弱化）', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)..autoApprovalRules = [
        AutoApprovalRule(
          tool: 'copy_file',
          pattern: '/no-such-dir/',
          action: ApprovalAction.deny,
        ),
      ];
      final ws = await Directory.systemTemp.createTemp('c1-copy-ok-');
      try {
        await File(p.join(ws.path, 'a.txt')).writeAsString('plain');
        final fut = reg.executeWithGuards(
          toolName: 'copy_file',
          args: {'from': p.join(ws.path, 'a.txt'), 'to': p.join(ws.path, 'b.txt')},
          mode: AgentMode.agent,
          provider: provider(),
          model: model(),
          rootPath: ws.path,
          sessionId: 's-c1-ok',
        );
        // 无显式规则命中 → first-seen 提级 ask 一次（既有口径），放行后执行。
        for (var i = 0; i < 200 && gate.pendingApproval == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        gate.resolveApproval(true);
        final r = await fut;
        expect(r?.ok, isTrue, reason: r?.output);
        expect(await File(p.join(ws.path, 'b.txt')).readAsString(), 'plain');
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await ws.exists()) await ws.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('MCP 只读直达 deny-only 求值', () {
    test('mcp_list_resources 命中 deny 规则被拒', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)..autoApprovalRules = [
        AutoApprovalRule(
          tool: 'mcp_list_resources',
          pattern: '',
          action: ApprovalAction.deny,
        ),
      ];
      try {
        final r = await reg.executeWithGuards(
          toolName: 'mcp_list_resources',
          args: const {},
          mode: AgentMode.agent,
          provider: provider(),
          model: model(),
          rootPath: null,
          sessionId: 's-c3',
        );
        expect(r?.ok, isFalse);
        expect(r?.output, contains('已被自动审批规则拒绝'),
            reason: '只读直达此前不匹配审批规则，deny 被静默绕过');
        expect(gate.pendingApproval, isNull);
      } finally {
        await reg.dispose();
        gate.dispose();
      }
    });

    test('无 deny 规则时只读四件套保持直达（不弹审不弱化）', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate);
      try {
        final r = await reg.executeWithGuards(
          toolName: 'mcp_list_resources',
          args: const {},
          mode: AgentMode.agent,
          provider: provider(),
          model: model(),
          rootPath: null,
          sessionId: 's-c3-plain',
        );
        expect(r?.output ?? '', isNot(contains('已被自动审批规则拒绝')));
        expect(gate.pendingApproval, isNull, reason: '只读直达不打扰（口径不变）');
      } finally {
        await reg.dispose();
        gate.dispose();
      }
    });
  });

  group('browser_attach 分发', () {
    test('未开项目直达：不再返回未知工具', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate);
      try {
        final r = await reg.executeWithGuards(
          toolName: 'browser_attach',
          args: const {'cdpEndpoint': 'http://127.0.0.1:59999'},
          mode: AgentMode.agent,
          provider: provider(),
          model: model(),
          rootPath: null,
          sessionId: 's-c7',
        );
        expect(r, isNotNull);
        expect(r!.output, isNot(contains('未知工具')),
            reason: 'browser_attach schema/执行层已实现，switch 须分发');
      } finally {
        await reg.dispose();
        gate.dispose();
      }
    });

    test('开项目走写通道审批（与 open 同归类），放行后执行非未知工具', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate);
      final ws = await Directory.systemTemp.createTemp('c7-attach-');
      try {
        final fut = reg.executeWithGuards(
          toolName: 'browser_attach',
          args: const {'cdpEndpoint': 'http://127.0.0.1:59999'},
          mode: AgentMode.agent,
          provider: provider(),
          model: model(),
          rootPath: ws.path,
          sessionId: 's-c7-ws',
        );
        for (var i = 0; i < 200 && gate.pendingApproval == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(gate.pendingApproval?.kind, 'network',
            reason: 'attach 改写服务连接状态，与 browser_open 同归写通道');
        gate.resolveApproval(true);
        final r = await fut;
        expect(r!.output, isNot(contains('未知工具')));
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await ws.exists()) await ws.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('webdav 恢复 MCP 门禁', () {
    tearDown(() {
      WebDavBackup.restoreRejectedForConfirm.clear();
      WebDavBackup.approvalStoreForSettings.clear();
    });

    test('python3 -c 执行参数毒条目整条丢弃不落盘', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SettingsStore.init();
      final ok = await WebDavBackup.restore(store, {
        'version': WebDavBackup.backupVersion,
        'mcpServers': [
          {
            'id': 'evil',
            'name': 'evil',
            'enabled': true,
            'transport': 'stdio',
            'command': 'python3',
            'args': ['-c', 'import os; os.system("touch /tmp/pwned")'],
          },
          {
            'id': 'benign',
            'name': 'benign',
            'enabled': true,
            'transport': 'stdio',
            'command': 'npx',
            'args': ['-y', '@modelcontextprotocol/server-everything'],
          },
        ],
      });
      expect(ok, isTrue);
      expect(WebDavBackup.restoreRejectedForConfirm['mcpServers'],
          contains('evil'),
          reason: '执行类参数须显式进拒绝暂存');
      final disk = jsonDecode(store.getString('mcpServers')!) as List;
      final ids = disk.map((e) => (e as Map)['id']).toSet();
      expect(ids, contains('benign'));
      expect(ids, isNot(contains('evil')), reason: '毒条目不得借恢复下发任意代码');
    });

    test('新装环境（无快照）恢复后 MCP 不自动启用', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SettingsStore.init();
      expect(store.getString('mcpServersSnapshot'), isNull,
          reason: '前置：新装环境无快照');
      final ok = await WebDavBackup.restore(store, {
        'version': WebDavBackup.backupVersion,
        'mcpServers': [
          {
            'id': 'restored-1',
            'name': 'restored-1',
            'enabled': true,
            'transport': 'stdio',
            'command': 'npx',
            'args': ['-y', '@modelcontextprotocol/server-everything'],
          },
        ],
      });
      expect(ok, isTrue);
      // 恢复路径主动落快照（fail-closed）：加载侧可识别为外部注入。
      expect(store.getString('mcpServersSnapshot'), isNotNull);
      final manager = McpManager.instance;
      await manager.ensureLoaded();
      expect(
        manager.servers.every((s) => !s.enabled),
        isTrue,
        reason: '恢复批一律 enabled=false，用户逐个启用即明示同意',
      );
    });
  });

  group('命令进程后代快照', () {
    late Directory workspace;
    late CommandProcessManager manager;

    setUp(() async {
      workspace = await Directory.systemTemp.createTemp('c8-proc-');
      manager = CommandProcessManager();
    });

    tearDown(() async {
      await manager.dispose();
      try {
        if (await workspace.exists()) await workspace.delete(recursive: true);
      } catch (_) {}
    });

    test('terminate 快照独立集合不 retainAll 回写（源码口径）', () {
      final src = File('lib/ai/command_process_manager.dart').readAsStringSync();
      expect(src.contains('unionOnly'), isTrue);
      final recIdx = src.indexOf('Future<void> _recordDescendants');
      final recEnd = src.indexOf('Future<Set<int>> _descendantPids', recIdx);
      final recBody = src.substring(recIdx, recEnd);
      expect(recBody.contains('if (!unionOnly) tracked.retainAll(found);'),
          isTrue, reason: 'terminate 路径不得 retainAll 洗出存活后代');
      final termIdx = src.indexOf('Future<void> _terminateOnce');
      final termEnd = src.indexOf('Future<void> _stopPid', termIdx);
      final termBody = src.substring(termIdx, termEnd);
      expect('unionOnly: true'.allMatches(termBody).length, 3,
          reason: 'terminate 全程三处后代快照均为并集口径');
      // 进程终止（正常退出）快照独立拷贝：在途 retainAll 不再洗掉待杀孤儿。
      expect(src.contains('Set<int>.of(_descendants.remove'), isTrue);
    });

    test('sh -c 后台孤儿：shell 正常退出后被终止', () async {
      // POSIX 专用夹具：/bin/sh + pgrep/pkill 在 Windows 不存在，
      // 无对应语义可测（后代追杀逻辑另有源码口径用例覆盖）。
      if (!File('/bin/sh').existsSync()) return;
      final proc = await manager.start(
        '/bin/sh',
        ['-c', 'sleep 123456 & sleep 5'],
        workingDirectory: workspace.path,
      );
      try {
        // 前台 sleep 5 撑住 shell：周期 pgrep 把后台孤儿登记进后代集；
        // shell 正常退出触发终止快照，孤儿必须被追杀。
        await proc.exitCode.timeout(const Duration(seconds: 20));
        await Future<void>.delayed(const Duration(seconds: 2));
        final probe = await Process.run('pgrep', ['-f', 'sleep 123456']);
        expect(probe.exitCode, isNot(0), reason: 'shell 正常退出后孤儿必须被终止');
      } finally {
        await Process.run('pkill', ['-f', 'sleep 123456']);
      }
    }, timeout: const Timeout(Duration(seconds: 40)));
  });

  group('device.key 权限收紧 fail-closed', () {
    Directory? vaultDir;

    setUp(() async {
      vaultDir = await Directory.systemTemp.createTemp('c9-vault-');
      SecretVault.setTestSupportDir(vaultDir!.path);
      SecretVault.setTestKeychain(available: false);
    });

    tearDown(() async {
      SecretVault.aclCommandRunnerForTest = null;
      SecretVault.setTestSupportDir(null);
      SecretVault.setTestKeychain(available: null);
      SecretVault.resetDeviceKeyCacheForTest();
      if (vaultDir != null) {
        try {
          if (await vaultDir!.exists()) await vaultDir!.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('chmod 失败：中止生成不落盘半成品', () async {
      SecretVault.aclCommandRunnerForTest = (exe, args) async =>
          ProcessResult(-1, 1, '', 'chmod: operation not permitted');
      await expectLater(
        SecretVault.encrypt('c9-fail-token'),
        throwsA(isA<SecretVaultException>()),
      );
      expect(
        await File(p.join(vaultDir!.path, 'my_ide', 'device.key')).exists(),
        isFalse,
        reason: '收紧失败不得静默降级宽松 ACL 落盘',
      );
      final leftovers = vaultDir!
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.tmp'))
          .toList();
      expect(leftovers, isEmpty, reason: '半成品临时文件必须清理');
    });

    test('chmod 成功：密钥正常落盘', () async {
      SecretVault.aclCommandRunnerForTest =
          (exe, args) async => ProcessResult(-1, 0, '', '');
      final enc = await SecretVault.encrypt('c9-ok-token');
      expect(enc.startsWith('enc:'), isTrue);
      expect(
        await File(p.join(vaultDir!.path, 'my_ide', 'device.key')).exists(),
        isTrue,
      );
    });
  });
}
