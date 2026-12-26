import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// D6：脱敏键清单共享常量（JSON 引号形态键名集合）——
/// `app_logger.redactSensitiveText`、[McpSession.redactSecrets] 与
/// exportRedactedJson 的 args 打码同源引用：此前各处抄一份正则字符串，
/// 漏同步即成日志/落盘/导出泄漏缺口（如 `refresh_token` 只在一侧覆盖）。
/// 键名含连字符变体，大小写不敏感由引用侧 RegExp 指定。
/// 定义在本文件（导入链最底层）：mcp_client_models（part of mcp_client，
/// 已 import mcp_config）复用本常量，避免循环导入。
const redactSensitiveKeyGroup =
    r'(?:x[-_]?api[-_]?key|api[-_]?key|apikey|api_key|access[-_]?token|access[-_]?key|client[-_]?secret|secret[-_]?key|private[-_]?key|refresh[-_]?token|id[-_]?secret|signing[-_]?secret|app[-_]?secret|auth(?:orization)?|authorization|token|secret|password|key|session[-_]?id|jsessionid|phpsessid|connect[.]sid)';

/// C3（2026-12-22 轮）：导出 args 敏感打码——env/headers/url 三通道已脱敏
/// 而 args 原样导出，stdio 密钥经 flag 进 args（--token=xxx / --api-key xxx）
/// 可过 isSafeStdioConfig（flag 跳过包名审计）再经唯一导出通道明文流出，
/// 与 E12"脱敏导出为唯一通道"意图矛盾。键名命中 [redactSensitiveKeyGroup]
/// 词表的 `--key=value` 值与 `--key value` 后继值替换为占位符；无法识别的
/// 参数保持原样。
List<String> redactExportArgs(List<String> args) {
  if (args.isEmpty) return args;
  // 词表常量走插值（无花括号——标识符后紧跟引号即终止）；尾段独立 raw
  // 串：普通串里 `$` 后跟 `)`/`=` 或串尾裸 `$` 都会触发插值解析错误
  // （"Expected an identifier"），raw 串无插值解析。
  // 纯 flag 形态（--key 单独成参，值在下一参）：键名须到串尾（$ 锚定），
  // 避免 '--keyring' 之类前缀误命中 'key' 词表项。
  final flagRe = RegExp(
    '^--?(?:$redactSensitiveKeyGroup' r')$',
    caseSensitive: false,
  );
  // group(1)=含 = 的键前缀（保留），group(2)=值（打码）。
  final kvRe = RegExp(
    '^(-{1,2}?(?:$redactSensitiveKeyGroup' r')=)(.*)$',
    caseSensitive: false,
  );
  const placeholder = '<已脱敏，需重新填写>';
  final redacted = List<String>.of(args);
  final valueIdx = <int>{};
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    final kv = kvRe.firstMatch(a);
    if (kv != null) {
      // --key=value 形态：值非空即打码，保留键前缀便于排查。
      if (kv.group(2)!.isNotEmpty) {
        redacted[i] = '${kv.group(1)}$placeholder';
      }
      continue;
    }
    if (!flagRe.hasMatch(a)) continue;
    // --key value 形态：后继非 flag 参数即值，打码并跳过消费。
    if (i + 1 < args.length && !args[i + 1].startsWith('-')) {
      valueIdx.add(i + 1);
      i++;
    }
  }
  for (final i in valueIdx) {
    redacted[i] = placeholder;
  }
  return redacted;
}

/// MCP 传输类型：本地进程 stdio，或远程 Streamable HTTP / SSE。
enum McpTransportType { stdio, http }

/// MCP 工具分级：只读直放参考，写/网络默认审批。
enum McpToolLevel { read, write, network }

class McpServerConfig {
  McpServerConfig({
    required this.id,
    required this.name,
    this.enabled = true,
    this.transport = McpTransportType.stdio,
    this.command = '',
    this.args = const [],
    this.env = const {},
    this.cwd,
    this.url = '',
    this.headers = const {},
    this.timeoutSeconds = 45,
    this.toolLevel = McpToolLevel.write,
    Set<String>? disabledTools,
    this.maxTools = 40,
    this.maxConcurrent = 4,
    this.maxLogEntries = 200,
    this.installDirectory,
    this.version,
    this.dependencies = const {},
    // F3：远程 HTTP 服务器 OAuth 2.1 + PKCE（仅 http 传输生效）。
    this.oauthEnabled = false,
    this.oauthAuthorizationEndpoint = '',
    this.oauthTokenEndpoint = '',
    this.oauthClientId = '',
    this.oauthScopes = const [],
  }) : disabledTools = disabledTools ?? {};

  String id;
  String name;
  bool enabled;
  McpTransportType transport;

  /// stdio
  String command;
  List<String> args;
  Map<String, String> env;
  String? cwd;

  /// http / sse
  String url;
  Map<String, String> headers;

  /// 单 server 超时秒数（5~300，默认 45）。
  int timeoutSeconds;
  /// server 级分级：read=只读参考，write=可写默认审批，network=涉网升级审批。
  McpToolLevel toolLevel;
  /// per-tool 开关：被禁用的原生工具名（不含 mcp__ 前缀）。
  Set<String> disabledTools;
  /// 注入 prompt 的工具数预算（1~200，默认 40），超预算按相关性截断。
  int maxTools;
  /// 单 server 并发请求上限（1~32）。
  int maxConcurrent;
  /// 保留的 server 日志条数（20~1000）。
  int maxLogEntries;
  /// 受治理的本地安装目录；仅 stdio server 使用。
  String? installDirectory;
  /// 本地安装版本与依赖元数据。
  String? version;
  Map<String, String> dependencies;

  // F3：OAuth 2.1 + PKCE（公开客户端）。以下字段均为非敏感信息（端点/
  // client_id/scope 公开），可随配置导出；access/refresh token 绝不入配置，
  // 仅存 SecretVault 密文（见 mcp_oauth.dart McpOAuthTokenStore）。
  /// 是否启用 OAuth（401 触发发现 + 连接前确保 token）。
  bool oauthEnabled;
  /// 手动指定授权端点（空=经 well-known 元数据发现）。
  String oauthAuthorizationEndpoint;
  /// 手动指定令牌端点（空=经 well-known 元数据发现）。
  String oauthTokenEndpoint;
  /// 手动指定 client_id（空=尝试 RFC 7591 动态注册）。
  String oauthClientId;
  /// 请求的 scope 列表（空=从 401 WWW-Authenticate 提示解析）。
  List<String> oauthScopes;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'enabled': enabled,
        'transport': transport == McpTransportType.http ? 'http' : 'stdio',
        'command': command,
        'args': args,
        'env': env,
        'cwd': cwd,
        'url': url,
        'headers': headers,
        'timeoutSeconds': timeoutSeconds,
        'toolLevel': toolLevel.name,
        if (disabledTools.isNotEmpty)
          'disabledTools': disabledTools.toList()..sort(),
        'maxTools': maxTools,
        'maxConcurrent': maxConcurrent,
        'maxLogEntries': maxLogEntries,
        if (installDirectory != null) 'installDirectory': installDirectory,
        if (version != null) 'version': version,
        if (dependencies.isNotEmpty) 'dependencies': dependencies,
        // F3：仅非敏感 OAuth 元数据入配置/导出；token 永不在此。
        if (oauthEnabled) 'oauthEnabled': true,
        if (oauthAuthorizationEndpoint.isNotEmpty)
          'oauthAuthorizationEndpoint': oauthAuthorizationEndpoint,
        if (oauthTokenEndpoint.isNotEmpty) 'oauthTokenEndpoint': oauthTokenEndpoint,
        if (oauthClientId.isNotEmpty) 'oauthClientId': oauthClientId,
        if (oauthScopes.isNotEmpty) 'oauthScopes': oauthScopes,
      };

  static McpToolLevel _toolLevelFromJson(dynamic raw) {
    final s = '$raw'.trim().toLowerCase();
    if (s == 'read') return McpToolLevel.read;
    if (s == 'network') return McpToolLevel.network;
    return McpToolLevel.write;
  }

  factory McpServerConfig.fromJson(Map<String, dynamic> json) {
    final transportRaw = '${json['transport'] ?? ''}'.toLowerCase();
    final hasUrl = '${json['url'] ?? ''}'.trim().isNotEmpty;
    // 轮次1：transportRaw 已 toLowerCase，与 'streamableHttp'（含大写 H）
    // 比较恒 false，且 http 兜底分支要求 transportRaw 为空——
    // "transport": "streamableHttp" + url 的常见配置被误判 stdio
    // （command 空）致连接必失败。改比对全小写字面量。
    final transport = (transportRaw == 'http' ||
            transportRaw == 'sse' ||
            transportRaw == 'streamablehttp' ||
            (transportRaw.isEmpty && hasUrl))
        ? McpTransportType.http
        : McpTransportType.stdio;
    // R15R10：args/env 有界——毒 JSON 万条 args 撑上下文+spawn 超长命令行。
    // args 限 50 条各 512 字，env 限 50 键各 key64/value2K。
    final rawArgs = ((json['args'] as List?) ?? const []);
    final boundedArgs = <String>[];
    for (final e in rawArgs) {
      if (boundedArgs.length >= 50) break;
      final s = '$e';
      boundedArgs.add(s.length > 512 ? s.substring(0, 512) : s);
    }
    final rawEnv = _stringMap(json['env']);
    final boundedEnv = <String, String>{};
    for (final e in rawEnv.entries) {
      if (boundedEnv.length >= 50) break;
      final k = e.key.length > 64 ? e.key.substring(0, 64) : e.key;
      final v = e.value.length > 2048 ? e.value.substring(0, 2048) : e.value;
      boundedEnv[k] = v;
    }
    // D3：headers 同款有界——R15R10 只收了 args/env，毒 JSON 可携带巨型
    // headers map：随每个 HTTP 请求全量发送并落盘 prefs。headers 限 50
    // 条各 key128/value4K（含 Authorization 大 token 亦在界内）。
    final rawHeaders = _stringMap(json['headers']);
    final boundedHeaders = <String, String>{};
    for (final e in rawHeaders.entries) {
      if (boundedHeaders.length >= 50) break;
      final k = e.key.length > 128 ? e.key.substring(0, 128) : e.key;
      final v = e.value.length > 4096 ? e.value.substring(0, 4096) : e.value;
      boundedHeaders[k] = v;
    }
    return McpServerConfig(
      // E6：缺 id 不再就地填同毫秒时间戳——同批多条无 id 配置会得到相同
      // id，importRaw 的"空 id 才补批内自增序号"分支永不触发，三条互相
      // 覆盖只剩一条。留空交由 importRaw 统一补唯一 id（持久化加载路径
      // 的条目恒带 id，不受影响）。
      id: '${json['id'] ?? ''}'.length > 128
          ? '${json['id'] ?? ''}'.substring(0, 128)
          : '${json['id'] ?? ''}',
      name: '${json['name'] ?? json['id'] ?? 'MCP'}'.length > 128
          ? '${json['name'] ?? json['id'] ?? 'MCP'}'.substring(0, 128)
          : '${json['name'] ?? json['id'] ?? 'MCP'}',
      enabled: json['enabled'] != false,
      transport: transport,
      command: '${json['command'] ?? ''}'.length > 512
          ? '${json['command'] ?? ''}'.substring(0, 512)
          : '${json['command'] ?? ''}',
      args: boundedArgs,
      env: boundedEnv,
      cwd: json['cwd'] == null
          ? null
          : ('${json['cwd']}'.length > 1024
              ? '${json['cwd']}'.substring(0, 1024)
              : '${json['cwd']}'),
      // scheme 收口（C9）：非 http(s)/无 host 置空（与 _validHttpUrl 同口径），
      // 防 file:/自定义 scheme 先落盘到连接阶段才失败。
      url: _validHttpUrl(json['url']),
      headers: boundedHeaders,
      timeoutSeconds: _boundedIntField(json['timeoutSeconds'], 45, 5, 300),
      toolLevel: _toolLevelFromJson(json['toolLevel']),
      disabledTools: ((json['disabledTools'] as List?) ?? const [])
          .map((e) => '$e'.trim().length > 128 ? '$e'.trim().substring(0, 128) : '$e'.trim())
          .where((e) => e.isNotEmpty)
          .take(200)
          .toSet(),
      maxTools: _boundedIntField(json['maxTools'], 40, 1, 200),
      maxConcurrent: _boundedIntField(json['maxConcurrent'], 4, 1, 32),
      maxLogEntries: _boundedIntField(json['maxLogEntries'], 200, 20, 1000),
      // D3（2026-12-22）：字符串字段长度钳制——args/env/headers 已收口
      // （take(200)/128 字符），installDirectory/version/dependencies/
      // oauthClientId 此前无上限，毒配置超长串直落设置持久化。
      installDirectory: json['installDirectory'] == null
          ? null
          : _capString('${json['installDirectory']}'),
      version: json['version'] == null
          ? null
          : _capString('${json['version']}'),
      dependencies: _boundedStringMap(json['dependencies']),
      // F3：OAuth 元数据（非敏感）。endpoint 形态非法按空处理（连接时
      // 发现兜底）。
      oauthEnabled: json['oauthEnabled'] == true,
      oauthAuthorizationEndpoint: _validHttpUrl(json['oauthAuthorizationEndpoint']),
      oauthTokenEndpoint: _validHttpUrl(json['oauthTokenEndpoint']),
      oauthClientId: _capString('${json['oauthClientId'] ?? ''}'.trim()),
      oauthScopes: ((json['oauthScopes'] as List?) ?? const [])
          .map((e) => '$e'.trim())
          .where((e) => e.isNotEmpty)
          .take(32)
          .toList(),
    );
  }

  /// C6：配置数字字段安全解析——非 num（字符串毒值）或非有限数
  /// （Infinity 解码）一律回落默认值再钳制。此前 `as num?` 强转 +
  /// `.toInt()` 对毒条目抛 TypeError/UnsupportedError，整批加载 catch
  /// 后 _servers.clear() 把全部服务器清空并可被后续 persist 落盘。
  static int _boundedIntField(dynamic raw, int fallback, int lo, int hi) {
    if (raw is num && raw.isFinite) {
      return raw.toInt().clamp(lo, hi);
    }
    return fallback.clamp(lo, hi);
  }

  /// F3：http(s) 绝对 URL 才采纳，其余置空（防 file:/自定义 scheme 注入）。
  static String _validHttpUrl(dynamic raw) {
    final s = '$raw'.trim();
    if (s.isEmpty) return '';
    final uri = Uri.tryParse(s);
    if (uri == null ||
        !uri.hasScheme ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return '';
    }
    return s;
  }

  static Map<String, String> _stringMap(dynamic raw) {
    if (raw is! Map) return const {};
    return raw.map((k, v) => MapEntry('$k', '$v'));
  }

  /// D3（2026-12-22）：单字符串钳制（256 字符，与 args/env 同量级口径）。
  static const int _maxFieldChars = 256;

  static String _capString(String s) =>
      s.length > _maxFieldChars ? s.substring(0, _maxFieldChars) : s;

  /// D3（2026-12-22）：dependencies 有界映射——键/值 256 字符、条目 64 上限。
  static Map<String, String> _boundedStringMap(dynamic raw) {
    if (raw is! Map) return const {};
    final out = <String, String>{};
    raw.forEach((k, v) {
      if (out.length >= 64) return;
      out[_capString('$k')] = _capString('$v');
    });
    return out;
  }

  McpServerConfig copy() => McpServerConfig.fromJson(toJson());
}

/// 官方 MCP Registry 检索结果条目（只读发现层，B3-9）。
/// 来源 https://registry.modelcontextprotocol.io/ （REST API /v0/servers）。
class McpRegistryEntry {
  McpRegistryEntry({
    required this.name,
    required this.description,
    this.title,
    this.command,
    this.args = const [],
    this.url,
    this.envHints = const [],
  });

  /// 规范 server 名，如 `io.github.user/server`。
  final String name;
  final String description;
  final String? title;
  /// stdio 启动命令（npx/uvx/node/...）；http 条目为 null。
  final String? command;
  final List<String> args;
  /// 远程 http(s) 端点；stdio 条目为 null。
  final String? url;
  /// 环境变量名提示（不含值——registry 只给名与是否必填）。
  final List<String> envHints;

  bool get isHttp => url != null && url!.isNotEmpty;

  /// 生成待保存的草稿配置：一律 enabled=false（默认禁用，用户显式启用
  /// 即明示同意，与 importRaw 门禁同口径）；毒配置 command 仍由
  /// McpManager.upsert/isSafeStdioConfig 门禁拦下（见 B3-9 校验标准）。
  McpServerConfig toDraftConfig() => McpServerConfig(
        id: name,
        name: title?.trim().isNotEmpty == true ? title! : name,
        enabled: false,
        transport: isHttp ? McpTransportType.http : McpTransportType.stdio,
        command: command ?? '',
        args: args,
        url: url ?? '',
      );
}

/// 解析用户导入的 MCP JSON（Claude Desktop / Cursor / 本应用导出）。
class McpConfigImporter {
  /// 环境变量展开：支持 ${ENV:VAR} 与 ${VAR}，缺失变量置空字符串。
  static String expandEnv(String raw, [Map<String, String>? env]) {
    final source = env ?? Platform.environment;
    return raw.replaceAllMapped(
      RegExp(r'\$\{(?:ENV:)?([A-Za-z_][A-Za-z0-9_]*)\}'),
      (m) => source[m.group(1)] ?? '',
    );
  }

  static Map<String, String> expandEnvMap(
    Map<String, String> raw, [
    Map<String, String>? env,
  ]) {
    return {for (final e in raw.entries) e.key: expandEnv(e.value, env)};
  }

  /// 配置校验：command/url 缺失告警，返回告警列表（空=通过）。
  /// http 同样校验 scheme：file:// 内网穿透此前可配，连接时才拒。
  static List<String> validateConfig(McpServerConfig cfg) {
    final out = <String>[];
    if (cfg.transport == McpTransportType.stdio) {
      if (cfg.command.trim().isEmpty) out.add('stdio 缺少 command');
    } else {
      final url = cfg.url.trim();
      if (url.isEmpty) {
        out.add('http 缺少 url');
      } else {
        final uri = Uri.tryParse(url);
        if (uri == null ||
            (uri.scheme != 'http' && uri.scheme != 'https') ||
            uri.host.isEmpty) {
          out.add('http url 仅支持 http(s)');
        }
      }
    }
    return out;
  }

  /// 返回解析出的服务器列表；失败抛出可读错误。
  static List<McpServerConfig> importJson(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('JSON 为空');
    }
    final decoded = jsonDecode(trimmed);
    if (decoded is! Map) {
      throw const FormatException('根节点必须是对象');
    }
    final map = Map<String, dynamic>.from(decoded);

    // 本应用导出：{ "servers": [ {...}, ... ] }
    // R-IMPORTCAP：导入条目数上限 100——单条配置有界但条数无上限时
    // 一万个 server 全量进内存并写爆 prefs。
    if (map['servers'] is List) {
      final servers = (map['servers'] as List)
          .whereType<Map>()
          .map((e) => McpServerConfig.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      if (servers.length > 100) {
        throw const FormatException('servers 条目超过上限 100，请拆分导入');
      }
      return servers;
    }

    // Claude Desktop / Cursor：{ "mcpServers": { "name": { command/args or url } } }
    final mcpServers = map['mcpServers'] ?? map['mcp'] ?? map['servers'];
    if (mcpServers is Map) {
      if (mcpServers.length > 100) {
        throw const FormatException('mcpServers 条目超过上限 100，请拆分导入');
      }
      final out = <McpServerConfig>[];
      for (final entry in mcpServers.entries) {
        final key = '${entry.key}';
        final value = entry.value;
        if (value is! Map) continue;
        final cfg = Map<String, dynamic>.from(value);
        cfg.putIfAbsent('id', () => key);
        cfg.putIfAbsent('name', () => key);
        out.add(McpServerConfig.fromJson(cfg));
      }
      if (out.isEmpty) {
        throw const FormatException('mcpServers 为空');
      }
      return out;
    }

    // 单个 server 对象
    if (map.containsKey('command') || map.containsKey('url')) {
      return [McpServerConfig.fromJson(map)];
    }

    throw const FormatException(
      '无法识别的 MCP 配置。支持 Claude Desktop / Cursor 的 mcpServers，或本应用导出的 servers 数组。',
    );
  }

  /// 脱敏导出：env/headers 的值全部打码，仅保留 key 与是否已配置，
  /// 避免复制分享时泄漏密钥。导入该脱敏 JSON 后需重新填写密钥。
  static String redactUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return raw;
    // D2-L8：脱敏不完整补齐——旧实现无 query 即原样返回，URL 内嵌
    // 凭据（user:pass@host）与 fragment（#token=…）整串导出泄漏。
    // 统一重建 URI：userinfo 清空、fragment 剥除、敏感 query 键剔除；
    // 无需变更时仍返回原文（不改变无敏感信息 URL 的输出形态）。
    var changed = uri.userInfo.isNotEmpty || uri.hasFragment;
    const sensitive = {
      'token',
      'api_key',
      'api-key',
      'apikey',
      'x-api-key',
      'access_token',
      'auth',
      'authorization',
      'client_secret',
      'secret',
      'password',
      'key',
      // D1（2026-12-22）：OAuth 授权码/状态经 query 传递（?code=…&state=…），
      // 此前未脱敏即随导出/日志泄漏。
      'code',
      'state',
    };
    final kept = <String, String>{};
    uri.queryParameters.forEach((k, v) {
      if (sensitive.contains(k.toLowerCase())) {
        changed = true;
        return;
      }
      kept[k] = v;
    });
    if (!changed) return raw;
    return uri
        .replace(
          userInfo: '',
          fragment: '',
          queryParameters: kept.isEmpty ? null : kept,
        )
        .toString();
  }

  static String exportRedactedJson(List<McpServerConfig> servers) {
    Map<String, String> redact(Map<String, String> m) => {
          for (final e in m.entries) e.key: '<已脱敏，需重新填写>',
        };
    return const JsonEncoder.withIndent('  ').convert({
      'servers': [
        for (final s in servers)
          {
            'id': s.id,
            'name': s.name,
            'enabled': s.enabled,
            'transport':
                s.transport == McpTransportType.http ? 'http' : 'stdio',
            'command': s.command,
            // C3：args 敏感打码（--token=xxx / --api-key xxx 形态）。
            'args': redactExportArgs(s.args),
            if (s.env.isNotEmpty) 'env': redact(s.env),
            'cwd': s.cwd,
            'url': redactUrl(s.url),
            if (s.headers.isNotEmpty) 'headers': redact(s.headers),
            // F3：仅非敏感 OAuth 元数据入导出。access/refresh token 存
            // SecretVault 密文，绝不进入导出（本函数不触碰 token 存储）。
            if (s.oauthEnabled) 'oauthEnabled': true,
            if (s.oauthAuthorizationEndpoint.isNotEmpty)
              'oauthAuthorizationEndpoint': s.oauthAuthorizationEndpoint,
            if (s.oauthTokenEndpoint.isNotEmpty)
              'oauthTokenEndpoint': s.oauthTokenEndpoint,
            if (s.oauthClientId.isNotEmpty) 'oauthClientId': s.oauthClientId,
            if (s.oauthScopes.isNotEmpty) 'oauthScopes': s.oauthScopes,
          },
      ],
      // D2（2026-12-22）：同名服务器去重（见 _dedupServerNames）。
      'mcpServers': _dedupMcpServersExport(servers),
    });
  }

  /// D2（2026-12-22）：mcpServers 导出映射——此前按 name 建 map，重名后项
  /// 覆盖前项，导出静默丢配置。现重名追加 -2/-3 后缀，条目不丢。
  static Map<String, dynamic> _dedupMcpServersExport(
    List<McpServerConfig> servers,
  ) {
    Map<String, String> redact(Map<String, String> m) => {
      for (final e in m.entries) e.key: '<已脱敏，需重新填写>',
    };
    final out = <String, dynamic>{};
    final seen = <String, int>{};
    for (final s in servers) {
      final n = seen[s.name] = (seen[s.name] ?? 0) + 1;
      final key = n == 1 ? s.name : '${s.name}-$n';
      out[key] = {
        if (s.transport == McpTransportType.stdio) ...{
          'command': s.command,
          // C3：args 敏感打码（与 servers 映射同口径）。
          'args': redactExportArgs(s.args),
          if (s.env.isNotEmpty) 'env': redact(s.env),
          if (s.cwd != null && s.cwd!.isNotEmpty) 'cwd': s.cwd,
        } else ...{
          'url': redactUrl(s.url),
          if (s.headers.isNotEmpty) 'headers': redact(s.headers),
        },
      };
    }
    return out;
  }

  /// B3-9：官方 MCP Registry REST 基址（https://registry.modelcontextprotocol.io/，
  /// API 文档 https://registry.modelcontextprotocol.io/docs）。
  static const String registryBaseUrl =
      'https://registry.modelcontextprotocol.io';

  /// B3-9：解析 registry /v0/servers 响应为条目列表。纯函数（无网络），
  /// 供测试与 fetch 后处理共用；形态异常的条目跳过不抛。
  /// 优先级：stdio packages（npm/oci/pypi 带 runtimeHint）> remotes 反代
  /// （streamable-http/sse 的 url 直填）。
  static List<McpRegistryEntry> parseRegistryJson(Map<String, dynamic> json) {
    final servers = json['servers'];
    if (servers is! List) return const [];
    final out = <McpRegistryEntry>[];
    for (final item in servers.whereType<Map>()) {
      final server = item['server'];
      if (server is! Map) continue;
      final s = Map<String, dynamic>.from(server);
      final name = '${s['name'] ?? ''}'.trim();
      if (name.isEmpty) continue;
      final packages = s['packages'];
      final remotes = s['remotes'];
      String? command;
      final args = <String>[];
      String? url;
      final envHints = <String>[];
      if (packages is List) {
        for (final p in packages.whereType<Map>()) {
          final pkg = Map<String, dynamic>.from(p);
          final transport = pkg['transport'];
          final tType = transport is Map ? '${transport['type']}' : '';
          if (tType == 'http' || tType == 'sse') {
            final u = transport is Map ? '${transport['url'] ?? ''}' : '';
            if (u.isNotEmpty) {
              url = u;
              break;
            }
            continue;
          }
          final hint = '${pkg['runtimeHint'] ?? ''}'.trim();
          final identifier = '${pkg['identifier'] ?? ''}'.trim();
          if (identifier.isEmpty) continue;
          final runtimeArgs = pkg['runtimeArguments'];
          for (final ra in runtimeArgs is List ? runtimeArgs : const []) {
            if (ra is Map && '${ra['value'] ?? ''}'.isNotEmpty) {
              args.add('${ra['value']}');
            }
          }
          final version = '${pkg['version'] ?? ''}'.trim();
          final pinned = version.isNotEmpty ? '$identifier@$version' : identifier;
          command = switch (hint) {
            'npx' => 'npx',
            'uvx' => 'uvx',
            'docker' => 'docker',
            'dotnet' => 'dotnet',
            _ => hint.isNotEmpty ? hint : 'npx',
          };
          // runtimeArguments 只含运行期参数（如 -y）；包标识紧随其后，
          // 与常见 npx -y <pkg> 形态对齐。docker 例外：镜像直接是标识。
          if (command == 'docker') {
            args..clear()..add('run')..add('-i')..add(pinned);
          } else {
            args.add(pinned);
          }
          final envVars = pkg['environmentVariables'];
          for (final ev in envVars is List ? envVars : const []) {
            if (ev is Map) {
              final n = '${ev['name'] ?? ''}'.trim();
              if (n.isNotEmpty) envHints.add(n);
            }
          }
          break;
        }
      }
      if (command == null && url == null && remotes is List) {
        for (final r in remotes.whereType<Map>()) {
          final u = '${r['url'] ?? ''}'.trim();
          if (u.isNotEmpty) {
            url = u;
            break;
          }
        }
      }
      if (command == null && (url == null || url.isEmpty)) continue;
      out.add(McpRegistryEntry(
        name: name,
        description: '${s['description'] ?? ''}'.trim(),
        title: '${s['title'] ?? ''}'.trim(),
        command: command,
        args: args,
        url: url,
        envHints: envHints,
      ));
    }
    return out;
  }

  /// B3-9：检索官方 registry。空 query 返回最新一批。网络失败/超时抛出
  /// 可读错误由 UI 提示；条目经 [parseRegistryJson] 解析。
  static Future<List<McpRegistryEntry>> searchRegistry(
    String query, {
    int limit = 20,
    http.Client? client,
  }) async {
    final q = Uri.encodeQueryComponent(query.trim());
    final uri = Uri.parse(
      '$registryBaseUrl/v0/servers?limit=${limit.clamp(1, 100)}'
      '${q.isEmpty ? '' : '&search=$q'}',
    );
    final httpClient = client ?? http.Client();
    try {
      final resp = await httpClient
          .get(uri, headers: const {'Accept': 'application/json'})
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        throw http.ClientException('registry 返回 ${resp.statusCode}', uri);
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! Map) return const [];
      return parseRegistryJson(Map<String, dynamic>.from(decoded));
    } finally {
      if (client == null) httpClient.close();
    }
  }
}
