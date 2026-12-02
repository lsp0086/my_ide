/// B4：Goal mode 长目标自驱循环（来源 Codex goal-mode 本地化口径，
/// https://developers.openai.com/codex/prompting#goal-mode）。
///
/// 给定目标 + 验证命令，循环驱动 Agent 回合：每轮结束后自动执行验证命令
/// （exit 0 视为达成），未过则把失败输出回灌为下一轮入站消息，直到
/// 达成 / 最大轮数熔断 / token 预算熔断 / 用户取消。
///
/// 本文件为可单测的纯 Dart 框架：生产运行时的三个适配点经 [GoalModeHooks]
/// 注入——轮驱动复用 runner 入站管线（run）、验证命令复用 Registry
/// run_command 全链（沙箱+审批）、token 用量走 UsageLedger 当日累计。
library;

// B2 校验（flutter analyze 0 issue）顺手修复：render() 引用的 clip 在本
// 文件未定义（B4 遗留），按全库统一口径改用 clipRunes（rune 安全截断）。
import 'remote_channel.dart' show clipRunes;

/// 目标规格：目标文本 + 验证命令 + 熔断条件。
class GoalSpec {
  const GoalSpec({
    required this.goal,
    required this.verifyCommand,
    this.maxRounds = 5,
    this.tokenBudget = 200000,
  });

  /// 要达成的目标（如"让 foo_test 测试变绿"）。
  final String goal;

  /// 验证命令：每轮结束自动执行，exit 0 视为达成。
  final String verifyCommand;

  /// 最大自驱轮数（达到即熔断停机）。
  final int maxRounds;

  /// 循环累计 token 预算（>=1 生效；超出即熔断停机，不再开新轮）。
  final int tokenBudget;
}

/// 验证命令执行结果：exit 0 即通过。
class GoalVerifyResult {
  const GoalVerifyResult({required this.exitCode, required this.output});

  final int exitCode;
  final String output;

  bool get passed => exitCode == 0;
}

/// 单轮轨迹：轮次 + 入站消息 + 输出摘要 + 验证结果（未验证为 null）。
class GoalRoundTrace {
  const GoalRoundTrace({
    required this.round,
    required this.message,
    required this.output,
    this.verify,
  });

  final int round;
  final String message;
  final String output;
  final GoalVerifyResult? verify;

  bool get verifyPassed => verify?.passed ?? false;
}

/// 停机原因：达成 / 最大轮数 / token 预算 / 取消 / 执行异常。
enum GoalStopReason { achieved, maxRounds, tokenBudget, cancelled, error }

/// 一次 Goal mode 循环的进度报告。
class GoalReport {
  const GoalReport({
    required this.reason,
    required this.traces,
    required this.tokensUsed,
    required this.spec,
  });

  final GoalStopReason reason;
  final List<GoalRoundTrace> traces;
  final int tokensUsed;
  final GoalSpec spec;

  /// 实际执行轮数：round>=1 的轨迹（入参守卫的结构化错误占位 round=0
  /// 不计），避免"未执行任何轮次"却报 1 轮。
  int get roundsRun => traces.where((t) => t.round >= 1).length;

  int get achievedRounds =>
      traces.where((t) => t.verifyPassed).length;

  /// 文本报告：状态行 + 轮次/token 汇总 + 每轮一行（验证结论与摘要）。
  String render() {
    final status = switch (reason) {
      GoalStopReason.achieved => '已达成（验证命令 exit 0）',
      GoalStopReason.maxRounds => '最大轮数停止（${spec.maxRounds} 轮）',
      GoalStopReason.tokenBudget =>
        'token 预算熔断（已用 $tokensUsed / 预算 ${spec.tokenBudget}）',
      GoalStopReason.cancelled => '已取消',
      GoalStopReason.error => '执行异常停止',
    };
    final buf = StringBuffer();
    buf.writeln('== Goal mode 进度报告 ==');
    buf.writeln('目标：${spec.goal}');
    buf.writeln('状态：$status');
    final budget = spec.tokenBudget > 0 ? '$tokensUsed/${spec.tokenBudget}' : '$tokensUsed（未限）';
    buf.writeln(
      '轮次：$roundsRun/${spec.maxRounds}    token：$budget'
      '    验证通过：$achievedRounds 轮',
    );
    for (final t in traces) {
      final v = t.verify;
      final verdict = v == null
          ? '未验证'
          : v.passed
          ? '验证通过'
          : '验证未过（exit ${v.exitCode}）';
      buf.writeln('第 ${t.round} 轮：$verdict');
      final out = clipRunes(t.output, 120);
      if (out.isNotEmpty) buf.writeln('  输出摘要：$out');
      if (v != null && !v.passed) {
        final vo = clipRunes(v.output, 200);
        if (vo.isNotEmpty) buf.writeln('  验证输出：$vo');
      }
    }
    return buf.toString().trimRight();
  }
}

/// 生产适配钩子集合：框架只管编排，执行全部注入。
class GoalModeHooks {
  const GoalModeHooks({
    required this.runRound,
    required this.runVerify,
    this.readTokens,
    this.onProgress,
    this.isCancelled,
  });

  /// 驱动一轮：入站消息进 Agent 管线，返回本轮最终输出（生产=runner.run）。
  final Future<String> Function(String message) runRound;

  /// 执行验证命令（生产=Registry run_command 全链：沙箱+审批）。
  final Future<GoalVerifyResult> Function(String command) runVerify;

  /// 读取累计 token 用量（生产=UsageLedger 当日累计；异常按 0 兜底）。
  final Future<int> Function()? readTokens;

  /// 进度回调（生产=日志）。
  final void Function(String line)? onProgress;

  /// 取消探针（生产=审批门会话取消态；与 [GoalModeController.cancel]
  /// 任一命中即停）。
  final bool Function()? isCancelled;
}

/// B4 核心：Goal mode 自驱循环控制器。
class GoalModeController {
  GoalModeController({required this.spec, required this.hooks});

  final GoalSpec spec;
  final GoalModeHooks hooks;

  bool _cancelRequested = false;

  /// 用户取消：循环在轮间检查点停机，不打断在途轮（由既有轮内取消机制承担）。
  void cancel() => _cancelRequested = true;

  bool get isCancelled =>
      _cancelRequested || (hooks.isCancelled?.call() ?? false);

  void _progress(String line) {
    try {
      hooks.onProgress?.call(line);
    } catch (_) {}
  }

  /// 主循环：逐轮 runRound → 验证 → 达成判定 → 熔断检查。
  /// 执行器抛错按该轮 error 停机（框架不吞轮驱动异常）；验证命令抛错
  /// 按未通过（exit -1）继续，不打断整轮循环。
  Future<GoalReport> drive() async {
    final traces = <GoalRoundTrace>[];
    var tokensBase = 0;
    var used = 0;
    try {
      tokensBase = await hooks.readTokens?.call() ?? 0;
    } catch (_) {}
    Future<int> readUsed() async {
      try {
        final now = await hooks.readTokens?.call() ?? 0;
        final delta = now - tokensBase;
        return delta > 0 ? delta : 0;
      } catch (_) {
        return used;
      }
    }

    var reason = GoalStopReason.maxRounds;
    // 入参守卫：maxRounds<1 是配置错误——此前静默跳过循环，报告落
    // "最大轮数停止（0 轮）"误导。现返回结构化错误，明确指出未执行轮次。
    if (spec.maxRounds < 1) {
      return GoalReport(
        reason: GoalStopReason.error,
        traces: [
          GoalRoundTrace(
            round: 0,
            message: '',
            output:
                'Goal mode 配置错误：maxRounds=${spec.maxRounds}（需 ≥ 1），'
                '未执行任何轮次。请以 maxRounds ≥ 1 重新发起。',
          ),
        ],
        tokensUsed: 0,
        spec: spec,
      );
    }
    if (spec.maxRounds >= 1) {
      for (var round = 1; round <= spec.maxRounds; round++) {
        // 取消检查点：轮间停机优先于一切。
        if (isCancelled) {
          reason = GoalStopReason.cancelled;
          break;
        }
        final message = round == 1
            ? _firstMessage()
            : _feedbackMessage(traces.last);
        String output;
        try {
          output = await hooks.runRound(message);
        } catch (e) {
          traces.add(
            GoalRoundTrace(
              round: round,
              message: message,
              output: '轮次执行异常：$e',
            ),
          );
          reason = GoalStopReason.error;
          break;
        }
        used = await readUsed();
        // 轮结束即查取消：用户停机不再验证、不再开新轮。
        if (isCancelled) {
          traces.add(
            GoalRoundTrace(round: round, message: message, output: output),
          );
          reason = GoalStopReason.cancelled;
          break;
        }
        GoalVerifyResult verify;
        try {
          verify = await hooks.runVerify(spec.verifyCommand);
        } catch (e) {
          verify = GoalVerifyResult(exitCode: -1, output: '验证命令执行异常：$e');
        }
        traces.add(
          GoalRoundTrace(
            round: round,
            message: message,
            output: output,
            verify: verify,
          ),
        );
        _progress(
          'B4 Goal mode 第 $round/${spec.maxRounds} 轮验证：'
          '${verify.passed ? '通过' : '未过（exit ${verify.exitCode}）'}'
          '，token 已用 $used',
        );
        if (verify.passed) {
          reason = GoalStopReason.achieved;
          break;
        }
        // token 预算熔断联动：超限不再开新轮（本轮验证已完成，如实报告）。
        if (spec.tokenBudget > 0 && used >= spec.tokenBudget) {
          reason = GoalStopReason.tokenBudget;
          break;
        }
      }
    }
    return GoalReport(
      reason: reason,
      traces: traces,
      tokensUsed: used,
      spec: spec,
    );
  }

  /// 第 1 轮入站消息：目标 + 自动验证口径告知。
  String _firstMessage() =>
      '【Goal mode】目标：${spec.goal}\n'
      '每轮结束后将自动执行验证命令「${spec.verifyCommand}」'
      '（exit 0 视为达成并停止），最多 ${spec.maxRounds} 轮、'
      'token 预算 ${spec.tokenBudget}。请直接开始推进目标。';

  /// 第 N（>=2）轮入站消息：回灌上一轮验证失败输出。
  String _feedbackMessage(GoalRoundTrace last) {
    final v = last.verify;
    final out = clip(v?.output ?? '', 2000);
    return '【Goal mode 第 ${last.round + 1} 轮】目标：${spec.goal}\n'
        '上一轮验证命令「${spec.verifyCommand}」未通过'
        '${v == null ? '' : '（exit ${v.exitCode}）'}：\n'
        '$out\n'
        '请继续修复以达成目标；本轮结束后会再次自动执行验证命令，'
        'exit 0 即停止。';
  }

  /// rune 级截断（防扩展区中文被 substring 拦腰截断）。
  static String clip(String s, [int max = 200]) {
    if (s.runes.length <= max) return s;
    return '${s.runes.take(max).join()}…';
  }
}
