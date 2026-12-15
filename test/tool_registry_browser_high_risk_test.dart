// A4：highRiskTools 与写通道清单脱节回归——highRiskTools 此前只收
// click/fill/select/upload/drag/touch/window/press/eval/cookies/permissions/
// storage_import，写通道清单（_execBrowserWrite 的 case 组）里的 attach/
// route/record/trace/download_dir/geolocate/viewport/emulate/user_agent/
// close_target/go_back/stop_loading/switch/highlight 不在表内；approveBrowser
// 默认 auto + LOW 档下这些有副作用的工具被静默 auto 直行。本文件锁定
// "默认设置下这些工具走审批（不 auto 直行）"，且既有 HIGH 档成员口径不变。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode, ApprovalAction;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'a4',
      name: 'a4',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'm');

void main() {
  group('A4 写通道清单工具默认强制人审', () {
    late ApprovalGate gate;
    late ToolRegistry registry;
    late Directory root;

    setUp(() async {
      gate = ApprovalGate();
      // 默认档位：approveBrowser=auto（产品默认），无显式规则。
      registry = ToolRegistry(gate: gate);
      root = await Directory.systemTemp.createTemp('a4-highrisk-');
    });

    tearDown(() async {
      await registry.dispose();
      gate.dispose();
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    Future<void> expectAsk(
      String toolName,
      Map<String, dynamic> args, {
      required String reason,
    }) async {
      final fut = registry.executeWithGuards(
        toolName: toolName,
        args: args,
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a4-$toolName',
      );
      for (var i = 0; i < 200 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull, reason: reason);
      expect(gate.pendingApproval?.kind, 'network',
          reason: '$toolName 归写通道（network kind）');
      gate.resolveApproval(false);
      await fut;
    }

    test('browser_attach 走审批（不 auto 直行）', () async {
      await expectAsk(
        'browser_attach',
        const {'cdpEndpoint': 'http://127.0.0.1:59999'},
        reason: 'attach 改写浏览器服务连接状态，A4 修复前 LOW 档静默执行',
      );
    });

    test('browser_route 走审批（不 auto 直行）', () async {
      await expectAsk(
        'browser_route',
        const {'action': 'list'},
        reason: 'route 改写请求行为，A4 修复前 LOW 档静默执行',
      );
    });

    test('browser_record 走审批（不 auto 直行）', () async {
      await expectAsk(
        'browser_record',
        const {'action': 'start'},
        reason: 'record 订阅帧流并落盘，A4 修复前 LOW 档静默执行',
      );
    });

    test('档位查询钩子：14 个写通道工具均已归 HIGH', () {
      for (final t in const [
        'browser_attach',
        'browser_route',
        'browser_record',
        'browser_trace',
        'browser_download_dir',
        'browser_geolocate',
        'browser_viewport',
        'browser_emulate',
        'browser_user_agent',
        'browser_close_target',
        'browser_go_back',
        'browser_stop_loading',
        'browser_switch',
        'browser_highlight',
      ]) {
        expect(ToolRegistry.isHighRiskToolForTest(t), isTrue, reason: t);
      }
      // 既有 HIGH 成员口径不变；只读观测工具仍在 LOW。
      expect(ToolRegistry.isHighRiskToolForTest('browser_click'), isTrue);
      expect(ToolRegistry.isHighRiskToolForTest('browser_screenshot'), isFalse);
      expect(ToolRegistry.isHighRiskToolForTest('browser_read'), isFalse);
    });

    test('显式 auto 规则仍优先于 HIGH 档（用户配置说话）', () async {
      final gate2 = ApprovalGate();
      final reg2 = ToolRegistry(gate: gate2)
        ..autoApprovalRules = [
          AutoApprovalRule(
            tool: 'browser_attach',
            pattern: '',
            action: ApprovalAction.auto,
          ),
        ];
      addTearDown(() async {
        await reg2.dispose();
        gate2.dispose();
      });
      final fut = reg2.executeWithGuards(
        toolName: 'browser_attach',
        args: const {'cdpEndpoint': 'http://127.0.0.1:59999'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a4-explicit',
      );
      for (var i = 0; i < 30 && gate2.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // 显式 auto 命中不弹 HIGH 档审批（applyRiskFloor explicitRule 豁免），
      // 进入执行后对拒绝端口快速失败返回结果。
      expect(gate2.pendingApproval, isNull,
          reason: '显式 auto 规则不得被 HIGH 档下限推翻');
      final r = await fut.timeout(const Duration(seconds: 10));
      expect(r, isNotNull, reason: '显式规则放行后应进入执行而非挂起审批');
    });
  });
}