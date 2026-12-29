part of 'mcp_client.dart';

/// 传输域：进程组探测、stdio/HTTP 建连、桌面 PATH 环境
extension _McpSessionTransportExt on McpSession {

  /// 查询指定 pid 的进程组 id，失败返回 null（ps 不可用时调用方跳过组杀）。
  Future<int?> _pgidOf(int queryPid) async {
    try {
      final result = await Process.run(
        'ps',
        ['-o', 'pgid=', '-p', '$queryPid'],
      ).timeout(const Duration(seconds: 2));
      if (result.exitCode != 0) return null;
      final raw = '${result.stdout}'.trim().split(RegExp(r'\s+')).firstWhere(
            (e) => e.isNotEmpty,
            orElse: () => '',
          );
      return int.tryParse(raw);
    } catch (_) {
      return null;
    }
  }

  /// E1 测试钩子：stdio 启动模式判定——POSIX/macOS 用 detachedWithStdio
  /// （POSIX spawn detached 模式子进程 setsid 自成会话/组长，pgid==pid，
  /// disconnect 的组杀可收割 npx 派生的孙进程；macOS 无 /usr/bin/setsid，
  /// 旧探针路径白抛异常后回退普通启动，组长关系丢失）；Windows 无
  /// 组信号语义，保持 normal。
  static ProcessStartMode stdioStartModeForTest({bool? isWindows}) =>
      (isWindows ?? Platform.isWindows)
          ? ProcessStartMode.normal
          : ProcessStartMode.detachedWithStdio;

  /// E1 测试钩子：进程组信号命令参数构造（`kill -<SIGNAL> -- -<pgid>`，
  /// 负 pgid 即整组投递；detachedWithStdio 下 pgid==pid）。
  static List<String> groupKillArgsForTest(String signal, int pgid) =>
      <String>['-$signal', '--', '-$pgid'];

  Future<void> _connectStdio() async {
    final command = config.command.trim();
    if (command.isEmpty) {
      throw StateError('stdio 服务器未配置 command');
    }
    // 环境最小化：不再合并全量 Platform.environment，只给 PATH + 必要项，
    // 密钥靠 config.env 显式传入，避免泄漏宿主全部环境变量。
    // env/headers 支持 ${ENV:VAR} / ${VAR} 本地展开。
    final expandedEnv = McpConfigImporter.expandEnvMap(config.env);
    final env = <String, String>{
      ..._desktopPathEnv(),
      ...McpSession._minimalEnv(),
      ...expandedEnv,
    };
    // 测试钩子：可注入假进程（假 stdin/stdout 流），生产路径走 Process.start。
    final factory = McpSession.processFactoryForTest;
    if (factory != null) {
      _process = await factory(command, config.args);
    } else {
      // E1：POSIX 用 detachedWithStdio（见 stdioStartModeForTest 注释），
      // Windows 保持 normal。代价：detached 模式 exitCode getter 抛
      // StateError（dart:io 文档口径，SDK _modeIsAttached 不含 detached），
      // 退出检测/收尾等待以 stdout EOF（onDone → _stdioClosed）等价替代。
      _process = await Process.start(
        command,
        config.args,
        workingDirectory:
            (config.cwd != null && config.cwd!.trim().isNotEmpty)
                ? config.cwd
                : null,
        environment: env,
        includeParentEnvironment: false,
        mode: _McpSessionTransportExt.stdioStartModeForTest(),
      );
      // 退出兜底登记：MCP server 是普通子进程（POSIX 走 detached 但同组），
      // IDE 退出不会连带杀它；引擎拆毁太快时靠退出同步收割。
      ChildProcessRegistry.register(
        _process!,
        label: 'mcp:${config.name}',
      );
    }
    _stdioClosed = Completer<void>();
    // 退出/崩溃监听：闭包捕获 connect 时的 proc 并按实例同一性判定——
    // 同实例二次 connect 后 _process 已指向新进程，仅判 `_process == null`
    // 会让旧进程退出误清新会话状态（_connected=false、pending 全清）。
    final proc = _process!;
    _stdoutSub = _process!.stdout.listen(
      _onStdioBytes,
      onDone: () {
        // E1：stdout EOF = 进程死亡等价信号（管道写端随进程关闭），
        // detached 路径的退出等待依赖它，无条件先完成（幂等）。
        try {
          if (_stdioClosed != null && !_stdioClosed!.isCompleted) {
            _stdioClosed!.complete();
          }
        } catch (_) {}
        // 崩溃监听：崩溃后 connected 置 false，不再谎报在线。
        // disconnect() 已置 _process=null，此分支只对崩溃生效。
        if (!identical(_process, proc)) return;
        _connected = false;
        _lastError = 'MCP 进程已退出，请重连';
        for (final c in _pending.values) {
          if (!c.isCompleted) {
            c.completeError(StateError('MCP 进程已退出'));
          }
        }
        _pending.clear();
        // D1：意外退出回调 manager——此前只有 session 内部降级，manager
        // 的 _status 仍显示 connected，UI 假活、callQualifiedTool 也不再
        // 重连。
        try {
          onClosed?.call();
        } catch (_) {}
      },
    );
    _stderrSub = _process!.stderr.listen((bytes) {
      // stderr 仅作诊断，不参与协议
      // A4-2：分块 UTF-8 解码——上 chunk 残留的不完整多字节序列由解码器
      // 保留到下 chunk 续拼，不再逐 chunk 独立 decode 切出 U+FFFD 乱码。
      _stderrByteSink.add(bytes);
      final text = _stderrChunkBuf.toString().trim();
      _stderrChunkBuf.clear();
      if (text.isEmpty) return;
      // D5：stderr 不再无条件覆盖 _lastError——server 正常运行时的
      // info/debug 级 stderr（进度、提示行）把真正的错误摘要冲掉，
      // UI 与 _lastFailure 持久化只剩最后一行噪声。仅首次（尚无错误
      // 摘要）或明显 error 级才写入 _lastError。
      // A4-8：中文错误词收窄为结构性模式——此前裸词"失败/错误/异常"
      // 命中普通中文 info 行（如"初始化完成，共加载 3 个错误码映射"），
      // 持续冲掉真实 _lastError。现仅"词+冒号"或"括号/方括号等级标记"
      // 形态判定；英文级关键词（error/fatal/panic/exception/traceback/
      // refus）维持裸词口径（英文日志等级标记普适）。
      final isErrorLevel = RegExp(
        r'error|fatal|panic|exception|traceback|refus'
        r'|(?:错误|失败|异常|致命)\s*[：:]'
        r'|[\[【(](?:error|fatal|exception|错误|失败|异常|致命)[\]】)]',
        caseSensitive: false,
      ).hasMatch(text);
      if (_lastError == null || isErrorLevel) {
        // D6：stderr 原文脱敏后才进 _lastError——网关/代理回显的
        // Authorization 头等凭据不得原样进入错误态（并经 manager
        // _lastFailure 持久化 prefs）。先截断再脱敏，防截断切坏掩码。
        final clipped = text.length > 400 ? text.substring(0, 400) : text;
        _lastError = McpSession.redactSecrets(clipped);
      }
      _appendLog('stderr: $text');
    });
  }

  Future<void> _connectHttp() async {
    final url = config.url.trim();
    if (url.isEmpty) throw StateError('HTTP 服务器未配置 url');
    // scheme 前置门禁（C9）：此前 validateConfig 无调用方，file:/自定义
    // scheme 可先落盘到连接阶段才散发失败。连接前统一校验 http(s)。
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      throw StateError('MCP HTTP url 仅支持 http(s) 且必须含 host');
    }
    // 配置完整性（C9 收尾）：transport/url 结构问题统一经 validateConfig
    // 判定（此前仅测试调用，生产连接无结构门禁）。
    final cfgProblems = McpConfigImporter.validateConfig(config);
    if (cfgProblems.isNotEmpty) {
      throw StateError('MCP 配置校验失败：${cfgProblems.join('；')}');
    }
    // D2/D3：测试可注入假 client（MockClient）编排 SSE/401 场景。
    _http = McpSession.httpClientForTest ?? http.Client();
  }

  /// D2：HTTP GET SSE 常驻通知通道——server 可经独立 GET
  /// text/event-stream 流下发 notifications（tools/list_changed 等）。
  /// 每条 data: 行复用 _handleMessage（与 stdio 通知同一分发口径）。
  /// 失败/断线按 1s/2s/4s…上限 32s 退避重开，会话断开（_http 置空）即停。
  void _openSseChannel() {
    final client = _http;
    if (client == null) return;
    final uri = Uri.parse(config.url.trim());
    final headers = <String, String>{
      'Accept': 'text/event-stream',
      ...McpConfigImporter.expandEnvMap(config.headers),
      // F3：OAuth Bearer（有 token 才带）。
      ..._bearerHeader(),
      'Mcp-Session-Id': ?_sessionId,
    };
    // E2：退避计数在「通道已建立」（收到 2xx）后才清零——此前在发起尝试
    // 时清零，失败后 _scheduleSseReopen 永远 step=0 → 1s 重连风暴。
    unawaited(() async {
      final req = http.Request('GET', uri)..headers.addAll(headers);
      final respFuture = client.send(req);
      late final http.StreamedResponse resp;
      try {
        resp = await respFuture.timeout(const Duration(seconds: 30));
      } on TimeoutException {
        // E4：超时只放弃 Future 不取消底层——迟到的响应（headers 已到）
        // 流无人订阅，keep-alive socket 悬挂；退避重开场景每次叠加一个。
        // 有限等待迟到响应落地后取消其流强制关 socket；等不到（黑洞）
        // 即放弃，连接由 disconnect 的 close() 兜底回收。
        unawaited(() async {
          try {
            final lateResp = await respFuture
                .timeout(const Duration(seconds: 5));
            try {
              // ByteStream 无 cancel（http 1.6 API）：订阅后立即取消即关 socket。
              await lateResp.stream.listen((_) {}).cancel();
            } catch (_) {}
          } catch (_) {}
        }());
        // 超时按既有失败口径退避重开（此分支已不在下方 try 内，需自行收尾）。
        _scheduleSseReopen();
        return;
      }
      try {
        if (resp.statusCode < 200 || resp.statusCode >= 300) {
          // A10：非 2xx 三路径（405 直返 / 401·404 自愈 / 其他透出）此前
          // 均未消费响应流——keep-alive socket 悬挂，退避重开场景每次叠加
          // 一个（对齐 E4 超时路径口径：订阅即关，无体不读）。
          Future<void> drainResp() async {
            try {
              // ByteStream 无 cancel（http 1.6 API）：订阅后立即取消即关 socket。
              await resp.stream.listen((_) {}).cancel();
            } catch (_) {}
          }

          // D2-补1：405 = server 不支持独立 GET SSE 通道（POST-only），
          // 重开注定失败——置负值哨兵让 _scheduleSseReopen 永久停开本
          // 通道（connect→disconnect 复位哨兵，重连后重新尝试）。
          if (resp.statusCode == 405) {
            _sseRetry = -1;
            await drainResp();
            return;
          }
          // D2-补2：会话过期（401/404）与 POST 路径同口径自愈——清
          // _sessionId 并重 initialize 一次（复用 _reinitializing 哨兵防
          // 与 _rpc 自愈并发自旋），完成后照常退避重开。
          if ((resp.statusCode == 401 || resp.statusCode == 404) &&
              !_reinitializing) {
            _appendLog('SSE 通道会话过期（${resp.statusCode}），重新 initialize');
            _sessionId = null;
            _reinitializing = true;
            try {
              await _initialize();
            } catch (_) {
              // 重 initialize 失败不阻断退避重开：下轮 GET 仍 401/404
              // 时会再试（受 32s 退避上限约束）。
            } finally {
              _reinitializing = false;
            }
          }
          await drainResp();
          throw StateError('SSE GET 状态 ${resp.statusCode}');
        }
        // 通道已建立（2xx）：以已建立为准清零退避计数。
        _sseRetry = 0;
        // R1-Ex E2：跨 chunk 行缓冲重组——网络分帧与 SSE 行边界不对齐，
        // data: 行被劈成两段后逐 chunk 独立 split('\n') 会把半行各自当
        // 独立行（一段 JSON 解码失败、另一段无 data: 前缀）静默丢弃，
        // 通知永久丢失。保留尾部不完整行到下一 chunk 拼接，凑齐完整行
        // 再逐行分发；缓冲有界（异常 server 长时间不发换行时截尾）。
        var lineBuf = '';
        void dispatchLine(String line) {
          final t = line.trim();
          if (!t.startsWith('data:')) return;
          final data = t.substring(5).trim();
          if (data.isEmpty || data == '[DONE]') return;
          _handleMessage(data);
        }

        await for (final chunk in resp.stream.transform(utf8.decoder)) {
          lineBuf += chunk;
          // 仅按最后一个 '\n' 切：其后没有行终止符的尾巴是不完整行，
          // 留到下一 chunk 续拼（与 LSP _onBytes 的跨包缓冲同口径）。
          final cut = lineBuf.lastIndexOf('\n');
          if (cut < 0) {
            if (lineBuf.length > 1 << 20) {
              lineBuf = lineBuf.substring(lineBuf.length - 4096);
            }
            continue;
          }
          final ready = lineBuf.substring(0, cut);
          lineBuf = lineBuf.substring(cut + 1);
          // SSE 行分帧：仅取 data: 行（与 _parseSseBody 同口径），
          // 空行/[DONE] 跳过；坏 JSON 由 _handleMessage 自身忽略。
          for (final line in ready.split('\n')) {
            dispatchLine(line);
          }
        }
        // 流自然结束：冲刷残量（服务端最后一行无尾随换行时不再丢弃）。
        if (lineBuf.trim().isNotEmpty) dispatchLine(lineBuf);
        // 流自然结束：按退避重开。
      } catch (_) {}
      _scheduleSseReopen();
    }());
  }

  /// D2：SSE 断线退避重开（1s→2s→4s…上限 32s）。_http 已置空
  /// （disconnect）或 _sseRetry 负值（405 永久停开哨兵）即不再重开。
  void _scheduleSseReopen() {
    if (_http == null || _sseRetry < 0) return;
    final step = _sseRetry < 5 ? _sseRetry : 5;
    _sseTimer?.cancel();
    _sseTimer = Timer(Duration(seconds: 1 << step), () {
      _sseTimer = null;
      if (_http == null || _sseRetry < 0) return;
      _sseRetry++;
      _openSseChannel();
    });
  }

  Map<String, String> _desktopPathEnv() {
    final path = Platform.environment['PATH'] ?? '';
    const extras = [
      '/opt/homebrew/bin',
      '/usr/local/bin',
      '/usr/bin',
      '/bin',
    ];
    final parts = <String>{
      ...path.split(':').where((e) => e.isNotEmpty),
      ...extras,
    };
    return {'PATH': parts.join(':')};
  }
}
