part of 'agent_client.dart';

/// OpenAI 协议域：chat/completions 流式解析与工具缓冲
extension _AgentClientOpenAiExt on AgentClient {

  /// 原有 OpenAI Chat Completions 路径，保持行为不变。
  Stream<AgentStreamEvent> _streamOpenAi({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String sessionId = '',
    int? maxTokens,
  }) async* {
    final url = Uri.parse(provider.chatCompletionsUrl);
    final body = <String, dynamic>{
      'model': model.id,
      'messages': messages,
      'stream': true,
      'stream_options': {'include_usage': true},
      // 输出上限：显式入参优先（MCP sampling 的有界补全只用小），其次设置
      // 项「模型输出上限」；都没有就不发（按服务端默认）。此前主对话路径
      // 恒不发：网关默认 4096，大文件写入直接被 length 截断。
      'max_tokens': ?effectiveMaxTokens(maxTokens),
    };
    if (tools != null && tools.isNotEmpty) {
      body['tools'] = tools;
      if (toolChoiceAuto) body['tool_choice'] = 'auto';
    }
    final effort = AgentClient.openAiEffort(model);
    if (effort != null) {
      body['reasoning_effort'] = effort;
    }
    AgentClient.applyCustomParams(body, model);

    final request = http.Request('POST', url);
    request.headers['Content-Type'] = 'application/json';
    request.headers['Accept'] = 'text/event-stream';
    request.headers.addAll(provider.authHeaders());
    request.body = jsonEncode(body);

    // 非 2xx 静默重试，始终复用上面这份初次请求内容
    // A4：预算在发起前创建并透传重试层——startedAt 自请求发起起算，
    // connect+退避+流式共用一份总时限账本（此前响应头后另建一份）。
    final budget = createStreamBudget();
    final response =
        await _sendWithRetry(request, budget: budget, sessionId: sessionId);
    final toolBuffers = <int, Map<String, dynamic>>{};
    // A2：abort 感知门——abort 后周期检查命中即断开本会话在途连接，
    // 服务端静默/慢滴时已取消的流不再挂满 idle（45s）或总时限（5min）。
    await for (var line in _sseLines(
      _abortAwareBytes(response.stream, sessionId),
      budget,
    )) {
        // A2：每事件复查取消标记：取消即退出（不再消费中断后到达的事件，
        // 剩余字节经门断开连接），不 flush 工具缓冲也不发 done。
        if (isAborted(sessionId)) return;
        if (line.isEmpty) continue;
        // A7：跳过非 data: 行（event: 命名事件、": keepalive" 注释行等）——
        // 此前落 jsonDecode 必败刷 R-SSE-OBS 噪声日志，与
        // _streamResponses/_streamAnthropic 通道跳过口径对齐。
        if (!line.startsWith('data:')) continue;
        line = line.substring(5).trimLeft();
        // 空 data 载荷（网关拆行残留）同样跳过，不进 jsonDecode 刷噪声。
        if (line.isEmpty) continue;
        if (line == '[DONE]') {
          for (final entry in toolBuffers.entries) {
            final buf = entry.value;
            // 空名工具不 yield：与 Responses/Anthropic 口径对齐，
            // 否则空参幻觉 tool 会进入下游执行。
            if ('${buf['name'] ?? ''}'.isEmpty) continue;
            yield AgentStreamEvent(
              toolCall: AgentToolCall(
                id: '${buf['id'] ?? 'call_${entry.key}'}',
                name: '${buf['name'] ?? ''}',
                arguments: _parseArgs('${buf['arguments'] ?? '{}'}'),
              ),
            );
          }
          // E4-SELFHEAL：[DONE]=协议正常终止。
          yield AgentStreamEvent(done: true, terminated: true);
          return;
        }
        Map<String, dynamic> data;
        try {
          data = jsonDecode(line) as Map<String, dynamic>;
        } catch (_) {
          // S1-10：jsonDecode 只抛 FormatException（as 失败抛 TypeError），
          // StateError/TimeoutException 不可能从此处冒出；预算超限由外层
          // try 的 rethrow 分支覆盖。非 JSON 行直接跳过。
          // R-SSE-OBS：跳过可观测——网关把长 JSON 拆成多行 data 时此处
          // 静默丢事件，留限频日志供排查。
          AgentClient.logSseParseFailure(line);
          continue;
        }
        try {
          final usage = data['usage'] as Map<String, dynamic>?;
          if (usage != null) {
            // A16：totalTokens 死字段已删（全库零消费），仅产出
            // prompt/completion 两路 usage 供 runner 计费与校准。
            final prompt = (usage['prompt_tokens'] as num?)?.toInt();
            final completion = (usage['completion_tokens'] as num?)?.toInt();
            yield AgentStreamEvent(
              promptTokens: prompt,
              completionTokens: completion,
            );
          }
          final choices = data['choices'] as List?;
          if (choices == null || choices.isEmpty) continue;
          final choice = choices.first as Map<String, dynamic>;
          // B3：finish_reason 透传（length=长度截断，供 Runner 简洁重试）。
          final fr = choice['finish_reason'];
          if (fr is String && fr.isNotEmpty) {
            yield AgentStreamEvent(finishReason: fr);
          }
          final delta = choice['delta'] as Map<String, dynamic>? ?? {};
          final content = delta['content'];
          if (content is String && content.isNotEmpty) {
            yield AgentStreamEvent(content: content);
          }
          final reasoning = delta['reasoning_content'] ??
              delta['reasoning'] ??
              delta['thinking'];
          if (reasoning is String && reasoning.isNotEmpty) {
            yield AgentStreamEvent(reasoning: reasoning);
          }
          final toolCalls = delta['tool_calls'] as List?;
          if (toolCalls != null) {
            for (final tc in toolCalls) {
              final m = tc as Map<String, dynamic>;
              final rawIndex = (m['index'] as num?)?.toInt();
              // 索引碰撞修复：无 index 的 tool_call 不再全归 0 互拼参数，
              // 按 id 分桶，缺省用负序号独立缓冲，避免幻觉空参循环。
              // 显式 index>=0 仍按协议复用（同 index 即同 tool_call 续包）。
              var index = rawIndex ?? -1;
              if (index < 0) {
                final callId = '${m['id'] ?? ''}';
                if (callId.isNotEmpty) {
                  final existing = toolBuffers.entries.where(
                    (e) => '${e.value['id'] ?? ''}' == callId,
                  );
                  if (existing.isNotEmpty) {
                    index = existing.first.key;
                  } else {
                    // 负序号分配后必须确认未被占用：hash 碰撞即另找空位，
                    // 此前直接覆盖旧桶致参数互拼。
                    // R1-Hash：换稳定DJB2——此前String.hashCode进程随机，
                    // 跨进程日志/回放无法对齐。
                    var candidate = -(AgentClient._stableHash(callId) & 0x3fffffff) - 1;
                    while (toolBuffers.containsKey(candidate)) {
                      candidate -= 1;
                    }
                    index = candidate;
                  }
                } else {
                  var candidate = -(toolBuffers.length + 1);
                  while (toolBuffers.containsKey(candidate)) {
                    candidate -= 1;
                  }
                  index = candidate;
                }
              }
              final buf = toolBuffers.putIfAbsent(
                  index, () => {'arguments': ''});
              if (m['id'] != null) buf['id'] = m['id'];
              final fn = m['function'] as Map<String, dynamic>?;
              if (fn != null) {
                if (fn['name'] != null) buf['name'] = fn['name'];
                if (fn['arguments'] != null) {
                  final deltaText = '${fn['arguments']}';
                  buf['arguments'] = '${buf['arguments'] ?? ''}$deltaText';
                  // A8：增量字节计数——此前每 delta 全文拼接+编码 O(n²)。
                  final acc = ((buf['__argsBytes'] as num?)?.toInt() ?? 0) +
                      AgentClient._utf8Length(deltaText);
                  buf['__argsBytes'] = acc;
                  budget.checkToolArgs(acc);
                }
              }
            }
          }
        } catch (e) {
          // 预算类错误（工具参数/行缓冲超限）必须上抛中断流，
          // 不能当“非 JSON 行”吞掉，否则限额被绕过。
          if (e is StateError || e is TimeoutException) rethrow;
          // 形态异常 chunk（choices 元素非 Map 等强转 TypeError）此前静默
          // 吞掉、增量无痕丢失，与 Responses/Anthropic 通道口径不一致；
          // 至少留限频日志可归因（R-SSE-OBS 同口径）。
          AgentClient.logSseParseFailure(line);
        }
    }
    // A29：取消关门后 _abortAwareBytes 使 await for 正常结束也会走到
    // 流尾兜底——与顶部显式 return 同口径：取消即退出，不 flush 半截
    // 工具缓冲（参数可能不完整，_parseArgs 会打 _parseError 标记）也
    // 不发 done，消费方拿不到残缺调用。
    if (isAborted(sessionId)) return;
    for (final entry in toolBuffers.entries) {
      final buf = entry.value;
      // R1-08：异常尾刷同样过滤空名工具——此前仅[DONE]分支过滤，
      // 此处未过滤，空参幻觉tool可进下游审批/执行。与三通道口径对齐。
      if ('${buf['name'] ?? ''}'.isEmpty) continue;
      yield AgentStreamEvent(
        toolCall: AgentToolCall(
          id: '${buf['id'] ?? 'call_${entry.key}'}',
          name: '${buf['name'] ?? ''}',
          arguments: _parseArgs('${buf['arguments'] ?? '{}'}'),
        ),
      );
    }
    yield AgentStreamEvent(done: true);
  }

  /// A6：flush 单个暂存工具桶——此前带 `__missingAdded` 标记（delta 先于
  /// added 到达，服务端重排/丢 added）的桶在 [DONE]/response.completed/流尾
  /// flush 时标记被静默丢弃，乱序恢复无从观测。现标记仍存活时先 yield 一条
  /// 警告（沿用 content 事件形态），再补发工具调用；标记消费后即移除。
  Stream<AgentStreamEvent> _flushToolBuffer(
    int index,
    Map<String, dynamic> buf,
  ) async* {
    if ('${buf['name'] ?? ''}'.isEmpty) return;
    if (buf.remove('__missingAdded') == true) {
      yield AgentStreamEvent(
        content:
            '\n[警告] 工具调用 #$index 缺少 output_item.added 事件，'
            '参数由乱序 arguments.delta 暂存恢复，请核对该调用完整性。\n',
      );
    }
    yield AgentStreamEvent(
      toolCall: AgentToolCall(
        id: '${buf['call_id'] ?? buf['id'] ?? 'call_$index'}',
        name: '${buf['name'] ?? ''}',
        arguments: _parseArgs('${buf['arguments'] ?? '{}'}'),
      ),
    );
  }
}
