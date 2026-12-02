part of 'mcp_client.dart';

/// D5 测试钩子：stdio 通知路径（_notify）与 !expectResult 分支（_rpc）的
/// stdin.flush() 悬挂超时——管道尾端无人读时（server 卡死不读 stdin）
/// flush 永久悬挂，无超时则把通知路径/发送方整个挂死。生产默认 5s；
/// 单测注入更短值即可验证"悬挂后超时收敛不挂死"，无需真等 5s。
@visibleForTesting
Duration mcpFlushTimeoutForTest = const Duration(seconds: 5);

/// F6 测试钩子：sampling/createMessage 转发超时。生产默认 120s（模型调用
/// 可较长；server 侧等待该应答），单测注入更短值验证超时回错。
@visibleForTesting
Duration mcpSamplingForwardTimeoutForTest = const Duration(seconds: 120);

/// F6 测试钩子：elicitation/create 等待审批超时。生产默认 60s（任务口径：
/// 默认拒绝超时 60s，fail-closed 先到者按 cancel 回应；早于 ApprovalGate
/// 自身 5min 审批超时先触发），单测注入短值。
@visibleForTesting
Duration mcpElicitationTimeoutForTest = const Duration(seconds: 60);

/// G6 测试钩子：SSE 回退流式消费总预算（POST 404/405 后的 GET 回退，
/// 从响应头到达起算，含等待匹配 data 事件的全部时间）。生产默认 10s
/// （原 client.get 缓冲式回退的超时口径）；单测注入短值验证"流不结束
/// 也能快速收敛/到期放弃"。
@visibleForTesting
Duration mcpSseFallbackBudgetForTest = const Duration(seconds: 10);

/// 协议域：stdout 分帧、消息分发、未知方法应答、通知、RPC 与 SSE
extension _McpSessionProtocolExt on McpSession {

  void _onStdioBytes(List<int> bytes) {
    // A4-2：改分块 UTF-8 解码——上 chunk 残留的不完整多字节序列由解码器
    // 保留到下 chunk 续拼，不再逐 chunk 独立 decode 切出 U+FFFD；解码成
    // 字符串后仍进原有行扫描（按 \n 分帧、单行上限、溢出扫描偏移不变）。
    _stdoutByteSink.add(bytes);
    // R-BUF-DISPATCH：先按行扫描 dispatch 所有完整行，溢出判定只看
    // 扫描后残留的"无换行尾部"——此前溢出分支先于扫描 return，
    // 缓冲里已完整的合法行随 keep 截断一起被丢弃、从未进 _handleMessage，
    // 整批在途请求悬挂到各自超时（注释声称"保留完整行"与实现相反）。
    // E5：滑动扫描偏移——在既有字符串上 indexOf 找行，循环结束一次性
    // 移除已消费前缀。此前每行全量 toString+clear+write（大缓冲 O(n²)
    // 主 isolate 卡顿，对照 lsp_client.dart A21 水位续扫同类修法）。
    // 行为不变：按 \n 分帧、单行上限保护、空行跳过。
    var raw = _stdoutBuf.toString();
    var scan = 0;
    while (true) {
      final nl = raw.indexOf('\n', scan);
      if (nl < 0) break;
      final line = raw.substring(scan, nl).trim();
      scan = nl + 1;
      if (line.isEmpty) continue;
      if (line.length > McpSession._maxStdioLine) {
        _lastError = 'MCP 单行过大，已丢弃';
        continue;
      }
      _handleMessage(line);
    }
    if (scan > 0) {
      final rest = scan >= raw.length ? '' : raw.substring(scan);
      _stdoutBuf
        ..clear()
        ..write(rest);
      raw = rest;
    }
    // 溢出兜底只看"无换行尾部"：完整行已全部 dispatch，仅当残留
    // 半行仍超 McpSession._maxStdioBuffer（对端持续发无换行巨行）才整体报错清空
    // 并 fail 全部在途请求，防内存无界增长。
    if (raw.length > McpSession._maxStdioBuffer) {
      _stdoutBuf.clear();
      _lastError = 'MCP stdout 未换行缓冲过大，已丢弃';
      for (final c in _pending.values) {
        if (!c.isCompleted) {
          c.completeError(StateError('MCP stdout 缓冲过大'));
        }
      }
      _pending.clear();
    }
  }

  void _handleMessage(String line) {
    Map<String, dynamic> msg;
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map) return;
      msg = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return;
    }
    // 无 id 的 notification：透出回调，不崩。
    if (!msg.containsKey('id') && msg['method'] is String) {
      _handleNotification('${msg['method']}', msg['params']);
      return;
    }
    // id 归一化后查 pending：JSON-RPC 允许字符串 id，服务端回显 "3" 也须
    // 命中 int 注册键，否则响应被当孤儿丢弃、请求假死到超时。
    final idKey = McpSession.normalizeRpcId(msg['id']);
    if (idKey != null) {
      final completer = _pending.remove(idKey);
      if (completer != null) {
        if (completer.isCompleted) return;
        if (msg.containsKey('error')) {
          completer.completeError(
            StateError('MCP error: ${jsonEncode(msg['error'])}'),
          );
        } else {
          completer.complete(msg);
        }
        return;
      }
    }
    // HTTP/SSE 响应里混入的 notification 同样透出；带 id 的 server→client
    // 请求（sampling/roots/elicitation）由 F6 分发器接管应答，未实现方法
    // 保持 JSON-RPC -32601——此前当孤儿丢弃，server 端可能挂起等待响应。
    if (msg['method'] is String) {
      if (idKey != null) {
        if (!_handleServerRequest('${msg['method']}', msg['params'], msg['id'])) {
          _replyMethodNotFound('${msg['method']}', msg['id']);
        }
      } else {
        _handleNotification('${msg['method']}', msg['params']);
      }
    }
  }

  /// R1-Ex E14：主动取消在途请求——从 _pending 摘槽并 completeError
  /// （外层 callQualifiedTool 60s 超时兜底用），槽位立即释放。摘槽仅在
  /// 映射里仍是本 completer 时生效（防 id 复用误摘），重复取消幂等。
  void _cancelPending(Object id, Completer<Map<String, dynamic>> completer) {
    if (!identical(_pending.remove(id), completer)) return;
    if (!completer.isCompleted) {
      completer.completeError(StateError('MCP 请求已取消'));
    }
  }

  /// F6：server→client 请求分发（带 id）。已实现的三方法在此接管应答：
  /// - roots/list：返回当前工作区根（只读，无需审批，同步即答，无超时）；
  /// - sampling/createMessage：按配置三档（默认拒绝），异步有超时；
  /// - elicitation/create：接审批队列（拒绝/超时/未装配即 cancel），有超时。
  /// 返回 false = 未实现，调用方回 -32601 兜底（其余方法保持原行为）。
  bool _handleServerRequest(String method, dynamic params, Object? id) {
    switch (method) {
      case 'roots/list':
        _replyResult(id, {
          'roots': [
            for (final root in workspaceRoots)
              if (root.trim().isNotEmpty)
                {
                  'uri': Uri.file(root.trim()).toString(),
                  'name': root.trim().split(Platform.pathSeparator).last,
                },
          ],
        });
        return true;
      case 'sampling/createMessage':
        unawaited(_handleSamplingRequest(params, id));
        return true;
      case 'elicitation/create':
        unawaited(_handleElicitationRequest(params, id));
        return true;
    }
    return false;
  }

  /// F6：sampling/createMessage 三档。默认 deny（设置开关关）回结构化
  /// -32603"未启用"明确文案；超时（mcpSamplingForwardTimeoutForTest，
  /// 默认 120s）或转发异常回结构化错误；forward 未装配 handler 自动降级
  /// structuredDeny——绝不静默烧 token。
  Future<void> _handleSamplingRequest(dynamic params, Object? id) async {
    final p = params is Map ? Map<String, dynamic>.from(params) : <String, dynamic>{};
    const denyCode = -32002;
    const denyMessage =
        'sampling/createMessage 已被客户端策略拒绝：未授权该 MCP 服务器使用模型采样';
    switch (samplingPolicy) {
      case McpSamplingPolicy.deny:
        // F6：默认（设置开关关）按任务口径回结构化 -32603 明确文案——
        // 不再伪装 -32601"未实现"（方法已实现，只是未授权）。
        _replyError(
          id,
          -32603,
          'sampling/createMessage 未启用：MCP 模型采样默认关闭，'
          '如需允许该服务器使用模型采样，请在 MCP 设置中开启',
        );
        return;
      case McpSamplingPolicy.structuredDeny:
        _replyError(id, denyCode, denyMessage);
        return;
      case McpSamplingPolicy.forward:
        final handler = samplingForwardHandler;
        if (handler == null) {
          _replyError(id, denyCode, '$denyMessage（转发未装配）');
          return;
        }
        try {
          final result = await handler(p).timeout(mcpSamplingForwardTimeoutForTest);
          if (result == null) {
            _replyError(id, denyCode, '$denyMessage（转发方拒绝）');
            return;
          }
          _replyResult(id, result);
        } on TimeoutException {
          _replyError(id, denyCode, 'sampling/createMessage 转发超时');
        } catch (e) {
          _replyError(id, denyCode, 'sampling/createMessage 转发失败：${McpSession.redactSecrets('$e')}');
        }
    }
  }

  /// F6：elicitation/create 接审批队列。文案/文本输入有界 4KB；拒绝（handler
  /// 回 false）、超时（mcpElicitationTimeoutForTest，默认 60s）、未装配
  /// handler 一律回 action=cancel（不带 content），server 端不挂起。
  Future<void> _handleElicitationRequest(dynamic params, Object? id) async {
    final p = params is Map ? Map<String, dynamic>.from(params) : <String, dynamic>{};
    final message = McpElicitationResult.clipUtf84KB('${p['message'] ?? ''}');
    final schemaRaw = p['requestedSchema'];
    final schema = schemaRaw is Map
        ? Map<String, dynamic>.from(schemaRaw)
        : <String, dynamic>{};
    final handler = elicitationHandler;
    McpElicitationResult? result;
    if (handler != null) {
      try {
        result = await handler(
          McpElicitationRequest(message: message, requestedSchema: schema),
        ).timeout(mcpElicitationTimeoutForTest);
      } on TimeoutException {
        result = null;
      } catch (_) {
        result = null;
      }
    }
    // 应答口径收敛：仅 accept 携带 content；非法 action 视为 cancel。
    final action = result?.action ?? '';
    if (action == 'accept' && result != null) {
      _replyResult(id, {'action': 'accept', 'content': result.content ?? <String, dynamic>{}});
      return;
    }
    _replyResult(id, {'action': 'cancel'});
  }

  /// 轮次1：对未实现的 server→client 请求回 JSON-RPC -32601（按传输层
  /// 同信封：stdio 写 stdin，HTTP POST 端点），尽力而为不崩。
  void _replyMethodNotFound(String method, Object? id) =>
      _replyError(id, -32601, 'Method not supported: $method');

  /// F6：server→client 应答助手——统一信封（jsonrpc/id/result），传输层
  /// 与 _replyMethodNotFound 同口径（stdio 写 stdin，HTTP POST 端点）。
  void _replyResult(Object? id, Map<String, dynamic> result) =>
      _sendServerMessage(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': id,
        'result': result,
      });

  void _replyError(Object? id, int code, String message) =>
      _sendServerMessage(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message},
      });

  void _sendServerMessage(Map<String, dynamic> payload) {
    try {
      if (config.transport == McpTransportType.stdio) {
        final proc = _process;
        if (proc == null) return;
        proc.stdin.writeln(jsonEncode(payload));
        // R1-Ex E7：flush 包超时（与 _rpc/_notify 的 mcpFlushTimeoutForTest
        // 同口径）——server 卡死不读 stdin 时管道写满，无超时 flush 永久
        // 悬挂。server→client 应答属尽力而为：超时/失败静默吞掉，不崩会话。
        proc.stdin.flush().timeout(mcpFlushTimeoutForTest).catchError((_) {});
        return;
      }
      final client = _http;
      if (client == null) return;
      final uri = Uri.parse(config.url.trim());
      final expandedHeaders = McpConfigImporter.expandEnvMap(config.headers);
      final req = http.Request('POST', uri)
        ..headers.addAll({
          'Content-Type': 'application/json',
          ...expandedHeaders,
          // F3：应答也走同一受保护端点，带当前 Bearer（无则裸发）。
          ..._bearerHeader(),
          'Mcp-Session-Id': ?_sessionId,
        })
        ..body = jsonEncode(payload);
      final respFuture = client.send(req);
      unawaited(() async {
        late final http.StreamedResponse resp;
        try {
          resp = await respFuture.timeout(const Duration(seconds: 5));
        } on TimeoutException {
          // E4：超时只放弃 Future 不取消底层——迟到的响应流无人订阅，
          // keep-alive socket 悬挂泄漏。有限等待迟到响应落地后取消其流
          // 强制关 socket；等不到即放弃（disconnect 的 close() 兜底）。
          unawaited(() async {
            try {
              final lateResp =
                  await respFuture.timeout(const Duration(seconds: 5));
              try {
                // ByteStream 无 cancel（http 1.6 API）：订阅后立即取消即关 socket。
                await lateResp.stream.listen((_) {}).cancel();
              } catch (_) {}
            } catch (_) {}
          }());
          return;
        } catch (_) {
          return;
        }
        // E4：成功路径同样消费响应体——只读 headers 后不 drain 会让
        // 连接不可复用（WebDAV 同类口径）。
        try {
          await resp.stream.drain<void>().timeout(const Duration(seconds: 5));
        } catch (_) {}
      }());
    } catch (_) {}
  }

  void _handleNotification(String method, dynamic params) {
    try {
      final map = params is Map ? Map<String, dynamic>.from(params) : <String, dynamic>{};
      if (method == 'notifications/tools/list_changed') {
        try {
          final now = DateTime.now();
          if (_lastToolsChangedAt == null ||
              now.difference(_lastToolsChangedAt!) >= const Duration(milliseconds: 500)) {
            _lastToolsChangedAt = now;
            _toolsChangedPending = false;
            onToolsChanged?.call();
          } else {
            // E10：窗口内后续变更 trailing 补发——置 pending 标记，Timer 到期
            // （按窗口剩余时间）补发一次后重置，节流窗口内不再丢尾。
            _toolsChangedPending = true;
            final remain = const Duration(milliseconds: 500) -
                now.difference(_lastToolsChangedAt!);
            _toolsChangedTimer ??= Timer(
              remain.isNegative ? Duration.zero : remain,
              () {
                _toolsChangedTimer = null;
                if (!_toolsChangedPending) return;
                _toolsChangedPending = false;
                _lastToolsChangedAt = DateTime.now();
                onToolsChanged?.call();
              },
            );
          }
        } catch (_) {}
        return;
      }
      if (method == 'notifications/message') {
        // 轮次1：logging 直接进 _logs（此前 onLog 回调生产代码无人接线，
        // 仅触发处空转，属死代码已删）；progress 无消费者一并删除。
        _appendLog(jsonEncode(map));
      }
      // B3-1：progress 通知（请求 _meta.progressToken 的回执）进日志，
      // 便于面板观察长任务；不影响 pending 结算。
      if (method == 'notifications/progress') {
        final token = '${map['progressToken'] ?? ''}';
        final pct = map['progress'];
        final total = map['total'];
        final label = token.isEmpty ? '' : '[$token] ';
        final pctText = pct is num && total is num && total > 0
            ? ' ${(pct / total * 100).round()}%'
            : (pct is num ? ' $pct' : '');
        _appendLog('MCP 进度：$label${map['message'] ?? ''}$pctText'.trim());
      }
      // A11：B3-1 资源订阅回调已随死代码删除（生产无订阅方）。
    } catch (_) {}
  }

  Future<Map<String, dynamic>> _rpc(
    String method, {
    Map<String, dynamic>? params,
    bool expectResult = true,
    // R1-Ex E14：外层超时取消句柄（stdio 摘 _pending 槽；A4-1：HTTP 经
    // 取消门结算 await 立即释放 _httpInFlight 槽，不再占至内层超时）。
    McpRpcCancel? cancelToken,
  }) async {
    final id = _nextId++;
    final payload = <String, dynamic>{
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': ?params,
      // B3-1：MCP 2026-07-28 起每个请求 MUST 带 _meta——progress token
      // 供 server 推送 notifications/progress 时关联本次请求（缺字段时
      // 严格 server 直接拒请求）。token 与请求 id 同值，回读即可定位。
      '_meta': {'progressToken': '$id'},
    };
    if (config.transport == McpTransportType.stdio) {
      final proc = _process;
      if (proc == null) throw StateError('stdio 未连接');
      // 背压熔断：pending 超 maxConcurrent 即拒新请求，防 hang server 无限堆 future。
      // R-PENDING-NOTIFY：只对 expectResult（真占 pending 槽的）检查——
      // 此前通知（notifications/initialized 等不占槽）在 pending 打满时
      // 也被误拒，导致握手收尾通知丢失、server 侧状态不一致。
      if (expectResult && _pending.length >= _maxPendingRequests) {
        throw StateError('MCP 在途请求过多，已熔断');
      }
      if (!expectResult) {
        try {
          proc.stdin.writeln(jsonEncode(payload));
          // D5：flush 加 5s 超时（可注钩子，单测注入短值验证）——管道尾端
          // 无人读时（server 卡死不读 stdin）flush 永久悬挂，此前的 await
          // 把通知路径整个挂死，后续全部请求一同堆积到超时。
          await proc.stdin.flush().timeout(mcpFlushTimeoutForTest);
        } catch (e) {
          throw StateError('MCP 发送失败（进程可能已退出）：$e');
        }
        return const {};
      }
      // 先注册 pending 再写 stdin：await flush 期间到达的响应必须能命中
      // pending，后注册会被当孤儿丢弃、请求假死到超时。发送失败即清理注册项。
      final completer = Completer<Map<String, dynamic>>();
      _pending[id] = completer;
      // R1-Ex E14：挂载取消句柄——外层超时 cancel() 即摘 _pending 槽并
      // completeError，孤儿 pending 不再占槽至内层 _timeout（上限 300s），
      // maxConcurrent=1 时不再连锁触发"在途请求过多已熔断"。
      cancelToken?._arm(() => _cancelPending(id, completer));
      if (!identical(_process, proc)) {
        _pending.remove(id);
        cancelToken?._disarm();
        throw StateError('MCP 连接已更换，已丢弃旧请求');
      }
      // R1-Ex E14：listener 链先于任何 await 建立——cancel（或响应）在
      // flush await 间隙到达时 completer 必已有监听者，否则 completeError
      // 无监听即成未处理异步错误炸 isolate。
      final future = completer.future.timeout(
        _timeout,
        onTimeout: () {
          _pending.remove(id);
          throw TimeoutException('MCP 请求超时：$method');
        },
      );
      // R1-Ex E14：终结即卸载句柄（此后 cancel() 为 no-op，防句柄误伤；
      // id 单调递增不复用，卸载为收口）。经 then 挂监听而非 whenComplete
      // 包装返回——包装 future 在 flush await 间隙尚未被调用方 await，
      // 错误完成会成无监听错误；对同一 future 多监听无此问题。
      if (cancelToken != null) {
        unawaited(
          future.then(
            (_) => cancelToken._disarm(),
            onError: (Object _) => cancelToken._disarm(),
          ),
        );
      }
      try {
        proc.stdin.writeln(jsonEncode(payload));
        // E1：flush 加超时（与通知分支 mcpFlushTimeoutForTest 同口径）——
        // 管道尾端无人读时（server 卡死不读 stdin）flush 永久悬挂，而
        // completer.future.timeout(_timeout) 在 flush 返回后才建立，请求
        // 被永久挂死、pending 堆满触发"在途过多"熔断。超时须清理 pending
        // 并按超时分类抛错。
        await proc.stdin.flush().timeout(mcpFlushTimeoutForTest);
        if (McpSession.dropProcessBeforeFlushForTest) _process = null;
      } on TimeoutException {
        _pending.remove(id);
        cancelToken?._disarm();
        throw TimeoutException('MCP 请求超时：$method（发送 flush 悬挂）');
      } catch (e) {
        _pending.remove(id);
        cancelToken?._disarm();
        throw StateError('MCP 发送失败（进程可能已退出）：$e');
      }
      if (!identical(_process, proc)) {
        _pending.remove(id);
        cancelToken?._disarm();
        throw StateError('MCP 连接已更换，已丢弃旧请求');
      }
      return future;
    }

    // Streamable HTTP：POST JSON-RPC，兼容 SSE 或纯 JSON 响应
    // 轮次1：HTTP 路径同口径熔断——此前仅 stdio 有在途上限，慢 server
    // 高频调用无界堆积。
    if (expectResult && _httpInFlight >= _maxPendingRequests) {
      throw StateError('MCP 在途请求过多，已熔断');
    }
    final client = _http;
    if (client == null) throw StateError('HTTP 未连接');
    final uri = Uri.parse(config.url.trim());
    final expandedHeaders = McpConfigImporter.expandEnvMap(config.headers);
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json, text/event-stream',
      ...expandedHeaders,
      // F3：OAuth Bearer（有 token 才带）。
      ..._bearerHeader(),
      'Mcp-Session-Id': ?_sessionId,
    };
    // A4-1：HTTP 路径挂载取消门——cancelToken 此前仅 stdio 挂载，外层
    // 60s 超时对 HTTP 无效：慢 POST 占 _httpInFlight 槽至内层 _timeout
    // （上限 300s），maxConcurrent 小时连锁触发"在途请求过多已熔断"。
    // 现经 Future.any 竞速：cancel() 即以 TimeoutException 结算本次 await
    // （槽位 finally 立即释放）；底层 socket 仍由内层 _timeout 收口，输家
    // future 的迟来完成/错误由 Future.any 吸收（无 unhandled error）。
    final cancelGate = Completer<Never>();
    if (cancelToken != null) {
      cancelToken._arm(() {
        if (!cancelGate.isCompleted) {
          cancelGate.completeError(
            TimeoutException('MCP 请求超时：$method（外层取消）'),
          );
        }
      });
    }
    http.Response response;
    _httpInFlight++;
    // D59：持 future——Future.any 的超时/取消分支只结算 await，底层
    // POST 无人消费（晚到完成/错误既无 unhandled error 兜底，也会半途
    // 占住 keep-alive 连接；慢 server 反复超时时逐次泄漏）。超时/取消
    // 后统一排干（http 包 post 为整体缓冲响应，await 到即释放连接）。
    final postFuture =
        client.post(uri, headers: headers, body: jsonEncode(payload));
    try {
      response = await Future.any<http.Response>([
        postFuture.timeout(_timeout),
        if (cancelToken != null) cancelGate.future,
      ]);
    } on TimeoutException {
      unawaited(_drainLateMcpResponse(postFuture));
      throw TimeoutException('MCP 请求超时：$method');
    } finally {
      _httpInFlight--;
      cancelToken?._disarm();
    }
    // Streamable HTTP 失败时回退 SSE GET（Accept: text/event-stream）尝试一次。
    // 轮次1：回退结果仅接受与请求 id 匹配的响应——SSE GET 是广播流，
    // 此前取最后一条 data 当本次结果，可能把无关通知/旧响应当工具输出。
    // G6：client.get 会整体缓冲 SSE 体，而真 SSE 流永不结束——POST 404
    // 且 GET 通道存活时固定烧满超时才落到错误/会话自愈路径。改
    // client.send 读到响应头即返回，随后流式逐行消费（命中请求 id 立即
    // 断开），总预算 mcpSseFallbackBudgetForTest 兜底（流不结束也收敛）。
    if ((response.statusCode == 404 || response.statusCode == 405) &&
        expectResult) {
      try {
        final sseHeaders = <String, String>{
          'Accept': 'text/event-stream',
          ...expandedHeaders,
          // F3：OAuth Bearer（有 token 才带）。
          ..._bearerHeader(),
          'Mcp-Session-Id': ?_sessionId,
        };
        final req = http.Request('GET', uri)..headers.addAll(sseHeaders);
        final streamed =
            await client.send(req).timeout(const Duration(seconds: 10));
        final parsed = await _consumeSseFallback(
          streamed,
          matchId: McpSession.normalizeRpcId(payload['id']),
        );
        if (parsed != null) return parsed;
      } catch (_) {}
    }
    final sid = response.headers['mcp-session-id'];
    if (sid != null && sid.isNotEmpty) _sessionId = sid;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      // F3：OAuth 401——单飞刷新一次并重试本请求（guard 内重试防自旋，
      // 第二次 401 落到下方既有路径收敛；initialize 同样允许刷新——
      // 连接期 token 失效正是刷新场景，无自旋风险）。刷新前记录
      // WWW-Authenticate 提示（scope hint 供后续 authorize 使用）。
      // 刷新失败或未启用 OAuth 时落到既有 D3 会话自愈/统一抛错。
      if (response.statusCode == 401 &&
          expectResult &&
          !_oauthRefreshing &&
          oauthClient != null) {
        _oauthRefreshing = true;
        oauthClient!.noteWwwAuthenticate(response.headers['www-authenticate']);
        try {
          if (await oauthClient!.refreshTokens()) {
            // E5：重试透传 cancelToken——外层超时 cancel 对刷新后的重试
            // 请求同样生效（否则孤儿重试占 _httpInFlight 槽至内层超时）。
            return await _rpc(
              method,
              params: params,
              expectResult: expectResult,
              cancelToken: cancelToken,
            );
          }
        } finally {
          _oauthRefreshing = false;
        }
      }
      // D3：会话过期（401/404）自愈——此前只清 _sessionId，后续请求仍带
      // 旧会话打过去继续 401/404，直到调用方（Agent 侧）整个失败。
      // 现自动重新 initialize 一次并重试本请求：401/404 语义即服务端
      // 未处理该请求（会话不存在），重放无重复执行风险。重 initialize
      // 自身不再递归重初始化（_reinitializing 哨兵），initialize 请求
      // 不进入该分支。
      if ((response.statusCode == 401 || response.statusCode == 404) &&
          expectResult &&
          method != 'initialize' &&
          !_reinitializing) {
        _sessionId = null;
        _reinitializing = true;
        try {
          await _initialize();
          // 重 initialize 已拿到新会话：按同参数重试一次本请求（E5：cancelToken
          // 同口径透传，取消对重试仍生效）。重试必须
          // 留在 guard 内——此前 finally 先于重试复位 _reinitializing，
          // server 持续回 401/404 时每轮重试都再次触发自愈，无限自旋
          // 重连、调用方永远等不到结果。guard 内置重试仅一次：第二次
          // 过期即落到下方统一抛错，由调用方 try/catch 兜底。
          return await _rpc(
            method,
            params: params,
            expectResult: expectResult,
            cancelToken: cancelToken,
          );
        } finally {
          _reinitializing = false;
        }
      }
      if (response.statusCode == 401 || response.statusCode == 404) {
        _sessionId = null;
      }
      final err = StreamBudget().clipError(response.body);
      throw StateError('HTTP ${response.statusCode}: $err');
    }
    if (!expectResult) return const {};
    // R-BODYBYTES：按字节而非 UTF-16 码元计上限——多字节字符下
    // body.length 会把实际上限放大最多 4 倍，截断保护精度失真。
    if (response.bodyBytes.length > McpSession._maxHttpBody) {
      // R1-Ex E8：插值须带花括号——`$McpSession._maxHttpBody` 里 $ 只消费
      // 标识符 `McpSession`，插出的是 Type 对象串"McpSession._maxHttpBody"
      // 而非数值上限，错误信息失去可读性。
      throw StateError('MCP HTTP 响应超过 ${McpSession._maxHttpBody} 字节');
    }
    final body = response.body.trim();
    if (body.isEmpty) return const {};
    final sseParsed = _parseSseBody(
      body,
      contentType: response.headers['content-type'],
    );
    if (sseParsed != null) return sseParsed;
    final decoded = jsonDecode(body);
    if (decoded is! Map) throw StateError('HTTP 响应不是 JSON 对象');
    final map = Map<String, dynamic>.from(decoded);
    if (map.containsKey('error')) {
      throw StateError('MCP error: ${jsonEncode(map['error'])}');
    }
    return map;
  }

  /// G6：SSE 回退流式消费（POST 404/405 后的 GET 回退）。
  /// - 非 2xx：不读体，订阅即关（对齐 A10/E4 无体不读口径），返回 null；
  /// - 2xx：流式逐行解析 data: 事件，命中 [matchId] 立即结算返回（订阅
  ///   取消关 socket，不再等待流结束）；流自然结束/出错/总预算
  ///   （mcpSseFallbackBudgetForTest）到期仍未命中返回 null，外层落到
  ///   错误/会话自愈路径。
  /// 行分帧与分发和 _parseSseBody 同口径：server→client 请求由 F6 分发器
  /// 接管应答、通知透出回调，均不参与结算（每行只处理一次，不重复派发）；
  /// 命中且含 error 时按 _parseSseBody 同语义抛 StateError（外层 catch 吞
  /// 后落统一错误路径）。
  Future<Map<String, dynamic>?> _consumeSseFallback(
    http.StreamedResponse resp, {
    required Object? matchId,
  }) async {
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      try {
        await resp.stream.listen((_) {}).cancel();
      } catch (_) {}
      return null;
    }
    final done = Completer<Map<String, dynamic>?>();
    final budgetTimer = Timer(mcpSseFallbackBudgetForTest, () {
      if (!done.isCompleted) done.complete(null);
    });
    var lineBuf = '';
    late final StreamSubscription<List<int>> sub;
    void dispatchLine(String line) {
      final t = line.trim();
      if (!t.startsWith('data:')) return;
      final data = t.substring(5).trim();
      if (data.isEmpty || data == '[DONE]') return;
      Object? decoded;
      try {
        decoded = jsonDecode(data);
      } catch (_) {
        return;
      }
      if (decoded is! Map) return;
      final m = Map<String, dynamic>.from(decoded);
      if (m['method'] is String) {
        if (m.containsKey('id')) {
          if (!_handleServerRequest('${m['method']}', m['params'], m['id'])) {
            _replyMethodNotFound('${m['method']}', m['id']);
          }
          return;
        }
        _handleNotification('${m['method']}', m['params']);
        return;
      }
      final hit = matchId == null ||
          McpSession.normalizeRpcId(m['id']) == matchId;
      if (!hit || done.isCompleted) return;
      if (m.containsKey('error')) {
        done.completeError(StateError('MCP error: ${jsonEncode(m['error'])}'));
      } else {
        done.complete(m);
      }
    }

    sub = resp.stream.listen(
      (chunk) {
        lineBuf += utf8.decode(chunk, allowMalformed: true);
        // 仅按最后一个 '\n' 切：其后没有行终止符的尾巴是不完整行，留到
        // 下一 chunk 续拼（与 _openSseChannel R1-Ex E2 同口径）；缓冲有界。
        final cut = lineBuf.lastIndexOf('\n');
        if (cut < 0) {
          if (lineBuf.length > 1 << 20) {
            lineBuf = lineBuf.substring(lineBuf.length - 4096);
          }
          return;
        }
        final ready = lineBuf.substring(0, cut);
        lineBuf = lineBuf.substring(cut + 1);
        for (final line in ready.split('\n')) {
          dispatchLine(line);
          if (done.isCompleted) break;
        }
        if (done.isCompleted) unawaited(sub.cancel());
      },
      onDone: () {
        // 流自然结束：冲刷残量（最后一行无尾随换行时不再丢弃）。
        if (lineBuf.trim().isNotEmpty) dispatchLine(lineBuf);
        if (!done.isCompleted) done.complete(null);
      },
      onError: (Object _) {
        if (!done.isCompleted) done.complete(null);
      },
      cancelOnError: true,
    );
    try {
      return await done.future;
    } finally {
      budgetTimer.cancel();
      try {
        await sub.cancel();
      } catch (_) {}
    }
  }

  /// SSE 体解析：取最后一条 data JSON；非 SSE 返回 null 由调用方走纯 JSON。
  /// 混入的 notification 在此透出回调，不影响主 result。
  /// 轮次1：matchId 提供时（SSE 广播流回退）仅返回 id 匹配的响应，
  /// 无匹配返回 null（不把无关通知/旧响应当本次结果）。
  Map<String, dynamic>? _parseSseBody(
    String body, {
    String? contentType,
    Object? matchId,
  }) {
    // R-SSE-CT：仅 Content-Type 明确为 event-stream 才按 SSE 解析——
    // 此前 body.contains('data:') 把含 data: URI/字面 "data:" 的纯 JSON
    // 响应误判为 SSE，找不到行首 data: 前缀即抛"SSE 响应无有效 JSON"。
    final isSse = (contentType ?? '').contains('text/event-stream');
    if (!isSse) return null;
    Map<String, dynamic>? last;
    Map<String, dynamic>? matched;
    for (final line in body.split('\n')) {
      final t = line.trim();
      if (!t.startsWith('data:')) continue;
      final data = t.substring(5).trim();
      if (data.isEmpty || data == '[DONE]') continue;
      try {
        final decoded = jsonDecode(data);
        if (decoded is Map) {
          final m = Map<String, dynamic>.from(decoded);
          if (m['method'] is String) {
            if (m.containsKey('id')) {
              // R-SSE-S2C：带 id 的 server→client 请求（sampling/roots/
              // elicitation）由 F6 分发器接管应答，未实现回 -32601；均不
              // 参与 last/matched 结算——否则被当本次工具结果返回，server
              // 端挂起等响应（与 stdio 路径同口径）。
              if (!_handleServerRequest('${m['method']}', m['params'], m['id'])) {
                _replyMethodNotFound('${m['method']}', m['id']);
              }
              continue;
            }
            _handleNotification('${m['method']}', m['params']);
            continue;
          }
          last = m;
          if (matchId != null && McpSession.normalizeRpcId(m['id']) == matchId) {
            matched = m;
          }
        }
      } catch (_) {}
    }
    if (matchId != null) {
      if (matched == null) return null;
      if (matched.containsKey('error')) {
        throw StateError('MCP error: ${jsonEncode(matched['error'])}');
      }
      return matched;
    }
    if (last == null) throw StateError('SSE 响应无有效 JSON');
    if (last.containsKey('error')) {
      throw StateError('MCP error: ${jsonEncode(last['error'])}');
    }
    return last;
  }

  Future<void> _notify(String method, Map<String, dynamic> params) async {
    // B3-1：通知同样带 _meta（request metadata 规范要求），token 用通知
    // 序号不回读，仅满足协议必填约束。
    final payload = <String, dynamic>{
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
      '_meta': {'progressToken': 'notify-${_nextId++}'},
    };
    if (config.transport == McpTransportType.stdio) {
      final proc = _process;
      if (proc == null) return;
      try {
        proc.stdin.writeln(jsonEncode(payload));
        await proc.stdin.flush().timeout(mcpFlushTimeoutForTest);
      } catch (_) {}
      return;
    }
    final client = _http;
    if (client == null) return;
    final uri = Uri.parse(config.url.trim());
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json, text/event-stream',
      ...McpConfigImporter.expandEnvMap(config.headers),
      // F3：OAuth Bearer（有 token 才带）。
      ..._bearerHeader(),
      'Mcp-Session-Id': ?_sessionId,
    };
    // 初始化通知挂起会卡死整条 connect 退避链：加超时，失败吞掉继续。
    // D59：持 future 排干孤儿响应（E4 口径，同 _rpc）。
    final postFuture =
        client.post(uri, headers: headers, body: jsonEncode(payload));
    try {
      await postFuture.timeout(const Duration(seconds: 10));
    } catch (_) {
      unawaited(_drainLateMcpResponse(postFuture));
    }
  }

  /// D59：排干迟到的 MCP HTTP 响应——http 包 post 整体缓冲响应体，
  /// await 到完成即归还 keep-alive 连接；迟到/错误均吞掉（调用方已
  /// 按超时/取消结算）。
  Future<void> _drainLateMcpResponse(Future<http.Response> fut) async {
    try {
      await fut.timeout(const Duration(seconds: 30));
    } catch (_) {}
  }
}
