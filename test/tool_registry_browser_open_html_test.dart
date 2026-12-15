// A5：browser_open html 模式审批 detail 空串 + URL deny 恒不命中回归——
// 工具层接受 html-only 本地渲染（url 可省，≤256KB），但审批 detail 与
// _ruleHaystack 都只取 args['url']：html 模式 detail 恒空串（用户无从
// 审阅），deny/ask 规则 haystack 恒空（含 script/外链的 html 永不命中）。
// 本文件锁定：html 模式 detail 含摘要特征；含 script 的 html 能被 outside
// 类 deny/ask 规则命中；url 模式口径不变。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode, ApprovalAction;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'a5',
      name: 'a5',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'm');

const _htmlWithScript =
    '<!doctype html><html><head><script src="https://evil.example/x.js"></script>'
    '</head><body><h1>本地渲染页</h1></body></html>';

void main() {
  group('A5 browser_open html 模式规则命中与 detail 摘要', () {
    late ApprovalGate gate;
    late ToolRegistry registry;
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('a5-open-html-');
    });

    tearDown(() async {
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('deny 规则命中含 script 的 html：整条拒绝不弹审', () async {
      gate = ApprovalGate();
      registry = ToolRegistry(gate: gate)
        ..autoApprovalRules = [
          // "outside 类" deny 规则：pattern 指向 html 内容特征
          // （<script/外链），此前 haystack 只取 url（html 模式可省）
          // 恒空串，规则永不命中。
          AutoApprovalRule(
            tool: 'browser_open',
            pattern: '<script',
            action: ApprovalAction.deny,
          ),
        ];
      addTearDown(() async {
        await registry.dispose();
        gate.dispose();
      });
      final r = await registry.executeWithGuards(
        toolName: 'browser_open',
        args: const {'html': _htmlWithScript},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a5-deny',
      );
      expect(r?.ok, isFalse, reason: 'deny 命中必须拒绝');
      expect(r?.output, contains('已被自动审批规则拒绝'));
      expect(gate.pendingApproval, isNull, reason: 'deny 优先不弹审');
    });

    test('ask 规则命中含 script 的 html：弹审且 detail 含 html 摘要', () async {
      gate = ApprovalGate();
      registry = ToolRegistry(gate: gate)
        ..autoApprovalRules = [
          AutoApprovalRule(
            tool: 'browser_open',
            pattern: 'script',
            action: ApprovalAction.ask,
          ),
        ];
      addTearDown(() async {
        await registry.dispose();
        gate.dispose();
      });
      final fut = registry.executeWithGuards(
        toolName: 'browser_open',
        args: const {'html': _htmlWithScript},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a5-ask',
      );
      for (var i = 0; i < 200 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull,
          reason: 'ask 规则应命中 html 内容特征');
      final detail = gate.pendingApproval?.detail ?? '';
      // A5 修复前 detail 只取 url（html 模式 url 可省）恒空串。
      expect(detail, isNotEmpty, reason: 'html 模式 detail 不得为空');
      expect(detail, contains('html 本地渲染'));
      expect(detail, contains('含 script'));
      expect(detail, contains('evil.example'),
          reason: '头部片段须含外链特征供审阅');
      gate.resolveApproval(false);
      await fut;
    });

    test('url 模式口径不变：url 进 detail/规则匹配', () async {
      gate = ApprovalGate();
      registry = ToolRegistry(gate: gate)
        ..autoApprovalRules = [
          AutoApprovalRule(
            tool: 'browser_open',
            pattern: 'blocked.example',
            action: ApprovalAction.deny,
          ),
        ];
      addTearDown(() async {
        await registry.dispose();
        gate.dispose();
      });
      final r = await registry.executeWithGuards(
        toolName: 'browser_open',
        args: const {'url': 'https://blocked.example/page'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a5-url',
      );
      expect(r?.ok, isFalse);
      expect(r?.output, contains('已被自动审批规则拒绝'),
          reason: 'url 模式规则匹配口径不回退');
    });
  });
}