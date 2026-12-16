import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:yaml/yaml.dart';

import '../ai/remote_channel.dart' show clipRunes;
import '../settings/settings_store.dart';
import 'skill_model.dart';

part 'skill_manager_lifecycle.dart';
part 'skill_manager_scan.dart';

/// 全局 Skill 管理：多源发现、启用状态、额外全局目录、导入。
///
/// 兼容开源 Agent Skills 目录：
/// - 项目：`.agents/skills`、`.cursor/skills`、`.claude/skills`、`.codex/skills`、`.my_ide/skills`
/// - 用户：`~/.agents/skills`、`~/.cursor/skills`、`~/.claude/skills`、`~/.codex/skills`
/// - 本应用默认全局：`ApplicationSupport/skills`
/// C10：SKILL.md 有界读顶层实现（静态校验入口用；扫描扩展内同名函数
/// 供实例上下文，口径一致：openRead(0, cap+1)，超 cap 返回 null）。
Future<String?> readSkillBoundedTextTop(File file, int cap) async {
  final chunks = <int>[];
  var total = 0;
  await for (final part in file.openRead(0, cap + 1)) {
    chunks.addAll(part);
    total += part.length;
    if (total > cap) return null;
  }
  return utf8.decode(chunks);
}

class SkillManager extends ChangeNotifier {
  SkillManager._();

  static final SkillManager instance = SkillManager._();

  static const _disabledKey = 'skills.disabledIds';
  // A4-10：显式启用集落盘键。
  static const _explicitEnabledKey = 'skills.explicitEnabledIds';
  static const _extraGlobalDirsKey = 'skills.extraGlobalDirs';
  static const _enabledSourcesKey = 'skills.enabledSources';
  static final _tmpRand = Random.secure();

  /// 可开关的来源 id → 相对/逻辑路径。
  static const Map<String, String> knownSourceIds = {
    'agents': '.agents/skills',
    'cursor': '.cursor/skills',
    'claude': '.claude/skills',
    'codex': '.codex/skills',
    'my_ide': '.my_ide/skills',
  };

  final List<AgentSkill> _skills = [];
  final Set<String> _disabledIds = {};
  // A4-10：用户显式启用集（指纹 skill 的显式启用不再被指纹停用覆盖）。
  final Set<String> _explicitEnabledIds = {};
  final List<String> _extraGlobalDirs = [];
  final Set<String> _enabledSources = {...knownSourceIds.keys};
  String? _workspaceRoot;
  String? _appGlobalSkillsDir;
  bool _loaded = false;
  String? _lastError;

  // ── H9 仓库指纹自动激活（OpenHands load_public_skills 本地化口径）──────
  /// skill id → SKILL.md frontmatter 声明的 fingerprints 标记文件名清单
  /// （如 ["uv.lock","deno.json","package.json"]）。声明了该字段的 skill
  /// 由工作区标记驱动启停；未声明的维持默认启用语义（无 front-matter
  /// 不受影响）。无远程市场，仅本地工作区根目录扫描。
  final Map<String, List<String>> _fingerprintProfiles = {};

  /// 当前工作区标记命中的自动激活 skill id 集（每次标记扫描全量重建，
  /// 标记移除后自动停用）。
  final Set<String> _fingerprintActiveIds = {};

  /// H9：mtime 复扫去重——记录上次扫描的工作区根与根目录 mtime，
  /// 根未切换且 mtime 未变时跳过重复扫描。
  String? _fingerprintScanRoot;
  DateTime? _fingerprintScanStamp;
  int _fingerprintScanCount = 0;

  /// H9（测试可见）：fingerprints 清单上限与单项长度上限（防超长
  /// frontmatter 撑爆内存/扫描时间）。
  static const int fingerprintMaxEntries = 16;
  static const int fingerprintMaxNameLen = 128;

  /// H9（测试可见）：已执行的标记扫描次数（mtime 去重命中不计数）。
  @visibleForTesting
  int fingerprintScanCountForTest() => _fingerprintScanCount;

  /// H9（测试可见）：当前标记命中的自动激活 skill id 集。
  @visibleForTesting
  Set<String> fingerprintActiveIdsForTest() =>
      Set<String>.from(_fingerprintActiveIds);

  /// B3-8：严格解析开关（SettingsStore.skillsStrictParse，默认 false）。
  bool _strictParse = false;

  /// H9 分域桥接：extension 内不可直接调用受 @protected 的
  /// notifyListeners（与 mcp_manager.notifyMcpChanged 同范式）。
  void notifySkillsChanged() => notifyListeners();

  List<AgentSkill> get skills => List.unmodifiable(_skills);

  List<AgentSkill> get enabledSkills =>
      _skills.where((s) => isEnabled(s)).toList(growable: false);

  List<String> get extraGlobalDirs => List.unmodifiable(_extraGlobalDirs);

  String? get appGlobalSkillsDir => _appGlobalSkillsDir;

  String? get lastError => _lastError;

  bool isSourceEnabled(String sourceId) => _enabledSources.contains(sourceId);

  /// H9 口径：用户显式禁用永远优先；声明了 fingerprints 的 skill 由当前
  /// 工作区标记命中驱动启停（匹配自动启用，标记移除自动停用）；
  /// 未声明 fingerprints 的 skill 维持原语义（默认启用）。
  bool isEnabled(AgentSkill skill) {
    if (_disabledIds.contains(skill.id)) return false;
    // A4-10：用户显式启用优先于指纹默认态——此前指纹 skill 只看
    // _fingerprintActiveIds，用户在设置里显式启用（_disabledIds.remove）
    // 仍被指纹停用态覆盖，与"用户显式操作优先"语义不一致。
    if (_explicitEnabledIds.contains(skill.id)) return true;
    final fps = _fingerprintProfiles[skill.id];
    if (fps != null && fps.isNotEmpty) {
      return _fingerprintActiveIds.contains(skill.id);
    }
    return true;
  }

  Future<void>? _loadFuture;

  Future<void> ensureLoaded({
    String? workspaceRoot,
    bool forceRefresh = false,
  }) {
    // 轮次1：首次加载挂起期间并发调用——此前 _loaded 已同步置 true，
    // 并发方直接返回未加载的空 skills 列表。现合并返回在途 future。
    // E11：in-flight 且请求了不同 workspaceRoot 时直接返回在途 future 会
    // 丢新 root 的项目级 skills——等在途完成后按新 root 链式补载。补载时
    // _loadFuture 已被 whenComplete 清空（后注册回调后执行），不会无限递归。
    final inFlight = _loadFuture;
    if (inFlight != null && !forceRefresh) {
      if (workspaceRoot != _workspaceRoot) {
        return inFlight.whenComplete(() => ensureLoaded(workspaceRoot: workspaceRoot));
      }
      return inFlight;
    }
    final f = _ensureLoadedInner(workspaceRoot, forceRefresh);
    _loadFuture = f;
    // 完成后清占位：下一次 rootChanged/forceRefresh 触发新加载。
    // ignore: unawaited_futures
    f.whenComplete(() {
      if (identical(_loadFuture, f)) _loadFuture = null;
    });
    return f;
  }

  /// D9：扫描在途合并令牌——refresh 与在途加载（ensureLoaded 的
  /// _ensureLoadedInner 扫描步）共用；并发 refresh 不再各起一次全盘扫描
  /// （此前双扫描并发写 _skills/_lastError，旧结果晚到即覆盖新结果，
  /// UI 闪现陈旧列表）。_ensureLoadedInner 的扫描步也走本令牌，
  /// 加载与刷新天然合并为同一次扫描。
  Future<void>? _scanFuture;
  /// D9 校验钩子：已执行的全盘扫描次数（并发 refresh 合并后只 +1）。
  // ignore: avoid_public_member_api_docs
  int scanRoundsForTest() => _scanRounds;
  int _scanRounds = 0;

  Future<void> refresh() {
    // D9：已有在途扫描直接合并——命中方拿到的就是正在进行的全盘扫描
    // 结果，不另起一次。
    final inFlight = _scanFuture;
    if (inFlight != null) return inFlight;
    final f = _refreshScan();
    _scanFuture = f;
    return f.whenComplete(() {
      if (identical(_scanFuture, f)) _scanFuture = null;
    });
  }

  /// F6 Windows 分支专用：自路径自身起逐级向上，用 typeSync
  /// (followLinks:false) 检测每个祖先前缀是否为重解析点（symlink/junction）。
  /// Windows 的 resolveSymbolicLinksSync 会展开 8.3 短名并归一大小写，
  /// 字符串直比无法区分「同目录规范化」与「真实链接别名绕过」；只要
  /// 路径（含自身）链上无任何重解析点，解析差异即规范化而非绕过。
  bool _hasLinkAncestor(String path) {
    var cur = path;
    while (cur.isNotEmpty) {
      try {
        if (FileSystemEntity.typeSync(cur, followLinks: false) ==
            FileSystemEntityType.link) {
          return true;
        }
      } catch (_) {
        // 单级探测异常不改变门禁结论，继续上级探测。
      }
      final parent = p.dirname(cur);
      if (parent == cur) break;
      cur = parent;
    }
    return false;
  }

  Future<void> _refreshScan() async {
    _scanRounds++;
    final found = <AgentSkill>[];
    final seenDirs = <String>{};
    // 轮次1：多源失败错误累积——此前 _lastError 只保留最后一个来源的
    // 失败，前序错误被覆盖；成功时旧错误也不清理。现逐源收集，
    // 刷新结束统一落 _lastError（成功即清）。
    final errors = <String>[];

    Future<void> scanRoot(
      String root,
      SkillScope scope,
      String sourceLabel,
    ) async {
      final normalized = p.normalize(root);
      // F6：扫描前对 normalized 执行 resolveSymbolicLinksSync，与原路径比对；
      // 不一致（链接别名绕过）即拒扫。macOS 系统目录别名（/var→/private/var、
      // /tmp→/private/tmp）归一不视为用户别名绕过。
      // Windows 例外：resolveSymbolicLinksSync 还会展开 8.3 短名（RUNNER~1→
      // runneradmin）并归一大小写——同目录规范化并非别名绕过，字符串直比会把
      // systemTemp 下的合法目录误杀（TEMP 环境变量即短名形式）。Windows 改以
      // 祖先前缀重解析点检测为真实链接门禁。
      if (Platform.isWindows) {
        if (_hasLinkAncestor(normalized)) {
          errors.add('跳过链接技能目录 $sourceLabel');
          return;
        }
      } else {
        try {
          final resolved = Directory(normalized).resolveSymbolicLinksSync();
          final systemAliasOnly = (normalized.startsWith('/var/') ||
                  normalized.startsWith('/tmp/')) &&
              resolved == '/private$normalized';
          if (resolved != normalized && !systemAliasOnly) {
            errors.add('跳过链接技能目录 $sourceLabel');
            return;
          }
        } catch (_) {}
      }
      if (!seenDirs.add(normalized)) return;
      final dir = Directory(normalized);
      // 扫描上限 200 目录：用户 skills 目录被塞文件时无界 list 即卡 UI。
      // R7-链接/路径门禁：scanRoot 走外部目录时此前 followLinks:false 仅禁
      // 顶层链接，顶层目录本身是链接（custom:$extra 指到 /etc）仍展开扫描。
      // 现顶层先判 link，链接即拒扫（与写侧 _isWriteLinkTarget 同口径）。
      try {
        if (FileSystemEntity.typeSync(normalized, followLinks: false) ==
            FileSystemEntityType.link) {
          errors.add('跳过链接技能目录 $sourceLabel');
          return;
        }
      } catch (_) {}
      var seen = 0;
      if (!await dir.exists()) return;
      try {
        await for (final entity in dir.list(followLinks: false)) {
          // 顶层链接（目录/文件）一律不展开也不加载，记录跳过原因便于排查。
          if (entity is Link) {
            errors.add('跳过链接技能目录 $sourceLabel/${p.basename(entity.path)}');
            continue;
          }
          if (entity is! Directory) continue;
          if (++seen > 200) {
            // R-SKILL-CAP：扫描截断不再静默——skills 目录超 200 项时
            // 后面的永不加载，用户需在 errors 里看到原因。
            errors.add('$sourceLabel 技能目录超过 200 项，其余未加载');
            break;
          }
          final skill = await _tryLoadSkillDir(
            entity,
            scope: scope,
            sourceLabel: sourceLabel,
          );
          if (skill != null) found.add(skill);
        }
      } catch (e) {
        errors.add('扫描 $sourceLabel 失败：$e');
      }
    }

    // 项目级
    final root = _workspaceRoot;
    if (root != null && root.isNotEmpty) {
      for (final entry in knownSourceIds.entries) {
        if (!_enabledSources.contains(entry.key)) continue;
        await scanRoot(
          p.join(root, entry.value),
          SkillScope.project,
          entry.value,
        );
      }
    }

    // 用户级兼容目录 ~/.xxx/skills
    final home = _home;
    if (home != null) {
      for (final entry in knownSourceIds.entries) {
        if (!_enabledSources.contains(entry.key)) continue;
        // my_ide 用户级走 ApplicationSupport，不走 ~/.my_ide
        if (entry.key == 'my_ide') continue;
        final label = '~/${entry.value}';
        await scanRoot(
          p.join(home, entry.value),
          SkillScope.global,
          label,
        );
      }
    }

    // 本应用默认全局目录
    if (_appGlobalSkillsDir != null) {
      await scanRoot(
        _appGlobalSkillsDir!,
        SkillScope.global,
        'app:skills',
      );
    }

    // 用户自定义额外全局目录
    for (final extra in List<String>.from(_extraGlobalDirs)) {
      await scanRoot(extra, SkillScope.global, 'custom:$extra');
    }

    // 同名优先：项目 > 全局；同 scope 先发现的保留
    final byName = <String, AgentSkill>{};
    for (final s in found) {
      final existing = byName[s.name];
      if (existing == null) {
        byName[s.name] = s;
        continue;
      }
      if (existing.scope == SkillScope.global &&
          s.scope == SkillScope.project) {
        byName[s.name] = s;
      }
    }

    _skills
      ..clear()
      ..addAll(byName.values.toList()
        ..sort((a, b) => a.name.compareTo(b.name)));
    _lastError = errors.isEmpty ? null : errors.join('\n');
    // D10：清理陈旧禁用 id——_disabledIds 按 `sourceLabel::name::dirPath`
    // 记账，目录改名/来源关闭后旧 id 永不命中却也永不消失，prefs 里
    // 无界累积（重装同名 skill 时还可能误命中残留键）。刷新后仅保留
    // 仍存在的 id，有丢弃即落盘。
    final liveIds = _skills.map((s) => s.id).toSet();
    final stale = _disabledIds.where((id) => !liveIds.contains(id)).toList();
    if (stale.isNotEmpty) {
      _disabledIds.removeWhere(stale.contains);
      try {
        await _persistDisabled();
      } catch (_) {}
    }
    // A4-10：显式启用集同口径清理陈旧 id。
    final staleEnabled =
        _explicitEnabledIds.where((id) => !liveIds.contains(id)).toList();
    if (staleEnabled.isNotEmpty) {
      _explicitEnabledIds.removeWhere(staleEnabled.contains);
      try {
        await _persistExplicitEnabled();
      } catch (_) {}
    }
    // H9：同步清理已消失 skill 的指纹清单，防止长期运行无界累积；
    // 随后按当前工作区标记重建自动激活集（mtime 去重，标记移除即停用）。
    _fingerprintProfiles.removeWhere((id, _) => !liveIds.contains(id));
    await _syncFingerprintSkills();
    notifyListeners();
  }

  AgentSkill? findByName(String name) {
    final n = name.trim();
    if (n.isEmpty) return null;
    for (final s in enabledSkills) {
      if (s.name == n) return s;
    }
    // 未启用也允许按名查找（load 时再提示）
    for (final s in _skills) {
      if (s.name == n) return s;
    }
    return null;
  }

  /// 供 system prompt：仅 name + description，超 8 条截断并提示可 load_skill 按需加载，
  /// 不再把全量 skill 目录整段塞 system prompt。
  String buildSkillsCatalogPrompt({int maxItems = 8, int maxDescLen = 80}) {
    final list = enabledSkills;
    if (list.isEmpty) return '';
    final buf = StringBuffer();
    buf.writeln('可用 Skills（Agent Skills 开源标准）。需要时调用 load_skill 加载全文：');
    var shown = 0;
    for (final s in list) {
      if (shown >= maxItems) {
        final rest = list.length - shown;
        buf.writeln('- …还有 $rest 个 skill 未全量列出，按需 load_skill 查看');
        break;
      }
      final scope = s.scope == SkillScope.project ? 'project' : 'global';
      var d = s.description;
      // D17：目录摘要截断改按 rune——substring 按 UTF-16 码元切，emoji/
      // 扩展区中文落边界即被拦腰切成代理对乱码进 system prompt。
      if (d.runes.length > maxDescLen) d = '${clipRunes(d, maxDescLen)}…';
      buf.writeln('- ${s.name} [$scope/${s.sourceLabel}]: $d');
      shown++;
    }
    return buf.toString().trimRight();
  }

  /// `/skill-name` 硬路由：用户消息以 / 开头时解析 skill 名。
  /// 返回 null 表示不是 skill 调用；返回 '' 表示格式错误（只有 /）。
  /// R6-3：路由正则含下划线——此前[A-Za-z0-9-]+在下划线处截断，
  /// /foo_bar误路由到foo调起完全错误的skill。磁盘已存在下划线名时须完整解析，
  /// 找不到再由调用方判空（不放宽导入校验，只修截断误路由）。
  static String? parseSkillRoute(String userText) {
    final text = userText.trimLeft();
    if (!text.startsWith('/')) return null;
    final match = RegExp(r'^/([A-Za-z0-9_-]+)').firstMatch(text);
    if (match == null) return '';
    return match.group(1);
  }

  /// allowed-tools 别名映射：Read/Edit/Bash 等常见别名 → 标准工具名。
  /// allowedToolNames 与 normalizeToolToken 共用，保证校验口径一致。
  static const _toolAliases = <String, String>{
    'read': 'read_file',
    'edit': 'edit_file',
    'patch': 'apply_patch',
    'apply': 'apply_patch',
    'write': 'write_file',
    'delete': 'delete_file',
    'move': 'move_file',
    'rename': 'move_file',
    'mkdir': 'make_dir',
    'copy': 'copy_file',
    'list': 'list_files',
    'search': 'search_text',
    'semantic': 'semantic_search',
    'repomap': 'repo_map',
    'definition': 'lsp_definition',
    'references': 'lsp_references',
    'hover': 'lsp_hover',
    'fetch': 'fetch_url',
    'web': 'fetch_url',
    'todo': 'todo_write',
    'todos': 'todo_write',
    'task': 'todo_write',
    'bash': 'run_command',
    'terminal': 'terminal_write',
    'question': 'ask_question',
    'subagent': 'spawn_subagent',
    'skill': 'load_skill',
  };

  /// allowed-tools 单 token 归一化（共享纯函数）：剥括号限定由调用方处理，
  /// 此处做小写 + 别名映射；mcp__ 工具名保留原始大小写（服务端大小写敏感），
  /// 限定符内含斜杠/点/空格时返回 null（调用方跳过）。空 token 与 `*` 返回 null。
  static String? normalizeToolToken(String raw) {
    final t = raw.trim();
    if (t.isEmpty || t == '*') return null;
    if (t.toLowerCase().startsWith('mcp__')) {
      // 限定符内斜杠/点/空格直接拒：`mcp__a/b` 经 ToolRegistry 前缀匹配
      // 可穿透到未授权 server，此前仅判前缀即收录。
      if (t.contains('/') || t.contains('.') || t.contains(' ')) return null;
      return t;
    }
    final lower = t.toLowerCase();
    return _toolAliases[lower] ?? lower;
  }

  /// allowed-tools 解析为标准工具名集合；null 表示不限制。
  /// 兼容 Read/Edit/Bash 别名与 mcp__ 前缀；基础工具名大小写不敏感，
  /// mcp__ 工具名保留原始大小写（服务端大小写敏感）。
  /// `*` 表示不限，返回 null。
  Set<String>? allowedToolNames(String skillName) {
    final skill = findByName(skillName);
    final raw = skill?.allowedTools?.trim();
    if (skill == null || raw == null || raw.isEmpty) return null;
    final out = <String>{};
    for (final token in raw.split(RegExp(r'[\s,;|]+'))) {
      var t = token.trim();
      if (t.isEmpty) continue;
      if (t == '*') return null;
      // 去掉 Bash(git:*) 这类括号限定
      final paren = t.indexOf('(');
      if (paren >= 0) t = t.substring(0, paren).trim();
      if (t.isEmpty) continue;
      if (t == '*') return null;
      final norm = normalizeToolToken(t);
      if (norm == null) continue;
      out.add(norm);
    }
    return out;
  }

  /// 标准工具白名单：allowed-tools 未知条目校验用。
  /// mcp__ 前缀为通配（服务端动态工具），不逐一枚举。
  static const knownToolNames = <String>{
    'read_file',
    'list_files',
    'search_text',
    'ask_question',
    'spawn_subagent',
    'write_file',
    'edit_file',
    'apply_patch',
    'todo_write',
    'fetch_url',
    'git_status',
    'git_diff',
    'git_preflight',
    'git_blame',
    'lsp_hover',
    'lsp_definition',
    'lsp_references',
    'repo_map',
    'semantic_search',
    'get_diagnostics',
    'delete_file',
    'move_file',
    'make_dir',
    'copy_file',
    'set_executable',
    'read_media',
    'terminal_create',
    'terminal_write',
    'terminal_poll',
    'terminal_kill',
    'run_command',
    'poll_task',
    'load_skill',
    // B5：本地评测（只读档）——skill allowed-tools 可引用不再误报未知。
    'run_evals',
    'mcp_list_resources',
    'mcp_read_resource',
    'mcp_list_prompts',
    'mcp_get_prompt',
    'browser_open',
    'browser_read',
    'browser_snapshot',
    'browser_eval',
    'browser_click',
    'browser_fill',
    'browser_console',
    'browser_network',
    'browser_screenshot',
    'browser_reload',
    'browser_status',
    'browser_targets',
    'browser_switch',
    // B6-01 定位模拟写工具：白名单补齐，否则 validateAllowedTools 误报未知。
    'browser_geolocate',
    // R4 新浏览器工具：白名单补齐。
    'browser_viewport',
    'browser_user_agent',
    'browser_close_target',
    'browser_go_back',
    'browser_stop_loading',
    'browser_wait_network_idle',
    'browser_drag',
    'browser_select',
    'browser_upload',
    'browser_press',
    'browser_scroll',
    'browser_hover',
    'browser_dialog',
    'browser_download_dir',
    'browser_wait',
    'browser_frames',
    // B6/B8/B9/后续轮新工具：白名单补齐，否则 validateAllowedTools 误报未知。
    'browser_emulate',
    'browser_metrics',
    'browser_trace',
    'browser_mhtml',
    'browser_pdf',
    'browser_route',
    // C15：attach 外部 CDP 端点工具——白名单补齐（否则 skill allowed-tools
    // 引用 browser_attach 会被 validateAllowedTools 误报未知）。
    'browser_attach',
    // C1：元素 computed 样式摘要（只读）。
    'browser_css',
    'computer_screenshot',
    'computer_click',
    'computer_move',
    'computer_drag',
    'computer_scroll',
    'computer_press',
    'computer_type',
    'computer_open',
    // B3：动作补齐（修饰键按住/释放分离、渲染等待）。
    'computer_key',
    'computer_wait',
    // 第8轮-B1：批量动作（skill allowed-tools 引用不误报未知）。
    'computer_batch',
    'browser_assert',
    'browser_cookies',
    'browser_coverage',
    'browser_heap_diff',
    'browser_highlight',
    'browser_permissions',
    'browser_record',
    'browser_storage_export',
    'browser_storage_import',
    'browser_touch',
    'browser_window',
    'mcp_output_read',
    'request_manual_command',
    'set_goal',
    'switch_mode',
    'web_search',
  };

  /// 校验 skill 的 allowed-tools：返回不在白名单的未知工具名。
  /// skill 不存在/不限（null）时返回空列表。
  List<String> validateAllowedTools(String skillName) {
    final resolved = allowedToolNames(skillName);
    if (resolved == null) return const [];
    return resolved
        .where((t) => !knownToolNames.contains(t) && !t.startsWith('mcp__'))
        .toList(growable: false);
  }

  Future<String> loadSkillBody(String name) async {
    final result = await loadSkillResult(name);
    return result.body;
  }

  /// 结构化加载结果：调用方按 ok 判定，不再用正文前缀猜，避免正文同前缀误判。
  Future<SkillLoadResult> loadSkillResult(String name) async {
    final skill = findByName(name);
    if (skill == null) {
      final names = enabledSkills.map((e) => e.name).join(', ');
      return SkillLoadResult(
        ok: false,
        body: '未找到 skill「$name」。可用：${names.isEmpty ? '（无）' : names}',
      );
    }
    if (!isEnabled(skill)) {
      return SkillLoadResult(
        ok: false,
        body: 'skill「${skill.name}」已禁用，请在设置 → Skills 中启用。',
      );
    }
    final buf = StringBuffer();
    buf.writeln('# Skill: ${skill.name}');
    buf.writeln();
    buf.writeln(skill.description);
    buf.writeln();
    buf.writeln('目录：${skill.directoryPath}');
    if (skill.version != null) buf.writeln('version: ${skill.version}');
    if (skill.author != null) buf.writeln('author: ${skill.author}');
    if (skill.allowedTools != null) {
      buf.writeln('allowed-tools: ${skill.allowedTools}');
    }
    // B3-3：MCP 导入来源保留（SEP-2640 要求 hosts 保留 server 身份与
    // 资源 URI）——快照带出，模型可判断 skill 的可信来源。
    final mcpServer = skill.metadata['mcp-server'];
    if (mcpServer != null && mcpServer.isNotEmpty) {
      buf.writeln('mcp-server: $mcpServer');
      final mcpUri = skill.metadata['mcp-skill-uri'];
      if (mcpUri != null && mcpUri.isNotEmpty) {
        buf.writeln('mcp-skill-uri: $mcpUri');
      }
    }
    buf.writeln();
    // 正文预算截断：超长只给前 8000 字符 + 截断提示，不整段塞上下文。
    const bodyBudget = 8000;
    if (skill.body.length <= bodyBudget) {
      buf.writeln(skill.body);
    } else {
      // D17：截断改按 rune——emoji/扩展区中文落 8000 边界即被 substring
      // 拦腰切成代理对乱码（提示文案的"字符"按 rune 口径计数）。
      buf.writeln(clipRunes(skill.body, bodyBudget));
      buf.writeln();
      buf.writeln('…（正文已按预算截断到 $bodyBudget 字符，可按需 read_file 读取 SKILL.md 全文）');
    }
    // 列出附属文件，便于模型用 read_file 继续加载
    // TrustFall/SymJack 对齐：附属文件仅列常规文本扩展名，sh/js/py/bin 等
    // 可执行与外链目标不直接暴露执行路径，模型仍需经 read_file/审批读取。
    try {
      final dir = Directory(skill.directoryPath);
      final extras = <String>[];
      // 枚举上限500：恶意skill万级文件时recursive全量卡UI，够展示即停。
      var scanned = 0;
      var truncated = false;
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (++scanned > 500) {
          truncated = true;
          break;
        }
        if (e is! File) continue;
        final rel = p.relative(e.path, from: skill.directoryPath);
        if (rel == 'SKILL.md' || rel == 'skill.md') continue;
        final ext = p.extension(rel).toLowerCase();
        if (const {
          '.sh',
          '.bash',
          '.zsh',
          '.py',
          '.js',
          '.exe',
          '.bat',
          '.ps1',
          '.bin',
        }.contains(ext)) {
          continue;
        }
        extras.add(rel);
      }
      if (extras.isNotEmpty) {
        extras.sort();
        buf.writeln();
        buf.writeln('附属文件（按需用 read_file 读取，路径相对于 skill 目录或绝对路径）：');
        // D8：展示截断可观测——take(40) 此前静默丢弃第 41 项起，模型
        // 以为已列全而不再自行探索。超出即补一行提示，与 R6-T3 的
        // 500 扫描截断同口径。
        final shown = extras.take(40).toList();
        for (final f in shown) {
          buf.writeln('- ${p.join(skill.directoryPath, f)}');
        }
        final hidden = extras.length - shown.length;
        if (hidden > 0) {
          buf.writeln('- …（仅列前 40 项，其余 $hidden 项未展示，可按需 read_file 或 list_files 查看）');
        }
        // R6-T3：500截断可观测——此前静默丢文件，模型以为已列全。
        if (truncated) buf.writeln('- …（附属文件过多，仅列前500项）');
        buf.writeln('说明：工作区外的 skill 附属文件请用绝对路径 read_file（需审批）。');
      } else if (truncated) {
        // R6-T3同口径：无文本附属但扫描截断同样告警。
        buf.writeln();
        buf.writeln('附属文件过多，仅列前500项。');
      }
    } catch (_) {}
    return SkillLoadResult(ok: true, body: buf.toString());
  }

  Future<void> setEnabled(AgentSkill skill, bool enabled) async {
    if (enabled) {
      _disabledIds.remove(skill.id);
      // A4-10：显式启用记账——指纹 skill 的显式启用不再被指纹停用覆盖。
      _explicitEnabledIds.add(skill.id);
    } else {
      _disabledIds.add(skill.id);
      _explicitEnabledIds.remove(skill.id);
    }
    // D10：两个 key 合并进单次串行写体（_persistEnabledState）——此前
    // _persistDisabled 与 _persistExplicitEnabled 两次独立 await，之间
    // 崩溃/失败即半状态（禁用已落盘、显式启用未落盘，恢复后禁用丢失），
    // 且与并发 refresh 尾部的 _persistDisabled 在队列间隙各自读内存集。
    await _persistEnabledState();
    notifyListeners();
  }

  /// B3-8：切换严格解析模式——落盘 SettingsStore 后立即按新口径重扫，
  /// 宽松→严格时不合规 skill 直接移出列表，严格→宽松时恢复加载。
  Future<void> setStrictParse(bool value) async {
    _strictParse = value;
    try {
      await SettingsStore.instance.setSkillsStrictParse(value);
    } catch (_) {}
    await refresh();
  }

  bool get strictParse => _strictParse;

  Future<void> setSourceEnabled(String sourceId, bool enabled) async {
    if (!knownSourceIds.containsKey(sourceId)) return;
    if (enabled) {
      _enabledSources.add(sourceId);
    } else {
      _enabledSources.remove(sourceId);
      if (_enabledSources.isEmpty) {
        _enabledSources.add('my_ide');
      }
    }
    await _persistSources();
    await refresh();
  }

  /// 添加额外全局 Skills 目录。返回 null=成功，非 null=拒绝原因
  /// （D1：此前各门禁静默 return，UI 无条件弹「已添加」，失败无反馈）。
  Future<String?> addExtraGlobalDir(String path) async {
    // R7-K1：外部目录门禁——此前仅normalize即落盘，../可穿越、超长可撑prefs。
    final raw = path.trim();
    if (raw.isEmpty) return '路径为空';
    if (raw.length > 1024) return '路径超过 1024 字符';
    // 轮次1：按路径分段判断穿越——此前 contains('..') 子串判断，
    // 合法路径（如 /Users/a..b/skills）被误拒。
    if (_hasDotDotSegment(raw)) return '路径包含 ".." 穿越段，已拒绝';
    final normalized = p.normalize(raw);
    if (normalized.isEmpty ||
        normalized == '.' ||
        _hasDotDotSegment(normalized) ||
        !p.isAbsolute(normalized)) {
      return '路径必须是绝对路径：$raw';
    }
    // D9：与 WebDAV 恢复侧同向收敛（按任务口径取"至少系统前缀/~ 拒绝"
    // 替代档）——UI 此前可把 /etc、/、~/.ssh 加成 skill 扫描源（SKILL.md
    // 无审批进系统提示）。恢复侧 isSafeExtraGlobalDirForRestore 因备份
    // 文件可被恶意构造，保持 home/app-support 白名单严格档；UI 手动添加
    // 属用户显式授权，按系统目录拒绝 + 用户可控子树放行折中。
    if (_isSystemForbiddenDir(normalized)) {
      return '系统目录不允许添加：$normalized';
    }
    if (_extraGlobalDirs.contains(normalized)) return '该目录已在全局目录列表中';
    _extraGlobalDirs.add(normalized);
    await _persistExtraDirs();
    await refresh();
    return null;
  }

  /// 轮次1：'..' 路径分段判定（测试可见，与子串 contains 区分合法路径）。
  static bool hasDotDotSegmentForTest(String path) => _hasDotDotSegment(path);
  /// 测试可见：R7-K1 门禁纯判定。
  static bool isSafeExtraGlobalDirForTest(String raw) {
    final t = raw.trim();
    if (t.isEmpty || t.length > 1024) return false;
    if (_hasDotDotSegment(t)) return false;
    final normalized = p.normalize(t);
    if (normalized.isEmpty ||
        normalized == '.' ||
        _hasDotDotSegment(normalized) ||
        !p.isAbsolute(normalized)) {
      return false;
    }
    return true;
  }

  Future<void> removeExtraGlobalDir(String path) async {
    _extraGlobalDirs.remove(path);
    await _persistExtraDirs();
    await refresh();
  }

  /// 将 skill 文件夹导入到应用全局目录（或指定目标根目录）。
  /// [sourceDir] 须包含 SKILL.md。
  Future<AgentSkill> importSkillDirectory(
    String sourceDir, {
    String? targetRoot,
  }) async {
    final src = Directory(sourceDir);
    if (!await src.exists()) {
      throw StateError('源目录不存在：$sourceDir');
    }
    final skillFile = File(p.join(src.path, 'SKILL.md'));
    final alt = File(p.join(src.path, 'skill.md'));
    final md = await skillFile.exists()
        ? skillFile
        : (await alt.exists() ? alt : null);
    if (md == null) {
      throw StateError('源目录缺少 SKILL.md');
    }
    // R-SKILL-LINK：导入同样拒文件级链接（与 _loadFromFile 对齐）——
    // 否则链接指向的区外文件内容被 parse 且拷入全局目录。
    if (FileSystemEntity.isLinkSync(md.path)) {
      throw StateError('SKILL.md 是符号链接，已拒绝导入：${md.path}');
    }
    // C10：有界读（与扫描侧 _readSkillBoundedText 同口径，cap 1MB）。
    final mdText = await _readSkillBoundedText(md, 1024 * 1024);
    if (mdText == null) {
      throw StateError('SKILL.md 过大（>1MB），已拒绝导入');
    }
    final parsed = SkillMdParser.parse(
      mdText,
      directoryName: p.basename(src.path),
      strict: _strictParse,
    );
    // 路径穿越门禁：parsed.name 直接拼 dest 路径，非严格模式下 `../`、
    // 绝对路径可逃出 targetRoot，且此前先递归删 dest。仅允许规范名。
    if (!RegExp(r'^[a-z0-9]+(?:-[a-z0-9]+)*$').hasMatch(parsed.name)) {
      throw StateError('skill 名称不合法，仅允许小写字母/数字/单连字符：${parsed.name}');
    }
    final root = targetRoot ??
        _appGlobalSkillsDir ??
        (throw StateError('全局 skills 目录未就绪'));
    final dest = Directory(p.join(root, parsed.name));
    if (p.normalize(dest.path) != p.join(p.normalize(root), parsed.name) ||
        (!p.equals(p.normalize(root), p.normalize(dest.path)) &&
            !p.isWithin(p.normalize(root), p.normalize(dest.path)))) {
      throw StateError('skill 目标路径越界，已拒绝导入');
    }
    // D7：dest 及路径链符号链接门禁——下方 dest.delete(recursive)/_copyDir
    // 此前不查链接：预埋 `root/<name>` 软链指向区外目录时，删除删的是
    // 链接目标内容（区外任意目录被清空），拷贝经链把 skill 写出管控区
    // （TrustFall/SymJack 同口径）。dest 自身及 root→dest 路径链上任一
    // 段是 link 即拒。
    final normalizedRoot = p.normalize(root);
    final relSegs = p.split(
      p.relative(p.normalize(dest.path), from: normalizedRoot),
    );
    var chain = '';
    for (final seg in relSegs) {
      chain = chain.isEmpty ? seg : p.join(chain, seg);
      final probe = Directory(p.join(normalizedRoot, chain));
      try {
        if (FileSystemEntity.typeSync(probe.path, followLinks: false) ==
            FileSystemEntityType.link) {
          throw StateError(
              'skill 目标路径含符号链接，已拒绝导入：${probe.path}');
        }
      } on StateError {
        rethrow;
      } catch (_) {}
    }
    // 轮次1：src==dest（用户在文件选择器中选中应用全局目录内已存在的
    // 同名 skill 目录）此前先递归删 dest（=源）再拷已删源必抛错，
    // skill 数据全丢且无回滚。已在位：跳过删除与拷贝直接刷新加载。
    if (p.equals(p.normalize(src.path), p.normalize(dest.path))) {
      await refresh();
      final existing = _loadedAtPath(dest.path) ?? findByName(parsed.name);
      if (existing == null) {
        throw StateError('导入后未能加载 skill「${parsed.name}」');
      }
      return existing;
    }
    // E3：src 是 dest 的子孙时，下方 dest.delete(recursive) 会递归进入
    // src 连源一起删（拷贝时源已不存在必炸且 skill 数据全丢）。反向包含
    // 校验不满足即拒绝导入，保源目录完好。
    if (p.isWithin(p.normalize(dest.path), p.normalize(src.path))) {
      throw StateError(
          '源目录位于目标目录内部，拒绝导入以避免删除源目录：${src.path}');
    }
    // S4-12：反向包含同样拒绝——dest ⊂ src 时 _copyDir(src→dest) 把
    // 位于 src 子树内的 dest 当目标递归自拷贝，源数据自吞/膨胀。
    // 两个包含方向都拒，保源目录完好。
    if (p.isWithin(p.normalize(src.path), p.normalize(dest.path))) {
      throw StateError(
          '目标目录位于源目录内部，拒绝导入：${dest.path}');
    }
    if (await dest.exists()) {
      await dest.delete(recursive: true);
    }
    // R3-3：拷贝中止（总量门禁/IO 失败）时清理半拷贝残留，失败语义不留垃圾。
    try {
      await _copyDir(src, dest);
    } catch (_) {
      try {
        if (await dest.exists()) await dest.delete(recursive: true);
      } catch (_) {}
      rethrow;
    }
    await refresh();
    // D10：解析按目标目录路径而非按名——目标根恰为已注册扫描根时，
    // 源目录本身也会被扫成同名 skill 并与导入产物竞争（同 scope 先发现
    // 者保留，目录列举顺序不定）。此前 findByName 可能返回源目录那份
    // 影子 skill，调用方拿到的 id 指向源路径，后续 setEnabled 禁用/
    // 目录改名后的陈旧清理全部错位。导入契约即"导入目标根的副本"，
    // 必须返回 dest 路径上那份。
    final loaded = _loadedAtPath(dest.path) ?? findByName(parsed.name);
    if (loaded == null) {
      throw StateError('导入后未能加载 skill「${parsed.name}」');
    }
    return loaded;
  }

  /// 按目录路径在当前已加载列表中解析 skill（导入目标定位专用）。
  AgentSkill? _loadedAtPath(String dirPath) {
    final normalized = p.normalize(dirPath);
    for (final s in _skills) {
      if (p.equals(p.normalize(s.directoryPath), normalized)) return s;
    }
    return null;
  }

  /// 从单个 SKILL.md 文本导入（无附属文件）。
  /// 原子写：SKILL.md 走 tmp+rename，避免崩溃半写。
  Future<AgentSkill> importSkillMdText(
    String raw, {
    String? targetRoot,
  }) async {
    final parsed = SkillMdParser.parse(raw, strict: _strictParse);
    if (!RegExp(r'^[a-z0-9]+(?:-[a-z0-9]+)*$').hasMatch(parsed.name)) {
      throw StateError('skill 名称不合法，仅允许小写字母/数字/单连字符：${parsed.name}');
    }
    final root = targetRoot ??
        _appGlobalSkillsDir ??
        (throw StateError('全局 skills 目录未就绪'));
    final dest = Directory(p.join(root, parsed.name));
    if (p.normalize(dest.path) != p.join(p.normalize(root), parsed.name)) {
      throw StateError('skill 目标路径越界，已拒绝导入');
    }
    if (!await dest.exists()) {
      await dest.create(recursive: true);
    }
    final skillFile = File(p.join(dest.path, 'SKILL.md'));
    // 收敛：tmp 命名加随机后缀——此前仅微秒戳，同微秒并发导入同名 skill
    // 即互盖侧车。对齐 checkpoint/workspace_fs 原子写 nonce 口径。
    // 来源 Agent Skills 导入并发安全（openclaw skills install 同类语义）。
    final rand = _tmpRand.nextInt(1 << 32).toRadixString(36);
    final tmp = File(
      '${skillFile.path}.${DateTime.now().microsecondsSinceEpoch}-$rand.tmp',
    );
    await tmp.writeAsString(raw, flush: true);
    // R-ATOMIC-RETRY：重试 rename 不直写——SKILL.md 半写即 skill 解析失败。
    Object? renameError;
    for (final wait in [
      const Duration(milliseconds: 5),
      const Duration(milliseconds: 25),
      const Duration(milliseconds: 50),
      null,
    ]) {
      if (wait != null) await Future<void>.delayed(wait);
      try {
        await tmp.rename(skillFile.path);
        renameError = null;
        break;
      } catch (e) {
        renameError = e;
      }
    }
    if (renameError != null) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      throw StateError('skill 落盘 rename 失败：$renameError');
    }
    await refresh();
    // 同 importSkillDirectory 口径：按 dest 路径解析，避免目标根内
    // 同名影子 skill 抢先返回（findByName 顺序不定）。
    final loaded = _loadedAtPath(dest.path) ?? findByName(parsed.name);
    if (loaded == null) {
      throw StateError('导入后未能加载 skill「${parsed.name}」');
    }
    return loaded;
  }

  /// B3-3：从 MCP server 的 skills 资源（SEP-2640）导入 SKILL.md 文本到
  /// 应用全局目录。与 [importSkillMdText] 共用原子写/名称门禁/路径穿越
  /// 防护，差异仅两点：
  /// - frontmatter 的 metadata 下注入 `mcp-server: <serverName>` 保留来源
  ///   （规范要求 hosts 保留 server 身份；loadSkill 快照会带出该行）；
  /// - 文本来自远端 server，按不可信数据处理由调用方围栏，此处只做与
  ///   本地导入完全同构的校验（名称非法即拒，不含额外特权）。
  Future<AgentSkill> importSkillFromMcpText({
    required String serverName,
    required String skillUri,
    required String skillMdText,
    String? targetRoot,
  }) async {
    final withOrigin = _injectMcpOrigin(skillMdText, serverName, skillUri);
    final loaded = await importSkillMdText(withOrigin, targetRoot: targetRoot);
    return loaded;
  }
  /// 删除仅位于应用全局目录内的 skill（不删项目/兼容目录里的）。
  Future<bool> deleteAppGlobalSkill(AgentSkill skill) async {
    final appDir = _appGlobalSkillsDir;
    if (appDir == null) return false;
    final normalizedApp = p.normalize(appDir);
    final skillDir = p.normalize(skill.directoryPath);
    if (skillDir != p.join(normalizedApp, skill.name) &&
        !p.isWithin(normalizedApp, skillDir)) {
      return false;
    }
    // symlink 门禁：skillDir 若为外链，delete(recursive:true) 可能删出管控目录。
    try {
      if (FileSystemEntity.typeSync(skillDir, followLinks: false) ==
          FileSystemEntityType.link) {
        return false;
      }
    } catch (_) {
      return false;
    }
    final dir = Directory(skillDir);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    _disabledIds.remove(skill.id);
    await _persistDisabled();
    await refresh();
    return true;
  }

  /// 校验 skill 目录：缺 SKILL.md / 缺 description / allowed-tools 未知项告警。
  /// E5：生产链路暂无调用方（仅测试断言），标注 @visibleForTesting 说明
  /// 其定位，保持测试可用。
  @visibleForTesting
  static Future<List<String>> validateSkillDir(
    String dir, {
    Set<String>? knownTools,
  }) async {
    final out = <String>[];
    final d = Directory(dir);
    if (!await d.exists()) return ['目录不存在：$dir'];
    final md = File(p.join(d.path, 'SKILL.md'));
    final alt = File(p.join(d.path, 'skill.md'));
    final File? target = await md.exists()
        ? md
        : (await alt.exists() ? alt : null);
    if (target == null) {
      out.add('缺 SKILL.md');
      return out;
    }
    String raw;
    try {
      final bounded = await readSkillBoundedTextTop(target, 1024 * 1024);
      if (bounded == null) return ['SKILL.md 过大（>1MB），已拒绝'];
      raw = bounded;
    } catch (e) {
      return ['SKILL.md 不可读：$e'];
    }
    ParsedSkillMd parsed;
    try {
      // validateSkillDir 为静态工具方法：严格开关直接读 SettingsStore
      // （与 _restorePrefs 同口径），不依赖实例状态。
      var strict = false;
      try {
        strict = SettingsStore.instance.skillsStrictParse;
      } catch (_) {}
      parsed = SkillMdParser.parse(
        raw,
        directoryName: p.basename(d.path),
        strict: strict,
      );
    } catch (e) {
      return ['SKILL.md 解析失败：$e'];
    }
    if (parsed.description.trim().isEmpty) out.add('缺 description');
    final allowed = parsed.allowedTools;
    if (allowed != null && allowed.trim().isNotEmpty) {
      final tools = allowed
          .split(RegExp(r'[\s,;|]+'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final known = knownTools ?? knownToolNames;
      for (final t in tools) {
        var base = t;
        if (base.contains('(')) {
          base = base.substring(0, base.indexOf('('));
        }
        // 归一化套用与 allowedToolNames 相同的别名表：read/bash 等
        // 合法别名不再误报未知项。
        final norm = normalizeToolToken(base);
        if (norm == null) continue;
        if (norm.startsWith('mcp__')) continue;
        if (!known.contains(norm)) out.add('allowed-tools 未知项：$t');
      }
    }
    if (parsed.warning != null && parsed.warning!.isNotEmpty) {
      out.add(parsed.warning!);
    }
    return out;
  }

  /// 生成 skill 模板文本：含 frontmatter + 正文骨架。
  /// R15R3：模板去 TODO 占位——此前正文含 TODO，Agent 经 load_skill
  /// 可直接注入半成品指令。现给可用最小骨架，无 TODO 即投产。
  /// E5：同 validateSkillDir——生产链路暂无调用方，标注 @visibleForTesting。
  @visibleForTesting
  static String skillTemplate(String name) {
    final n = name.trim().isEmpty ? 'my-skill' : name.trim();
    return '---\nname: $n\ndescription: 一句话描述该 skill 的用途\nallowed-tools: read_file, edit_file\n---\n\n# $n\n\n## 用法\n\n- 补充触发条件与步骤\n';
  }
}
