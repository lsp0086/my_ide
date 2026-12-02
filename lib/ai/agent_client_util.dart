part of 'agent_client.dart';

/// 工具域：SSE 行解析、dataUrl 解析、错误体读取、参数解析
extension _AgentClientUtilExt on AgentClient {

  _DataUrlParts? _parseDataUrl(String url) {
    final m = RegExp(r'^data:([^;]+);base64,(.+)$', dotAll: true)
        .firstMatch(url.trim());
    if (m == null) return null;
    return _DataUrlParts(mediaType: m.group(1)!, data: m.group(2)!);
  }

  Future<String> _readErrorBody(
    Stream<List<int>> stream,
    StreamBudget budget, {
    String sessionId = '',
  }) async {
    final buf = StringBuffer();
    // R15R9：超限即排空残留——此前 break 即返，残留体污染连接复用下次请求。
    // R-DRAIN-FIX：原实现在 break 后 `stream.drain()` 对单订阅流二次
    // listen 必抛 StateError 被 catch 静吞，排空实际从未发生。改为
    // "置限额后继续消费丢弃直至流结束"（break 后登记 limitReached，
    // 循环体只累加不写 buf），既让底层 socket 读完，也拿得到报错体。
    // A17：限额按 chunk 字节数累计——此前 buf.length（UTF-16 字符数）
    // 对比字节上限，中文错误体最多提前 3 倍截断，与全库"预算按 UTF-8
    // 字节"口径不一致。
    // R1-A4：静默超时不抛错而是"视为流结束返回已读部分"——TimeoutException
    // 会顶掉 HTTP 状态码，_sendWithRetry 的 429/5xx/503 分类与 Retry-After
    // 全部失真。显式订阅正常返回部分文本；真异常（网络错）原样重抛。
    // A3：计时器改为自起始时刻的固定总 deadline——此前 idle 计时器每收
    // 一个 chunk 即重置（慢滴错误体永不触发）且无总时限、不感知 abort：
    // 持续慢滴使 _sendWithRetry 永久卡在等错误体，用户取消（abort 只置
    // 标记不关连接）无法中断。现每个 chunk 到达即检查到期与 isAborted
    // 提前完成；完全静默时固定 Timer 到期兜底收尾，语义同"总时限"。
    final deadline = DateTime.now().add(budget.connectTimeout);
    var limitReached = false;
    var seenBytes = 0;
    final completer = Completer<void>();
    Timer? deadlineTimer;
    StreamSubscription<List<int>>? sub;
    void finishEarly() {
      deadlineTimer?.cancel();
      sub?.cancel();
      if (!completer.isCompleted) completer.complete();
    }

    sub = stream.listen(
      (chunk) {
        if (DateTime.now().isAfter(deadline) || isAborted(sessionId)) {
          finishEarly();
          return;
        }
        if (limitReached) return;
        seenBytes += chunk.length;
        buf.write(utf8.decode(chunk, allowMalformed: true));
        if (seenBytes >= budget.maxErrorBytes) limitReached = true;
      },
      onError: (Object e, StackTrace st) {
        deadlineTimer?.cancel();
        sub?.cancel();
        if (!completer.isCompleted) completer.completeError(e, st);
      },
      onDone: () {
        deadlineTimer?.cancel();
        if (!completer.isCompleted) completer.complete();
      },
    );
    deadlineTimer = Timer(budget.connectTimeout, finishEarly);
    try {
      await completer.future;
    } finally {
      deadlineTimer.cancel();
    }
    return budget.clipError(buf.toString());
  }

  /// A2：abort 感知字节流门（带会话 id 的流式请求启用）——abort() 只置
  /// 标记不关连接：AgentClient 的 http.Client 为全库共享（整体 close 会
  /// 误伤并行会话在途流，R1-07 口径），只能按会话断开"自己名下"的响应。
  /// 此前已取消的流在服务端静默时挂满 idle 超时（45s）、慢滴时挂满总时限
  /// （5min）。现按会话在途桥接一层：周期检查取消标记，命中即 cancel 上游
  /// 订阅（取消传播到响应字节流，底层连接随即断开，服务端停止生成）并关
  /// 控制器结束下游；流自然结束/被下游取消时经 onDone/onCancel 摘除计时器。
  Stream<List<int>> _abortAwareBytes(
    Stream<List<int>> source,
    String sessionId,
  ) {
    if (sessionId.isEmpty) return source;
    late final StreamController<List<int>> gate;
    late final StreamSubscription<List<int>> sub;
    Timer? abortTimer;
    var upstreamDone = false;
    void closeGate() {
      abortTimer?.cancel();
      if (!gate.isClosed) gate.close();
    }

    gate = StreamController<List<int>>(
      onCancel: () {
        abortTimer?.cancel();
        return sub.cancel();
      },
    );
    sub = source.listen(
      (chunk) {
        if (!gate.isClosed) gate.add(chunk);
      },
      onError: (Object e, StackTrace st) {
        if (!gate.isClosed) gate.addError(e, st);
      },
      onDone: () {
        upstreamDone = true;
        closeGate();
      },
      cancelOnError: true,
    );
    abortTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (isAborted(sessionId)) {
        if (!upstreamDone) sub.cancel();
        closeGate();
      }
    });
    return gate.stream;
  }

  Stream<String> _sseLines(
    Stream<List<int>> byteStream,
    StreamBudget budget,
  ) async* {
    var buffer = '';
    // A6：未换行部分字节数增量累计——此前每 chunk 对整个未换行 buffer
    // 重跑 utf8.encode 计长（O(n²)：1MB 级长 buffer 每行 SSE 都全量编码）。
    // 按 chunk 增量累加，行提取后按离开 buffer 的字节差值扣减，
    // pendingBytes 恒等于 utf8(buffer).length，checkBuffer 语义不变。
    var pendingBytes = 0;
    // 增量解码：多字节字符跨 chunk 时不能按包直接 utf8.decode，
    // 否则 allowMalformed 会把半个字符替换成乱码。用 decoder 绑定字节流。
    // A18：totalDeadline 按绝对 deadline 逐事件检查——此前经
    // Stream.timeout 传入，其语义是"事件间隔超时"（慢滴流永不触发），
    // 与"流总时限"名义不符。起始时刻 + 每事件 isAfter 检查即真总时限，
    // 与 StreamBudget.addBytes 内的同类检查同口径。
    final totalDeadline = DateTime.now().add(budget.totalDeadline);
    final textStream = utf8.decoder.bind(
      withIdleTimeout(byteStream, budget.idleTimeout),
    );
    await for (final text in textStream) {
      if (DateTime.now().isAfter(totalDeadline)) {
        throw TimeoutException('流总时限已到');
      }
      budget.addBytes(AgentClient._utf8Length(text));
      buffer += text;
      pendingBytes += AgentClient._utf8Length(text);
      budget.checkBuffer(pendingBytes);
      while (true) {
        final idx = buffer.indexOf('\n');
        if (idx < 0) break;
        final rawLine = buffer.substring(0, idx);
        buffer = buffer.substring(idx + 1);
        // 离开 buffer 的字节 = 行内容 + 换行符（'\n' 恒 1 字节）。
        pendingBytes -= AgentClient._utf8Length(rawLine) + 1;
        final line = rawLine.trimRight();
        budget.checkLine(AgentClient._utf8Length(line));
        yield line;
      }
    }
    if (buffer.isNotEmpty) {
      budget.checkLine(AgentClient._utf8Length(buffer));
      yield buffer.trimRight();
    }
  }

  Map<String, dynamic> _parseArgs(String raw) {
    try {
      final v = jsonDecode(raw);
      if (v is Map<String, dynamic>) return v;
      if (v is Map) return Map<String, dynamic>.from(v);
    } catch (_) {}
    // 空参打标：截断/半包 JSON 不再静默变 {}，调用方靠该标记识别
    // “幻觉 tool→空参→报错回填→再幻觉”循环，熔断更快停。
    if (raw.trim().isEmpty || raw.trim() == '{}') {
      return <String, dynamic>{};
    }
    return <String, dynamic>{'_parseError': '参数 JSON 解析失败，已按空参处理', '_rawLength': raw.length};
  }
}
