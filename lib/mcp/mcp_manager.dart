import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../diagnostics/app_logger.dart';
import '../settings/secret_vault.dart';
import '../settings/settings_store.dart';
import 'mcp_client.dart';
import 'mcp_config.dart';
import 'mcp_oauth.dart';
import 'mcp_managed_policy.dart';

part 'mcp_manager_load.dart';
part 'mcp_manager_servers.dart';

part 'mcp_manager_queries.dart';

/// 全局 MCP 管理：配置落盘、连接生命周期、工具聚合。
class McpManager extends ChangeNotifier {
  McpManager._();

  static final McpManager instance = McpManager._();

  final List<McpServerConfig> _servers = [];
  final Map<String, McpSession> _sessions = {};
  final Map<String, String> _status = {}; // id -> connected/error/idle/connecting
  final Map<String, String> _lastFailure = {};
  bool _loaded = false;

  /// E6：无 id 服务器导入时的批内自增序号——同一批连续导入时
  /// DateTime.now().microsecondsSinceEpoch 可能同值（Windows 时钟粒度粗），
  /// 同 id 会在 _servers 中产生重复条目互相覆盖；拼序号保证批内唯一。
  int _importSeq = 0;

  /// G-R2-14：托管策略（工作区 .my_ide/mcp-managed.json）——deny 优先
  /// 且用户不可覆盖；未设置/未托管时为 null，行为零变化。
  McpManagedPolicy? _managedPolicy;
  String? _managedRoot;
  bool _managedLoaded = false;
  Future<void>? _managedReload;

  // ── F6：server→client 能力配置 ───────────────────────────────────────
  /// forward 档的模型转发回调（main 装配"当前会话模型"的有界补全桥；
  /// 设置开关关时连接派生 deny 档，不触达本回调）。
  Future<Map<String, dynamic>?> Function(Map<String, dynamic> params)?
      samplingForwardHandler;
  /// elicitation 审批门（main 装配 ApprovalGate 串行队列 + 单输入框）；
  /// approved=true 时 text 携带用户输入（回填 schema 唯一 string 属性）；
  /// null=未装配时 elicitation 请求一律回 cancel（默认拒绝）。
  Future<({bool approved, String text})> Function(McpElicitationRequest request)?
      elicitationApprover;

  /// F6：会话级 elicitation 处理——审批门（装配时）→ accept（用户输入回填
  /// 唯一 string 属性，缺省回退 schema 默认值，文本 4KB 有界）/cancel。
  Future<McpElicitationResult?> _handleElicitation(
    McpElicitationRequest request,
  ) async {
    final approver = elicitationApprover;
    if (approver == null) return McpElicitationResult.cancel;
    final r = await approver(request);
    if (!r.approved) return McpElicitationResult.cancel;
    return McpElicitationResult.acceptWithUserText(
          request.requestedSchema,
          r.text,
        ) ??
        McpElicitationResult.cancel;
  }

  // ── F3：远程服务器 OAuth 2.1 + PKCE ──────────────────────────────────
  /// OAuth 客户端缓存（per server）：token 存 SecretVault，重连复用免重授权。
  final Map<String, McpOAuthClient> _oauthClients = {};

  McpOAuthClient _oauthClientFor(McpServerConfig cfg) {
    return _oauthClients.putIfAbsent(cfg.id, () {
      Uri? manualAuth;
      Uri? manualToken;
      final authRaw = cfg.oauthAuthorizationEndpoint.trim();
      final tokenRaw = cfg.oauthTokenEndpoint.trim();
      if (authRaw.isNotEmpty) manualAuth = Uri.tryParse(authRaw);
      if (tokenRaw.isNotEmpty) manualToken = Uri.tryParse(tokenRaw);
      return McpOAuthClient(
        serverId: cfg.id,
        serverUrl: Uri.parse(cfg.url.trim()),
        manualAuthorizationEndpoint: manualAuth,
        manualTokenEndpoint: manualToken,
        clientId: cfg.oauthClientId.trim().isEmpty ? null : cfg.oauthClientId.trim(),
        scopes: List<String>.from(cfg.oauthScopes),
        onLog: (message) {
          // OAuth 事件摘要进会话日志面板（mcp_oauth 已脱敏，_appendLog 再过
          // redactSecrets 双保险）。
          try {
            _sessions[cfg.id]?.appendOAuthLog(message);
          } catch (_) {}
        },
      );
    });
  }

  /// E6：配置变更时失效 OAuth 客户端缓存——_oauthClientFor 按 server id
  /// putIfAbsent，importRaw/upsert 替换配置（端点/clientId/scope 可能变）后
  /// 旧客户端复用旧发现/token 状态；remove 后同 id 重装同理。
  void _invalidateOAuthClient(String serverId) =>
      _oauthClients.remove(serverId);

  /// 分域 part 桥接：extension 内不可直接调用受 @protected 的 notifyListeners。
  void notifyMcpChanged() => notifyListeners();

  /// 工作区根接入：项目打开/切换（ide_shell）与设置面板打开时注入，
  /// 触发策略重载并广播（面板启用开关态随策略刷新）。
  String? get managedWorkspaceRoot => _managedRoot;
  set managedWorkspaceRoot(String? root) {
    final next = (root == null || root.trim().isEmpty) ? null : root.trim();
    if (next == _managedRoot && _managedLoaded) return;
    _managedRoot = next;
    _managedLoaded = false;
    _managedPolicy = null;
    _managedReload = _reloadManagedPolicy();
  }

  Future<void> _reloadManagedPolicy() async {
    // 规则1自检修复：进入时快照 root，await 后校验——快速连续切工作区时
    // 旧 reload 晚于新 reload 完成，会把陈旧 _managedPolicy 回写覆盖新策略
    // （陈旧 root 的旧数据回灌）。
    final rootSnapshot = _managedRoot;
    final policy = await McpManagedPolicy.loadFor(rootSnapshot);
    if (!identical(rootSnapshot, _managedRoot)) return;
    _managedPolicy = policy;
    _managedLoaded = true;
    // D56：策略变更后复查在途连接——策略加载完成前已建连的 denied
    // server 此前一直存活（"deny 优先"只拦新连接）。对新命中的按
    // disconnect 断开并持久化禁用态。
    // E1：无托管策略文件（最常见场景）时 loadFor 返回 null，此前 policy!
    // 一旦有活跃 session 即抛 TypeError：D56 复查中断、后续 session 漏检、
    // notifyListeners 不执行、setter 抛错冒泡到 ensureLoaded 启动路径成
    // unhandled error。null=未托管=全部放行，无需复查在途连接。
    for (final entry in _sessions.entries.toList()) {
      final denial = policy?.rejectionFor(entry.value.config.name);
      if (denial == null) continue;
      final sid = entry.key;
      unawaited(() async {
        try {
          await disconnect(sid);
        } catch (_) {}
        final idx = _servers.indexWhere((e) => e.id == sid);
        if (idx >= 0) {
          _servers[idx].enabled = false;
          _status[sid] = 'error: $denial';
          _lastFailure[sid] = denial;
          await _persist();
          notifyListeners();
        }
      }());
    }
    notifyListeners();
  }

  /// G-R2-14：托管拒绝判定（连接前校验/开关双闸共用口径）。
  /// 未托管返回 null 放行；denied 命中或 allowManagedOnly 清单外返回原因。
  String? managedRejectionFor(String serverName) =>
      _managedPolicy?.rejectionFor(serverName);

  McpManagedPolicy? get managedPolicyForTest => _managedPolicy;

  /// D14 测试可见：连接代际（remove 后不得删键，只递增）。
  @visibleForTesting
  int? connectGenForTest(String id) => _connectGen[id];

  /// C11 测试可见：接力标记与登记时刻（remove 清理断言用）。
  @visibleForTesting
  bool connectRelayedForTest(String id) => _connectRelay[id] == true;
  @visibleForTesting
  DateTime? connectRelayAtForTest(String id) => _connectRelayAt[id];

  /// 测试钩子：等待策略重载完成（setter 为 fire-and-forget）。
  @visibleForTesting
  Future<void> managedPolicyLoadedForTest() async {
    await _managedReload;
  }

  List<McpServerConfig> get servers => List.unmodifiable(_servers);

  String statusOf(String id) => _status[id] ?? 'idle';

  String? lastFailureOf(String id) => _lastFailure[id];

  McpSession? sessionOf(String id) => _sessions[id];

  /// R7：聚合已连接服务器的 resources（serverId -> 列表）。

  Future<void> ensureLoaded({bool forceDisabled = false}) async {
    if (_loaded) return;
    // R5-D1：loadFuture合并并发+失败可重试——此前_inner首行即_loaded=true，
    // 第二并发因_loaded直接返回读半初始化_servers。现收尾置位，失败清future。
    final existing = _loadFuture;
    if (existing != null) return existing;
    // F3：forceDisabled 供恢复注入显式通道（reloadFromStore 透传）——
    // 快照比对识别不了"恢复内容与现盘相同"，显式通道强制全部禁用。
    final f = _ensureLoadedInner(forceDisabled: forceDisabled).then((_) {
      _loaded = true;
    }).catchError((Object e) {
      _loadFuture = null;
      throw e;
    });
    _loadFuture = f;
    return f;
  }

  Future<void>? _loadFuture;

  Future<void> _persistRuntimeState() async {
    // R1-T1同口径：单测未初始化时不落盘，只保内存态。
    if (SettingsStore.maybeInstance == null) return;
    await SettingsStore.instance.setString(
      'mcpRuntimeState',
      jsonEncode({
        'failures': _lastFailure,
        'updatedAt': DateTime.now().toIso8601String(),
      }),
    );
  }

  /// D3：持久化单飞队列（仿 SettingsStore._serializedWrite）——_persist
  /// 三次 setString（哨兵→数据→快照）非原子，此前并发 _persist 交错执行
  /// 会落盘 snapshot≠raw 的中间态，下次启动全部 server 被误判"恢复注入"
  /// 强制禁用。现同一时刻仅一个写体运行，后到写排队等前序完成。
  Future<void>? _pendingPersist;

  Future<T> _serializedPersist<T>(Future<T> Function() action) {
    final prev = _pendingPersist;
    final Future<void> waited = prev == null
        ? Future<void>.value()
        // 前序写失败不阻断后续写。
        : prev.then<void>((_) {}, onError: (Object _) {});
    final next = waited.then((_) => action());
    _pendingPersist = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<void> _persist() => _serializedPersist(_persistLocked);

  Future<void> _persistLocked() async {
    // R1-T1：单测/未初始化时SettingsStore.instance抛Null check，
    // 此前upsert/remove直调_persist即崩。守卫后仅改内存+通知，
    // 不落盘（调用方ensureLoaded后正常路径仍落盘）。
    if (SettingsStore.maybeInstance == null) {
      return;
    }
    // 异步迁移路径：内存里可能暂存 v4 原串（同步解码保留），
    // _encodeSecrets 前先异步解密还原明文再重加密，避免双重加密。
    // R7-M1：单条捕全异常——此前只捕SecretVaultException，损坏明文utf8等
    // 异常逃逸致upsert/remove整链崩。现捕全异常保留原串。
    final decodedServers = <McpServerConfig>[];
    for (final server in _servers) {
      final json = server.toJson();
      for (final key in ['env', 'headers']) {
        final v = json[key];
        if (v is Map) {
          final restored = <String, String>{};
          for (final entry in v.entries) {
            try {
              restored['${entry.key}'] =
                  await SecretVault.decrypt('${entry.value}');
            } catch (_) {
              restored['${entry.key}'] = '${entry.value}';
            }
          }
          json[key] = restored;
        }
      }
      decodedServers.add(McpServerConfig.fromJson(json));
    }
    final encoded = <Map<String, dynamic>>[];
    for (final server in decodedServers) {
      encoded.add(await _encodeSecrets(server.toJson()));
    }
    final encodedJson = jsonEncode(encoded);
    // 轮次1：先写哨兵再写数据——两次 setString 非原子，中间崩溃即
    // snapshot≠raw，下次启动全部服务器被误判"恢复注入"强制禁用。
    // '__writing__' 哨兵标记上次为自身持久化中断，加载侧按正常加载
    // 处理并回写快照消除哨兵；外部直写（webdav 恢复）不带哨兵仍被识别。
    // R-PERSIST-WIN：顺序为"哨兵 → 数据 → 快照"——旧顺序是
    // 哨兵 → 快照 → 数据，在"快照已写、数据未写"窗口崩溃时
    // snapshot≠raw 被误判为外部恢复注入、全部 server 强制禁用。
    // 新顺序下该窗口的 snapshot 仍是 '__writing__' 哨兵，加载侧据此
    // 判 selfPersistInterrupted=按正常加载并回写快照消除哨兵。
    await SettingsStore.instance.setString('mcpServersSnapshot', '__writing__');
    await SettingsStore.instance.setString('mcpServers', encodedJson);
    await SettingsStore.instance.setString('mcpServersSnapshot', encodedJson);
  }

  /// MCP env/headers 可能含密钥：落盘加密 enc:，读取解密，兼容旧明文。
  /// R6-D1：已是 enc: 串原样保留——此前无条件 encrypt，解码失败保留的
  /// 原 enc: 串被套一层 enc: 永久损坏（双重加密后谁也解不开）。
  /// 测试可见：单层 enc: 语义回归用。
  static Future<Map<String, dynamic>> encodeSecretsForTest(
    Map<String, dynamic> m,
  ) =>
      _encodeSecrets(m);

  static Future<Map<String, dynamic>> _encodeSecrets(
    Map<String, dynamic> m,
  ) async {
    final out = Map<String, dynamic>.from(m);
    for (final key in ['env', 'headers']) {
      final v = out[key];
      if (v is Map) {
        final encoded = <String, String>{};
        for (final entry in v.entries) {
          final raw = '${entry.value}';
          if (raw.startsWith(SecretVault.prefix)) {
            encoded['${entry.key}'] = raw;
          } else {
            encoded['${entry.key}'] =
                await SecretVault.encrypt(raw);
          }
        }
        out[key] = encoded;
      }
    }
    return out;
  }

  static Map<String, dynamic> _decodeSecrets(Map<String, dynamic> m) {
    final out = Map<String, dynamic>.from(m);
    for (final key in ['env', 'headers']) {
      final v = out[key];
      if (v is Map) {
        // 同步启动路径：v4 密文抛错转异步迁移，不静默丢密钥；
        // 调用方 ensureLoaded 后台触发 migrateMcpSecretsToDeviceKey。
        final decoded = <String, String>{};
        v.forEach((k, val) {
          try {
            decoded['$k'] = SecretVault.decryptSync('$val');
          } on SecretVaultException {
            decoded['$k'] = '$val';
            _needsAsyncSecretMigration = true;
          }
        });
        out[key] = decoded;
      }
    }
    return out;
  }

  static bool _needsAsyncSecretMigration = false;

  /// 后台迁移 MCP 密钥到当前钥匙串主密钥：ensureLoaded 置位后调用，
  /// 同步路径遇到 v4 密文保留原串，异步重加密后 persist。
  Future<void> migrateMcpSecretsToDeviceKey() async {
    if (!_needsAsyncSecretMigration) return;
    _needsAsyncSecretMigration = false;
    try {
      await _persist();
    } catch (_) {
      _needsAsyncSecretMigration = true;
    }
  }

  static bool _isSystemPrefix(String normalized) {
    const blocked = {
      '/',
      '/tmp',
      '/var',
      '/private',
      '/opt',
      '/Users',
      '/home',
      '/usr',
      '/bin',
      '/sbin',
      '/etc',
      '/System',
      '/Library',
    };
    if (blocked.contains(normalized)) return true;
    for (final prefix in ['/tmp/', '/var/', '/private/', '/opt/']) {
      if (normalized.startsWith(prefix)) return true;
    }
    return false;
  }

  /// stdio 毒配置判定（测试可见）：command 白名单 + shell 元字符/换行/穿越、
  /// 超长、cwd 绝对逃逸即不安全。注意备份恢复门禁并非同口径：webdav 侧
  /// _safeRestoreMcp 只拦元字符/超长/cwd 逃逸，无本处 command 白名单；
  /// 恢复回来的 server 由加载侧快照比对强制 enabled=false 兜底
  /// （见 _ensureLoadedInner），用户逐个启用即明示同意。
  /// 来源 OpenClaw policy-is-code（deny 结构化非 prompt 约束）。
  /// R15R5：command 白名单纵深（LiteLLM CVE-2026-30623 口径，经CSA
  /// https://labs.cloudsecurityalliance.org/wp-content/uploads/2026/04/CSA_research_note_mcp-sdk-rce-by-design_20260422-csa-styled-1.pdf ）：
  /// 毒配置拒的是 shell 元字符，但 `rm`/`curl|sh` 这类裸命令无元字符
  /// 仍直达 Process.spawn。仅放行已知 MCP 启动器，其余即使无元字符
  /// 同样判不安全走禁用+用户明示启用。
  static const allowedStdioCommands = {
    'npx',
    'uvx',
    'uv',
    // S4-9：pip/pip3/npm（npm exec）同为已知包管理器启动器——纳入白名单
    // 后由下方位置参数包名审计承接（裸包名/scoped 未钉版本仍判不安全）。
    'pip',
    'pip3',
    'npm',
    'python',
    'python3',
    'node',
    'deno',
    'docker',
    'podman',
  };

  static bool isAllowedStdioCommandForTest(String command) =>
      allowedStdioCommands.contains(command.trim().toLowerCase());

  /// S4-9：包管理器启动器（npx/uvx/uv/pip/pip3/npm，npm exec 同属 npm）。
  /// 其位置参数一律按包名审计；node/python/docker 等位置参数是脚本路径/
  /// 容器参数，不做包名审计。
  static const _packageLauncherCommands = {
    'npx',
    'uvx',
    'uv',
    'pip',
    'pip3',
    'npm',
  };

  /// S4-9：已知带值 flag——其值（路径/仓库地址/包说明）不当包名审计，
  /// flag 与其值一并跳过。`--flag=value` 内联形态只跳过自身。
  static const _launcherValueFlags = {
    // npm/npx
    '-p', '--package', '-c', '--call', '--registry', '--cache',
    '--userconfig', '--workspace',
    // uv/uvx
    '--from', '--with', '--python', '--index-url', '--find-links',
    // pip
    '-r', '--requirement', '-t', '--target', '--prefix', '-i',
    '--extra-index-url', '--src',
  };

  /// S4-9：pip/npm 的子命令（install/exec/i）不是包名，不参与审计。
  static const _launcherSubcommands = {'install', 'exec', 'i'};

  /// D4：解释器/窗口器类白名单命令（node/python/python3/deno 与
  /// docker/podman）——此前命令白名单放行后 args 完全不看，`node
  /// /etc/evil.js`、`docker run 未钉镜像` 无元字符即直达 spawn（CSA
  /// MCP RCE 研究同款向量，白名单形同虚设）。两组的位置参数按组深审。
  static const _interpreterCommands = {'node', 'python', 'python3', 'deno'};
  static const _containerCommands = {'docker', 'podman'};

  /// D4：解释器 `-m/-e/-c/--eval/--module` 的后继值是模块名/内联代码，
  /// 不按脚本路径审计（即任务口径的"或 -m/-e 形态"）。
  static const _interpreterCodeFlags = {
    '-m',
    '--module',
    '-e',
    '--eval',
    '-c',
    '--print',
  };

  /// D4：deno 子命令（run/test/eval…）本身是动作词，不是脚本路径；
  /// 其后首个位置参数才是脚本路径。
  static const _denoSubcommands = {
    'run',
    'test',
    'eval',
    'repl',
    'check',
    'cache',
    'bundle',
    'compile',
    'bench',
    'doc',
    'fmt',
    'lint',
    'task',
    'info',
    'serve',
  };

  /// D4：docker/podman 已知带值 flag（其值可能是映射名/环境赋值，不当
  /// 镜像名）；`--flag=value` 内联形态自带值，只跳自身。
  static const _containerValueFlags = {
    '-v', '--volume', '--mount',
    '-e', '--env', '--env-file',
    '-p', '--publish', '--expose',
    '--name', '--network', '--network-alias',
    '-w', '--workdir', '-u', '--user',
    '--entrypoint', '-m', '--memory', '--memory-reservation',
    '-l', '--label', '--add-host', '-h', '--hostname',
    '--gpus', '--cpus', '--cpuset-cpus', '--device', '--pid',
    '--userns', '--security-opt', '--cap-add', '--cap-drop',
    '--dns', '--dns-search', '--log-driver', '--log-opt',
    '--storage-opt', '--ulimit', '--group-add', '--ip', '--ip6',
  };

  /// D4：docker/podman 子命令（run/exec/compose…）不是镜像名。
  static const _containerSubcommands = {
    'run',
    'create',
    'start',
    'stop',
    'exec',
    'rm',
    'ps',
    'images',
    'build',
    'pull',
    'push',
    'logs',
    'compose',
    'cp',
    'inspect',
    'kill',
    'restart',
    'volume',
    'network',
    'system',
  };

  static bool isSafeStdioConfig(McpServerConfig cfg, {String? workspaceRoot}) {
    final command = cfg.command.trim();
    if (command.isEmpty) return true;
    if (!isAllowedStdioCommandForTest(command)) return false;
    if (command.length > 4096 ||
        command.contains(RegExp('[\\s;&|<>`\$()\n\r]')) ||
        command.contains('..')) {
      return false;
    }
    // D4：解释器/容器命令的位置参数深审（脚本路径限工作区内 / 镜像
    // 名必须钉版本）。深审失败即判不安全：调用方强制禁用+用户显式启用。
    if (stdioPositionalArgDenial(cfg, workspaceRoot: workspaceRoot) != null) {
      return false;
    }
    // R2-M1：args同审——此前只审command不审args，
    // npx -y evil-pkg无元字符即放行，供应链包即RCE。
    // S4-9：包管理器启动器（npx/uvx/uv/pip/pip3/npm）全部位置参数按
    // 包名审计：位置参数必须是钉版本包名（npm `pkg@ver`、scoped
    // `@scope/pkg@ver`，pip `pkg==ver`），scoped 未钉版本的 `@scope/name`
    // 同样不放行。跳过已知带值 flag 及其值与 install/exec 子命令。
    if (_packageLauncherCommands.contains(command.toLowerCase())) {
      var subcommandSeen = false;
      var skipValue = false;
      for (final a in cfg.args) {
        if (a.length > 512) return false;
        if (a.contains(RegExp('[;&|<>`\$()\n\r]'))) return false;
        final t = a.trim();
        if (skipValue) {
          skipValue = false;
          continue;
        }
        if (t.startsWith('-')) {
          if (t.contains('=')) {
            // C7：--flag=value 的 value 按同一口径审计——此前直接跳过，
            // uvx --from=<未钉版包> 可绕过包名钉版审计。value 含路径/URL
            // 形态无法确认是包名 → 从严拒（回落到整体拒绝走人工确认）。
            final value = t.substring(t.indexOf('=') + 1).trim();
            if (value.isNotEmpty &&
                !RegExp(r'(@[0-9][^@\s]*|==[0-9][^=\s]*)$').hasMatch(value)) {
              return false;
            }
            continue;
          }
          if (_launcherValueFlags.contains(t)) skipValue = true;
          continue;
        }
        if (!subcommandSeen && _launcherSubcommands.contains(t)) {
          continue; // pip/npm 子命令，不消费审计资格
        }
        subcommandSeen = true;
        // 位置参数 = 包名：必须钉版本（@ver / ==ver），scoped 未钉不放行。
        final pinned = RegExp(r'(@[0-9][^@\s]*|==[0-9][^=\s]*)$').hasMatch(t);
        if (!pinned) return false;
      }
    }
    // R2-M1：env白名单——NODE_OPTIONS=--require evil同理RCE。
    const blockedEnvKeys = {
      'NODE_OPTIONS',
      'LD_PRELOAD',
      'DYLD_INSERT_LIBRARIES',
      'PYTHONPATH',
    };
    for (final k in cfg.env.keys) {
      if (blockedEnvKeys.contains(k.trim().toUpperCase())) return false;
    }
    final cwd = (cfg.cwd ?? '').trim();
    if (cwd.isNotEmpty &&
        (cwd.contains('..') ||
            cwd.startsWith('/') ||
            (cwd.length > 2 && cwd[1] == ':'))) {
      return false;
    }
    return true;
  }

  /// D4：解释器/容器命令位置参数深审的纯判定入口——返回 null 表示放行，
  /// 返回原因字符串表示拒绝（供 isSafeStdioConfig 与 UI 展示复用）。
  /// [workspaceRoot] 为 null 时按"相对路径不逃逸"从宽判定（未知工作区
  /// 不得假设全区可跑，绝对/家目录/URL scheme 一律拒）。
  static String? stdioPositionalArgDenial(
    McpServerConfig cfg, {
    String? workspaceRoot,
  }) {
    final command = cfg.command.trim().toLowerCase();
    if (_interpreterCommands.contains(command)) {
      return _interpreterArgDenial(
        cfg.args,
        workspaceRoot: workspaceRoot,
        deno: command == 'deno',
      );
    }
    if (_containerCommands.contains(command)) {
      return _containerArgDenial(cfg.args);
    }
    return null;
  }

  /// D4：node/python/python3/deno 位置参数（脚本路径）必须限工作区内或
  /// 不逃逸的相对路径；`-m/-e/-c/--eval/--module` 的后继值是模块名/内联
  /// 代码，不当脚本路径；deno 的子命令（run/test…）不是脚本路径。
  /// flag 值（`-r`/`--require` 等）按同一口径审计——require 即加载执行，
  /// 不能因为是 flag 的值就跳过。
  static String? _interpreterArgDenial(
    List<String> args, {
    required String? workspaceRoot,
    required bool deno,
  }) {
    var skipNextValue = false;
    var subcommandSeen = false;
    for (final a in args) {
      if (a.length > 512) return '脚本参数过长：${clipArg(a)}';
      if (a.contains(RegExp(r'[;&|<>`$()\n\r]'))) {
        return '脚本参数含 shell 元字符：${clipArg(a)}';
      }
      final t = a.trim();
      if (skipNextValue) {
        skipNextValue = false;
        continue; // -m/-e/-c 的值：模块名/内联代码，不按脚本路径审
      }
      if (t.startsWith('-')) {
        if (t.contains('=')) {
          // C7：--flag=value 的 value 按脚本路径同口径审计——此前跳过，
          // node --require=/区外/evil.js 可绕过深审（与 -r 值同口径，
          // 见函数注释）。代码类 flag（-e/--eval）的内联值是代码本身，
          // 走既有代码 flag 语义跳过（skipNextValue 分支）。
          final flagName = t.substring(0, t.indexOf('='));
          if (!_interpreterCodeFlags.contains(flagName)) {
            final value = t.substring(t.indexOf('=') + 1).trim();
            if (value.isNotEmpty &&
                !_isWorkspaceInternalScriptPath(
                  value,
                  workspaceRoot: workspaceRoot,
                )) {
              return '脚本路径越出工作区：${clipArg(value)}';
            }
          }
          continue;
        }
        if (_interpreterCodeFlags.contains(t)) skipNextValue = true;
        continue;
      }
      if (deno && !subcommandSeen && _denoSubcommands.contains(t)) {
        subcommandSeen = true;
        continue; // deno run/test… 子命令不是脚本路径
      }
      if (!_isWorkspaceInternalScriptPath(t, workspaceRoot: workspaceRoot)) {
        return '脚本路径越出工作区：${clipArg(t)}';
      }
    }
    return null;
  }

  /// D4：docker/podman 首个位置参数（子命令之后的镜像名）必须钉版本：
  /// `name:tag`（tag 不得为 latest）或 `name@sha256:…` digest。
  /// 容器内命令参数不做主机执行判定（在容器内执行，不触宿主机）。
  static String? _containerArgDenial(List<String> args) {
    var skipNextValue = false;
    var imageSlotSeen = false;
    for (final a in args) {
      if (a.length > 512) return '容器参数过长：${clipArg(a)}';
      if (a.contains(RegExp(r'[;&|<>`$()\n\r]'))) {
        return '容器参数含 shell 元字符：${clipArg(a)}';
      }
      final t = a.trim();
      if (skipNextValue) {
        skipNextValue = false;
        continue;
      }
      if (t.startsWith('-')) {
        if (t.contains('=')) {
          // C7：docker run --mount=type=bind,source=/,... 的宿主挂载此前
          // 被跳过审计。含 source=/target= 或绝对路径值的粘连参数一律
          // 从严拒绝（宿主挂载面不进自动深审，通过人工确认路径）。
          final lowered = t.toLowerCase();
          if (lowered.contains('source=') ||
              lowered.contains('mount=') ||
              t.contains(':/')) {
            return '容器粘连参数含宿主挂载：${clipArg(t)}';
          }
          continue;
        }
        if (_containerValueFlags.contains(t)) skipNextValue = true;
        continue;
      }
      if (imageSlotSeen) continue; // 镜像后的参数是容器内命令
      imageSlotSeen = true;
      if (_containerSubcommands.contains(t)) {
        imageSlotSeen = false; // run/exec… 子命令，继续找镜像名
        continue;
      }
      if (!_isPinnedContainerImage(t)) {
        return 'docker 镜像未钉版本：${clipArg(t)}';
      }
    }
    return null;
  }

  /// D4：脚本路径是否限工作区内——拒绝对路径/家目录/盘符/URL scheme，
  /// 拒绝 `..` 段穿越；workspaceRoot 已知时 normalize 后必须仍在区内。
  static bool _isWorkspaceInternalScriptPath(
    String raw, {
    required String? workspaceRoot,
  }) {
    if (raw.isEmpty) return false;
    final normalized = raw.replaceAll(r'\', '/');
    if (normalized.startsWith('file:') ||
        RegExp(r'^[a-zA-Z][a-zA-Z0-9+.\-]*:').hasMatch(normalized)) {
      return false;
    }
    if (normalized.startsWith('/') || normalized.startsWith('~')) return false;
    for (final seg in normalized.split('/')) {
      if (seg == '..') return false;
    }
    if (workspaceRoot != null && workspaceRoot.isNotEmpty) {
      final full = p.normalize(p.join(workspaceRoot, normalized));
      if (full != p.normalize(workspaceRoot) &&
          !p.isWithin(workspaceRoot, full)) {
        return false;
      }
    }
    return true;
  }

  /// D4：镜像名是否钉版本——`@sha256:…` digest 或非 latest 的 tag。
  /// 注册表 host 段可含端口（localhost:5000/x），tag 判定只看最后一段。
  static bool _isPinnedContainerImage(String image) {
    if (image.isEmpty) return false;
    if (image.contains('@sha256:')) return true;
    final lastSeg = image.split('/').last;
    final colon = lastSeg.lastIndexOf(':');
    if (colon <= 0 || colon >= lastSeg.length - 1) return false;
    return lastSeg.substring(colon + 1) != 'latest';
  }

  /// D4：审计消息里的参数片段截断（防超长串刷状态栏）。
  static String clipArg(String raw) =>
      raw.length > 60 ? '${raw.substring(0, 60)}…' : raw;

  Future<void> setEnabled(String id, bool enabled) async {
    final idx = _servers.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    // G-R2-14：启用开关闸——托管拒绝的 server 用户不可启用（deny 优先，
    // 用户不可覆盖）；保持禁用并落状态说明，不发起连接。
    if (enabled) {
      final denial = managedRejectionFor(_servers[idx].name);
      if (denial != null) {
        _servers[idx].enabled = false;
        _status[id] = 'error: $denial';
        _lastFailure[id] = denial;
        await _persist();
        notifyListeners();
        return;
      }
    }
    _servers[idx].enabled = enabled;
    await _persist();
    notifyListeners();
    if (enabled) {
      await connect(id);
    } else {
      await disconnect(id);
    }
  }

  Future<List<McpServerConfig>> importRaw(String raw) async {
    final imported = McpConfigImporter.importJson(raw);
    for (final item in imported) {
      // 导入默认禁用：JSON 可来自网页/分享，stdio command 即本地命令执行，
      // 自动 enabled 会在 ensureLoaded/connect 时无审批直跑。用户在设置页
      // 逐个启用（setEnabled→connect）即为明示同意。
      item.enabled = false;
      final existing = _servers.indexWhere(
        (e) => e.name == item.name || e.id == item.id,
      );
      if (existing >= 0) {
        item.id = _servers[existing].id;
        // E4：替换条目同样断开在途 session——防旧进程跑旧命令、
        // 毒配置（enabled=false）不生效；下次调用按新配置重连。
        if (_sessions.containsKey(item.id)) {
          await disconnect(item.id);
        }
        // E6：配置被替换，失效该 server 的 OAuth 客户端缓存。
        _invalidateOAuthClient(item.id);
        _servers[existing] = item;
      } else {
        if (item.id.trim().isEmpty) {
          // E6：时间戳拼批内自增序号——同批同时间戳时序号不同，id 唯一
          // 不互相覆盖。
          item.id =
              '${DateTime.now().microsecondsSinceEpoch}-${_importSeq++}';
        }
        _servers.add(item);
      }
    }
    await _persist();
    notifyListeners();
    // E12：safeTokenCollisions 接线到导入后告警（此前无调用方）。
    _warnTokenCollisions();
    return imported;
  }

  /// E12：safeToken 碰撞告警落日志——`a b` 与原生 `a_b` 会生成同名工具
  /// 前缀，路由歧义需用户改名。
  void _warnTokenCollisions() {
    final collisions = safeTokenCollisions();
    if (collisions.isEmpty) return;
    AppLogger.instance
        .warn('MCP', '检测到 MCP 工具名冲突：${collisions.join('；')}');
  }

  /// 默认脱敏导出：env/headers 打码，防复制分享泄漏密钥。
  /// E12：exportRawWithSecrets（完整导出含密钥）零引用死代码已删，
  /// 防误用泄漏密钥；脱敏导出为唯一导出通道。
  String exportRaw() => McpConfigImporter.exportRedactedJson(_servers);

  final Map<String, Future<void>> _connecting = {};
  // S4-7：connect 命中在途旧 future 的登记——旧 inner 因代际失配弃权时，
  // 命中者（新调用方）拿到的只是旧 future 的完成信号，无人接力则白等且
  // 无连接。命中时置标，弃权点消费后由弃权方代为重连。
  final Map<String, bool> _connectRelay = {};
  // E8：接力标记登记时刻 vs 最近一次用户主动 disconnect 时刻——纯
  // disconnect 推进代际令旧 inner 弃权时消费接力标记会复活刚断开的
  // server（setEnabled(false) 路径有 _connectInner 入口复检挡住，纯
  // disconnect 没有）。弃权点消费时比较两个时刻：disconnect 晚于标记
  // 登记（等待方登记后才发生断开）即尊重断开意图，不复活。
  final Map<String, DateTime> _connectRelayAt = {};
  final Map<String, DateTime> _disconnectIntentAt = {};
  // R3-T2：连续失败计数——坏server三轮退避仍失败即+1，成功清零，
  // >=5自动禁用熔断，不再常驻烧token。
  final Map<String, int> _connectFailCount = {};
  // 重连代际：setEnabled(false)->disconnect 后，旧 _connectInner 退避
  // （1s/2s/4s）期间的成功连接不应复活已禁用的 server。每次 connect 递增，
  // disconnect/setEnabled(false)/remove 使旧代际失效。
  final Map<String, int> _connectGen = {};

  Future<void> connect(String id) {
    // 同 server 并发 connect 合并：此前 disconnect+connect 交错可删掉
    // 对方刚存的新 session，泄漏旧连接。
    final existing = _connecting[id];
    if (existing != null) {
      // S4-7：命中在途旧 future——登记待接力；旧 inner 因代际失配弃权时
      // 由其代为重连，命中方才不是白等一场。
      _connectRelay[id] = true;
      _connectRelayAt[id] = DateTime.now();
      return existing.whenComplete(() {
        if (identical(_connecting[id], existing)) _connecting.remove(id);
      });
    }
    final fut = _connectInner(id);
    _connecting[id] = fut;
    return fut.whenComplete(() {
      if (identical(_connecting[id], fut)) _connecting.remove(id);
    });
  }

  /// S4-7：旧 inner 代际失配弃权时的接力重启。仅当确有调用方命中过本
  /// 在途 future（_connectRelay 置标）才代为重连——纯 disconnect/禁用
  /// 推进的代际尊重断开意图，不复活连接。延迟到事件循环执行：whenComplete
  /// 的 _connecting.remove（微任务）先跑，代启 connect 落到空档新建
  /// inner，不会命中本（已完成）future，防自旋环。
  void _relayConnectIfRequested(String id) {
    final registeredAt = _connectRelayAt.remove(id);
    if (_connectRelay.remove(id) != true) return;
    Future<void>.delayed(Duration.zero, () {
      if (_connecting.containsKey(id)) return;
      // E8：消费接力前复检——删除/禁用不复活；最近一次用户主动 disconnect
      // 晚于接力标记登记（等待方开始等待后才发生断开）即尊重断开意图。
      final idx = _servers.indexWhere((e) => e.id == id);
      if (idx < 0 || !_servers[idx].enabled) return;
      final disconnectedAt = _disconnectIntentAt[id];
      if (disconnectedAt != null &&
          registeredAt != null &&
          disconnectedAt.isAfter(registeredAt)) {
        return;
      }
      // ignore: unawaited_futures
      connect(id);
    });
  }

  Future<void> _connectInner(String id) async {
    final gen = (_connectGen[id] ?? 0) + 1;
    _connectGen[id] = gen;
    final idx = _servers.indexWhere((e) => e.id == id);
    if (idx < 0) {
      // 规则1自检修复：非弃权退出同样清接力标记——残留 true 会被之后某次
      // 无关的代际弃权误消费，触发一次多余 connect。
      _connectRelay.remove(id);
      return;
    }
    final cfg = _servers[idx];
    // 入口复检：禁用中的 server 不再发起连接。
    if (!cfg.enabled) {
      _connectRelay.remove(id);
      return;
    }
    // R3-T2：连续失败熔断——此前坏server每次ensureLoaded/connect都三轮退避，
    // 常驻烧token。现连续失败>=5即自动禁用，需用户手动启用才再试。
    final fails = _connectFailCount[id] ?? 0;
    if (fails >= 5) {
      _connectRelay.remove(id);
      _servers[idx].enabled = false;
      _status[id] = 'error: 连续失败已熔断，需手动启用';
      // 轮次1：熔断一并持久化禁用态——此前仅落 runtime state（failures），
      // mcpServers 里 enabled 仍 true，重启后熔断失效自动重连。
      await _persist();
      await _persistRuntimeState();
      notifyListeners();
      return;
    }
    // 毒配置实时拦截：含 shell 元字符的 stdio 不得直跑，标错并保持禁用。
    // R6-1：同样持久化禁用态——此前仅落runtime state，重启后enabled
    // 仍true自动重连再拒（与连续失败熔断持久化同口径收敛）。
    // D4：解释器/容器命令（node/python/deno/docker）的位置参数按工作区
    // 根深审（脚本路径限区内、镜像名钉版本），拒绝原因一并落状态栏。
    if (cfg.transport == McpTransportType.stdio &&
        !isSafeStdioConfig(cfg, workspaceRoot: _managedRoot)) {
      final denial = stdioPositionalArgDenial(cfg, workspaceRoot: _managedRoot) ??
          '不安全 stdio 命令已拒绝';
      _connectRelay.remove(id);
      _status[id] = 'error: $denial';
      _lastFailure[id] = denial;
      _servers[idx].enabled = false;
      await _persist();
      await _persistRuntimeState();
      notifyListeners();
      return;
    }
    // G-R2-14：托管白名单连接前校验——denied 命中或 allowManagedOnly
    // 清单外拒绝连接，并持久化禁用态（deny 优先，用户重试不可绕过）。
    // D56：连接前先 await 策略重载完成——setter 为 fire-and-forget，
    // 启动/切工作区窗口内被 deny 的 server 曾越过检查成功连接
    // （"deny 优先、用户不可覆盖"被竞态打破）。
    await _managedReload;
    final managedDenial = managedRejectionFor(cfg.name);
    if (managedDenial != null) {
      _connectRelay.remove(id);
      _status[id] = 'error: $managedDenial';
      _lastFailure[id] = managedDenial;
      _servers[idx].enabled = false;
      await _persist();
      await _persistRuntimeState();
      notifyListeners();
      return;
    }
    _status[id] = 'connecting';
    notifyListeners();
    // 指数退避重连：1s / 2s / 4s，最多 3 次，避免单次失败即标 error。
    Object? lastErr;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(
            Duration(seconds: 1 << (attempt - 1)));
      }
      // 退避期间若被禁用/删除/新一轮 connect，旧代际直接放弃，不再复活。
      if (_connectGen[id] != gen) {
        // S4-7：弃权前接力——有调用方命中本 future 在等时代为重连。
        _relayConnectIfRequested(id);
        return;
      }
      final cur = _servers.indexWhere((e) => e.id == id);
      if (cur < 0 || !_servers[cur].enabled) {
        _connectRelay.remove(id);
        return;
      }
      final session = McpSession(_servers[cur].copy());
      // F6 接线：工作区根（roots/list，只读）、sampling 策略与转发回调、
      // elicitation 审批门。
      session.workspaceRoots = [
        if (_managedRoot != null && _managedRoot!.trim().isNotEmpty)
          _managedRoot!.trim(),
      ];
      // F6：sampling 策略按设置开关派生——关（默认）=deny 结构化拒绝；
      // 开=forward（经 main 装配的模型通道有界补全；handler 未装配时协议
      // 侧自动降级 structuredDeny）。设置变更重连后生效。
      session.samplingPolicy =
          (SettingsStore.maybeInstance?.mcpSamplingEnabled ?? false)
              ? McpSamplingPolicy.forward
              : McpSamplingPolicy.deny;
      session.samplingForwardHandler = samplingForwardHandler;
      session.elicitationHandler = _handleElicitation;
      // F3 接线：oauthEnabled 的 HTTP 服务器注入 OAuth 客户端
      //（token 存 SecretVault，重连复用）。
      if (cfg.transport == McpTransportType.http &&
          _servers[cur].oauthEnabled) {
        session.oauthClient = _oauthClientFor(_servers[cur]);
      }
      try {
        // R7-F1：连接包30s超时——此前无timeout，hang住即槽位永占，
        // 后续connect合并到同一hanging future，disconnect中途无法取消。
        await session.connect().timeout(const Duration(seconds: 30));
        if (_connectGen[id] != gen) {
          try {
            await session.disconnect();
          } catch (_) {}
          // S4-7：连接成功但代际失配弃权——有命中方在等时代为重连。
          _relayConnectIfRequested(id);
          return;
        }
        // 旧 session 不在存新之前断：先存新再断旧，避免并发 disconnect
        // 删掉刚存的新 session。
        final old = _sessions[id];
        _sessions[id] = session;
        // 工具变更订阅：server 发 tools/list_changed 时刷新工具表并通知 UI，
        // 否则新工具滞留在 server 侧，prompt 快照永远看不到（此前 onToolsChanged
        // 在 manager 侧无人订阅）。
        session.onToolsChanged = () {
          // ignore: unawaited_futures
          refreshTools(id);
        };
        // D1：进程意外退出回调——session 内部只把自己降级，manager 的
        // _status 此前仍显示 connected（UI 假活、callQualifiedTool 直接
        // 报"未连接"且不自愈）。此处把状态纠错为 error 并广播；旧 session
        // （已被新连接替换）的退出不得覆盖新会话状态。
        session.onClosed = () {
          if (!identical(_sessions[id], session)) return;
          final reason = session.lastError ?? 'MCP 进程已退出';
          _status[id] = 'error: $reason';
          _lastFailure[id] = McpSession.redactSecrets(reason);
          notifyListeners();
        };
        _status[id] = 'connected';
        _lastFailure.remove(id);
        _connectFailCount.remove(id);
        // S4-7：正常连上即清接力标记——防残留标记被后续弃权误消费。
        _connectRelay.remove(id);
        await _persistRuntimeState();
        notifyListeners();
        // 先存新再断旧：disconnect 并发时 remove 的是旧引用，不误删新 session。
        try {
          await old?.disconnect();
        } catch (_) {}
        return;
      } catch (e) {
        lastErr = e;
        await session.disconnect();
      }
    }
    // E2：三轮退避全失败的收尾——旧 inner 挂起（退避/建连）期间新代际
    // connect 可能已写入新会话并把状态置 connected；remove/覆写前必须
    // 复检代际，不符即本 inner 已被取代，不得动新会话与状态（恢复后误删
    // 新会话、connected 被覆盖为 error）。接力标记交由弃权口径消费。
    if (_connectGen[id] != gen) {
      _relayConnectIfRequested(id);
      return;
    }
    _sessions.remove(id);
    // D6：失败摘要脱敏后才进 _status/_lastFailure——_lastFailure 会
    // 经 _persistRuntimeState 落盘 prefs，异常串携带的凭据（如 HTTP
    // 网关回显 Authorization 头）不得原样持久化。
    final errText = McpSession.redactSecrets('$lastErr');
    _status[id] = 'error: $errText';
    _lastFailure[id] = errText;
    // R3-T2同口径：三轮退避仍失败即+1，成功已清零。
    _connectFailCount[id] = (_connectFailCount[id] ?? 0) + 1;
    // 规则1自检修复：失败退出清接力标记（同上，防残留误消费）。
    _connectRelay.remove(id);
    await _persistRuntimeState();
    notifyListeners();
  }

  Future<void> disconnect(String id) async {
    // 代际失效：在途 _connectInner 退避/连接成功后不再写回复活。
    _connectGen[id] = (_connectGen[id] ?? 0) + 1;
    // E8：登记用户主动断开时刻（接力消费复检用；remove 时清理）。
    _disconnectIntentAt[id] = DateTime.now();
    final session = _sessions.remove(id);
    // E6：断开成功即清历史失败摘要（含无 session 路径）——此前仅 remove
    // 路径清理 _lastFailure，disconnect 后残留且已落盘，重装同 id 前 UI
    // 一直显示历史失败（两条路径口径不一）。同步持久化保持盘上一致。
    _lastFailure.remove(id);
    if (session == null) {
      _status[id] = 'idle';
      await _persistRuntimeState();
      return;
    }
    await session.disconnect();
    _status[id] = 'idle';
    await _persistRuntimeState();
    notifyListeners();
  }

  Future<void> reconnect(String id) async {
    await disconnect(id);
    await connect(id);
  }

  /// 工具表刷新：server 发 notifications/tools/list_changed 时调用，
  /// 同步 server 侧新增/删除的工具并通知 UI 刷新 prompt 快照。
  Future<void> refreshTools(String id) async {
    final session = _sessions[id];
    if (session == null || !session.connected) return;
    try {
      await session.refreshTools();
    } catch (_) {
      return;
    }
    notifyListeners();
  }

  /// [sessionId] 可选：H8 归档文件名带会话用；未传时文件名会话段落
  /// unknown 占位（既有调用点不传，行为零变化）。
  Future<McpCallResult> callQualifiedTool(
    String qualifiedName,
    Map<String, dynamic> args, {
    String sessionId = '',
  }) async {
    final split = McpToolDef.splitQualifiedName(qualifiedName);
    if (split == null) {
      return McpCallResult(ok: false, output: 'MCP 工具名格式错误');
    }
    final serverKey = split.serverKey;
    final toolName = split.toolName;
    // D1：路由改走 _resolveServerByQualifiedKey——含空格/中文 server 名
    // 按 safeToken 命中、碰撞按原名精确消歧、仍歧义拒绝并告警。
    final s = _resolveServerByQualifiedKey(serverKey, enabledOnly: true);
    if (s == null) {
      return McpCallResult(ok: false, output: '未找到 MCP 服务器：$serverKey');
    }
    // per-tool 开关：被禁用的工具直接拒绝，不再执行。
    if (s.disabledTools.contains(toolName)) {
      return McpCallResult(
          ok: false, output: 'MCP 工具已禁用：${s.name} / $toolName');
    }
    var session = _sessions[s.id];
    // D1：进程崩溃后惰性"重连一次再调用"——此前 session.connected=false
    // 时直接返回"未连接"，用户/Agent 只能手动重连，一次崩溃即永久断。
    // 仅本次调用自动重连一次（退避链内置），失败按原口径报未连接。
    if (session == null || !session.connected) {
      try {
        await connect(s.id).timeout(const Duration(seconds: 40));
      } catch (_) {}
      session = _sessions[s.id];
      if (session == null || !session.connected) {
        return McpCallResult(ok: false, output: 'MCP 未连接：${s.name}');
      }
    }
    // R7-F2：调用包60s超时——此前直透无timeout，hang住server调用方
    // 永久挂起。超时抛错由Agent只读批熔断承接，不在此吞错。
    // R1-Ex E14：外层 60s 小于内层 config.timeoutSeconds 可配上限 300s——
    // 超时后须主动取消 inner（completeError + 摘 _pending 槽），否则孤儿
    // pending 至多占槽 240s，maxConcurrent=1 时连续调用触发
    // "在途请求过多已熔断"。
    final cancel = McpRpcCancel();
    try {
      final callResult = await session
          .callTool(toolName, args, cancelToken: cancel)
          .timeout(const Duration(seconds: 60));
      // C1（2026-12-22 轮）：删除本层 mcp_outputs 归档——此前超长输出
      // 在此归档到应用支持目录 mcp_outputs/ 并附"全文已保存：<绝对路径>；
      // 用 mcp_output_read 分页续读"注记，但 mcp_output_read 真实执行体
      // （tool_registry_mcp._readMcpArtifactPage）只认工作区
      // .my_ide/artifacts/ 的 basename，注记路径恒解析失败（续读死路）；
      // 且 _execMcpTool 已把同一全文归档到工作区 artifacts 并附可解析
      // 注记——全文双写盘、两条注记互相矛盾，mcp_outputs 成为任何工具
      // 都读不到的孤儿（readMcpOutputPage 全库零生产调用方）。现收敛为
      // 工作区 artifacts 单通道（Cline/Cursor/Claude Code 同口径：全文
      // 落工作区文件+模型拿指针）。archiveTruncatedOutput/readMcpOutputPage
      // 保留为库函数（单测仍锁其行为）。
      return callResult;
    } on TimeoutException {
      cancel.cancel();
      return McpCallResult(ok: false, output: 'MCP 调用超时（60s）：${s.name} / $toolName');
    }
  }

  Future<void> disposeAll() async {
    // R6-A4 并发断开：此前逐个 await，坏 server 3s×N 卡关闭。
    // 并发断、单路 5s 兜底，关闭不卡死。
    final ids = _sessions.keys.toList();
    await Future.wait(ids.map((id) async {
      try {
        await disconnect(id).timeout(const Duration(seconds: 5));
      } catch (_) {}
    }));
  }

  // ── H8：MCP 超长输出分页续读（Cline 4.1.23 口径，任务清单 H8）─────────
  // 客户端（mcp_client）在输出超 64k 截断时随 McpCallResult.fullOutput 携带
  // 全文（8MB 上限）。本域把全文落盘到应用支持目录 mcp_outputs/：
  // 文件名带工具名/会话/毫秒时间戳/随机 nonce，目录只保留最近 50 个；
  // 截断输出尾部附"全文已保存：<路径>（N 字节）"注记，模型用
  // mcp_output_read 工具（offset/limit 分页）按需续读，不再整读撑爆上下文。

  /// H8（测试可见）：归档目录注入点——未设置时用应用支持目录 mcp_outputs/。
  static Directory? mcpOutputsDirOverrideForTest;

  /// H8（测试可见）：归档保留个数（最近 N 个，超出按 mtime 最旧先删）。
  static const int mcpOutputsKeepCount = 50;

  /// H8：单文件字节上限（与客户端全文缓冲 8MB 上限同口径，防御性再校验）。
  static const int mcpOutputsMaxFileBytes = 8 * 1024 * 1024;

  /// H8（测试可见）：分页默认/单页上限（字符），与 64k 截断线同量级。
  static const int mcpOutputPageDefaultChars = 20000;
  static const int mcpOutputPageMaxChars = 65536;

  static final Random _outputsRand = Random.secure();

  static Future<Directory?> _mcpOutputsDir() async {
    final override = mcpOutputsDirOverrideForTest;
    if (override != null) return override;
    try {
      final support = await getApplicationSupportDirectory();
      return Directory(p.join(support.path, 'mcp_outputs'));
    } catch (_) {
      return null;
    }
  }

  /// H8：文件名 token 清洗——只留安全字符并限长，防工具名/会话 id 带
  /// 路径分隔符把归档写出目录。G1：转公开供 tool_registry_mcp 的
  /// artifact 命名复用（qualifiedName 含未转义字符时不再进文件名）。
  static String safeFileToken(String raw) {
    final t = raw.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return t.isEmpty ? 'unknown' : (t.length > 48 ? t.substring(0, 48) : t);
  }

  /// H8：超长输出归档并生成续读注记。[result.fullOutput] 为 null（未超长
  /// 截断）时直接返回 null，不落盘。任何 IO 失败静默降级（返回 null，
  /// 只留 warn），不影响工具调用主流程。
  static Future<({String path, int bytes, String note})?>
  archiveTruncatedOutput({
    required String sessionId,
    required String toolName,
    required McpCallResult result,
  }) async {
    final full = result.fullOutput;
    if (full == null || full.isEmpty) return null;
    final bytes = utf8.encode(full).length;
    if (bytes > mcpOutputsMaxFileBytes) {
      // 与客户端 8MB 缓冲同口径的防御性兜底：异常超限不落盘不注记。
      return null;
    }
    final dir = await _mcpOutputsDir();
    if (dir == null) return null;
    final name = 'mcp-${safeFileToken(toolName)}-'
        'session-${safeFileToken(sessionId)}-'
        '${DateTime.now().millisecondsSinceEpoch}-'
        '${_outputsRand.nextInt(1 << 32).toRadixString(36)}.txt';
    final target = File(p.join(dir.path, name));
    final nonce =
        '${DateTime.now().microsecondsSinceEpoch}-'
        '${_outputsRand.nextInt(1 << 32).toRadixString(36)}';
    final tmp = File('${target.path}.$nonce.tmp');
    try {
      await dir.create(recursive: true);
      await tmp.writeAsString(full, flush: true);
      await tmp.rename(target.path);
    } catch (e) {
      AppLogger.instance.warn('MCP', 'H8 归档超长输出失败：$e');
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      return null;
    }
    // ignore: unawaited_futures
    _pruneMcpOutputs(dir);
    // A2：指引工具名对齐真实可调用的 mcp_output_read——此前注记写
    // "mcp_read_output"，该名全库无 dispatch/schema，模型照注记调用
    // 恒被"未知工具"拒收，超长输出续读死路。
    final note = '\n全文已保存：${target.path}（$bytes 字节）；'
        '用 mcp_output_read 分页续读（offset/limit）。';
    return (path: target.path, bytes: bytes, note: note);
  }

  /// H8：归档目录只保留最近 [mcpOutputsKeepCount] 个文件（mtime 最旧先删）。
  /// 清理失败静默（下次归档再试）。
  static Future<void> _pruneMcpOutputs(Directory dir) async {
    try {
      final files = <File>[];
      await for (final e in dir.list(followLinks: false)) {
        if (e is File) files.add(e);
      }
      if (files.length <= mcpOutputsKeepCount) return;
      final withStat = <(DateTime, File)>[];
      for (final f in files) {
        try {
          withStat.add(((await f.stat()).modified, f));
        } catch (_) {}
      }
      withStat.sort((a, b) => b.$1.compareTo(a.$1)); // 新→旧
      for (final (_, f) in withStat.skip(mcpOutputsKeepCount)) {
        try {
          await f.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// H8：分页读取归档全文（mcp_read_output 工具执行体）。
  /// offset 越界钳制：负值取 0，超出全文取 total（空页收尾）；limit 钳
  /// 1~[mcpOutputPageMaxChars]。返回记录：page 本页文本、total 全文字符数、
  /// nextOffset 下页起点（无下页等于 total）、hasMore 是否还有剩余。
  /// 只读本地归档，不触网络；文件缺失/超上限/读取失败抛 StateError，
  /// 由调用方（工具层）转失败结果。
  static Future<({String page, int total, int nextOffset, bool hasMore})>
  readMcpOutputPage(
    String path, {
    int offset = 0,
    int? limit,
  }) async {
    final f = File(path);
    if (!await f.exists()) {
      throw StateError('归档不存在：$path');
    }
    if (await f.length() > mcpOutputsMaxFileBytes) {
      throw StateError('归档超过 $mcpOutputsMaxFileBytes 字节上限，拒绝整读');
    }
    // B1：length 预检与读取之间文件可被替换/膨胀（TOCTOU）——按字节有界读，
    // 超过上限即拒绝，不再裸 readAsString 无界整读。
    final bytes = <int>[];
    var readBytes = 0;
    var tooBig = false;
    await for (final chunk in f.openRead(0, mcpOutputsMaxFileBytes + 1)) {
      bytes.addAll(chunk);
      readBytes += chunk.length;
      if (readBytes > mcpOutputsMaxFileBytes) {
        tooBig = true;
        break;
      }
    }
    if (tooBig) {
      throw StateError('归档超过 $mcpOutputsMaxFileBytes 字节上限，拒绝整读');
    }
    final full = utf8.decode(bytes);
    final total = full.length;
    var start = offset < 0 ? 0 : offset;
    if (start > total) start = total; // 越界钳制：空页收尾，不抛错
    final cap = limit ?? mcpOutputPageDefaultChars;
    final pageLen = cap < 1
        ? mcpOutputPageDefaultChars
        : (cap > mcpOutputPageMaxChars ? mcpOutputPageMaxChars : cap);
    var end = (start + pageLen > total) ? total : start + pageLen;
    // 不在 UTF-16 代理对中间截断（emoji/扩展区中文），与 mcp_client 同口径。
    if (end > start && end < total) {
      final cu = full.codeUnitAt(end - 1);
      if (cu >= 0xD800 && cu <= 0xDBFF) end--;
    }
    final page = full.substring(start, end);
    return (
      page: page,
      total: total,
      nextOffset: end,
      hasMore: end < total,
    );
  }
}
