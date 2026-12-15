// A7：get_diagnostics/lsp_hover 绕过区门禁 + _resolve 在 try 外直抛回归——
// 两工具入口此前不走 zoneOf/_readDenyRuleHit（_execReadOnlyTool 同文件既有
// 写法），区外/敏感 path 可经 hover/诊断通道读内容；AgentTools._diagnostics
// 的 _resolve 在 try 外，区外 path 直接抛未捕获异常炸执行链。本文件锁定：
// deny 规则对两工具生效；区外 path 返回拒绝而非抛异常；区内路径口径不变。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode, ApprovalAction;
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:path/path.dart' as p;

AiProviderConfig _provider() => AiProviderConfig(
      id: 'a7',
      name: 'a7',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'm');

void main() {
  group('A7 lsp_hover/get_diagnostics 区门禁与 deny 规则', () {
    late ApprovalGate gate;
    late ToolRegistry registry;
    late Directory root;
    late Directory outside;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('a7-inside-');
      outside = await Directory.systemTemp.createTemp('a7-outside-');
      await File(p.join(root.path, 'a.dart')).writeAsString('int a = 1;\n');
      await File(p.join(root.path, 'secret.txt')).writeAsString('token=1\n');
      await File(p.join(outside.path, 'leak.txt')).writeAsString('outside\n');
      gate = ApprovalGate();
      registry = ToolRegistry(gate: gate);
    });

    tearDown(() async {
      await registry.dispose();
      gate.dispose();
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
      try {
        if (await outside.exists()) await outside.delete(recursive: true);
      } catch (_) {}
    });

    test('deny 规则对 lsp_hover 生效', () async {
      final gate2 = ApprovalGate();
      final reg2 = ToolRegistry(gate: gate2)
        ..autoApprovalRules = [
          AutoApprovalRule(
            tool: 'lsp_hover',
            pattern: 'secret.txt',
            action: ApprovalAction.deny,
          ),
        ];
      addTearDown(() async {
        await reg2.dispose();
        gate2.dispose();
      });
      final r = await reg2.executeWithGuards(
        toolName: 'lsp_hover',
        args: const {'path': 'secret.txt', 'line': 1, 'character': 0},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a7-hover-deny',
      );
      expect(r?.ok, isFalse);
      expect(r?.output, contains('已被自动审批规则拒绝'),
          reason: 'A7 修复前 lsp_hover 零门禁，deny 规则从不生效');
    });

    test('deny 规则对 get_diagnostics 生效', () async {
      final gate2 = ApprovalGate();
      final reg2 = ToolRegistry(gate: gate2)
        ..autoApprovalRules = [
          AutoApprovalRule(
            tool: 'get_diagnostics',
            pattern: 'secret.txt',
            action: ApprovalAction.deny,
          ),
        ];
      addTearDown(() async {
        await reg2.dispose();
        gate2.dispose();
      });
      final r = await reg2.executeWithGuards(
        toolName: 'get_diagnostics',
        args: const {'path': 'secret.txt'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a7-diag-deny',
      );
      expect(r?.ok, isFalse);
      expect(r?.output, contains('已被自动审批规则拒绝'),
          reason: 'A7 修复前 get_diagnostics 零门禁，deny 规则从不生效');
    });

    test('lsp_hover 区外 path 返回拒绝（不抛未捕获异常）', () async {
      final r = await registry.executeWithGuards(
        toolName: 'lsp_hover',
        args: {
          'path': p.join(outside.path, 'leak.txt'),
          'line': 1,
          'character': 0,
        },
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a7-hover-out',
      );
      expect(r, isNotNull, reason: '区外 path 必须返回结果而非抛异常');
      expect(r?.ok, isFalse);
      expect(r?.output, contains('区外/敏感路径不支持 lsp_hover'));
    });

    test('get_diagnostics 区外 path 返回拒绝（不抛未捕获异常）', () async {
      final r = await registry.executeWithGuards(
        toolName: 'get_diagnostics',
        args: {'path': p.join(outside.path, 'leak.txt')},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a7-diag-out',
      );
      expect(r, isNotNull, reason: '区外 path 必须返回结果而非抛异常');
      expect(r?.ok, isFalse);
      expect(r?.output, contains('区外/敏感路径不支持 get_diagnostics'));
    });

    test('AgentTools 层 _resolve 区外 path 同样返回拒绝（纵深兜底）', () async {
      final tools = AgentTools(rootPath: root.path);
      final r = await tools.execute(
        'get_diagnostics',
        {'path': p.join(outside.path, 'leak.txt')},
      );
      expect(r.ok, isFalse,
          reason: 'A7 修复前 _resolve 在 try 外直抛 FsDeniedException');
      expect(r.output, contains('拒绝诊断'));
    });

    test('区内路径口径不变（不误伤）', () async {
      // lsp_hover 未挂载编辑器通道：区内 path 照常走"暂未挂载"占位。
      final hover = await registry.executeWithGuards(
        toolName: 'lsp_hover',
        args: const {'path': 'a.dart', 'line': 1, 'character': 0},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a7-hover-ok',
      );
      expect(hover?.ok, isTrue, reason: hover?.output);
      // get_diagnostics 区内文件：走本地完整性检查（无 reader 回退）。
      final diag = await registry.executeWithGuards(
        toolName: 'get_diagnostics',
        args: const {'path': 'a.dart'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a7-diag-ok',
      );
      expect(diag?.ok, isTrue, reason: diag?.output);
      expect(diag?.output, contains('a.dart'));
    });
  });
}