import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';

import '../settings/settings_store.dart';
import 'bundled_language_servers.dart';
import 'lsp_client.dart';

/// 语言服务器注册表：官方 server + Zed 式应用目录自动下发。
class LanguageServerSpec {
  const LanguageServerSpec({
    required this.id,
    required this.label,
    required this.languageIds,
    required this.extensions,
    required this.command,
    required this.args,
    required this.installHint,
    this.autoInstall = false,
    this.enabledByDefault = true,
  });

  final String id;
  final String label;
  final List<String> languageIds;
  final List<String> extensions;
  final String command;
  final List<String> args;
  final String installHint;
  final bool autoInstall;
  /// 默认是否启用；java/kotlin/swift 占位默认关闭。
  final bool enabledByDefault;

  /// R10：用户自定义服务器（无自动安装/下载，一律走 PATH 或绝对路径 command）。
  factory LanguageServerSpec.custom(Map<String, dynamic> j) {
    final exts = ((j['extensions'] as List?) ?? [])
        .map((e) => '$e'.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .map((e) => e.startsWith('.') ? e : '.$e')
        .toList();
    final args = ((j['args'] as List?) ?? []).map((e) => '$e').toList();
    final id = '${j['id'] ?? ''}'.trim();
    return LanguageServerSpec(
      id: id,
      label: '${j['label'] ?? id}',
      languageIds: const [],
      extensions: exts,
      command: '${j['command'] ?? ''}'.trim(),
      args: args,
      installHint: '用户自定义（PATH 或绝对路径）',
    );
  }
}

/// R10：内置 + 用户自定义的全部 spec。自定义 id 不得覆盖内置 id。
List<LanguageServerSpec> allLanguageServerSpecs() {
  final customs = SettingsStore.instance.customLanguageServers
      .map((j) {
        try {
          return LanguageServerSpec.custom(j);
        } catch (_) {
          return null;
        }
      })
      .whereType<LanguageServerSpec>()
      .where((s) => !kLanguageServerSpecs.any((k) => k.id == s.id))
      .toList();
  return [...kLanguageServerSpecs, ...customs];
}

const kLanguageServerSpecs = [
  LanguageServerSpec(
    id: 'dart',
    label: 'Dart Analysis Server',
    languageIds: ['dart'],
    extensions: ['.dart'],
    command: 'dart',
    args: ['language-server', '--protocol=lsp'],
    installHint: '随 Dart SDK 自带，无需安装',
  ),
  LanguageServerSpec(
    id: 'gopls',
    label: 'gopls (Go)',
    languageIds: ['go'],
    extensions: ['.go'],
    command: 'gopls',
    args: [],
    installHint: '首次打开 .go 时询问后下载到应用支持目录',
    autoInstall: true,
  ),
  LanguageServerSpec(
    id: 'pyright',
    label: 'Pyright (Python)',
    languageIds: ['python'],
    extensions: ['.py', '.pyi'],
    command: 'pyright-langserver',
    args: ['--stdio'],
    installHint: '首次打开 .py 时询问后下载到应用支持目录',
    autoInstall: true,
  ),
  LanguageServerSpec(
    id: 'rust-analyzer',
    label: 'rust-analyzer (Rust)',
    languageIds: ['rust'],
    extensions: ['.rs'],
    command: 'rust-analyzer',
    args: [],
    installHint: '首次打开 .rs 时询问后下载到应用支持目录',
    autoInstall: true,
  ),
  LanguageServerSpec(
    id: 'clangd',
    label: 'clangd (C/C++)',
    languageIds: ['c', 'cpp'],
    extensions: ['.c', '.h', '.cpp', '.hpp', '.cc'],
    command: 'clangd',
    args: [],
    installHint: '首次打开 C/C++ 时询问后下载到应用支持目录',
    autoInstall: true,
  ),
  LanguageServerSpec(
    id: 'typescript',
    label: 'TypeScript / JavaScript Language Server',
    languageIds: ['typescript', 'javascript'],
    extensions: ['.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs'],
    command: 'typescript-language-server',
    args: ['--stdio'],
    installHint: '首次打开 JS/TS 时询问后下载到应用支持目录（不写 jsconfig）',
    autoInstall: true,
  ),
  // HTML 无独立内置 LS：script 内跳转可复用 TS server
  LanguageServerSpec(
    id: 'html-via-ts',
    label: 'HTML (via TypeScript LS)',
    languageIds: ['html', 'javascript'],
    extensions: ['.html', '.htm'],
    command: 'typescript-language-server',
    args: ['--stdio'],
    installHint: '复用 TypeScript 语言包；首次打开时询问下载',
    autoInstall: true,
  ),
  LanguageServerSpec(
    id: 'jdtls',
    label: 'JDT LS (Java，本地命令)',
    languageIds: ['java'],
    extensions: ['.java'],
    command: 'jdtls',
    args: [],
    installHint: '需本地安装 Eclipse JDT Language Server，暂不支持应用目录自动下发',
    enabledByDefault: false,
  ),
  LanguageServerSpec(
    id: 'kotlin-ls',
    label: 'Kotlin LS（本地命令）',
    languageIds: ['kotlin'],
    extensions: ['.kt', '.kts'],
    command: 'kotlin-language-server',
    args: [],
    installHint: '需本地安装 kotlin-language-server，暂不支持应用目录自动下发',
    enabledByDefault: false,
  ),
  LanguageServerSpec(
    id: 'sourcekit-lsp',
    label: 'SourceKit-LSP (Swift，本地命令）',
    languageIds: ['swift'],
    extensions: ['.swift'],
    command: 'sourcekit-lsp',
    args: [],
    installHint: '需本地安装 SourceKit-LSP（Xcode 自带），暂不支持应用目录自动下发',
    enabledByDefault: false,
  ),
];

class DefinitionService {
  DefinitionService._();
  static final DefinitionService instance = DefinitionService._();

  final Map<String, LspClient> _clients = {};
  final Map<String, bool> _availabilityCache = {};

  /// 可执行文件绝对路径解析缓存（键=命令名，含"解析不到"的 null）。
  /// 为什么需要缓存：解析要跑 which / 登录 shell / flutter 探测，成本不低，
  /// 而每次打开文件、每次诊断都会问一次可用性。
  final Map<String, String?> _executablePaths = {};
  final Map<String, DateTime> _lastUsed = {};
  // D2：per-key 在途启动表——同 key 并发首启此前各自走完启动段，双
  // Process.start 拉起双 LSP 进程，后完成者把先完成者当 staleClient stop。
  // 仿 LspClient._starting 哨兵：并发共享同一启动 Future，完成后清理
  //（失败返回 null 同样清理，下次调用可重试）。
  final Map<String, Future<LspClient?>> _inFlightStarts = {};
  static const _ttl = Duration(minutes: 5);
  static const _maxClients = 3;

  LanguageServerSpec? specForExtension(String ext) {
    final lower = ext.toLowerCase();
    // R-SPEC-CACHE：跳转热路径此前每次调用重建 spec 列表（含读 SettingsStore）。
    // 自定义 server 变更时由 invalidateAvailabilityCache 一并失效。
    final cached = _specByExtCache[lower];
    if (cached != null) return cached;
    for (final spec in allLanguageServerSpecs()) {
      if (spec.extensions.contains(lower)) {
        _specByExtCache[lower] = spec;
        return spec;
      }
    }
    return null;
  }

  final Map<String, LanguageServerSpec?> _specByExtCache = {};

  bool _usesBundled(LanguageServerSpec spec) =>
      spec.autoInstall && BundledLanguageServers.instance.canAutoInstall(spec.id);

  String _consentId(LanguageServerSpec spec) =>
      spec.id == 'html-via-ts' ? 'typescript' : spec.id;

  /// 是否允许下载语言包。null=尚未询问。
  bool? packConsent(LanguageServerSpec spec) =>
      SettingsStore.instance.languagePackConsent(_consentId(spec));

  Future<void> setPackConsent(LanguageServerSpec spec, bool value) =>
      SettingsStore.instance.setLanguagePackConsent(_consentId(spec), value);

  Future<String?> resolveCommand(
    LanguageServerSpec spec, {
    String? commandOverride,
    bool ensureBundled = true,
  }) async {
    final override =
        (commandOverride != null && commandOverride.trim().isNotEmpty)
            ? commandOverride.trim()
            : null;
    if (override != null) return override;

    if (_usesBundled(spec)) {
      final present =
          await BundledLanguageServers.instance.binaryPathIfPresent(spec.id);
      if (present != null) return present;
      // 仅在用户明确同意后才下载；拒绝或未询问都不自动装。
      final consent = packConsent(spec);
      if (ensureBundled && consent == true) {
        final installed =
            await BundledLanguageServers.instance.ensureInstalled(spec.id);
        if (installed != null) return installed;
      }
    }
    // 不要直接返回 spec.command：GUI 启动的应用 PATH 往往只有
    // /usr/bin:/bin:/usr/sbin:/sbin，而 dart/gopls 装在用户 shell 的 PATH
    // （flutter SDK、homebrew、asdf…）里。这里解析成绝对路径，启动才真的能跑通。
    return await resolveExecutablePath(spec.command) ?? spec.command;
  }

  /// 把命令名解析成可执行文件绝对路径；解析不到返回 null。
  ///
  /// 顺序（命中即返回并缓存）：
  /// 1. 已经是绝对路径：文件存在即用。
  /// 2. 当前进程 PATH：`which` / `where`。
  /// 3. 登录 shell 的 PATH：`/bin/zsh -lc 'command -v <cmd>'`（macOS）、
  ///    `/bin/bash -lc`（Linux）。这就是「额外跑一条命令能通就算有」——
  ///    GUI 应用的 PATH 与终端里的 PATH 本来就不是同一份。
  /// 4. Dart 专属兜底：机器上有 Flutter（`flutter` 能跑）时，直接用 SDK 自带的
  ///    `bin/cache/dart-sdk/bin/dart`——很多人根本没单独装 Dart SDK。
  Future<String?> resolveExecutablePath(String command) async {
    final cmd = command.trim();
    if (cmd.isEmpty) return null;
    if (_executablePaths.containsKey(cmd)) return _executablePaths[cmd];

    String? found;
    if (pIsAbsolute(cmd)) {
      found = File(cmd).existsSync() ? cmd : null;
    } else {
      found = await _whichInProcessPath(cmd);
      found ??= await _whichInLoginShell(cmd);
      if (found == null && cmd == 'dart') {
        found = await _resolveDartViaFlutter();
      }
    }
    _executablePaths[cmd] = found;
    return found;
  }

  Future<String?> _whichInProcessPath(String cmd) async {
    try {
      final result = await Process.run(
        Platform.isWindows ? 'where' : 'which',
        [cmd],
      ).timeout(
        // R-AVAIL-TIMEOUT：PATH 异常环境（网络盘/NFS挂起）此前无超时，
        // clientFor 链路可能卡住补全/跳转。
        const Duration(seconds: 3),
        onTimeout: () => ProcessResult(0, 127, '', 'timeout'),
      );
      if (result.exitCode != 0) return null;
      return _firstExistingPathLine('${result.stdout}', cmd);
    } catch (_) {
      return null;
    }
  }

  Future<String?> _whichInLoginShell(String cmd) async {
    if (Platform.isWindows) return null;
    final shell = Platform.isMacOS ? '/bin/zsh' : '/bin/bash';
    if (!File(shell).existsSync()) return null;
    // 两段式：先 `-lc`（干净、快），再 `-ilc`（读 ~/.zshrc / ~/.bashrc）。
    // 很多人把 flutter/PATH 写在 .zshrc 里，而非交互 shell 不读它——
    // 只跑 `-lc` 会误判成"没有 dart"（本机实测就是这样）。
    for (final args in [
      ['-lc', 'command -v ${_shellQuote(cmd)} 2>/dev/null'],
      ['-ilc', 'command -v ${_shellQuote(cmd)} 2>/dev/null'],
    ]) {
      try {
        final result = await Process.run(
          shell,
          args,
          // 交互 shell 需要 TERM，否则某些 rc 会打印 terminfo 错误。
          environment: {'TERM': 'xterm-256color'},
        ).timeout(
          const Duration(seconds: 8),
          onTimeout: () => ProcessResult(0, 127, '', 'timeout'),
        );
        if (result.exitCode != 0) continue;
        final found = _firstExistingPathLine('${result.stdout}', cmd);
        if (found != null) return found;
      } catch (_) {
        // 继续下一段：rc 报错不应让整条链路失败。
      }
    }
    return null;
  }

  /// 常见 Flutter SDK 安装位置（which/登录 shell 都没查到时兜底）。
  List<String> _knownFlutterSdkRoots() {
    final home = Platform.environment['HOME'] ?? '';
    final roots = <String>[
      if (home.isNotEmpty) '$home/flutter',
      if (home.isNotEmpty) '$home/development/flutter',
      if (home.isNotEmpty) '$home/fvm/default',
      if (home.isNotEmpty) '$home/snap/flutter/common/flutter',
      '/opt/homebrew/Caskroom/flutter/flutter',
      '/usr/local/Caskroom/flutter/flutter',
    ];
    // fvm 的多版本目录：~/fvm/versions/<ver>。
    if (home.isNotEmpty) {
      try {
        final dir = Directory('$home/fvm/versions');
        if (dir.existsSync()) {
          roots.addAll(
            dir.listSync().whereType<Directory>().map((d) => d.path),
          );
        }
      } catch (_) {}
      try {
        // homebrew cask 会把具体版本放在 flutter/<ver>/flutter。
        for (final base in const [
          '/opt/homebrew/Caskroom/flutter',
          '/usr/local/Caskroom/flutter',
        ]) {
          final dir = Directory(base);
          if (!dir.existsSync()) continue;
          for (final sub in dir.listSync().whereType<Directory>()) {
            roots.add('${sub.path}/flutter');
          }
        }
      } catch (_) {}
    }
    return roots;
  }

  /// Flutter 兜底：`flutter` 能跑通，就说明本机有 Dart SDK——
  /// 用户口径「额外跑命令能通就算有」。优先直接拼 SDK 路径（零额外进程），
  /// 拼不出来再跑 `flutter --version --machine` 取 flutterRoot。
  Future<String?> _resolveDartViaFlutter() async {
    final exe = Platform.isWindows ? 'dart.exe' : 'dart';

    // 已知 SDK 目录优先：零额外进程，命中就不必再跑 shell。
    for (final root in _knownFlutterSdkRoots()) {
      final candidate =
          '$root${Platform.pathSeparator}bin${Platform.pathSeparator}'
          'cache${Platform.pathSeparator}dart-sdk${Platform.pathSeparator}'
          'bin${Platform.pathSeparator}$exe';
      if (File(candidate).existsSync()) return candidate;
    }

    final flutter = await _whichInProcessPath('flutter') ??
        await _whichInLoginShell('flutter');
    if (flutter == null) return null;

    // flutter 可能是符号链接/shim（homebrew 等）：按真实路径找 SDK 根。
    final candidates = <String>[];
    final file = File(flutter);
    void addSdkRoot(String root) {
      candidates.add(
        '$root${Platform.pathSeparator}bin${Platform.pathSeparator}'
        'cache${Platform.pathSeparator}dart-sdk${Platform.pathSeparator}'
        'bin${Platform.pathSeparator}$exe',
      );
    }

    // 常规布局：<flutter-sdk>/bin/flutter → <flutter-sdk>。
    addSdkRoot(file.parent.parent.path);
    try {
      final real = file.resolveSymbolicLinksSync();
      addSdkRoot(File(real).parent.parent.path);
    } catch (_) {}
    for (final candidate in candidates) {
      if (File(candidate).existsSync()) return candidate;
    }

    // 布局不常规：问 flutter 自己的 flutterRoot。
    try {
      final result = await Process.run(
        flutter,
        ['--version', '--machine'],
      ).timeout(
        const Duration(seconds: 12),
        onTimeout: () => ProcessResult(0, 127, '', 'timeout'),
      );
      if (result.exitCode == 0) {
        final json = jsonDecode('${result.stdout}');
        final root = json is Map ? '${json['flutterRoot'] ?? ''}'.trim() : '';
        if (root.isNotEmpty) {
          final path =
              '$root${Platform.pathSeparator}bin${Platform.pathSeparator}'
              'cache${Platform.pathSeparator}dart-sdk${Platform.pathSeparator}'
              'bin${Platform.pathSeparator}$exe';
          if (File(path).existsSync()) return path;
        }
      }
    } catch (_) {}
    return null;
  }

  String _shellQuote(String value) =>
      "'${value.replaceAll("'", "'\\''")}'";

  /// which/command -v 可能返回多行（别名、多个命中），取第一条真实存在的文件。
  String? _firstExistingPathLine(String stdout, String cmd) {
    for (final raw in stdout.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (!pIsAbsolute(line)) continue;
      if (File(line).existsSync()) return line;
    }
    return null;
  }

  Future<bool> isAvailable(
    LanguageServerSpec spec, {
    String? commandOverride,
    bool ensureBundled = false,
  }) async {
    final command = await resolveCommand(
      spec,
      commandOverride: commandOverride,
      ensureBundled: ensureBundled,
    );
    if (command == null || command.isEmpty) return false;
    final cacheKey = '${spec.id}::$command';
    if (_availabilityCache.containsKey(cacheKey)) {
      return _availabilityCache[cacheKey]!;
    }
    try {
      if (_usesBundled(spec)) {
        final bundled =
            await BundledLanguageServers.instance.binaryPathIfPresent(spec.id);
        if (bundled != null) {
          _availabilityCache[cacheKey] = true;
          return true;
        }
      }
      // 判定与启动同源：resolveExecutablePath 会走 PATH → 登录 shell →
      // （Dart）Flutter SDK 兜底，判定为"有"时拿到的就是能直接启动的绝对路径。
      final ok = await resolveExecutablePath(command) != null;
      _availabilityCache[cacheKey] = ok;
      return ok;
    } catch (_) {
      _availabilityCache[cacheKey] = false;
      return false;
    }
  }

  bool pIsAbsolute(String path) =>
      path.startsWith('/') ||
      (path.length > 2 && path[1] == ':' && (path[2] == '\\' || path[2] == '/'));

  /// H16：只取「已在运行」的 client（不启动新进程、不触发语言包下载），
  /// 供 documentColor 等被动查询复用诊断/跳转链路已启动的实例。
  /// key 格式 `${spec.id}::$command::$rootPath`，按前后缀匹配。
  LspClient? peekRunningClient(LanguageServerSpec spec, String rootPath) {
    final prefix = '${spec.id}::';
    final suffix = '::$rootPath';
    for (final entry in _clients.entries) {
      if (!entry.key.startsWith(prefix) || !entry.key.endsWith(suffix)) {
        continue;
      }
      final client = entry.value;
      if (!client.running) continue;
      _lastUsed[entry.key] = DateTime.now();
      return client;
    }
    return null;
  }

  /// F3（测试可见）：把「已在运行」的 client 按 peekRunningClient 同口径
  /// 键登记进查找表——保存即格式化的离线验证（mock LSP 返回 TextEdit）
  /// 不经 clientFor 启动/下载语言包，直接以运行中实例参与 format 链路。
  /// 键格式与 _startClientForKey 一致：`<spec.id>::<command>::<rootPath>`。
  @visibleForTesting
  static void debugRegisterRunningClientForTest(
    LanguageServerSpec spec,
    String rootPath,
    LspClient client,
  ) {
    final key = '${spec.id}::${spec.command}::$rootPath';
    instance._clients[key] = client;
    instance._lastUsed[key] = DateTime.now();
  }

  String? lastStartError;

  Future<LspClient?> clientFor({
    required String rootPath,
    required LanguageServerSpec spec,
    String? commandOverride,
  }) async {
    lastStartError = null;
    // 不写入项目 jsconfig.json；checkJs 走 workspace/configuration。
    final allowDownload = packConsent(spec) == true;
    var command = await resolveCommand(
      spec,
      commandOverride: commandOverride,
      ensureBundled: allowDownload,
    );
    if (command == null || command.isEmpty) {
      lastStartError = '未找到 ${spec.id} 可执行文件';
      return null;
    }

    // 需要应用目录包、但尚未同意 / 已拒绝：不偷偷下载。
    // PATH / 绝对路径已有命令时仍可直接启动。
    if (_usesBundled(spec)) {
      final absoluteOk =
          pIsAbsolute(command) && File(command).existsSync();
      if (!absoluteOk) {
        final present =
            await BundledLanguageServers.instance.binaryPathIfPresent(spec.id);
        if (present != null) {
          command = present;
        } else {
          final onPath = await isAvailable(
            spec,
            commandOverride: commandOverride,
            ensureBundled: false,
          );
          if (!onPath) {
            final consent = packConsent(spec);
            if (consent == null) {
              lastStartError = '需要下载 ${spec.label} 语言包（等待确认）';
            } else if (consent == false) {
              lastStartError = '已跳过 ${spec.label} 语言包下载；可在设置中重新安装';
            } else {
              lastStartError =
                  BundledLanguageServers.instance.lastErrorFor(spec.id) ??
                      '语言包安装失败';
            }
            return null;
          }
        }
      }
    }

    final key = '${spec.id}::$command::$rootPath';
    // D2：per-key in-flight 合并——并发首启共享同一启动 Future，完成后
    // 清理（失败返回 null 同样清理，下次调用可重试）。
    final inFlight = _inFlightStarts[key];
    if (inFlight != null) return inFlight;
    final op = _startClientForKey(key, rootPath, spec, command,
        allowDownload: allowDownload);
    _inFlightStarts[key] = op;
    try {
      return await op;
    } finally {
      if (identical(_inFlightStarts[key], op)) _inFlightStarts.remove(key);
    }
  }

  /// D2：clientFor 的启动段（原 key 计算之后逻辑原样下沉）——查重、
  /// TTL 淘汰、tsserver 检查、进程启动与 staleClient 替换。
  Future<LspClient?> _startClientForKey(
    String key,
    String rootPath,
    LanguageServerSpec spec,
    String command, {
    required bool allowDownload,
  }) async {
    final existing = _clients[key];
    if (existing != null && existing.running) {
      _lastUsed[key] = DateTime.now();
      return existing;
    }
    // 超时淘汰：长久不用的旧 client 主动 stop 释放内存。
    // removeWhere 回调内不能 await，改为先收集 key 再串行 stop，
    // 此前 c?.stop() 不 await 直接丢弃，进程残留。
    final now = DateTime.now();
    final evictKeys = <String>[];
    _lastUsed.removeWhere((k, at) {
      final evict = at.add(_ttl).isBefore(now) ||
          (_clients.length - evictKeys.length >= _maxClients && k != key);
      if (evict) evictKeys.add(k);
      return evict;
    });
    for (final k in evictKeys) {
      final c = _clients.remove(k);
      try {
        await c?.stop();
      } catch (_) {}
    }
    _lastUsed[key] = now;

    Map<String, dynamic>? initOptions;
    final checkJs = SettingsStore.instance.jsImplicitCheckJs;
    if (spec.id == 'typescript' || spec.id == 'html-via-ts') {
      var tsserver = await BundledLanguageServers.instance.tsserverJsPath();
      if (tsserver == null && allowDownload) {
        await BundledLanguageServers.instance
            .ensureInstalled('typescript', force: true);
        tsserver = await BundledLanguageServers.instance.tsserverJsPath();
      }
      if (tsserver == null) {
        lastStartError =
            'TypeScript 语言服务缺少 tsserver.js（请下载 typescript@5.8 语言包）';
        return null;
      }
      initOptions = {
        'preferences': {'checkJs': checkJs, 'allowJs': true},
        'tsserver': {'path': tsserver},
      };
    }

    final launch = await BundledLanguageServers.instance
        .launchCommandFor(spec.id, command);
    final exe = launch.first;
    final extraArgs = launch.length > 1 ? launch.sublist(1) : const <String>[];
    final args = [...extraArgs, ...spec.args];

    final client = LspClient(
      command: exe,
      args: args,
      environment: BundledLanguageServers.instance.processEnvironment(),
      initializationOptions: initOptions,
    )..jsImplicitCheckJs = checkJs;
    try {
      await client.start(rootPath: rootPath);
    } catch (e) {
      lastStartError = '$e';
      // 失败实例在 start 抛错时尚未登记进 _clients，无人替它清理：
      // 补一次 stop 复位状态机（进程 kill），否则下次重试撞 running 假活。
      try {
        await client.stop();
      } catch (_) {}
      return null;
    }
    // R-LSP-LEAK：替换同键旧实例前先 stop——此前直接覆盖 _clients[key]，
    // 崩溃/已停的旧实例无人 stop（exitCode 回调已自摘 _allClients，
    // 但 running 仍假 true 或进程未清的中间态会滞留缓冲与句柄）。
    final staleClient = _clients[key];
    _clients[key] = client;
    if (!identical(staleClient, client) && staleClient != null) {
      try {
        await staleClient.stop();
      } catch (_) {}
    }
    return client;
  }

  void invalidateAvailabilityCache() {
    _availabilityCache.clear();
    // 命令解析结果同样过期：用户刚装了 Dart/改了 PATH，重新检测要能翻盘。
    _executablePaths.clear();
    // R-SPEC-CACHE：自定义 server 变更时扩展名映射同步失效。
    _specByExtCache.clear();
  }

  /// 停掉指定 root 下的旧 server：切项目时调用，避免旧 rootUri 常驻多 server 并存。
  /// key 格式 `${spec.id}::$command::$rootPath`，按后缀匹配。
  /// 返回被停掉的 spec id 集合：调用方凭此清掉对应 `lsp:<id>` 诊断源，
  /// 否则停掉的源残留在问题面板里（此前无源注销机制）。
  Future<Set<String>> disposeForRoot(String rootPath) async {
    final keys = _clients.keys
        .where((k) => k.endsWith('::$rootPath'))
        .toList();
    final stopped = <String>{};
    for (final k in keys) {
      final c = _clients.remove(k);
      _lastUsed.remove(k);
      stopped.add(k.split('::').first);
      try {
        await c?.stop();
      } catch (_) {}
    }
    return stopped;
  }

  Future<void> disposeAll() async {
    // 快照后逐个停：stop 内 await 间隙 disposeAll 重入即 ConcurrentModification。
    for (final c in List<LspClient>.from(_clients.values)) {
      try {
        await c.stop();
      } catch (_) {}
    }
    _clients.clear();
    _lastUsed.clear();
  }
}
