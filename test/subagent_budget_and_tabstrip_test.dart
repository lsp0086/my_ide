import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 本轮两条口径：
/// 1. 子 Agent 预算/时长可设置（0 = 不限），不再只有硬编码 20000 / 10 分钟；
/// 2. 编辑器标签条可横向滚动（滚轮 dy 转横向 + 按住拖动）。
void main() {
  test('子 Agent token 预算 0 = 不限：预算判定全部短路', () {
    final src = File('lib/ai/subagent_runtime.dart').readAsStringSync();
    final hits = 'tokenBudget > 0 && usedTokens >= tokenBudget'.allMatches(src);
    expect(
      hits.length,
      greaterThanOrEqualTo(4),
      reason: '预算为 0 时不得在首步就 budgetHit，所有判定点都要带 tokenBudget > 0',
    );
    expect(
      src.contains('if (tokenBudget <= 0) return text;'),
      isTrue,
      reason: '不限预算时工具输出不得被 clipToBudget 截断',
    );
    expect(
      src.contains('tokenBudget > 0 && usedTokens >= tokenBudget * 0.8'),
      isTrue,
      reason: '不限预算不得触发 80% 压缩阈值',
    );
  });

  test('设置键接线：预算与时长都从 prefs 读、并传到 runtime', () {
    final settings = File('lib/ai/agent_runner_settings.dart').readAsStringSync();
    expect(settings, contains("'agentSubagentTokenBudget'"));
    expect(settings, contains("'agentSubagentMaxMinutes'"));
    final subs = File('lib/ai/agent_runner_subagents.dart').readAsStringSync();
    expect(subs, contains('tokenBudget: subagentTokenBudget'));
    expect(
      subs.contains('SubagentRuntime.defaultTokenBudget'),
      isFalse,
      reason: '预占也要跟设置（subagentReserveUnit），不能再写死默认预算',
    );
    final runner = File('lib/ai/agent_runner.dart').readAsStringSync();
    expect(runner, contains('int get subagentReserveUnit'));
  });

  test('设置页可调：两个滑块 + 0 档显示「无限」', () {
    final card =
        File('lib/ui/ide_shell_settings_agent_agent_card.dart')
            .readAsStringSync();
    expect(card, contains("title: '子 Agent 预算'"));
    expect(card, contains("title: '子 Agent 时长上限'"));
    expect(card, contains("'agentSubagentTokenBudget'"));
    expect(card, contains("'agentSubagentMaxMinutes'"));
    expect(card, contains("v.round() == 0 ? '无限'"));
  });

  test('标签条可滚动：滚轮转横向 + 按住拖动 + 滚动条', () {
    final src = File('lib/ui/ide_shell_editor.dart').readAsStringSync();
    expect(src, contains('class _TabStripScroll'));
    expect(src, contains('if (event is! PointerScrollEvent) return;'));
    expect(src, contains('onHorizontalDragUpdate: (d) => _scrollBy(-d.delta.dx)'));
    expect(src, contains('Scrollbar(\n          controller: _ctrl,'));
    expect(
      src.contains('scrollDirection: Axis.horizontal'),
      isTrue,
      reason: '标签条仍是横向列表，只是补上滚轮/拖动通道',
    );
    final shell = File('lib/ui/ide_shell.dart').readAsStringSync();
    expect(shell, contains("import 'package:flutter/gestures.dart'"));
  });
}
