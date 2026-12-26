part of 'agent_runner.dart';
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member

/// 断点续跑域（采纳 Cline task resume / OpenHands convo pause-and-resume）：
/// abort/崩溃时把该批未收尾的 tool_calls 快照挂到会话上（随 gzip 会话文件
/// 落盘，复用既有持久化链），resume 时从首个未完成的工具调用重放——
/// 已成功执行过的调用不重放、不重复落盘（磁盘写入由既有 expectedContent
/// 乐观锁/fail-closed 兜底）；审批与写串行语义不变（重放仍走
/// _executeReadOnlyBatch/_executeWriteToolWatched 同一执行链）。
extension AgentRunnerResume on AgentRunner {
  /// 从中断时的本地 messages 尾部派生续跑检查点：定位最后一个
  /// assistant(tool_calls) 批次，未执行（无真实结果）的调用即待重放项。
  /// [executedOutputs] 为轮内已真实执行完成的 tool_call_id → 结果正文
  /// （占位/拒绝/未执行均不登记）。无未收尾调用时返回 null（清除标记）。
  ChatResumeCheckpoint? deriveResumeCheckpoint(
    List<Map<String, dynamic>> messages,
    Map<String, String> executedOutputs,
  ) {
    if (messages.isEmpty) return null;
    var i = messages.length - 1;
    // 第6轮-A11：反向跳过容忍注入消息——steer/hook 注入的 user 消息
    // 夹在 tool 结果之后时，此前 while 遇 user 即停，落到非 assistant
    // 位置返 null 清标记，中断轮无法续跑。user 注入消息随 tool 结果
    // 一并跳过（续跑从最后一个 assistant(tool_calls) 批次定位）。
    while (i >= 0 &&
        (messages[i]['role'] == 'tool' || messages[i]['role'] == 'user')) {
      i--;
    }
    if (i < 0) return null;
    final assistant = messages[i];
    if (assistant['role'] != 'assistant') return null;
    final rawCalls = assistant['tool_calls'];
    if (rawCalls is! List || rawCalls.isEmpty) return null;
    final calls = <ChatResumeToolCall>[];
    for (final c in rawCalls) {
      if (c is! Map) continue;
      final fn = c['function'];
      final id = '${c['id'] ?? ''}'.trim();
      if (id.isEmpty) continue;
      calls.add(
        ChatResumeToolCall(
          id: id,
          name: fn is Map ? '${fn['name'] ?? ''}' : '',
          argsJson: fn is Map ? '${fn['arguments'] ?? '{}'}' : '{}',
        ),
      );
    }
    if (calls.isEmpty) return null;
    final pending = calls
        .where((c) => !executedOutputs.containsKey(c.id))
        .toList();
    if (pending.isEmpty) return null;
    return ChatResumeCheckpoint(
      assistantText: '${assistant['content'] ?? ''}',
      toolCalls: calls,
      executedResults: {
        for (final c in calls)
          if (executedOutputs.containsKey(c.id)) c.id: executedOutputs[c.id]!,
      },
      createdAt: DateTime.now(),
    );
  }

  /// 收尾落标记：有未收尾调用即挂"可继续"检查点，否则清除（正常完成/
  /// 请求失败都把旧标记洗掉，防陈旧检查点被误续跑）。清标记按 sessionId
  /// 作用于 store 内存+磁盘，会话已删时静默。
  Future<void> persistResumeMarker(
    String sessionId,
    ChatResumeCheckpoint? checkpoint,
  ) async {
    try {
      if (checkpoint == null) {
        await _chats.clearSessionResume(sessionId);
      } else {
        await _chats.markSessionResumable(sessionId, checkpoint);
      }
    } catch (_) {}
  }

  /// 重放续跑检查点：把中断批次的 assistant(tool_calls) 与已执行结果重建
  /// 进 [messages]（协议配对完整），再从首个未完成的调用按序执行——
  /// 连续只读段走只读批（超时熔断+取消轮询同主循环），写类逐个走写串行
  /// 看门狗（审批+串行落盘语义不变）。返回 '用户中断' 表示重放中再次
  /// 取消（剩余项已回填占位，由收尾按 executedOutputs 重新标记）。
  Future<String?> replayResumeCheckpoint({
    required String runSessionId,
    required ChatResumeCheckpoint checkpoint,
    required AiProviderConfig provider,
    required AiModelOption model,
    required String? rootPath,
    required List<Map<String, dynamic>> messages,
    required List<String> touched,
    required List<CommandRecord> commandRecords,
    required List<String> stepVersionIds,
    required Map<String, String> executedOutputs,
  }) async {
    final calls = checkpoint.toolCalls;
    // 1) 重建 assistant(tool_calls) 消息（含已执行项——模型需要完整批次）。
    messages.add({
      'role': 'assistant',
      'content': checkpoint.assistantText,
      'tool_calls': [
        for (final c in calls)
          {
            'id': c.id,
            'type': 'function',
            'function': {'name': c.name, 'arguments': c.argsJson},
          },
      ],
    });
    // 2) 结果按 tool_call_id 收集，最后严格按原 tool_calls 顺序统一回填。
    //    A3：此前先追加全部已执行项再追加待执行项，已执行集合非前缀
    //    （如 A、C 已执行）时顺序变 A,C,B，Anthropic 要求 tool_result 与
    //    tool_use 同序，会 400。
    final resultsById = <String, String>{};
    for (final c in calls) {
      final done = checkpoint.executedResults[c.id];
      if (done == null) continue;
      executedOutputs[c.id] = done;
      resultsById[c.id] = done;
    }
    void appendToolMessages() {
      for (final c in calls) {
        final content = resultsById[c.id];
        if (content == null) continue;
        messages.add({
          'role': 'tool',
          'tool_call_id': c.id,
          'name': c.name,
          'content': content,
        });
      }
    }

    // 3) 未执行项：从首个未完成的调用起重放。
    final pending = calls
        .where((c) => !checkpoint.executedResults.containsKey(c.id))
        .toList();
    var i = 0;
    while (i < pending.length) {
      if (isRunSessionCancelled(runSessionId) ||
          _gate.isSessionCancelled(runSessionId)) {
        _backfillResumeRemainder(pending, i, resultsById);
        appendToolMessages();
        return '用户中断';
      }
      final p = pending[i];
      if (_isReadOnlyTool(p.name)) {
        // 连续只读段合批执行（与主循环只读批同口径：Future.wait + 熔断）。
        final batch = <_PendingToolCall>[];
        while (i < pending.length && _isReadOnlyTool(pending[i].name)) {
          final c = pending[i];
          batch.add(
            _PendingToolCall(
              id: c.id,
              name: c.name,
              args: _decodeResumeArgs(c.argsJson),
              argsJson: c.argsJson,
            ),
          );
          i++;
        }
        final results = await _executeReadOnlyBatch(
          batch,
          provider: provider,
          model: model,
          rootPath: rootPath,
          sessionId: runSessionId,
        );
        for (var k = 0; k < batch.length; k++) {
          final item = batch[k];
          if (isRunSessionCancelled(runSessionId) ||
              _gate.isSessionCancelled(runSessionId)) {
            for (var j = k; j < batch.length; j++) {
              resultsById[batch[j].id] = '用户中断，已取消。';
            }
            // 批次之后的 pending 也要补齐，保持 assistant/tool 成对。
            _backfillResumeRemainder(pending, i, resultsById);
            appendToolMessages();
            return '用户中断';
          }
          final r = results[k];
          if (r == null) {
            resultsById[item.id] = '用户拒绝了该操作，已跳过。';
            continue;
          }
          touched.addAll(r.touchedFiles);
          _pushCommandTrace(
            commandRecords,
            item.name,
            item.args,
            r,
            sessionId: runSessionId,
          );
          executedOutputs[item.id] = r.output;
          resultsById[item.id] = r.output;
          // 进度落盘：已执行项移出待重放集合（崩溃后续跑不重放已成功项）。
          await rearmResumeMarker(runSessionId, checkpoint, executedOutputs);
        }
        // 批次内取消时已按 i（批次末尾）补齐后续 pending。
        continue;
      }
      // 写类/命令类：逐个走写串行看门狗（审批门 + 串行落盘不变）。
      final call = _PendingToolCall(
        id: p.id,
        name: p.name,
        args: _decodeResumeArgs(p.argsJson),
        argsJson: p.argsJson,
      );
      final result = await _executeWriteToolWatched(
        pending: call,
        provider: provider,
        model: model,
        rootPath: rootPath,
        sessionId: runSessionId,
      );
      i++;
      if (isRunSessionCancelled(runSessionId) ||
          _gate.isSessionCancelled(runSessionId)) {
        // 执行后取消：结果已拿到的同主循环口径补一条中断占位后停。
        // A9 parity（对照 agent_runner_turn.dart 写循环）：取消前真实写入已
        // 落盘时，touched 必须并入轨迹并补记 ai-edit-step 版本节点，否则该次
        // 磁盘写入既无版本节点也不进对话文件清单，undo/版本追溯盲区。
        if (result != null) {
          touched.addAll(result.touchedFiles);
          // A1（2026-12-22 轮）：执行后取消同样登记已执行输出并落进度——
          // 真实执行已发生（写已落盘/命令已跑），不登记即留在待重放集合，
          // 进程被杀或再次 resume 会把已执行操作再执行一遍（run_command
          // 默认 auto 审批无二次确认）。与正常路径 :261-264 同口径。
          executedOutputs[call.id] = result.output;
          if (AgentRunner.checkpointPerTurn &&
              result.ok &&
              result.touchedFiles.isNotEmpty) {
            try {
              final stepCp = await _checkpoints.checkpoint(
                message:
                    'AI 单步 ${call.name} ${result.touchedFiles.take(2).join(', ')}'
                    '${result.touchedFiles.length > 2 ? ' 等' : ''}（断点续跑取消前已落盘）',
                kind: 'ai-edit-step',
                chatId: runSessionId,
                toolCallId: call.id,
              );
              if (stepCp != null) stepVersionIds.add(stepCp.id);
            } catch (e) {
              debugPrint('[checkpoint] 续跑取消后补记版本失败：$e');
            }
          }
        }
        // 进度落盘：已执行项（含取消前已跑完的）移出待重放集合。
        await rearmResumeMarker(runSessionId, checkpoint, executedOutputs);
        resultsById[call.id] = '用户中断，已取消。';
        _backfillResumeRemainder(pending, i, resultsById);
        appendToolMessages();
        return '用户中断';
      }
      if (result == null) {
        resultsById[call.id] = '用户拒绝了该操作，已跳过。';
        continue;
      }
      touched.addAll(result.touchedFiles);
      _pushCommandTrace(
        commandRecords,
        call.name,
        call.args,
        result,
        sessionId: runSessionId,
      );
      executedOutputs[call.id] = result.output;
      resultsById[call.id] = result.output;
      // 进度落盘：同上——已执行项移出待重放集合。
      await rearmResumeMarker(runSessionId, checkpoint, executedOutputs);
      // 写类成功同主循环补单步版本节点（可回退追溯不断链）。
      if (AgentRunner.checkpointPerTurn &&
          result.ok &&
          result.touchedFiles.isNotEmpty) {
        try {
          final stepCp = await _checkpoints.checkpoint(
            message:
                'AI 单步 ${call.name} ${result.touchedFiles.take(2).join(', ')}'
                '${result.touchedFiles.length > 2 ? ' 等' : ''}（断点续跑补记）',
            kind: 'ai-edit-step',
            chatId: runSessionId,
            toolCallId: call.id,
          );
          if (stepCp != null) stepVersionIds.add(stepCp.id);
        } catch (e) {
          debugPrint('[checkpoint] 续跑单步版本落盘失败：$e');
        }
      }
    }
    appendToolMessages();
    return null;
  }

  /// 重放进度落盘：每执行完一项即把已执行项并入检查点的 executedResults
  /// （待重放集合 = 整批 - 已执行）——进程在重放中途被杀后，下次 resume
  /// 只续剩余项，已成功的写不在待重放集合里（窄窗口内由既有乐观锁/
  /// fail-closed 兜底）。全部完成即清标记。
  Future<void> rearmResumeMarker(
    String sessionId,
    ChatResumeCheckpoint checkpoint,
    Map<String, String> executedOutputs,
  ) async {
    final remaining = checkpoint.toolCalls
        .where((c) => !executedOutputs.containsKey(c.id))
        .toList();
    if (remaining.isEmpty) {
      await persistResumeMarker(sessionId, null);
      return;
    }
    await persistResumeMarker(
      sessionId,
      ChatResumeCheckpoint(
        assistantText: checkpoint.assistantText,
        toolCalls: checkpoint.toolCalls,
        executedResults: {
          for (final c in checkpoint.toolCalls)
            if (executedOutputs.containsKey(c.id)) c.id: executedOutputs[c.id]!,
        },
        createdAt: checkpoint.createdAt,
      ),
    );
  }

  /// 剩余未执行项回填取消占位（只写结果表，统一按原顺序落消息）。
  void _backfillResumeRemainder(
    List<ChatResumeToolCall> pending,
    int fromIndex,
    Map<String, String> resultsById,
  ) {
    for (var j = fromIndex; j < pending.length; j++) {
      resultsById[pending[j].id] = '用户中断，已取消。';
    }
  }

  Map<String, dynamic> _decodeResumeArgs(String argsJson) {
    try {
      final decoded = jsonDecode(argsJson);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return const {};
  }
}
