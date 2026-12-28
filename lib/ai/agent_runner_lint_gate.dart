part of 'agent_runner.dart';

/// B1（Aider lint-and-fix 口径，https://aider.chat/docs/usage/lint-test.html）：
/// 编辑后 lint/test 自动修复闭环——本轮写盘后按配置自动执行校验命令
/// （lint / test 两档，各自开关+命令），非零退出携输出回注为排队追问
///（模型修复），连续失败达 agentLintMaxRetries 上限即转人工（落一条
/// assistant 提示、不再自动重试）。命令经 _executeToolWithGuards 走
/// run_command 同一执行链（三档沙箱 + 审批语义），不旁路执行。配置未设
/// 或本轮无写盘不执行。
/// B7：执行链照常，但自检调用不 bump 重复调用指纹（skipRepeatFingerprint）
/// ——连续复验同一条校验命令不得触发"检测到重复调用"提示。
extension AgentRunnerLintGate on AgentRunner {
  /// 本轮末校验入口：完成轮且有写盘时执行；校验重试轮（计数 > 0）即使
  /// 无写盘也复验（模型可能只改了此轮未触碰的文件/声称已修复）。
  Future<void> runPostWriteLintGate({
    required String runSessionId,
    required List<String> touched,
    required AiProviderConfig provider,
    required AiModelOption model,
    required String? rootPath,
  }) async {
    final retrying = (_lintRetryCountBySession[runSessionId] ?? 0) > 0;
    if (touched.isEmpty && !retrying) return;
    final checks = <(String, String)>[
      if (agentAutoLint && agentLintCommand.trim().isNotEmpty)
        ('lint', agentLintCommand.trim()),
      if (agentAutoTest && agentTestCommand.trim().isNotEmpty)
        ('test', agentTestCommand.trim()),
    ];
    if (checks.isEmpty) return;
    for (final (name, command) in checks) {
      final failed = await _runLintCheckOnce(
        runSessionId: runSessionId,
        checkName: name,
        command: command,
        provider: provider,
        model: model,
        rootPath: rootPath,
      );
      if (failed) return; // 已回注修复追问/转人工，本轮校验链终止。
    }
  }

  /// 执行单条校验命令；失败即处理（回注重试或转人工），返回是否失败。
  Future<bool> _runLintCheckOnce({
    required String runSessionId,
    required String checkName,
    required String command,
    required AiProviderConfig provider,
    required AiModelOption model,
    required String? rootPath,
  }) async {
    (int code, String output)? exec;
    final hook = AgentRunner.debugLintExecutorForTest;
    if (hook != null) {
      exec = await hook(command, rootPath ?? '');
    } else {
      // 生产：走 run_command 同一执行链（三档沙箱 + 审批语义）。
      // B7：系统自检调用不 bump 重复调用指纹——同一校验命令每轮回灌重跑
      // 是同一条命令，计进指纹桶后连续复验≥5 次即向模型注入"检测到重复
      // 调用"，把 Runner 自检误报成模型卡壳（旁路通道与
      // _refreshStaleReads 的 executeApprovedRead 不 bump 先例同口径）。
      final result = await _executeToolWithGuards(
        toolName: 'run_command',
        args: {'command': command},
        provider: provider,
        model: model,
        rootPath: rootPath,
        sessionId: runSessionId,
        skipRepeatFingerprint: true,
      );
      if (result == null) return false; // 被审批拒/取消：视作未失败不回注。
      exec = (result.ok ? 0 : 1, result.output);
    }
    if (exec == null) return false;
    final (code, output) = exec;
    if (code == 0) {
      _lintRetryCountBySession.remove(runSessionId);
      return false;
    }
    final clipped = output.length > 2000
        ? '…${output.substring(output.length - 2000)}'
        : output;
    // B2：校验命令输出属外部数据——截断脱敏（AgentToolResult 构造器已
    // 脱敏）后再包 UNTRUSTED 围栏回灌：排队消息进历史后，跨轮
    // seedUntrustedFromHistory 据围栏关键字继续对本轮提级，注入链断链。
    final clippedFenced = wrapUntrustedToolOutput(
      source: 'lint-gate:$checkName',
      body: clipped,
    );
    final attempt = _lintRetryCountBySession[runSessionId] ?? 0;
    if (attempt >= agentLintMaxRetries) {
      // 转人工：清零计数、落 assistant 提示、不再回注自动修复。
      _lintRetryCountBySession.remove(runSessionId);
      try {
        await _chats.addMessageTo(
          sessionId: runSessionId,
          msg: ChatMessage(
            role: 'assistant',
            text: '【自动校验】$checkName 命令连续 '
                '${agentLintMaxRetries + 1} 次未通过，已转人工处理'
                '（停止自动重试）。\n'
                '命令：$command\n最近输出：\n$clippedFenced',
          ),
        );
      } catch (_) {}
      return true;
    }
    _lintRetryCountBySession[runSessionId] = attempt + 1;
    // 回注重试：排队追问携带失败输出，drain 语义与普通追问一致
    //（上限/费用拦截共用，防校验环绕过既有闸门）。
    queueMessage(
      '【自动校验】$checkName 命令失败（exit $code，'
      '第 ${attempt + 1}/$agentLintMaxRetries 次自动修复）：$command\n'
      '输出：\n$clippedFenced\n请修复上述失败项；本轮结束后我会重新执行校验。',
      sessionId: runSessionId,
      // SYS-NUDGE：这条是 Runner 自己生成的续跑提示，不是用户请求——
      // 不标记的话，证据闸门会把里面的 `flutter analyze` 当“用户本轮明确
      // 要求静态检查”，因校验走旁路直执行而无 run_command 轨迹，反复续跑。
      systemInjected: true,
    );
    return true;
  }
}
