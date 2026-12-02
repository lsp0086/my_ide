part of 'workspace_fs.dart';

// ---------------------------------------------------------------------------
// H3 命令级网络出口策略（来源：Codex network access
// https://developers.openai.com/codex/agent-approvals-security ；
// Goose v1.25 network visibility https://block.github.io/goose/blog/2026/02/23/goose-v1-25-0/）。
//
// 分层（与任务书 H3 一致，按现实可行性裁剪）：
// - (a) 通用预检层（本文件，跨平台立即生效）：命令执行前解析其中的
//   URL/host（curl/wget/git/ssh/nc 等常见网络命令参数），deny 命中或
//   allow 白名单未命中即拒绝执行；两表均空 = 不限制（保持现状，零回归）。
// - (b) Linux 加固层（landlock_sandbox.dart）：ABI v4+ NET_PORT 端口级
//   connect 放行（allow 驱动；Landlock 无 host/IP 维度，端口粒度局限
//   在该文件与 landlockAllowPorts 注明）。
// - (c) macOS 加固层（tool_registry.dart seatbeltProfileFor）：sandbox-exec
//   profile 网络段按 allow/deny 生成（现有 G7 档已用 sandbox-exec）。
//
// 已知局限（静态分析的固有边界，注释与拒绝文案均如实声明）：
// - 包管理器/脚本运行期的隐式外联（npm install、pip download、脚本内
//   http 库）无静态目标，不在预检范围；沙箱档仍兜底（landlock/seatbelt
//   未配置 allow 时空洞照旧，docker --network none 照旧）。
// - ssh -o ProxyCommand 等元命令执行面、HTTP 头伪装（-H 'Host:'）这类
//   间接通道无法静态枚举，本层不承诺。
// ---------------------------------------------------------------------------

/// 单个网络目标（host 小写；port 为从 URL/位置参数推断的显式端口，
/// null = 目标未指明端口，按主机级命中）。
class EgressHostRef {
  const EgressHostRef(this.host, this.port);
  final String host;
  final int? port;

  @override
  bool operator ==(Object other) =>
      other is EgressHostRef && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(host, port);

  @override
  String toString() => port == null ? host : '$host:$port';
}

/// 策略条目：host 支持精确与 `*.suffix` 通配（`*.example.com` 匹配
/// example.com 自身与全部子域）；port 可空 = 任意端口。
class EgressEntry {
  const EgressEntry(this.host, this.port);
  final String host;
  final int? port;

  bool matches(EgressHostRef target) {
    if (!_hostMatch(host, target.host)) return false;
    // 条目未指定端口 = 任意端口命中；指定端口时目标显式端口相等，或
    // 目标端口未知（主机级目标）按主机命中。
    if (port == null) return true;
    return target.port == null || target.port == port;
  }
}

bool _hostMatch(String pattern, String host) {
  if (pattern.startsWith('*.')) {
    final base = pattern.substring(2);
    return host == base || host.endsWith('.$base');
  }
  return host == pattern;
}

/// 策略条目解析：容忍整段 URL/带路径/带 user@ 的粘贴；IPv6 裸字面量与
/// 非法字符条目丢弃（不进 allow/deny），解析口径在类文档注明。
EgressEntry? _parseEgressEntry(String raw) {
  var v = raw.trim().toLowerCase();
  if (v.isEmpty) return null;
  final scheme = RegExp(r'^[a-z][a-z0-9+.-]*://').firstMatch(v);
  if (scheme != null) v = v.substring(scheme.end);
  final slash = v.indexOf('/');
  if (slash >= 0) v = v.substring(0, slash);
  final at = v.lastIndexOf('@');
  if (at >= 0) v = v.substring(at + 1);
  int? port;
  final colon = v.lastIndexOf(':');
  if (colon >= 0) {
    final p = int.tryParse(v.substring(colon + 1));
    if (p == null || p < 1 || p > 65535) return null; // IPv6 裸地址等 → 丢弃
    port = p;
    v = v.substring(0, colon);
  }
  if (v.isEmpty || v.length > 253) return null;
  final wildcard = v.startsWith('*.');
  if (wildcard) v = v.substring(2);
  if (v.isEmpty || !RegExp(r'^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$').hasMatch(v)) {
    return null;
  }
  // `*.a.b` 重复通配/中缀 `*` 一律不收（只在首部支持通配前缀）。
  if (v.contains('*')) return null;
  return EgressEntry(wildcard ? '*.$v' : v, port);
}

/// 出口策略（allow/deny 域名列表；deny 优先；两表均空 = 不限制保持现状）。
/// 实例不可变；[parse] 负责把用户配置文本（逗号/分号/空白分隔）解析为条目。
class EgressPolicy {
  const EgressPolicy._(this.allow, this.deny);

  /// 未配置哨兵（两表均空）：预检直接放行，沙箱档保持现状。
  static const EgressPolicy unconfigured = EgressPolicy._([], []);

  final List<EgressEntry> allow;
  final List<EgressEntry> deny;

  bool get configured => allow.isNotEmpty || deny.isNotEmpty;

  factory EgressPolicy.parse(String allowRaw, String denyRaw) {
    List<EgressEntry> parseList(String raw) => [
          for (final part in raw.split(RegExp(r'[,;\s]+')))
            ?_parseEgressEntry(part),
        ];
    return EgressPolicy._(parseList(allowRaw), parseList(denyRaw));
  }

  bool allowMatches(EgressHostRef target) => allow.any((e) => e.matches(target));
  bool denyMatches(EgressHostRef target) => deny.any((e) => e.matches(target));

  /// H3-b：landlock 端口级允许集（仅 allow 驱动）——host-only 条目展开
  /// {80, 443}，显式端口条目取该端口。deny 不参与收缩：allow 条目（尤其
  /// 无端口条目=任意端口）已授予的端口若被 deny 条目剔除，会反向打断
  /// 策略允许的合法主机；主机级 deny 由通用预检层承担（端口粒度局限）。
  /// allow 为空返回空集 = 不放宽（deny-only 配置不打开沙箱出口）。
  Set<int> landlockAllowPorts() {
    if (allow.isEmpty) return const <int>{};
    final ports = <int>{};
    for (final e in allow) {
      if (e.port != null) {
        ports.add(e.port!);
      } else {
        ports
          ..add(80)
          ..add(443);
      }
    }
    return ports;
  }

  /// H3-c：seatbelt allow 子句原料（host, port 展开对）。通配条目无法
  /// 表达为 remote ip 过滤器，跳过（预检层仍生效），由审计注释声明。
  List<EgressHostRef> seatbeltAllowRefs() => [
    for (final e in allow)
      if (!e.host.startsWith('*.'))
        if (e.port != null)
          EgressHostRef(e.host, e.port)
        else ...[
          EgressHostRef(e.host, 80),
          EgressHostRef(e.host, 443),
        ],
  ];

  /// H3-c：seatbelt deny 子句原料（host, port?）。通配条目同样跳过。
  List<EgressHostRef> seatbeltDenyRefs() => [
    for (final e in deny)
      if (!e.host.startsWith('*.')) EgressHostRef(e.host, e.port),
  ];
}

/// 预检裁决：blocked=true 时 reason 说明命中原因（拒绝文案直接透出）。
class EgressVerdict {
  const EgressVerdict._(this.blocked, this.reason);
  final bool blocked;
  final String? reason;

  static const EgressVerdict allowed = EgressVerdict._(false, null);
}

/// 提取命令中的网络目标 host（含端口）。三层来源：
/// 1. 全串强模式：`scheme://host[:port]`（含链式/引号内/环境变量值里的
///    目标，宁可多报不漏报——allow 语义下漏报即放行）。
/// 2. 全串强模式：`user@host.tld:path` scp 形态（git/scp/rsync 常见）。
/// 3. 分段网络命令（curl/wget/git/ssh/nc 等）的位置参数，跳过取值旗标
///    防误报（-o 本地文件名等）；`--resolve/--connect-to` 值首段为网络
///    目标，单独解析。
List<EgressHostRef> extractEgressHosts(String command) {
  final found = <EgressHostRef>{};
  final urlRe = RegExp(
    r'\b(https?|ftps?|ssh|git|rsync|ws|wss)://'
    r'(?:[^\s/@]+@)?'
    r'([a-z0-9](?:[a-z0-9._-]*[a-z0-9])?|\[[0-9a-f:.]+\])'
    r'(?::(\d{1,5}))?',
    caseSensitive: false,
  );
  for (final m in urlRe.allMatches(command)) {
    final rawHost = m.group(2)!;
    final host = rawHost.startsWith('[')
        ? rawHost.substring(1, rawHost.length - 1)
        : rawHost.toLowerCase();
    final scheme = m.group(1)!.toLowerCase();
    final port = int.tryParse(m.group(3) ?? '') ?? _egressSchemePorts[scheme];
    if (_egressHostPlausible(host)) found.add(EgressHostRef(host, port));
  }
  final scpRe = RegExp(
    r'\b[a-zA-Z0-9._-]+@([a-zA-Z0-9](?:[a-zA-Z0-9._-]*[a-zA-Z0-9])?\.[a-zA-Z0-9._-]+):',
  );
  for (final m in scpRe.allMatches(command)) {
    final host = m.group(1)!.toLowerCase();
    if (_egressHostPlausible(host)) found.add(EgressHostRef(host, null));
  }
  for (final seg in command.split(RegExp(r'[;|&\n]'))) {
    // _parsePlainArgv 遇 $/反引号/元字符返回 null：回退空白切分（宁可
    // 粗切产生噪声候选，hostlike 校验兜住误报）。
    final argv = _parsePlainArgv(seg) ?? seg.split(RegExp(r'\s+'));
    var first = '';
    for (final a in argv) {
      final t = a.trim();
      if (t.isEmpty) continue;
      if (RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*=').hasMatch(t)) continue;
      first = t.toLowerCase();
      break;
    }
    if (_egressNetworkFirst.contains(first)) {
      _collectNetworkCommandHosts(first, argv, found);
    }
  }
  return found.toList();
}

/// URL scheme → 默认端口（URL 未写显式端口时推断，供 deny/allow 条目
/// 端口匹配）。
const _egressSchemePorts = <String, int>{
  'http': 80,
  'https': 443,
  'ftp': 21,
  'ftps': 990,
  'ssh': 22,
  'git': 9418,
  'rsync': 873,
  'ws': 80,
  'wss': 443,
};

/// 首词命中的网络外联命令集合（分段解析位置参数用）。
const _egressNetworkFirst = <String>{
  'curl', 'wget', 'nc', 'netcat', 'telnet', 'ssh', 'scp', 'sftp', 'ftp',
  'ping', 'ping6', 'dig', 'nslookup', 'host', 'rsync', 'git',
};

const _egressCurlValueFlags = <String>{
  '-o', '--output', '-D', '--dump-header', '--cookie', '--cookie-jar',
  '-A', '--user-agent', '-e', '--referer', '-u', '--user', '-H', '--header',
  '-d', '--data', '--data-raw', '--data-binary', '--data-urlencode',
  '-F', '--form', '--form-string', '-C', '--continue-at', '-m', '--max-time',
  '--connect-timeout', '--retry', '--proxy', '-x', '--proxy-user', '-U',
  '--cacert', '--capath', '--cert', '-E', '--key', '--pass', '-K', '--config',
  '-b', '--connect-to', '--resolve',
};

const _egressWgetValueFlags = <String>{
  '-O', '--output-document', '-o', '--output-file', '-a', '--append-output',
  '-U', '--user-agent', '--user', '--password', '-P', '--directory-prefix',
  '--header', '--referer', '-e', '--proxy', '-T', '--timeout', '-t', '--tries',
  '-w', '--wait', '--limit-rate', '--load-cookies', '--save-cookies',
};

const _egressSshValueFlags = <String>{
  '-p', '-i', '-F', '-b', '-w', '-c', '-l', '-L', '-R', '-D', '-o',
};

const _egressNcValueFlags = <String>{'-w', '-q', '-G', '-s', '-p', '-e'};

const _egressPingValueFlags = <String>{'-c', '-w', '-W', '-i', '-t', '-I', '-s', '-m'};

const _egressDigValueFlags = <String>{'-p', '-b', '-k', '-y', '-m'};

const _egressRsyncValueFlags = <String>{'-e', '--rsh', '--port', '--password-file'};

/// host 令牌可信判定：localhost、IPv4、含点域名（防 `-X POST`/`MX` 等
/// 误报）；IPv6 只认 `[..]` 包裹形态（剥括号后的十六进制冒号串）。
bool _egressHostPlausible(String host) {
  if (host.isEmpty || host.length > 253) return false;
  if (host == 'localhost') return true;
  if (RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host)) return true;
  if (host.contains(':')) return RegExp(r'^[0-9a-f:]+$').hasMatch(host);
  return RegExp(
    r'^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$',
  ).hasMatch(host);
}

/// 令牌 → 网络目标（host:port 拆解）；含 =/$/`/通配/路径展开痕迹或
/// `host:path`（尾段非端口）的令牌不视为网络目标。
EgressHostRef? _egressHostFromToken(String raw) {
  var v = raw.trim().toLowerCase();
  if (v.isEmpty || v.length > 253) return null;
  if (v.contains('=') ||
      v.contains(r'$') ||
      v.contains('`') ||
      v.contains('*') ||
      v.contains('?')) {
    return null;
  }
  if (v.contains('://')) return null; // 强模式已覆盖
  final at = v.lastIndexOf('@');
  if (at >= 0) v = v.substring(at + 1);
  int? port;
  final colon = v.indexOf(':');
  if (colon >= 0) {
    final p = int.tryParse(v.substring(colon + 1));
    if (p == null || p < 1 || p > 65535) return null;
    port = p;
    v = v.substring(0, colon);
  }
  if (!_egressHostPlausible(v)) return null;
  return EgressHostRef(v, port);
}

void _collectNetworkCommandHosts(
  String first,
  List<String> argv,
  Set<EgressHostRef> found,
) {
  switch (first) {
    case 'curl':
    case 'wget':
      final valueFlags = first == 'curl'
          ? _egressCurlValueFlags
          : _egressWgetValueFlags;
      for (var i = 1; i < argv.length; i++) {
        final a = argv[i];
        if (a.startsWith('-') && a.length > 1) {
          // --resolve/--connect-to 值形态 host:port:addr——首段为网络目标。
          if (valueFlags.contains(a)) {
            if (a == '--resolve' || a == '--connect-to') {
              if (i + 1 < argv.length) {
                final ref = _egressHostFromToken(argv[i + 1].split(':').first);
                if (ref != null) found.add(ref);
              }
            }
            i++;
          }
          continue;
        }
        // 位置参数：scheme URL 已由强模式覆盖；此处兜底无 scheme 目标。
        if (!a.contains('://')) {
          final hostPart = a.contains('/') ? a.substring(0, a.indexOf('/')) : a;
          final ref = _egressHostFromToken(hostPart);
          if (ref != null) found.add(ref);
        }
      }
    case 'nc':
    case 'netcat':
    case 'telnet':
    case 'ftp':
      final positions = <EgressHostRef>[];
      for (var i = 1; i < argv.length; i++) {
        final a = argv[i];
        if (a.startsWith('-') && a.length > 1) {
          if (_egressNcValueFlags.contains(a)) i++;
          continue;
        }
        final p = int.tryParse(a);
        if (p != null && p >= 1 && p <= 65535) {
          // 全数字端口回填前一个 host（nc host 443）；已知端口的 host
          // 不再补无端口变体（allow 条目按端口严格命中）。
          if (positions.isNotEmpty && positions.last.port == null) {
            positions[positions.length - 1] = EgressHostRef(
              positions.last.host,
              p,
            );
          }
          continue;
        }
        final ref = _egressHostFromToken(a);
        if (ref != null) positions.add(ref);
      }
      found.addAll(positions);
    case 'ssh':
      for (var i = 1; i < argv.length; i++) {
        final a = argv[i];
        if (a.startsWith('-') && a.length > 1) {
          if (_egressSshValueFlags.contains(a)) i++;
          continue;
        }
        final at = a.lastIndexOf('@');
        final ref = _egressHostFromToken(at >= 0 ? a.substring(at + 1) : a);
        if (ref != null) found.add(ref);
      }
    case 'scp':
    case 'sftp':
    case 'rsync':
      // 远端规格必含 ':'（本地路径不含冒号）；user@host:path 强模式已覆盖
      // 带点主机，此处兜底 host:path 与 host::module。
      for (var i = 1; i < argv.length; i++) {
        final a = argv[i];
        if (a.startsWith('-') && a.length > 1) {
          if (_egressRsyncValueFlags.contains(a)) i++;
          continue;
        }
        final colon = a.indexOf(':');
        if (colon <= 0) continue;
        final ref = _egressHostFromToken(a.substring(0, colon));
        if (ref != null) found.add(EgressHostRef(ref.host, null));
      }
    case 'ping':
    case 'ping6':
      for (var i = 1; i < argv.length; i++) {
        final a = argv[i];
        if (a.startsWith('-') && a.length > 1) {
          if (_egressPingValueFlags.contains(a)) i++;
          continue;
        }
        final ref = _egressHostFromToken(a);
        if (ref != null) found.add(ref);
      }
    case 'dig':
    case 'nslookup':
    case 'host':
      for (var i = 1; i < argv.length; i++) {
        final a = argv[i];
        if (a.startsWith('-') && a.length > 1) {
          if (_egressDigValueFlags.contains(a)) i++;
          continue;
        }
        // dig @server → DNS 服务器本身是网络目标。
        final ref = _egressHostFromToken(
          a.startsWith('@') ? a.substring(1) : a,
        );
        if (ref != null) found.add(ref);
      }
    case 'git':
      // 强模式已覆盖 scheme:// 与 user@host:path；此处兜底 host.tld:path
      // 形态（`git clone github.com:user/repo.git`）。旗标跳过（-c k=v 的
      // 值含 '='，_egressHostFromToken 拒收）。
      for (var i = 1; i < argv.length; i++) {
        final a = argv[i];
        if (a.startsWith('-')) continue;
        final colon = a.indexOf(':');
        if (colon <= 0) continue;
        final ref = _egressHostFromToken(a.substring(0, colon));
        if (ref != null) found.add(EgressHostRef(ref.host, null));
      }
  }
}
