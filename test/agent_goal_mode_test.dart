// B4 Goal mode 回归：五场景——达成停 / 达上限停 / token 超限停 / 取消停 /
// set_goal schema 注册与只读审批归类。框架（GoalModeController）用假钩子
// 离线驱动，接线（ToolRegistry set_goal）用注入 GoalModeDriver 直调校验。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_goal_mode.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode;
import 'package:my_ide/ai/agent_tool_schemas.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:path/path.dart' as p;

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'test-model');

void main() {
  group('B4 GoalModeController 自驱循环', () {
    test('达成停：验证 exit 0 即停，失败输出回灌为下一轮入站消息', () async {
      final rounds = <int>[];
      final controller = GoalModeController(
        spec: const GoalSpec(
          goal: '让 foo_test 变绿',
          verifyCommand: 'flutter test',
          maxRounds: 5,
        ),
        hooks: GoalModeHooks(
          runRound: (message) async {
            rounds.add(rounds.length + 1);
            return '第 ${rounds.length} 轮推进输出';
          },
          runVerify: (command) async {
            // 第 1 轮验证未过，第 2 轮通过（exit 0）。
            if (rounds.length < 2) {
              return const GoalVerifyResult(
                exitCode: 1,
                output: 'TESTS-STILL-RED：1 failing',
              );
            }
            return const GoalVerifyResult(exitCode: 0, output: 'All tests passed!');
          },
        ),
      );
      final report = await controller.drive();
      expect(report.reason, GoalStopReason.achieved, reason: '验证通过即达成停机');
      expect(report.roundsRun, 2, reason: '第 2 轮验证通过，不开第 3 轮');
      expect(report.traces[0].verifyPassed, isFalse);
      expect(report.traces[1].verifyPassed, isTrue);
      expect(rounds, [1, 2]);
      // 回灌管线：第 2 轮入站消息携带第 1 轮验证失败输出。
      final feedback = report.traces[1].message;
      expect(feedback, contains('【Goal mode 第 2 轮】'));
      expect(feedback, contains('TESTS-STILL-RED'), reason: '失败输出回灌下轮');
      expect(feedback, contains('flutter test'));
      // 首轮入站消息带目标与自动验证口径。
      expect(report.traces[0].message, contains('【Goal mode】目标：让 foo_test 变绿'));
      final text = report.render();
      expect(text, contains('已达成'));
      expect(text, contains('第 2 轮：验证通过'));
    });

    test('达上限停：验证恒不过时跑满 maxRounds 熔断，不再开新轮', () async {
      var roundCount = 0;
      final controller = GoalModeController(
        spec: const GoalSpec(
          goal: '修复报错',
          verifyCommand: 'make check',
          maxRounds: 3,
        ),
        hooks: GoalModeHooks(
          runRound: (_) async {
            roundCount++;
            return 'round $roundCount';
          },
          runVerify: (_) async =>
              const GoalVerifyResult(exitCode: 2, output: 'make: *** check 失败'),
        ),
      );
      final report = await controller.drive();
      expect(report.reason, GoalStopReason.maxRounds);
      expect(report.roundsRun, 3, reason: '跑满 maxRounds 即停');
      expect(roundCount, 3);
      expect(report.traces.every((t) => !t.verifyPassed), isTrue);
      final text = report.render();
      expect(text, contains('最大轮数停止（3 轮）'));
      expect(text, contains('轮次：3/3'));
      expect(text, contains('验证未过（exit 2）'));
    });

    test('token 超限停：累计用量按基线差值计，超预算不再开新轮', () async {
      // 用量序列：基线 1000，第 1 轮后 1050（差 50 < 预算 100，继续），
      // 第 2 轮后 1160（差 160 >= 100，熔断停机）。
      final usage = <int>[1000, 1050, 1160];
      var readCalls = 0;
      var roundCount = 0;
      final controller = GoalModeController(
        spec: const GoalSpec(
          goal: '压低告警',
          verifyCommand: 'grep -c WARN log.txt',
          maxRounds: 5,
          tokenBudget: 100,
        ),
        hooks: GoalModeHooks(
          runRound: (_) async {
            roundCount++;
            return 'round $roundCount';
          },
          runVerify: (_) async => const GoalVerifyResult(exitCode: 1, output: '3'),
          readTokens: () async => usage[readCalls++],
        ),
      );
      final report = await controller.drive();
      expect(report.reason, GoalStopReason.tokenBudget, reason: '超预算不再开新轮');
      expect(report.roundsRun, 2);
      expect(roundCount, 2);
      expect(report.tokensUsed, 160, reason: '按基线差值记账（1160-1000）');
      expect(report.render(), contains('token 预算熔断（已用 160 / 预算 100）'));
    });

    test('取消停：轮前取消零轮停机；轮后取消不再验证不开新轮', () async {
      // (a) drive 前取消：一个轮都不跑。
      final before = GoalModeController(
        spec: const GoalSpec(
          goal: 'g',
          verifyCommand: 'true',
          maxRounds: 3,
        ),
        hooks: GoalModeHooks(
          runRound: (_) async => '不应执行',
          runVerify: (_) async => const GoalVerifyResult(exitCode: 0, output: ''),
        ),
      );
      before.cancel();
      final beforeReport = await before.drive();
      expect(beforeReport.reason, GoalStopReason.cancelled);
      expect(beforeReport.roundsRun, 0);
      expect(beforeReport.render(), contains('已取消'));

      // (b) 第 1 轮执行完即取消：不再验证、不再开新轮，轨迹如实记录。
      var verifyCalls = 0;
      var roundDone = false;
      final controller = GoalModeController(
        spec: const GoalSpec(
          goal: 'g',
          verifyCommand: 'true',
          maxRounds: 3,
        ),
        hooks: GoalModeHooks(
          runRound: (_) async {
            roundDone = true;
            return '第 1 轮输出';
          },
          runVerify: (_) async {
            verifyCalls++;
            return const GoalVerifyResult(exitCode: 0, output: '');
          },
          // 生产=审批门会话取消态：第 1 轮结束后才置真（轮前检查点不命中）。
          isCancelled: () => roundDone,
        ),
      );
      final report = await controller.drive();
      expect(report.reason, GoalStopReason.cancelled);
      expect(report.roundsRun, 1);
      expect(verifyCalls, 0, reason: '取消后不再执行验证命令');
      expect(report.traces[0].verify, isNull);
      expect(report.render(), contains('已取消'));
    });
  });

  group('B4 set_goal 工具注册与接线', () {
    late Directory root;
    late ApprovalGate gate;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('b4-set-goal-');
      gate = ApprovalGate();
    });

    tearDown(() async {
      gate.dispose();
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    });

    Map<String, dynamic> schemaOf(String name) {
      for (final t in AgentToolSchemas.base()) {
        final fn = t['function'] as Map<String, dynamic>;
        if (fn['name'] == name) return fn;
      }
      throw StateError('schema 未注册：$name');
    }

    test('schema 注册：goal/verify_command 必填，轮数与 token 预算可选', () {
      final fn = schemaOf('set_goal');
      expect(fn['description'], isNotEmpty);
      final params = fn['parameters'] as Map<String, dynamic>;
      expect(params['required'], ['goal', 'verify_command']);
      final props = params['properties'] as Map<String, dynamic>;
      expect(props.keys, containsAll(['goal', 'verify_command', 'max_rounds', 'token_budget']));
    });

    test('只读档归类：read-only 沙箱不阻断，工具自身无审批决策点', () async {
      // 只读编排档：read-only 沙箱不拒（非写/联网工具），执行不弹审批。
      expect(ToolRegistry.isSandboxBlockedToolForTest('read-only', 'set_goal'),
          isFalse);
      final reg = ToolRegistry(gate: gate);
      final r = await reg.executeWithGuards(
        toolName: 'set_goal',
        args: {'goal': 'g', 'verify_command': 'true'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 'b4-readonly',
      );
      expect(r, isNotNull);
      expect(r!.output, contains('set_goal 未启用'), reason: '无驱动回调占位返回');
      expect(gate.pendingApproval, isNull, reason: 'set_goal 自身无审批决策点');
    });

    test('参数校验：缺必填拒收，max_rounds/token_budget 越界钳制', () {
      final missingGoal = ToolArgs.validate('set_goal', {
        'verify_command': 'true',
      });
      expect(missingGoal.ok, isFalse);
      expect(missingGoal.error, contains('goal'));

      final missingVerify = ToolArgs.validate('set_goal', {'goal': 'g'});
      expect(missingVerify.ok, isFalse);
      expect(missingVerify.error, contains('verify_command'));

      final clamped = ToolArgs.validate('set_goal', {
        'goal': 'g',
        'verify_command': 'true',
        'max_rounds': 999,
        'token_budget': 0,
      });
      expect(clamped.ok, isTrue);
      expect(clamped.args['max_rounds'], 50, reason: '上限钳 50');
      expect(clamped.args['token_budget'], 1, reason: '下限钳 1');
    });

    test('执行接线：驱动回调收到钳制后 GoalSpec，报告渲染进工具输出', () async {
      GoalSpec? captured;
      final reg = ToolRegistry(
        gate: gate,
        runGoalMode: (spec, {sessionId}) async {
          captured = spec;
          return GoalReport(
            reason: GoalStopReason.achieved,
            traces: [
              const GoalRoundTrace(
                round: 1,
                message: 'm',
                output: 'ok',
                verify: GoalVerifyResult(exitCode: 0, output: ''),
              ),
            ],
            tokensUsed: 7,
            spec: spec,
          );
        },
      );
      final r = await reg.executeWithGuards(
        toolName: 'set_goal',
        args: {
          'goal': '让 foo_test 变绿',
          'verify_command': 'flutter test test/foo_test.dart',
          'max_rounds': 999,
          'token_budget': 5000,
        },
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 'b4-wire',
      );
      expect(r!.ok, isTrue, reason: '达成即工具成功');
      expect(captured, isNotNull);
      expect(captured!.goal, '让 foo_test 变绿');
      expect(captured!.verifyCommand, 'flutter test test/foo_test.dart');
      expect(captured!.maxRounds, 50, reason: 'ToolArgs 钳制透传');
      expect(captured!.tokenBudget, 5000);
      expect(r.output, contains('Goal mode 进度报告'));
      expect(r.output, contains('已达成'));
      expect(r.output, contains('token：7/5000'));
      expect(r.untrusted, isTrue, reason: '轮输出按读通道标不可信');
    });

    test('模式门禁：Chat/Plan 拒绝自驱循环', () async {
      final reg = ToolRegistry(gate: gate);
      for (final m in [AgentMode.chat, AgentMode.plan]) {
        final r = await reg.executeWithGuards(
          toolName: 'set_goal',
          args: {'goal': 'g', 'verify_command': 'true'},
          mode: m,
          provider: _provider(),
          model: _model(),
          rootPath: root.path,
          sessionId: 'b4-mode-${m.name}',
        );
        expect(r!.ok, isFalse, reason: '${m.name} 模式应拒绝');
        expect(r.output, contains('set_goal'));
      }
      expect(gate.pendingApproval, isNull);
    });

    test('工作区路径就绪：schema 经 readOnly 过滤不受影响（set_goal 不入子 Agent 只读集）', () {
      // Goal mode 归主循环编排：不进子 Agent 只读集（子 Agent 无驱动回调，
      // 放进去只会拿到"未启用"占位）。
      expect(AgentToolSchemas.isReadOnly('set_goal'), isFalse);
      expect(
        AgentToolSchemas.readOnly().every(
          (t) => (t['function'] as Map<String, dynamic>)['name'] != 'set_goal',
        ),
        isTrue,
      );
      // 主循环 schema 仍注册（防误删）。
      expect(
        AgentToolSchemas.base().any(
          (t) => (t['function'] as Map<String, dynamic>)['name'] == 'set_goal',
        ),
        isTrue,
      );
      // 目录存在性（与 root 撕毁 tearDown 对账，防目录句柄泄漏告警）。
      expect(Directory(p.join(root.path)).existsSync(), isTrue);
    });
  });
}
