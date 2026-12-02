import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart'
    show AgentMode, ApprovalAction, PendingApproval;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:path/path.dart' as p;

AiProviderConfig provider() => AiProviderConfig(
      id: 't',
      name: 't',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption model() => AiModelOption(id: 'm');

void main() {
  group('敏感读审批超时恒拒', () {
    test('isSensitiveReadApprovalForTimeout 仅命中 file-read 敏感标记', () {
      expect(
        ApprovalGate.isSensitiveReadApprovalForTimeout(
          PendingApproval(kind: 'file-read', title: '读取敏感路径', detail: 'd'),
        ),
        isTrue,
      );
      expect(
        ApprovalGate.isSensitiveReadApprovalForTimeout(
          PendingApproval(
              kind: 'file-read', title: '读取工作区外路径', detail: 'd'),
        ),
        isFalse,
      );
      // 非读取 kind 不命中（写类带敏感标记也不进超时放行逻辑）。
      expect(
        ApprovalGate.isSensitiveReadApprovalForTimeout(
          PendingApproval(kind: 'file', title: '写入文件（敏感路径）', detail: 'd'),
        ),
        isFalse,
      );
      expect(
        ApprovalGate.isSensitiveReadApprovalForTimeout(
          PendingApproval(kind: 'read', title: '读取敏感路径', detail: 'd'),
        ),
        isFalse,
      );
    });

    test('敏感路径读审批超时恒拒，普通区外读仍超时放行', () async {
      ApprovalGate.approvalTimeoutForTest = const Duration(milliseconds: 30);
      ApprovalGate.approvalTimeoutContinueForTest = true;
      addTearDown(() {
        ApprovalGate.approvalTimeoutForTest = const Duration(minutes: 5);
        ApprovalGate.approvalTimeoutContinueForTest = null;
      });
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      // 敏感读（title 带『敏感路径』标记，registry 读侧拼入）：超时恒拒。
      final sensitive = gate.askApproval(
        PendingApproval(kind: 'file-read', title: '读取敏感路径', detail: 'd'),
        sessionId: 's-c2-sens',
      );
      expect(await sensitive, isFalse);
      expect(gate.takeApprovalTimeout('s-c2-sens'), isTrue,
          reason: '敏感读超时按拒绝结算（fail-closed），不得自动放行');
      // 普通区外读：开关开启时超时继续放行（既有口径不变）。
      final normal = gate.askApproval(
        PendingApproval(kind: 'file-read', title: '读取工作区外路径', detail: 'd'),
        sessionId: 's-c2-norm',
      );
      expect(await normal, isTrue, reason: '普通区外读超时仍放行');
      expect(gate.takeApprovalTimeout('s-c2-norm'), isFalse,
          reason: '超时放行不置会话超时标记（既有口径）');
    });
  });

  group('二次审批统一经 shouldProceed', () {
    test('策略 read-outside→critical：敏感读被 deny 而非弹 ask', () async {
      final policyDir = await Directory.systemTemp.createTemp('c4-policy-');
      ApprovalReviewPolicy.policyDirForTest = policyDir.path;
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      addTearDown(() {
        ApprovalReviewPolicy.policyDirForTest = null;
        ApprovalReviewPolicy.resetPolicyCacheForTest();
      });
      await File(p.join(policyDir.path, 'approval_review_policy.json'))
          .writeAsString('{"version":1,"risks":{"read-outside":"critical"}}');
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..approveReadOutside = ApprovalAction.ask;
      final ws = await Directory.systemTemp.createTemp('c4-ws-');
      try {
        await File(p.join(ws.path, '.env')).writeAsString('SECRET=1\n');
        final r = await reg.executeWithGuards(
          toolName: 'read_file',
          args: {'path': '.env'},
          mode: AgentMode.agent,
          provider: provider(),
          model: model(),
          rootPath: ws.path,
          sessionId: 's-c4',
        );
        expect(r, isNull, reason: '策略 critical 应直接 deny');
        expect(gate.pendingApproval, isNull,
            reason: '敏感读不得再弹 ask（此前直调 askApproval 绕过策略）');
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await ws.exists()) await ws.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('无策略文件时区外读照常弹 ask（不弱化既有行为）', () async {
      ApprovalReviewPolicy.policyDirForTest = null;
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..approveReadOutside = ApprovalAction.ask;
      final ws = await Directory.systemTemp.createTemp('c4-nofs-');
      try {
        final fut = reg.executeWithGuards(
          toolName: 'read_file',
          args: {'path': '.env'},
          mode: AgentMode.agent,
          provider: provider(),
          model: model(),
          rootPath: ws.path,
          sessionId: 's-c4-plain',
        );
        for (var i = 0; i < 200 && gate.pendingApproval == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(gate.pendingApproval?.kind, 'file-read',
            reason: '无策略文件时仍走 ask 队列');
        gate.resolveApproval(false);
        expect(await fut, isNull);
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await ws.exists()) await ws.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('脏缓冲/后台冲突/task级/委派二次审批不再直调 askApproval（源码口径）', () {
      final read = File('lib/ai/tool_registry_exec_read.dart').readAsStringSync();
      expect(read.contains('_gate.askApproval'), isFalse,
          reason: '区外读二次审批应经 shouldProceed');
      expect(read.contains('_gate.shouldProceed'), isTrue);
      final write =
          File('lib/ai/tool_registry_exec_write.dart').readAsStringSync();
      expect(write.contains('_gate.askApproval'), isFalse,
          reason: '脏缓冲/后台冲突二次审批应经 shouldProceed');
      expect(write.contains('_gate.shouldProceed'), isTrue);
      final agent =
          File('lib/ai/tool_registry_exec_agent.dart').readAsStringSync();
      expect(agent.contains('_gate.askApproval'), isFalse,
          reason: 'task级/委派二次审批应经 shouldProceed');
      expect(agent.contains('_gate.shouldProceed'), isTrue);
      // shouldProceed 透传 entryId：R1-4 按 id 精确摘除不回退。
      final gateSrc = File('lib/ai/approval_gate.dart').readAsStringSync();
      expect(gateSrc.contains('String? entryId,'), isTrue);
    });
  });

  group('整批 deadline 熔断摘除排队审批', () {
    test('批超时按 entryId 摘除审批：点允许不再幽灵执行', () async {
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      Future<bool> ask(String path) => gate.askApproval(
            PendingApproval(
                kind: 'file-read', title: '读取工作区外路径', detail: path),
            sessionId: 's-batch',
            entryId: ApprovalGate.approvalEntryIdFor(
                's-batch', 'read_file', path),
          );
      final f1 = ask('/outside/b1');
      final f2 = ask('/outside/b2');
      await Future<void>.delayed(Duration.zero);
      expect(gate.pendingApproval, isNotNull);
      // 整批 deadline 熔断：runner 按 entryId 摘除本批全部在途/排队审批
      // （与单工具 300s 熔断同口径）。
      expect(
        gate.dropApprovalEntry(
          ApprovalGate.approvalEntryIdFor('s-batch', 'read_file', '/outside/b1'),
        ),
        isTrue,
      );
      expect(
        gate.dropApprovalEntry(
          ApprovalGate.approvalEntryIdFor('s-batch', 'read_file', '/outside/b2'),
        ),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      expect(await f1, isFalse);
      expect(await f2, isFalse);
      expect(gate.pendingApproval, isNull, reason: '审批卡已随熔断摘除');
      // 事后点允许：无可决议对象，孤儿不复活（幽灵执行被阻断）。
      gate.resolveApproval(true);
      expect(gate.pendingApproval, isNull);
    });

    test('deadline 回填路径按 entryId 摘除审批（源码口径）', () {
      final src =
          File('lib/ai/agent_runner_readonly_exec.dart').readAsStringSync();
      final idx = src.indexOf('final restResults =');
      expect(idx, greaterThan(0));
      final endIdx =
          src.indexOf('Future<AgentToolResult?> _executeToolWithGuards', idx);
      final backfill = src.substring(idx, endIdx > idx ? endIdx : src.length);
      expect(backfill.contains('dropApprovalEntry'), isTrue,
          reason: '整批 deadline 截断时未收集项须按 entryId 摘除审批');
      expect(backfill.contains('approvalEntryIdFor'), isTrue);
    });
  });
}
