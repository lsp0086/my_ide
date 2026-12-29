import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../ai/child_process_registry.dart';
import '../ai/remote_channel.dart' show clipRunes;
import '../app_version.dart';
import '../ai/stream_budget.dart';
import 'mcp_config.dart';
import 'mcp_oauth.dart';

part 'mcp_client_models.dart';
part 'mcp_client_transport.dart';
part 'mcp_client_protocol.dart';
part 'mcp_client_setup.dart';

/// A4-2：Utf8Decoder.startChunkedConversion 的输出适配——把解码出的
/// 字符串片段写入 StringBuffer（`Sink<String>` 适配）。
class _StringBufferSink implements Sink<String> {
  final StringBuffer buffer;
  _StringBufferSink(this.buffer);

  @override
  void add(String data) => buffer.write(data);

  @override
  void close() {}
}

/// 单个 MCP Server 会话：JSON-RPC 2.0 over stdio 或 Streamable HTTP。
class McpSession {
  McpSession(this.config);

  final McpServerConfig config;

  Process? _process;

  /// E1：stdio 管道关闭信号——detachedWithStdio 模式 exitCode getter 抛
  /// StateError，stdout EOF（onDone）即进程死亡等价信号，disconnect 收尾
  /// 等待与超时判定共用。每次 _connectStdio 重建（Completer 单次性）。
  Completer<void>? _stdioClosed;

  /// 测试：flush 返回前换掉进程，验证旧请求不会写进新连接。
  static bool dropProcessBeforeFlushForTest = false;

  /// F1 测试钩子（纯函数）：disconnect 的组杀决策——给定 ps 探测结果返回
  /// `(groupIsolated, fallbackKillpg)`：
  /// - groupIsolated：双方 pgid 可查、target 自成组（leader）且与 IDE 不同组；
  /// - fallbackKillpg：ps 查不到 target（探测失败/进程已退出）时降级
  ///   `killpg(proc.pid)`，防只杀父进程留下 npx/uvx 孙进程（stdio 泄漏）；
  /// - 其余（与 IDE 同组等）两者皆 false：只走逐进程信号，不误伤 IDE 组。
  static (bool, bool) groupKillPlanForTest(
    int? targetPgid,
    int? myPgid,
    int pid,
  ) {
    final groupIsolated = targetPgid != null &&
        targetPgid > 1 &&
        targetPgid == pid &&
        myPgid != null &&
        targetPgid != myPgid;
    final fallback = !groupIsolated && targetPgid == null;
    return (groupIsolated, fallback);
  }
  http.Client? _http;
  String? _sessionId;
  final _stdoutBuf = StringBuffer();
  // A4-2：stdio stdout 分块 UTF-8 解码器——此前按网络 chunk 独立
  // decode，中文/emoji 跨 chunk 边界被切成 U+FFFD（SSE 路径
  // transform(utf8.decoder) 无此问题）。跨 chunk 残留的不完整多字节
  // 序列由 chunked 解码器持有，下一 chunk 自然续拼。
  late final _stdoutByteSink =
      const Utf8Decoder(allowMalformed: true).startChunkedConversion(
    _StringBufferSink(_stdoutBuf),
  );
  // A4-2：stderr 同口径分块解码缓冲。
  final _stderrChunkBuf = StringBuffer();
  late final _stderrByteSink =
      const Utf8Decoder(allowMalformed: true).startChunkedConversion(
    _StringBufferSink(_stderrChunkBuf),
  );
  /// 在途请求：键经 normalizeRpcId 归一（注册为 int id；服务端回显字符串 id
  /// 归一后同键命中），键类型与响应查找处统一。
  final _pending = <Object, Completer<Map<String, dynamic>>>{};
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<List<int>>? _stderrSub;
  int _nextId = 1;
  bool _connected = false;
  String? _lastError;
  List<McpToolDef> _tools = const [];
  final List<String> _logs = <String>[];

  /// 日志条数上限接线自 config.maxLogEntries（20~1000，越界收敛）。
  int get _maxLogEntries => config.maxLogEntries.clamp(20, 1000);

  /// 在途请求上限接线自 config.maxConcurrent（1~32，越界收敛）。
  int get _maxPendingRequests => config.maxConcurrent.clamp(1, 32);

  bool get connected => _connected;
  String? get lastError => _lastError;
  List<McpToolDef> get tools => List.unmodifiable(_tools);
  List<String> get logs => List.unmodifiable(_logs);

  // ── F6：server→client 能力（roots/sampling/elicitation）───────────────
  /// 工作区根列表（roots/list 应答）：manager 接入项目根（附加根若有则一并
  /// 注入）。只读能力，无需审批。为空时回空 roots 列表。
  List<String> workspaceRoots = const [];
  /// sampling/createMessage 策略三档，默认 deny（默认安全：不自动烧 token）。
  McpSamplingPolicy samplingPolicy = McpSamplingPolicy.deny;
  /// forward 档的模型转发回调（manager/上层装配当前会话模型；未装配时
  /// forward 自动降级 structuredDeny）。
  Future<Map<String, dynamic>?> Function(Map<String, dynamic> params)?
      samplingForwardHandler;
  /// elicitation/create 审批回调（manager 装配审批队列串行展示）；null=一律
  /// 回 cancel（默认拒绝）。
  Future<McpElicitationResult?> Function(McpElicitationRequest request)?
      elicitationHandler;

  // ── F3：远程服务器 OAuth 2.1 + PKCE ──────────────────────────────────
  /// OAuth 客户端（manager 仅对 oauthEnabled 的 HTTP 服务器注入；null=不启用）。
  McpOAuthClient? oauthClient;
  /// F3：401 刷新重入 guard——单飞刷新已在途/重试中时不再递归刷新。
  bool _oauthRefreshing = false;

  /// F3：OAuth Bearer 请求头（有 token 才带；无 token 裸发，由 401 刷新
  /// 路径兜底）。头值来自内存缓存，不触发网络。
  Map<String, String> _bearerHeader() {
    final token = oauthClient?.currentAccessToken;
    if (token == null || token.isEmpty) return const {};
    return {'Authorization': 'Bearer $token'};
  }

  /// F3：manager 侧 OAuth 事件写会话日志（mcp_oauth 已脱敏，此处再过
  /// redactSecrets 双保险；公开仅限 manager 接线）。
  // ignore: avoid_public_member_api_docs
  void appendOAuthLog(String message) => _appendLog(message);

  static String redactSecrets(String text) {
    var out = text;
    out = out.replaceAll(
      RegExp(r'sk-[A-Za-z0-9_\-]{8,}'),
      'sk-***',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'(Bearer\s+)[A-Za-z0-9._\-]{8,}',
        caseSensitive: false,
      ),
      (m) => '${m[1]}***',
    );
    // S4-2：Basic 认证头整值打码——第三条键组规则键后取值遇空格即停，
    // `authorization: Basic dXNlcjpwYXNz` 此前只打到 Basic，base64
    // 凭据原文留存在日志面板。本条先于键组规则整值打码（大小写不敏感）。
    out = out.replaceAllMapped(
      RegExp(
        r'(authorization\s*:\s*)basic\s+\S+',
        caseSensitive: false,
      ),
      (m) => '${m[1]}***',
    );
    out = out.replaceAllMapped(
      RegExp(
        // E5：值字符类排除 '*'——sk- 规则先行产出的 'sk-***' 不再被键组
        // 规则二次吞掉前缀（'token=sk-***' 误打成 'token=***'），密钥形态
        // 可读性保留（既能看出是 sk- 系密钥，又不泄真值）。
        r'((?:x[-_]?api[-_]?key|api[-_]?key|apikey|api_key|access[-_]?token|client[-_]?secret|auth(?:orization)?|token|secret|password|key)\s*[=:]\s*)([^\s&,"*]{4,})',
        caseSensitive: false,
      ),
      (m) => '${m[1]}***',
    );
    // 轮次1：JSON 引号形态兜底——键值对 `"api_key":"v"`（键后是引号）
    // 此前不匹配第三条正则（要求键后紧跟 [=:]，且值字符类排除引号），
    // 非 sk-/Bearer 的 JSON 串形态密钥在日志面板泄漏。
    // E6：键组同步扩充 api-key/apikey/x-api-key/auth 变体（大小写不敏感）。
    // D9：键清单补齐 access-key/secret-key/private-key/refresh-token/
    // id-secret/signing-secret/app-secret（此前 `{"refresh_token":"…"}`
    // 这类键在 MCP 日志面板明文泄漏）。
    // D6：键清单与 diagnostics/app_logger.dart redactSensitiveText 合一——
    // 同源引用 mcp_client_models.dart 顶层常量 redactSensitiveKeyGroup，
    // 双维护形态删除（漏同步即成单侧泄漏缺口）。
    out = out.replaceAllMapped(
      RegExp(
        '("$redactSensitiveKeyGroup"\\s*:\\s*")[^"]{4,}"',
        caseSensitive: false,
      ),
      (m) => '${m[1]}***"',
    );
    return out;
  }

  /// tools_changed 通知回调：接到 notifications/tools/list_changed 即回调，不崩。
  /// 500ms 节流：恶意 server 高频推送不再致频繁 refresh。
  /// E10：节流改 trailing 补发——窗口内后续变更不再直接丢弃，置 pending 标记
  /// 由 Timer 到期补发一次（防丢尾：工具增删在节流窗口内永远看不到）。
  void Function()? onToolsChanged;
  /// D1：进程意外退出回调（非主动 disconnect 的退出）——stdio 进程崩溃/
  /// 被杀、HTTP 连接不可用时触发，供 manager 把 status 从 'connected'
  /// 纠错为 error 并对下次调用惰性重连（此前只有 session 内部把
  /// _connected 置 false，manager/UI 仍显示在线）。
  void Function()? onClosed;
  DateTime? _lastToolsChangedAt;
  bool _toolsChangedPending = false;
  Timer? _toolsChangedTimer;

  Future<void> connect() async {
    await disconnect();
    _lastError = null;
    _appendLog('开始连接 ${config.name}');
    try {
      if (config.transport == McpTransportType.stdio) {
        await _connectStdio();
      } else {
        await _connectHttp();
      }
      // F3：OAuth 启用的 HTTP 服务器，initialize 前确保可用 token——有效
      // 直接复用；过期先单飞刷新；无 token 走完整授权（发现→loopback→换
      // token→SecretVault 密文落盘）。授权失败按连接失败上报，不裸发请求。
      // 注意：浏览器授权等待受 manager 连接 30s 窗口约束——超时后用户在
      // 浏览器完成的授权仍会落盘，重连（token 已存）即直接成功。
      final oauth = oauthClient;
      if (config.transport == McpTransportType.http && oauth != null) {
        await oauth.restore();
        final token = await oauth.ensureAccessToken();
        if (token == null || token.isEmpty) {
          throw const McpOAuthException('OAuth 授权未取得访问令牌');
        }
      }
      await _initialize();
      await _refreshTools();
      _connected = true;
      // D2：HTTP 传输在 initialize 后开启 GET text/event-stream 常驻
      // 通知通道——tools/list_changed 等 server 推送此前只能搭 POST
      // 响应的车到达，长连接下通知全部丢失（MCP Streamable HTTP 规范
      // 允许 server 经独立 GET SSE 通道下发）。断线按指数退避重开。
      if (config.transport == McpTransportType.http) {
        _openSseChannel();
      }
      _appendLog('连接成功');
    } catch (e) {
      // D6：异常文本同样脱敏后才进 _lastError——HTTP 网关回显等场景
      // 异常串可能携带 Authorization 头（并经 manager _lastFailure 持久化）。
      _lastError = redactSecrets('$e');
      _appendLog('连接失败：$e');
      await disconnect();
      rethrow;
    }
  }

  /// 超时秒数：单 server 可配（5~300），默认 45。
  Duration get _timeout =>
      Duration(seconds: config.timeoutSeconds.clamp(5, 300));

  Future<void> disconnect() async {
    _connected = false;
    _tools = const [];
    // E10：断开时清理 trailing 补发 Timer，防断开后回调复活。
    _toolsChangedPending = false;
    _toolsChangedTimer?.cancel();
    _toolsChangedTimer = null;
    // D2：断开即取消 SSE 常驻通道的退避重开——否则断开后 Timer 到期
    // 仍试图新开 GET 流（_http 已置空会立即返回，但定时器自旋无谓）。
    _sseTimer?.cancel();
    _sseTimer = null;
    _sseRetry = 0;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('MCP disconnected'));
    }
    _pending.clear();
    // D10：杀进程前移到取消订阅之前——此前先 cancel 再杀进程，
    // 订阅 cancel() 一抛错即跳过整段杀进程逻辑，MCP server 永驻
    // 孤儿进程。且两步 cancel 各自 try——单个抛错不得阻断另一个。
    final proc = _process;
    _process = null;
    if (proc != null) {
      // 组杀前先验 pgid 归属：未独立成组（与 IDE 同组）时跳过组杀，
      // 只走逐进程信号，避免 `kill -- -pid` 误伤整个 IDE 进程组。
      // 非 detached 老进程 kill -- -pid 会 ESRCH 失败，无副作用。
      var groupIsolated = false;
      var groupKillFallback = false;
      try {
        final targetPgid = await _pgidOf(proc.pid);
        final myPgid = await _pgidOf(pid);
        // 轮次1：fail-closed 收紧——此前 myPgid 查询失败(null) 时
        // `(myPgid == null || targetPgid != myPgid)` 短路跳过同组校验
        // 仍执行组杀；且未校验 targetPgid==proc.pid 的组 leader 身份。
        // 现要求 pgid 双方可查、target 自成组（leader）且与 IDE 不同组。
        // F1：ps 探测失败（targetPgid==null，ps 不可用/进程已退出）时降级
        // killpg(proc.pid)——此前只杀父进程，npx/uvx 派生的孙进程永久残留
        // （stdio 进程泄漏，重连后重复累积）。决策纯函数见
        // [McpSession.groupKillPlanForTest]（单测直注两态 pgid）。
        final plan = McpSession.groupKillPlanForTest(
          targetPgid,
          myPgid,
          proc.pid,
        );
        groupIsolated = plan.$1;
        groupKillFallback = plan.$2;
      } catch (_) {}
      final groupKillArgs =
          (groupIsolated || groupKillFallback)
              ? _McpSessionTransportExt.groupKillArgsForTest('TERM', proc.pid)
              : null;
      if (groupKillArgs != null) {
        try {
          await Process.run('kill', groupKillArgs)
              .timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
      try {
        proc.kill(ProcessSignal.sigterm);
      } catch (_) {}
      // 先关 stdin 再等退出：与 LspClient.stop() 同序，
      // 等 stdin EOF 优雅退出的 server 不再必走 3s 超时+sigkill。
      try {
        await proc.stdin.close();
      } catch (_) {}
      // E1：退出等待——normal 模式（Windows/测试假进程）用 exitCode；
      // detachedWithStdio 的 exitCode getter 同步抛 StateError，改等
      // stdout EOF（_stdioClosed，进程死亡管道关闭必然触发）。
      Future<void> exited;
      try {
        exited = proc.exitCode;
      } on StateError {
        exited = _stdioClosed?.future ?? Future<void>.value();
      }
      try {
        await exited.timeout(const Duration(seconds: 3));
      } catch (_) {
        if (groupIsolated || groupKillFallback) {
          try {
            await Process.run(
              'kill',
              _McpSessionTransportExt.groupKillArgsForTest('KILL', proc.pid),
            ).timeout(const Duration(seconds: 2));
          } catch (_) {}
        }
        try {
          proc.kill(ProcessSignal.sigkill);
        } catch (_) {}
        // F4：sigkill 后强制完成 _stdioClosed，避免 detached 悬挂。
        try {
          if (_stdioClosed != null && !_stdioClosed!.isCompleted) {
            _stdioClosed!.complete();
          }
        } catch (_) {}
      }
    }
    // D10：订阅取消后置且各自 try——杀进程已完成，此处抛错不再有
    // 进程泄漏风险，也不得阻断后续 _http 清理。
    try {
      await _stdoutSub?.cancel();
    } catch (_) {}
    try {
      await _stderrSub?.cancel();
    } catch (_) {}
    _stdoutSub = null;
    _stderrSub = null;
    _http?.close();
    _http = null;
    _sessionId = null;
    _stdoutBuf.clear();
    _stdioClosed = null;
  }

  /// 最小环境白名单：语言运行时与地区必需项，其余一律不透传。
  /// NODE_PATH/PYTHONPATH 不透传：与 mcp_manager 毒配置 env 黑名单
  /// （NODE_OPTIONS/LD_PRELOAD/PYTHONPATH）同口径，宿主模块搜索路径注入
  /// 可让 MCP server 加载任意模块，属 RCE 向量。
  /// R-WINENV：Windows 必需系统变量按平台补充——缺 SystemRoot/windir
  /// 时 node/python 运行时启动即失败或行为异常，全部 stdio server
  /// 连接三轮退避失败后被熔断持久化禁用（Windows 平台知名坑）。
  /// 补充项均不含密钥/代理类变量，白名单语义不变。
  static Map<String, String> _minimalEnv() {
    const allow = [
      'HOME',
      'USER',
      'LOGNAME',
      'LANG',
      'LC_ALL',
      'TMPDIR',
      'TZ',
    ];
    const windowsAllow = [
      'SystemRoot',
      'windir',
      'TEMP',
      'TMP',
      'COMSPEC',
      'PATHEXT',
      'APPDATA',
      'LOCALAPPDATA',
      'PROGRAMFILES',
      'ProgramFiles(x86)',
      'ProgramW6432',
      'SYSTEMDRIVE',
      'HOMEDRIVE',
      'HOMEPATH',
      'USERNAME',
      'USERPROFILE',
    ];
    final out = <String, String>{};
    for (final k in allow) {
      final v = Platform.environment[k];
      if (v != null && v.isNotEmpty) out[k] = v;
    }
    if (Platform.isWindows) {
      for (final k in windowsAllow) {
        final v = Platform.environment[k];
        if (v != null && v.isNotEmpty) out[k] = v;
      }
    }
    return out;
  }

  /// 测试钩子：最小环境白名单口径（NODE_PATH/PYTHONPATH 不透传）。
  // ignore: avoid_public_member_api_docs
  static Map<String, String> minimalEnvForTest() => _minimalEnv();

  /// 测试钩子：注入假进程（假 stdin/stdout 流）替代 Process.start。
  static Future<Process> Function(String command, List<String> args)?
      processFactoryForTest;

  /// D2/D3 测试钩子：注入假 http.Client（MockClient/FakeClient）替代
  /// http.Client()，供 HTTP 传输的 SSE 常驻通道与会话过期自愈单测编排。
  static http.Client? httpClientForTest;

  /// JSON-RPC id 归一化：数字→int（double 收敛）；数字字符串→int（服务端
  /// 回显字符串 id 时仍命中 int 注册键）；非数字字符串原样作键；其余→null。
  /// _pending 注册与响应查找共用此口径。
  // ignore: avoid_public_member_api_docs
  static Object? normalizeRpcId(Object? raw) {
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw) ?? raw;
    return null;
  }

  static const _maxStdioLine = 256 * 1024;
  static const _maxStdioBuffer = 1024 * 1024;
  static const _maxHttpBody = 2 * 1024 * 1024;
  // 轮次1：HTTP 在途请求计数（与 stdio _pending 熔断同口径）。
  var _httpInFlight = 0;

  /// D3：会话过期自愈重入标记——401/404 后自动重 initialize 只做一次，
  /// 防 _rpc 递归自旋（重 initialize 的请求本身不得再次触发重初始化）。
  bool _reinitializing = false;

  /// D2：GET SSE 常驻通知通道的退避定时器（断线重开用，disconnect 取消）。
  Timer? _sseTimer;
  int _sseRetry = 0;

  /// Refresh cached tool definitions from the server.
  /// Public so McpManager can refresh on notifications/tools/list_changed.
  Future<void> refreshTools() => _refreshTools();

  /// 页码上限：恶意/bug server 持续回 nextCursor 时收敛，防无限翻页。
  static const int _maxListPages = 100;

  /// R7：列出服务器 resources（不支持的服务器返回空，不抛错）。
  /// B3-1：分页拉全——资源超 100 条的 server 单页只回部分，续页按
  /// nextCursor 合并，不丢项（此前 params:{} 单页即止）。
  Future<List<Map<String, dynamic>>> listResources() async {
    try {
      return await _rpcListAll('resources/list', itemsKey: 'resources');
    } catch (_) {
      return const [];
    }
  }

  // A11：B3-1 资源订阅层死代码已删（listResourceTemplates/
  // subscribeResource/unsubscribeResource/onResourcesChanged 全库零生产
  // 调用，仅测试自证）——资源列表聚合（listResources，manager 在用）与
  // 参数补全（complete）保留。后续若需订阅能力在 McpManager 接线后再补。

  /// B3-1：参数补全（completion/complete）——对 ref/resource、ref/prompt
  /// 的某个参数给出候选值列表。返回空列表表示无候选或 server 不支持。
  Future<List<String>> complete({
    required String refType,
    String? uri,
    String? promptName,
    required String argumentName,
    String value = '',
  }) async {
    try {
      final ref = <String, dynamic>{
        'type': refType,
        'uri': ?uri,
        'name': ?promptName,
      };
      final resp = await _rpc(
        'completion/complete',
        params: {
          'ref': ref,
          'argument': {'name': argumentName, 'value': value},
        },
      );
      final result = resp['result'];
      final completion = result is Map ? result['completion'] : null;
      final values = completion is Map ? completion['values'] : null;
      if (values is! List) return const [];
      return values.map((e) => '$e').where((e) => e.isNotEmpty).toList();
    } catch (_) {
      return const [];
    }
  }

  /// B3-3：（SEP-2640 Final）列出 server 暴露的 Agent Skills——
  /// skills/list 分页拉全，条目形状 {uri, frontmatter:{name,description},
  /// resources:[{uri,digest,size}]}。server 未实现该扩展时抛错，调用方
  /// 回退 [discoverSkillsViaResources]。
  Future<List<Map<String, dynamic>>> listSkills() async {
    return _rpcListAll('skills/list', itemsKey: 'skills');
  }

  /// B3-3：兼容发现层——resources/list 中 uri scheme 为 skill/skills 的
  /// 条目（旧 server 未实现 skills/list 时的退路）。规范要求 hosts 不得
  /// 仅凭 scheme 判定 skill，故只作为发现提示，导入时仍以 SKILL.md
  /// frontmatter 的 name 为权威（与 skills-ref 判定一致）。
  Future<List<Map<String, dynamic>>> discoverSkillsViaResources() async {
    final out = <Map<String, dynamic>>[];
    for (final r in await listResources()) {
      final uri = '${r['uri'] ?? ''}'.trim();
      if (uri.isEmpty) continue;
      final scheme = Uri.tryParse(uri)?.scheme.toLowerCase() ?? '';
      if (scheme != 'skill' && scheme != 'skills') continue;
      final entry = Map<String, dynamic>.from(r);
      entry.putIfAbsent('uri', () => uri);
      out.add(entry);
    }
    return out;
  }

  /// R7：读取单个 resource，返回拼接后的文本内容。
  Future<String> readResource(String uri) async {
    final resp = await _rpc(
      'resources/read',
      params: {'uri': uri},
    );
    final result = resp['result'];
    final contents = result is Map ? result['contents'] : null;
    if (contents is! List) return '';
    final buf = StringBuffer();
    for (final c in contents) {
      if (c is! Map) continue;
      if (buf.length >= 64 * 1024) break;
      String? text;
      final rawText = c['text'];
      if (rawText is String && rawText.isNotEmpty) {
        text = rawText;
      } else if (c['blob'] is String) {
        // C10：blob（base64）形态解码纳入拼接——此前非文本资源整条丢弃。
        try {
          final bytes = base64Decode(c['blob'] as String);
          if (bytes.length <= 64 * 1024) {
            text = utf8.decode(bytes, allowMalformed: true);
          }
        } catch (_) {}
      }
      if (text == null || text.isEmpty) continue;
      // C10：按剩余预算截断单条（此前单条 MB 文本一次 writeln 击穿 64K 上限）。
      final rest = 64 * 1024 - buf.length;
      buf.writeln(text.length <= rest ? text : text.substring(0, rest));
    }
    var out = buf.toString().trim();
    if (buf.length >= 64 * 1024) out = '$out\n…（MCP 输出过长已截断）';
    return out;
  }

  /// R7：列出服务器 prompts（不支持返回空）。
  /// B3-1：分页拉全（同 listResources 口径）。
  Future<List<Map<String, dynamic>>> listPrompts() async {
    try {
      return await _rpcListAll('prompts/list', itemsKey: 'prompts');
    } catch (_) {
      return const [];
    }
  }

  /// R7：取 prompt 展开后的消息文本。
  Future<String> getPrompt(
    String name, [
    Map<String, dynamic> args = const {},
  ]) async {
    final resp = await _rpc(
      'prompts/get',
      params: {'name': name, 'arguments': args},
    );
    final result = resp['result'];
    final messages = result is Map ? result['messages'] : null;
    if (messages is! List) return '';
    final buf = StringBuffer();
    for (final m in messages) {
      if (m is! Map) continue;
      if (buf.length >= 64 * 1024) break;
      final content = m['content'];
      if (content is Map && content['text'] is String) {
        buf.writeln(content['text']);
      } else if (content is List) {
        // C7：数组型 content 拼接 text 部件（与 sampling 同口径）。
        for (final part in content) {
          if (part is Map && part['text'] is String) {
            buf.writeln(part['text']);
          }
          if (buf.length >= 64 * 1024) break;
        }
      }
    }
    var out = buf.toString().trim();
    if (buf.length >= 64 * 1024) out = '$out\n…（MCP 输出过长已截断）';
    return out;
  }

  Future<McpCallResult> callTool(
    String toolName,
    Map<String, dynamic> arguments, {
    // R1-Ex E14：外层（manager 60s）超时后主动取消 inner 在途请求的句柄。
    McpRpcCancel? cancelToken,
  }) async {
    try {
      final resp = await _rpc(
        'tools/call',
        params: {
          'name': toolName,
          'arguments': arguments,
        },
        cancelToken: cancelToken,
      );
      final result = resp['result'];
      if (result is! Map) {
        return McpCallResult(ok: false, output: '空结果');
      }
      final isError = result['isError'] == true;
      final content = result['content'];
      final buf = StringBuffer();
      // B6：全文缓冲（上限 8MB）——64k 截断后全文随 McpCallResult 返回，
      // 调用方落盘 artifacts 供 read_file 按需回读；未截断不产生全文。
      final fullBuf = StringBuffer();
      var fullOverflow = false;
      const maxFull = 8 * 1024 * 1024;
      void writeFull(String s) {
        if (fullOverflow) return;
        final rest = maxFull - fullBuf.length;
        if (rest <= 0) {
          fullOverflow = true;
          return;
        }
        fullBuf.write(s.length <= rest ? s : _clipSurrogateSafe(s, rest));
        if (s.length > rest) fullOverflow = true;
      }

      // 总预算：恶意 server 无限 text 块可撑爆上下文，超 64k 截断。
      const maxTotal = 64 * 1024;
      var truncated = false;
      void writeCapped(String s) {
        writeFull(s);
        if (truncated) return;
        final rest = maxTotal - buf.length;
        if (rest <= 0) {
          truncated = true;
          return;
        }
        buf.write(s.length <= rest ? s : _clipSurrogateSafe(s, rest));
        if (s.length > rest) truncated = true;
      }
      // B1-3：image 块收集（Zed "MCP tool image output" 口径）——上限
      // 4 张/单张 8MB base64 字符，超限丢弃；上下文只写占位标记。
      final images = <({String mime, String base64})>[];
      if (content is List) {
        for (final c in content) {
          if (c is! Map) continue;
          final type = '${c['type'] ?? ''}';
          if (type == 'text') {
            writeCapped('${c['text'] ?? ''}\n');
          } else if (type == 'image') {
            // B1-3：上下文仅留占位标记（同样记入 64k 总预算）——此前把
            // 截断 base64（至多 200k 字符）写进上下文，既撑爆预算，截断
            // 后模型也无法还原图片；现在原文随 McpCallResult.images 上交，
            // 调用方落盘 chat_assets 渲染缩略图。
            final data = c['data'];
            final mime = '${c['mimeType'] ?? c['mime_type'] ?? 'image/png'}';
            writeCapped(
                '[图片 $mime ${data is String ? '${data.length} 字符' : ''}]\n');
            if (data is String &&
                data.isNotEmpty &&
                images.length < 4 &&
                data.length <= 8 * 1024 * 1024) {
              images.add((mime: mime, base64: data));
            }
          } else if (type == 'audio') {
            writeCapped('[音频：${c['mimeType'] ?? c['mime_type'] ?? ''}]\n');
          } else if (type == 'resource' || type == 'resource_link') {
            writeCapped('[资源：${c['uri'] ?? c['resource'] ?? ''}]\n');
            final text = c['text'];
            if (text is String && text.isNotEmpty) writeCapped('$text\n');
          } else {
            writeCapped('${jsonEncode(c)}\n');
          }
        }
      } else if (result['structuredContent'] != null) {
        writeCapped('${jsonEncode(result['structuredContent'])}\n');
      }
      var text = buf.toString().trim();
      if (truncated) text = '$text\n…（MCP 输出过长已截断）';
      return McpCallResult(
        ok: !isError,
        output: text.isEmpty ? (isError ? '工具返回错误' : '（无输出）') : text,
        // B6：截断时携带全文（8MB 上限内），调用方落盘 artifacts。
        fullOutput: truncated ? fullBuf.toString() : null,
        // B1-3：image 块原文随结果上交，调用方落盘渲染。
        images: images,
      );
    } catch (e) {
      // E5：错误体（HTTP 网关回显/请求回显等）可能携带 token/sk- 串，
      // 与 _lastError 路径同口径脱敏后再返回。
      return McpCallResult(
        ok: false,
        output: 'MCP 调用失败：${redactSecrets('$e')}',
      );
    }
  }

  /// E13：按 UTF-16 截断回退代理对——截断点前一位是高代理（0xD800-0xDBFF）
  /// 时回退 1 个 code unit，避免 substring 把代理对切成两半产生乱码。
  static String _clipSurrogateSafe(String s, int rest) {
    if (s.length <= rest) return s;
    var cut = rest;
    if (cut > 0 && cut < s.length) {
      final prev = s.codeUnitAt(cut - 1);
      if (prev >= 0xD800 && prev <= 0xDBFF) cut--;
    }
    return s.substring(0, cut);
  }
}

/// R1-Ex E14：在途 RPC 取消句柄——外层超时后主动取消 inner 请求
/// （completer completeError + 从 _pending 摘除槽位），否则孤儿 pending
/// 至多占槽至内层 _timeout（上限 300s），maxConcurrent=1 时连续触发
/// "在途请求过多，已熔断"。请求终结（响应/超时/异常/取消）后自动卸载，
/// 未挂载时 [cancel] 为 no-op。
class McpRpcCancel {
  void Function()? _onCancel;

  /// 是否仍挂载在某个在途请求上（请求已终结或已取消即 false）。
  bool get isArmed => _onCancel != null;

  /// 主动取消挂载的在途请求；未挂载（已完成/已取消）时为 no-op。
  void cancel() {
    final cb = _onCancel;
    _onCancel = null;
    cb?.call();
  }

  /// 同库（part 文件）挂载/卸载接口：_rpc 注册/终结 in-flight 请求时接线，
  /// 非公开 API。
  void _arm(void Function() onCancel) => _onCancel = onCancel;
  void _disarm() => _onCancel = null;
}
