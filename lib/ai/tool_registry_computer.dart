part of 'tool_registry.dart';

/// computer-use 本机操控执行
extension ToolRegistryComputer on ToolRegistry {
  /// computer-use 本机操控：审批+轮内上限+untrusted。
  Future<AgentToolResult?> _execComputerTools({
    required String toolName,
    required Map<String, dynamic> effectiveArgs,
    required String sessionId,
    required AgentMode mode,
  }) async {
    if (!AgentComputerTools.toolNames.contains(toolName)) {
      return AgentToolResult(ok: false, output: '未知电脑操控工具：$toolName');
    }
    if (mode == AgentMode.chat) {
      return AgentToolResult(ok: false, output: 'Chat 模式禁止操作电脑，请切换到 Agent');
    }
    if (mode == AgentMode.plan) {
      return AgentToolResult(
        ok: false,
        output: 'Plan 模式只做只读调研，不操作电脑。请先出方案，用户切到 Agent 后再执行。',
      );
    }
    // 第6轮-B8：computer_wait 是纯睡眠（无系统级动作），不占轮内配额。
    // 第8轮-B1/B3：batch 按非 wait 子动作数计权（防批量绕过 20 步上限）；
    // 计数改为审批前预检（不 bump）+审批通过后 bump——拒绝/取消不再
    // 消耗额度。截图为只读观测留 LOW（comment 口径见 highRiskTools：
    // computer_screenshot 只读观测，留 LOW）。
    var weight = toolName == 'computer_wait' ? 0 : 1;
    if (toolName == 'computer_batch') {
      weight = 0;
      final raw = effectiveArgs['actions'];
      if (raw is List) {
        for (final item in raw) {
          if (item is Map &&
              '${item['name'] ?? ''}'.trim() != 'computer_wait') {
            weight++;
          }
        }
      }
    }
    final used = sessionId.isEmpty
        ? _computerOpsThisTurn
        : (_computerOpsBySession[sessionId] ?? 0);
    // T-BYPASS：全部允许 = 完全访问，电脑操控轮内限流不再拦。
    // 每轮次数上限走设置（agentComputerOpsPerTurn，默认 20；0 = 不限）。
    final opsLimit = computerOpsPerTurnLimit;
    if (!approvalBypassAll &&
        opsLimit > 0 &&
        weight > 0 &&
        used + weight > opsLimit) {
      return AgentToolResult(
        ok: false,
        output:
            '本轮电脑操控次数超过上限（已用 $used/$opsLimit，本次需 $weight），已拒绝；'
            '可在 设置 → Agent → 电脑操控每轮上限 调高（0 为不限）',
      );
    }
    final computerRule = _matchAutoApprovalRule(toolName, effectiveArgs);
    if (!approvalBypassAll && computerRule == ApprovalAction.deny) {
      return AgentToolResult(ok: false, output: '电脑操控已被自动审批规则拒绝');
    }
    final computerApproved = await _gate.shouldProceed(
      _elevateIfSkillRisk(
        _elevateIfUntrusted(
          // B1：HIGH 档下限抬升——全局 auto 也强制人审；显式 per-tool
          // 规则（computerRule 非空）优先。
          ToolRegistry.applyRiskFloor(
            computerRule ??
                sessionApprovalPolicy(sessionId, 'computer', approveComputer),
            toolName,
            explicitRule: computerRule != null,
          ),
          sessionId: sessionId,
        ),
        toolName,
        sessionId: sessionId,
      ),
      PendingApproval(
        kind: 'computer',
        title:
            '${ToolRegistry.isHighRiskToolForTest(toolName) ? '【高风险】' : ''}'
            '${toolName == 'computer_screenshot'
                ? '本机截图'
                : toolName == 'computer_click'
                ? '本机鼠标点击'
                : toolName == 'computer_move'
                ? '本机鼠标移动'
                : toolName == 'computer_drag'
                ? '本机鼠标拖拽'
                : toolName == 'computer_scroll'
                ? '本机滚轮滚动'
                : toolName == 'computer_press'
                ? '本机按键'
                : toolName == 'computer_type'
                ? '本机键入文本'
                : toolName == 'computer_key'
                ? '本机组合键/修饰键'
                : toolName == 'computer_wait'
                ? '本机等待渲染'
                : toolName == 'computer_batch'
                ? '本机批量操控'
                : '本机打开'}',
        detail:
            '本机系统级操作（屏幕坐标为像素，误点/误输风险自负）${toolName == 'computer_type' ? '\n注意：macOS 键入经剪贴板中转，粘贴后尽力恢复原文本（仅文本）' : ''}${toolName == 'computer_batch' ? '\n批量子动作：${(effectiveArgs['actions'] is List) ? (effectiveArgs['actions'] as List).map((e) => e is Map ? '${e['name'] ?? '?'}' : '?').join(' → ') : '非法'}' : ''}\n${_shortJson(effectiveArgs)}',
      ),
      sessionId: sessionId,
    );
    if (!computerApproved || _gate.isSessionCancelled(sessionId)) {
      return null;
    }
    // T2 审批后执行前取消复检：与 browser 写通道同口径。
    if (_gate.isSessionCancelled(sessionId)) return null;
    // 第8轮-B3：审批通过且未取消后才计额（拒绝/取消不耗 20 步配额）。
    for (var i = 0; i < weight; i++) {
      _bumpTurnCount(sessionId, _computerOpsBySession, () {
        _computerOpsThisTurn++;
      });
    }
    // 第8轮-C2：设置页"电脑控制"参数每次执行前同步（改动下一步即生效）。
    _computerTools
      ..autoShotAfterAction = computerAutoScreenshot
      ..shotSettleMs = computerShotSettleMs
      ..shotMaxEdge = computerShotMaxEdge
      ..blockedApps = computerBlockedApps;
    final stComputer = statusBegin('正在执行 $toolName', sessionId: sessionId);
    try {
      final result = await _computerTools.execute(toolName, effectiveArgs);
      _markUntrusted(result, sessionId: sessionId);
      return result;
    } finally {
      statusEnd(stComputer, sessionId: sessionId);
    }
  }
}
