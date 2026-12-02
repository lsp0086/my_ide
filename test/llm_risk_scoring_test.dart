import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart'
    show ApprovalAction, PendingApproval;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/llm_risk_scoring.dart';

void main() {
  tearDown(() {
    ApprovalGate.llmRiskScoringForTest = null;
    ApprovalGate.llmRiskScoringTimeoutForTest = const Duration(seconds: 10);
  });

  PendingApproval approval() => PendingApproval(
    kind: 'command',
    title: '执行命令',
    detail: '命令摘要：npm test',
  );

  group('LlmRiskScoring 纯函数', () {
    test('prompt 含 kind/title/detail，超长 detail 截断', () {
      final p = LlmRiskScoring.prompt(
        kind: 'command',
        title: '执行命令',
        detail: 'npm test',
      );
      expect(p, contains('command'));
      expect(p, contains('执行命令'));
      expect(p, contains('npm test'));
      final long = 'x' * 3000;
      final clipped = LlmRiskScoring.prompt(
        kind: 'command',
        title: 't',
        detail: long,
      );
      expect(clipped.length, lessThan(long.length));
    });

    test('parse：合法 low/high；非法 JSON/缺字段/枚举外→null', () {
      expect(
        LlmRiskScoring.parse('{"risk": "low", "reason": "常规构建"}')?.level,
        LlmRiskLevel.low,
      );
      final high = LlmRiskScoring.parse(
        '前置说明 {"risk":"high","reason":"rm -rf"} 尾部',
      );
      expect(high?.level, LlmRiskLevel.high);
      expect(high?.reason, 'rm -rf');
      expect(LlmRiskScoring.parse('不是 JSON'), isNull);
      expect(LlmRiskScoring.parse('{"reason": "缺risk"}'), isNull);
      expect(
        LlmRiskScoring.parse('{"risk": "medium", "reason": "枚举外"}'),
        isNull,
      );
    });
  });

  group('ApprovalGate LLM 风险评分动态确认（B3）', () {
    test('低分自动放行：不进 ask 队列直接放行', () async {
      final gate = ApprovalGate();
      var calls = 0;
      gate.llmRiskScorer = (approval, sessionId) async {
        calls++;
        return const LlmRiskScore(level: LlmRiskLevel.low, reason: '常规测试');
      };
      ApprovalGate.llmRiskScoringForTest = true;
      final ok = await gate.shouldProceed(
        ApprovalAction.auto,
        approval(),
        sessionId: 's1',
      );
      expect(ok, isTrue);
      expect(calls, 1);
      expect(gate.pendingApproval, isNull);
    });

    test('高分强制审批：进入 ask 队列，人工批准后放行', () async {
      final gate = ApprovalGate();
      gate.llmRiskScorer = (approval, sessionId) async =>
          const LlmRiskScore(level: LlmRiskLevel.high, reason: '外发数据');
      ApprovalGate.llmRiskScoringForTest = true;
      final fut = gate.shouldProceed(
        ApprovalAction.auto,
        approval(),
        sessionId: 's1',
      );
      // 高分 → 强制人工：审批卡入队待决。
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(gate.pendingApproval, isNotNull);
      gate.resolveApproval(true);
      expect(await fut, isTrue);
    });

    test('评分超时：fail-closed 转人工（ask 队列）', () async {
      final gate = ApprovalGate();
      ApprovalGate.llmRiskScoringTimeoutForTest = const Duration(
        milliseconds: 50,
      );
      gate.llmRiskScorer = (approval, sessionId) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return const LlmRiskScore(level: LlmRiskLevel.low, reason: '慢');
      };
      ApprovalGate.llmRiskScoringForTest = true;
      final fut = gate.shouldProceed(
        ApprovalAction.auto,
        approval(),
        sessionId: 's1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(gate.pendingApproval, isNotNull);
      gate.resolveApproval(true);
      expect(await fut, isTrue);
    });

    test('评分器抛错：fail-closed 转人工', () async {
      final gate = ApprovalGate();
      gate.llmRiskScorer = (approval, sessionId) async {
        throw StateError('网络故障');
      };
      ApprovalGate.llmRiskScoringForTest = true;
      final fut = gate.shouldProceed(
        ApprovalAction.auto,
        approval(),
        sessionId: 's1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(gate.pendingApproval, isNotNull);
      gate.resolveApproval(false);
      expect(await fut, isFalse);
    });

    test('无评分器（无 Key 场景）：fail-closed 转人工', () async {
      final gate = ApprovalGate();
      ApprovalGate.llmRiskScoringForTest = true;
      final fut = gate.shouldProceed(
        ApprovalAction.auto,
        approval(),
        sessionId: 's1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(gate.pendingApproval, isNotNull);
      gate.resolveApproval(true);
      expect(await fut, isTrue);
    });

    test('开关关闭：零开销不调评分器，维持既有直放', () async {
      final gate = ApprovalGate();
      var calls = 0;
      gate.llmRiskScorer = (approval, sessionId) async {
        calls++;
        return const LlmRiskScore(level: LlmRiskLevel.high, reason: '不应生效');
      };
      // 开关未开（llmRiskScoringForTest == null 且 prefs 默认关）。
      final ok = await gate.shouldProceed(
        ApprovalAction.auto,
        approval(),
        sessionId: 's1',
      );
      expect(ok, isTrue);
      expect(calls, 0);
      expect(gate.pendingApproval, isNull);
    });

    test('deny/ask 档不受评分影响：deny 恒拒、ask 恒人工', () async {
      final gate = ApprovalGate();
      var calls = 0;
      gate.llmRiskScorer = (approval, sessionId) async {
        calls++;
        return const LlmRiskScore(level: LlmRiskLevel.low, reason: '');
      };
      ApprovalGate.llmRiskScoringForTest = true;
      expect(
        await gate.shouldProceed(ApprovalAction.deny, approval(), sessionId: 's1'),
        isFalse,
      );
      final fut = gate.shouldProceed(
        ApprovalAction.ask,
        approval(),
        sessionId: 's1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(gate.pendingApproval, isNotNull);
      gate.resolveApproval(true);
      expect(await fut, isTrue);
      // deny/ask 路径均不触发评分。
      expect(calls, 0);
    });
  });
}
