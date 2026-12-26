// 运行中进度行（详细版）：文案分档 + 阶段计时写入点。
//
// 背景：长任务运行中界面上只有不动的「已思考 · N 行」，用户无法区分
// "在等模型""在执行工具""子 Agent 在跑"还是卡死。文案由纯函数
// runProgressLabelForTest 统一生成，阶段时间由 runner 在工具起止/轮首
// 写入（_setCurrentTool / _prepareTurnState），UI 只读差值。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/ide_shell.dart';

void main() {
  String label({
    bool retrying = false,
    String? tool,
    int subAgentCount = 0,
    bool hasReasoning = false,
    bool hasContent = false,
    int toolCalls = 0,
    int phaseMs = 0,
    int turnMs = 0,
    bool commandActivity = false,
    int retryAttempt = 0,
  }) =>
      runProgressLabelForTest(
        retrying: retrying,
        tool: tool,
        subAgentCount: subAgentCount,
        hasReasoning: hasReasoning,
        hasContent: hasContent,
        toolCalls: toolCalls,
        phaseMs: phaseMs,
        turnMs: turnMs,
        commandActivity: commandActivity,
        retryAttempt: retryAttempt,
      );

  test('轮首等模型：正在请求模型 + 阶段与本轮计时', () {
    expect(
      label(phaseMs: 4000, turnMs: 4000),
      '正在请求模型 · 4s（本轮 4s）',
    );
  });

  test('思考流 → 模型思考中；正文流 → 正在输出回答', () {
    expect(
      label(hasReasoning: true, phaseMs: 12000, turnMs: 60000),
      '模型思考中 · 12s（本轮 1分0s）',
    );
    expect(
      label(hasContent: true, phaseMs: 3000, turnMs: 75000),
      '正在输出回答 · 3s（本轮 1分15s）',
    );
  });

  test('工具在途：执行工具 + 工具次数；工具已回等模型：正在等待模型下一步', () {
    expect(
      label(tool: 'read_file', toolCalls: 3, phaseMs: 2000, turnMs: 90000),
      '执行工具：read_file · 2s（本轮 1分30s · 工具 3 次）',
    );
    expect(
      label(toolCalls: 3, phaseMs: 8000, turnMs: 98000),
      '正在等待模型下一步 · 8s（本轮 1分38s · 工具 3 次）',
    );
  });

  test('子 Agent：单个/多个并行按数量报，任务名交给子 Agent 卡', () {
    expect(
      label(
        tool: '子 Agent 调研中：检查对话流',
        subAgentCount: 1,
        phaseMs: 26000,
        turnMs: 130000,
      ),
      '子 Agent 运行中 · 26s（本轮 2分10s）',
    );
    expect(
      label(subAgentCount: 2, phaseMs: 1000, turnMs: 5000),
      '子 Agent 并行运行 2 个 · 1s（本轮 5s）',
    );
  });

  test('纯命令轮次也算已有活动：执行过命令后在等模型→「正在等待模型下一步」', () {
    expect(
      label(commandActivity: true, phaseMs: 6000, turnMs: 40000),
      '正在等待模型下一步 · 6s（本轮 40s）',
    );
  });

  test('流中断自动重试要露出次数（此前静默，用户以为没重试）', () {
    expect(
      label(retrying: true, retryAttempt: 2, phaseMs: 3000, turnMs: 70000),
      '模型响应失败 · 第 2 次重试 · 3s（本轮 1分10s）',
    );
    // 整轮重试（无次数）沿用旧文案。
    expect(
      label(retrying: true, phaseMs: 1000),
      '模型响应失败 · 重试中 · 1s',
    );
  });

  test('重试优先级最高（盖过在途工具与流式内容）', () {
    expect(
      label(
        retrying: true,
        tool: 'read_file',
        subAgentCount: 2,
        hasReasoning: true,
        phaseMs: 5000,
        turnMs: 100000,
      ),
      '模型响应失败 · 重试中 · 5s（本轮 1分40s）',
    );
  });

  test('无计时基准时不显示括号尾巴（异常路径不出现「本轮 0s」）', () {
    expect(label(tool: 'grep'), '执行工具：grep');
  });

  test('在途工具文案缩写：冒号类目/超长截断（进度行单行省略）', () {
    expect(
      runProgressToolLabelForTest('代码审查子 Agent 运行中：diff 范围很长的说明'),
      '代码审查子 Agent 运行中',
    );
    final long = 'tool_${'x' * 40}';
    final short = runProgressToolLabelForTest(long);
    expect(short.endsWith('…'), isTrue);
    expect(short.length, 25);
  });

  test('源码口径：阶段计时只在 _setCurrentTool 与轮首写，UI 不自己造时间', () {
    final streaming =
        File('lib/ai/agent_runner_streaming.dart').readAsStringSync();
    // 统一写入口：写当前工具的同时重设阶段起点。
    expect(streaming.contains('void _setCurrentTool(String sessionId, String? value)'),
        isTrue);
    expect(
      streaming.contains('_phaseStartedAtBySession[sessionId] = _progressClock();'),
      isTrue,
    );
    // 对外只读接口。
    expect(streaming.contains('DateTime? turnStartedAtOf(String sessionId)'), isTrue);
    expect(streaming.contains('DateTime? phaseStartedAtOf(String sessionId)'), isTrue);

    final prep =
        File('lib/ai/agent_runner_turn_prep.dart').readAsStringSync();
    expect(prep.contains('_turnStartedAtBySession[runSessionId] = now;'), isTrue);
    expect(prep.contains('_phaseStartedAtBySession[runSessionId] = now;'), isTrue);

    // 不允许遗漏的直写点（绕过统一入口会让阶段计时停在旧值）。
    for (final f in [
      'lib/ai/agent_runner.dart',
      'lib/ai/agent_runner_review.dart',
      'lib/ai/agent_runner_subagents.dart',
    ]) {
      final src = File(f).readAsStringSync();
      expect(
        RegExp(r'_currentToolBySession\[[^\]]+\]\s*=').hasMatch(src),
        isFalse,
        reason: '$f 仍直写 _currentToolBySession，应改走 _setCurrentTool',
      );
    }

    // 清理：轮末/会话收尾必须摘掉计时桶，防跨轮继承。
    expect(
      File('lib/ai/agent_runner_run.dart')
          .readAsStringSync()
          .contains('_turnStartedAtBySession.clear();'),
      isTrue,
    );
  });

  test('UI 口径：进度行常显（不再只在全空时出现）', () {
    final ui = File('lib/ui/ide_shell_chat_streaming.dart').readAsStringSync();
    expect(ui.contains('RunProgressLine('), isTrue);
    // 旧的条件渲染（四者全空才出一行）已删。
    expect(
      ui.contains('if (reasoning.isEmpty &&\n'
          '                    content.isEmpty &&'),
      isFalse,
    );
    // 底部重复的在途工具行已并入进度行。
    expect(
      ui.contains("!(subAgents.isNotEmpty && tool!.startsWith('子 Agent'))"),
      isFalse,
    );
  });
}
