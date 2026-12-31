import 'dart:async';
import 'dart:convert';
import 'dart:io'
    show
        Directory,
        File,
        FileSystemEntity,
        FileSystemEntityType,
        PathNotFoundException,
        Platform,
        pid;
import 'dart:math' show Random;

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../diagnostics/app_logger.dart';
import '../fs/landlock_sandbox.dart';
import '../fs/workspace_fs.dart';
import '../mcp/mcp_client.dart';
import '../mcp/mcp_config.dart';
import '../mcp/mcp_manager.dart';
import '../skills/skill_manager.dart';
// B5：run_evals 本地评测运行器（用例装载/打分/存档）。
import '../skills/skill_eval_runner.dart';
import '../skills/skill_model.dart';
// I6：web_search 执行层读 searxngUrl 设置（未配置即拒，schema 层未注册）。
import '../settings/settings_store.dart';
import '../version/checkpoint_store.dart';
import 'agent_goal_mode.dart' show GoalReport, GoalSpec, GoalStopReason;
import 'agent_runner.dart'
    show AgentMode, AgentQuestion, ApprovalAction, PendingApproval;
import 'agent_browser_tools.dart';
import 'agent_computer_tools.dart';
import 'agent_templates.dart';
import 'agent_tool_schemas.dart';
import 'agent_tools.dart';
import 'approval_gate.dart';
import 'command_process_manager.dart';
import 'external_content.dart';
import 'provider_config.dart';
import 'searxng_search.dart';
// F5：子 Agent 调研留痕（引用既有记录，不重跑）。
import 'subagent_research_store.dart';
part 'tool_registry_mcp.dart';
part 'tool_registry_sessions.dart';
part 'tool_registry_workspace.dart';
part 'tool_registry_untrusted.dart';
part 'tool_registry_skills.dart';
part 'tool_registry_schemas_status.dart';
part 'tool_registry_policy_rules.dart';
part 'tool_registry_approval_rules.dart';
part 'tool_registry_args.dart';
part 'tool_registry_execute.dart';
part 'tool_registry_computer.dart';
part 'tool_registry_exec_agent.dart';
part 'tool_registry_exec_command.dart';
part 'tool_registry_exec_read.dart';
part 'tool_registry_exec_terminal.dart';
part 'tool_registry_exec_web.dart';
part 'tool_registry_exec_write.dart';

/// 诊断读取回调：Registry 不直接依赖 UI 的 DiagnosticsStore，
/// 由 Runner 侧注入，get_diagnostics 走它读内存诊断。
/// 返回 null = 未挂载（无头/cron/测试），Registry 回退本地完整性检查。
typedef DiagnosticsReader = Future<String?> Function(String? path);

/// Hover 读取回调：由 Runner/编辑器侧注入，lsp_hover 走它读真实 hover。
typedef HoverReader = Future<String> Function(Map<String, dynamic> args);

/// 工具执行回调：Runner 侧传入子 Agent 调度与状态上报，Registry 不直接依赖 Runner。
typedef SubagentRunner =
    Future<AgentToolResult> Function({
      required String task,
      required List<String> files,
      required AiProviderConfig provider,
      required AiModelOption model,
      required String rootPath,
      required String sessionId,
      Set<String>? allowedTools,
      CommandProcessManager? processManager,
      List<String>? todos,
      // R7-S1：plan/research 透传——此前 mode 仅参数校验，执行侧不读，
      // plan 与 research 同行为空转。现透传 Runner，plan 加方案约束。
      String? mode,
      // R1-2：spawnId 透传——扇出超时按id精确取消，不按task文本误杀同名分支。
      String? spawnId,
      // E5-MODEL：子任务可指定模型 id（弱/强模型），Runner 侧按已启用模型解析。
      String? modelId,
      // G-R2-9：角色模板命中时的角色系统提示附加段（空=无角色模板）。
      String? promptAppendix,
      // T36：true=异步派生，立即返回 spawnId 不阻塞主流；结果由
      // poll_task 按 spawnId 取回。null/false 保持原同步阻塞语义。
      bool? async,
      // B1-2（Claude Code fork 模式）：true=子 Agent 任务前导附加父会话
      // 近期对话有界摘要（Runner 侧构建，UNTRUSTED 围栏内只读参考）。
      // 可选参数：既有实现（含测试桩）按函数子类型规则无需改动。
      bool? inheritContext,
      // E3：模板 permission deny 拒绝清单（写类工具名）——spawn 时生效于
      // 子代理工具注册/门禁层。可选参数：既有测试桩按函数子类型规则无需改动。
      Set<String>? deniedTools,
    });

/// B4：Goal mode 驱动回调（AgentRunner 侧注入生产适配，与 SubagentRunner
/// 同范式）：Runner 组装 GoalModeHooks——轮驱动=入站管线、验证命令=
/// Registry run_command 全链（沙箱+审批）、token=UsageLedger 当日累计、
/// 取消=审批门会话取消态。未注入时 set_goal 返回未启用占位。
typedef GoalModeDriver =
    Future<GoalReport> Function(GoalSpec spec, {String? sessionId});

/// 工具注册与分发：schema 组装 + 审批守卫 + 执行。
/// 从 AgentRunner 搬出，Runner 只保留编排循环，执行细节收敛到这里。
class ToolRegistry {
  ToolRegistry({
    required ApprovalGate gate,
    SubagentRunner? runSubagent,
    void Function(String? status)? onStatus,
    void Function(String? status, String sessionId)? onStatusWithSession,
    void Function(List<String> paths)? onFilesTouched,
    DiagnosticsReader? readDiagnostics,
    HoverReader? hoverReader,
    bool Function(String absolutePath)? fileDirtyCheck,
    bool Function()? restoreBusyCheck,
    int Function()? restoreGenCheck,
    // T37：模型自主切换模式（agent↔plan）回调，runner 注入以写自身
    // mode 字段；返回 bool 表示是否已应用。A1-1：第三参为所属会话 id，
    // Runner 按会话分桶写 mode，并行会话不互串（空 id 保持全局语义）。
    Future<bool> Function(String targetMode, String reason, String sessionId)?
    onSwitchMode,
    // T36：异步子 Agent 结果取回——Runner 注入以查自身 async 池。
    // 返回 null 表示该 taskId 不属于异步派生（继续走 bgTasks 旧路径）。
    // D2：resume=poll_task 的 resume 位；rootPath 供 Runner 定位
    // <root>/.my_ide/subagent_resume 快照目录（异步读盘，故回调为 FutureOr）。
    FutureOr<AgentToolResult?> Function(
      String taskId,
      String sessionId,
      String rootPath,
      bool resume,
    )?
    onPickAsyncSubagent,
    // B4：Goal mode 驱动回调（AgentRunner 注入，见 GoalModeDriver）。
    GoalModeDriver? runGoalMode,
  }) : _gate = gate,
       _runSubagent = runSubagent,
       _onStatus = onStatus,
       _onStatusWithSession = onStatusWithSession,
       _onFilesTouched = onFilesTouched,
       _readDiagnostics = readDiagnostics,
       _hoverReader = hoverReader,
       _fileDirtyCheck = fileDirtyCheck,
       _restoreBusyCheck = restoreBusyCheck,
       _restoreGenCheck = restoreGenCheck,
       _onSwitchMode = onSwitchMode,
       _onPickAsyncSubagent = onPickAsyncSubagent,
       _runGoalMode = runGoalMode;

  /// T37：mode 切换回调（AgentRunner 注入）。A1-1：附带会话 id。
  final Future<bool> Function(
    String targetMode,
    String reason,
    String sessionId,
  )?
  _onSwitchMode;

  /// T36：异步子 Agent 结果取回回调（AgentRunner 注入）。
  final FutureOr<AgentToolResult?> Function(
    String taskId,
    String sessionId,
    String rootPath,
    bool resume,
  )?
  _onPickAsyncSubagent;

  /// B4：Goal mode 驱动回调（AgentRunner 注入，见 [GoalModeDriver]）。
  final GoalModeDriver? _runGoalMode;

  final ApprovalGate _gate;
  final SubagentRunner? _runSubagent;
  final void Function(String? status)? _onStatus;
  final void Function(String? status, String sessionId)? _onStatusWithSession;
  final void Function(List<String> paths)? _onFilesTouched;
  final DiagnosticsReader? _readDiagnostics;
  final HoverReader? _hoverReader;

  /// 编辑器脏缓冲探测（绝对路径）：写入前发现用户正在编辑时强制人工确认。
  final bool Function(String absolutePath)? _fileDirtyCheck;

  /// R2-06 restore 互斥探针：UI 侧注入 checkpointStore.busy 与世代，
  /// 写盘前等待在途 restore，避免恢复与写盘竞态丢写。
  final bool Function()? _restoreBusyCheck;
  final int Function()? _restoreGenCheck;
  final CommandProcessManager _processManager = CommandProcessManager();
  final Map<String, AgentTools> _workspaceTools = {};

  /// R1-1（规则1#1）：工作区绑定 LRU 触点序列（队首=最久未用、队尾=最新
  /// 绑定）——_bindWorkspace 此前每次绑定即 dispose 其它全部工作区的
  /// AgentTools/浏览器工具，双工作区并行会话交替执行时 A 的一次工具调用
  /// 会把 B 在途的后台任务/终端杀掉（use-after-dispose）。现改为有界
  /// 缓存：非当前绑定项最多保留 [_kWorkspaceLruOtherMax] 个，逐出最久
  /// 未用者；被绑定的当前工作区永不被逐出。dispose()/dropWorkspace()
  /// 全清口径不变（同样要摘除本序列，防幽灵键占据配额）。
  static const int _kWorkspaceLruOtherMax = 4;
  final List<String> _workspaceLru = <String>[];

  final Map<String, AgentBrowserTools> _browserTools = {};
  final AgentComputerTools _computerTools = AgentComputerTools();

  /// 第8轮 测试钩子：computer 执行层实例（桩注入 runOverrideForTest 用）。
  @visibleForTesting
  AgentComputerTools get computerToolsForTest => _computerTools;

  /// 第8轮-B3 测试钩子：轮内 computer 配额计数（拒绝/取消不计额断言用）。
  @visibleForTesting
  int computerOpsForTest(String sessionId) => sessionId.isEmpty
      ? _computerOpsThisTurn
      : (_computerOpsBySession[sessionId] ?? 0);
  final List<({Object token, String label, String sessionId})> _statusStack =
      [];

  // 默认档位：除删除文件外全部自动审核（用户口径）。
  // 删除保持 ask；敏感路径写入/高危命令/仓库 hook 仍是强制确认或拒绝的安全底线。
  ApprovalAction approveCreateInside = ApprovalAction.auto;
  ApprovalAction approveCreateOutside = ApprovalAction.auto;
  ApprovalAction approveDelete = ApprovalAction.ask;
  ApprovalAction approveCommand = ApprovalAction.auto;
  ApprovalAction approveMcp = ApprovalAction.auto;
  ApprovalAction approveBrowser = ApprovalAction.auto;
  ApprovalAction approveFetch = ApprovalAction.auto;
  ApprovalAction approveReadOutside = ApprovalAction.auto;

  /// computer-use 本机操控档位：默认 ask（高危动作逐次确认）。
  /// 与 browser 写通道同口径：规则表可放行/拒绝，deny 永远优先。
  ApprovalAction approveComputer = ApprovalAction.ask;

  /// T-BYPASS：全部允许（绕过审批）总闸，与 ApprovalGate.bypassAllApproval
  /// 同键同默认（默认关，读取异常 fail-closed 到关）。开启即"完全访问"：
  /// 命令侧不再有任何硬门禁参与判定——IDE 状态目录、破坏性 denylist、
  /// 网络出口策略、verdict deny、规则 deny、轮内次数上限统统跳过，命令
  /// 原样执行；命令是否被挡只看用户开关，不由系统替用户判断。
  bool get approvalBypassAll {
    try {
      return SettingsStore.maybeInstance?.approvalBypassAll ?? false;
    } catch (_) {
      return false;
    }
  }

  /// #71 会话钉权限：会话开轮时钉入的审批档快照。
  /// 与 `_modeBySession ??=` 同范式——首次开轮把当前全局九档快照进本会话，
  /// 此后设置面板改全局档不再翻既有会话；快照缺失（旧会话/未开轮/测试）
  /// 回退全局档字段，行为与现状等价。key 为档位名，value 为钉入时档位。
  final Map<String, Map<String, ApprovalAction>> _sessionApprovalPolicy = {};

  /// 第8轮-C2：电脑控制执行参数（设置页"电脑控制"分组，loadSettings
  /// 经 _syncRegistryPolicy 注入，每次执行前同步到 AgentComputerTools）。
  bool computerAutoScreenshot = true;
  int computerShotSettleMs = AgentComputerTools.defaultShotSettleMs;
  int computerShotMaxEdge = AgentComputerTools.defaultShotMaxEdge;
  List<String>? computerBlockedApps;

  /// 电脑操控每轮次数上限（prefs agentComputerOpsPerTurn）；<=0 = 不限。
  /// 此前固定 [AgentComputerTools.turnLimitForTest]=20，动作多的交互会在
  /// 中途被拒且没有设置入口（"全部允许"本就不计数）。
  int computerOpsPerTurnLimit = AgentComputerTools.turnLimitForTest;

  /// 外部内容提级开关（untrusted 提级 auto→ask）：默认关闭。
  /// 读通道输出恒标 untrusted，提级恒开会把"全部自动审核"架空成处处弹窗；
  /// 需要注入防护时在设置里打开（agentUntrustedElevation）。
  bool untrustedElevation = false;

  /// E5-SWITCH 委派豁免开关（prefs agentSubagentExemptApproval，默认开）：
  /// 开=委派 spawn_subagent 直放、子 Agent 只读工具豁免逐工具审批
  /// （子代理无交互通道，逐工具弹窗不可行，落地为委派级豁免）；
  /// 关=每次委派先走一次主循环审批，批准后子代理只读执行。
  /// 来源 Zed v1.22.0 #64498、Cline 4.1.20 CHANGELOG。
  bool subagentExemptApproval = true;

  /// （测试可见）：endSessionLedger 注入抛错——run 收尾容错回归用
  /// （清理失败不得跳过会话解锁）。置 null 恢复正常路径。
  @visibleForTesting
  static void Function(String sessionId)? debugEndSessionLedgerForTest;

  /// 自动审批规则表（prefs agentAutoApprovalRules JSON）：
  /// 开源对齐项——Claude Code allow/ask/deny 前缀匹配、Continue allow/ask/exclude
  /// glob、Zed always_allow/always_deny 正则优先级、Roo allowedCommands 数组。
  /// 求值：deny 优先于一切 > ask > auto；无命中规则时回退全局档位。
  /// R9-1：权限模型文档化——对标 OpenCode permission（allow/ask/deny+
  /// 对象粒度，来源 https://opencode.ai/docs/de/permissions/ ，采纳 deny 优先
  /// 与子 Agent 级约束；不采纳整套权限引擎）与 Continue（来源
  /// https://docs.continue.dev/cli/tool-permissions ，采纳轻量可持久化规则表）。
  /// 本仓口径：八档全局（删文件默认 ask 其余 auto）+ 逐工具·路径规则（deny 优先）
  /// + 子 Agent 级 allowedTools 交集收紧；影子快照（checkpoint）与业务 git 解耦，
  /// 回滚不污染业务分支（对标 Roo checkpoints，来源
  /// https://roocodeinc.github.io/Roo-Code/features/checkpoints/ ）。
  List<AutoApprovalRule> autoApprovalRules = const [];

  /// G-R2-5：命令信任键规则落库键（与 agent_runner_settings loadSettings
  /// 读取同源，重启后规则经 loadSettings 恢复）。
  static const autoApprovalRulesPrefsKey = 'agentAutoApprovalRules';

  /// 规则匹配用的调用摘要：文件工具取路径，命令取命令文本，
  /// fetch_url/mcp 取参数 JSON 全文。
  /// 路径类参数的 haystack 归一：反斜杠→正斜杠。用户书写 deny/ask 规则
  /// 惯例用 `/` 分隔（POSIX 风格），Windows 原始路径为 `\`，不归一则
  /// 规则永不命中（copy_file from/to deny 失效，静默降级为逐次弹审）。
  static String _pathHaystack(String? raw) => (raw ?? '').replaceAll(r'\', '/');

  /// A5：browser_open html 模式的规则/审批摘要——html 本地渲染时 url
  /// 可省（agent_browser_tools_nav._open 口径，≤256KB），此前 detail 只取
  /// url 恒空串、_ruleHaystack 同口径，含 script/外链的 html 无法被
  /// ask/deny 规则命中也无从审阅。摘要含长度、是否含 script/外链与
  /// 头部片段：url 模式原样回传 url（口径不变）。
  static String browserOpenSummary(Map<String, dynamic> args) {
    final html = '${args['html'] ?? ''}'.trim();
    final url = '${args['url'] ?? ''}'.trim();
    // 高危参数可见标注：initScript 注入/证书旁路/Basic 凭据此前审批卡
    // 不可见（仅 url），用户在不知情下批准即等于放行注入面。
    final danger = <String>[
      if ('${args['initScript'] ?? ''}'.trim().isNotEmpty) '含 initScript 注入',
      if (args['certBypass'] == true) 'certBypass 证书旁路',
      if ('${args['basicAuthUser'] ?? ''}'.trim().isNotEmpty ||
          '${args['basicAuthPassword'] ?? ''}'.trim().isNotEmpty)
        '含 Basic 凭据',
    ];
    final dangerNote = danger.isEmpty ? '' : '（${danger.join('、')}）';
    if (html.isEmpty) return url.isEmpty ? dangerNote : '$url$dangerNote';
    final hasScript = html.contains('<script') || html.contains('javascript:');
    final hasExternal = RegExp(
      r'''(src|href)\s*=\s*["']?https?://''',
      caseSensitive: false,
    ).hasMatch(html);
    final head = html.length > 200 ? '${html.substring(0, 200)}…' : html;
    return 'html 本地渲染（${html.length} 字符${hasScript ? '，含 script' : ''}'
        '${hasExternal ? '，含外链' : ''}$dangerNote）：$head';
  }

  static String _ruleHaystack(String toolName, Map<String, dynamic> args) {
    switch (toolName) {
      case 'write_file':
      case 'edit_file':
      case 'delete_file':
      case 'make_dir':
      case 'set_executable':
      case 'read_media':
      case 'lsp_definition':
      case 'lsp_references':
        return _pathHaystack('${args['path'] ?? ''}');
      case 'semantic_search':
        return '${args['query'] ?? ''}';
      case 'move_file':
        return '${_pathHaystack('${args['from'] ?? args['path'] ?? ''}')} '
            '${_pathHaystack('${args['to'] ?? args['newPath'] ?? ''}')}';
      case 'copy_file':
        // 参数即 from/to（无 path）：拼双端供规则匹配，防 deny 规则永不命中。
        return '${_pathHaystack('${args['from'] ?? ''}')} '
            '${_pathHaystack('${args['to'] ?? ''}')}';
      case 'apply_patch':
        final patches = args['patches'];
        if (patches is List) {
          return patches
              .whereType<Map>()
              .map((e) => _pathHaystack('${e['path'] ?? ''}'))
              .join(' ');
        }
        return '';
      case 'run_command':
      case 'terminal_write':
        return '${args['command'] ?? args['input'] ?? ''}';
      case 'computer_click':
      case 'computer_move':
        return '${args['x'] ?? ''},${args['y'] ?? ''} ${args['button'] ?? ''}';
      case 'computer_drag':
        return '${args['x1'] ?? ''},${args['y1'] ?? ''} ${args['x2'] ?? ''},${args['y2'] ?? ''}';
      case 'computer_scroll':
        return '${args['direction'] ?? ''} ${args['amount'] ?? ''}';
      case 'computer_press':
        return '${args['key'] ?? ''}';
      case 'computer_type':
        return '${args['text'] ?? ''}';
      case 'computer_open':
        return '${args['target'] ?? ''}';
      case 'fetch_url':
        return '${args['url'] ?? ''}';
      case 'web_search':
        // I6：web_search 规则摘要取查询词（与 semantic_search 同口径），
        // deny 规则按关键词可命中。
        return '${args['query'] ?? ''}';
      case 'browser_open':
        // A5：html 模式 url 可省——haystack 改取 html 摘要（长度/script/
        // 外链特征/头部片段），含 script 的 html 才能被 outside 类规则命中。
        return browserOpenSummary(args);
      case 'browser_eval':
        return '${args['js'] ?? ''}';
      case 'browser_click':
        return '${args['selector'] ?? ''}';
      case 'browser_fill':
        // R20-F5：批量填表审批摘要——逐字段目标与文本可见（与单字段同
        // 口径展示 text，用户可审阅将填内容）。
        final fillFields = args['fields'];
        if (fillFields is List && fillFields.isNotEmpty) {
          final sels = fillFields
              .whereType<Map>()
              .map((m) => '${m['selector'] ?? m['ref'] ?? '?'}')
              .take(10)
              .join(', ');
          return '批量 ${fillFields.length} 字段：$sels';
        }
        return '${args['selector'] ?? ''} ${args['text'] ?? ''}';
      case 'browser_route':
        return '${args['action'] ?? ''} ${args['pattern'] ?? ''}';
      case 'browser_cookies':
        return '${args['action'] ?? ''} ${args['name'] ?? ''} ${args['url'] ?? ''} ${args['domain'] ?? ''}';
      case 'browser_permissions':
        return '${args['action'] ?? ''} ${args['origin'] ?? ''}';
      default:
        try {
          return jsonEncode(args);
        } catch (_) {
          return '$args';
        }
    }
  }

  /// 命令沙箱偏好：prefs agentSandboxMode，'docker' 时 run_command 走 docker 包裹。
  /// R4-Ext4 Codex三档：read-only=拒一切写/联网命令，
  /// workspace-write=越界写拒，full=本地直跑（审批门禁仍在）。
  /// https://openai.claude-world.com/guides/sandbox-approvals-network/
  /// G7（Gemini CLI v0.36 原生 Seatbelt / Codex 沙箱对照）：'seatbelt' 档
  /// 以 `sandbox-exec -f <profile>` 包装单次 run_command——deny-default
  /// profile 文本可审计（工作区可读写、系统只读、禁网），默认关闭、
  /// 设置可选开启；作为 Docker 缺席时的 macOS 本机中间档。
  /// 仅覆盖单次 run_command：常驻终端/后台命令在沙箱开启期一律拒绝
  /// （与 docker 档同口径）。注意：设置 UI 无沙箱档位面板（后端直读
  /// prefs agentSandboxMode），'seatbelt' 经同 key 流转，无需改存储。
  /// F1：'landlock' 档——Linux 原生档（Landlock LSM，dart:ffi 绑定，
  /// fork 子进程内 restrict，见 lib/fs/landlock_sandbox.dart），仅包裹
  /// 单次 run_command，常驻终端/后台拒绝；平台/内核不支持时按现有
  /// 本地通道降级执行，输出与审批弹窗均标注"landlock 不可用已降级"
  /// （不静默）；探测通过后运行时失败仍 fail-closed 拒绝不裸跑。
  String sandboxMode = 'local';

  /// B8：角色档执行层策略（Runner 每轮从 activeProfile 同步；schema 层
  /// 收窄之外的双重保险——防幻觉/越权直调绕过 schema 过滤）。
  /// profileAllowedTools：白名单执行层兜底（load_skill/switch_mode 豁免）。
  /// profileFileRegex：文件范围正则（对工作区相对路径），写类工具目标
  /// 必须命中，否则拒绝；解析失败按不限制处理（warn 可观测，审批仍兜底）。
  Set<String>? profileAllowedTools;
  RegExp? _profileFileRegexRe;
  String? _profileFileRegexRaw;
  String? profileLabel;

  /// 同步 fileRegex 并预编译（失败降级为不限制，不阻断主流程）。
  set profileFileRegexRaw(String? raw) {
    final trimmed = (raw == null || raw.trim().isEmpty) ? null : raw.trim();
    _profileFileRegexRe = null;
    _profileFileRegexRaw = null;
    if (trimmed == null) return;
    try {
      _profileFileRegexRe = RegExp(trimmed);
      _profileFileRegexRaw = trimmed;
    } catch (e) {
      try {
        AppLogger.instance.warn(
          'agent',
          '角色档 fileRegex「$trimmed」解析失败，本次按不限制处理：$e',
        );
      } catch (_) {}
    }
  }

  String? get profileFileRegexRaw => _profileFileRegexRaw;

  /// B8（测试可见）：工作区相对路径是否命中当前档文件范围。
  bool profilePathAllowedForTest(String relPath) {
    final re = _profileFileRegexRe;
    if (re == null) return true;
    final norm = relPath
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'^\./'), '');
    return re.hasMatch(norm);
  }

  /// B8：文件范围约束覆盖的写类工具（读类不限制；run_command 的命令文本
  /// 无法可靠提取路径，不做范围匹配——审批门禁照常兜底）。
  static const Set<String> _profileWriteTools = {
    'write_file',
    'edit_file',
    'apply_patch',
    'delete_file',
    'move_file',
    'copy_file',
    'make_dir',
  };

  /// B8：从写类工具参数提取目标路径（工作区相对路径口径）。
  /// move/copy 双端（from/to）都算目标：源在范围外同样拒绝（防把范围外
  /// 文件搬进来绕过读前写门禁）。
  static List<String> _profileTargetPathsOf(
    String toolName,
    Map<String, dynamic> args,
  ) {
    if (toolName == 'apply_patch') return _patchPaths(args);
    final keys = (toolName == 'move_file' || toolName == 'copy_file')
        ? const ['from', 'to', 'path', 'newPath', 'dest']
        : const ['path'];
    return [
      for (final k in keys)
        if (args[k] is String && '${args[k]}'.trim().isNotEmpty)
          '${args[k]}'.trim(),
    ];
  }

  /// R4-Ext4测试可见：三档合法值校验。
  static bool isValidSandboxModeForTest(String v) =>
      v == 'read-only' ||
      v == 'workspace-write' ||
      v == 'full' ||
      v == 'local' ||
      v == 'docker' ||
      v == 'seatbelt' ||
      v == 'landlock';

  // ---------------------------------------------------------------------------
  // G7：macOS Seatbelt 沙箱档（sandbox-exec deny-default，profile 文本可审计）。
  // 对照 Gemini CLI v0.36 原生 Seatbelt、Codex 沙箱。默认关闭（sandboxMode
  // 停留 'local'），设置项 agentSandboxMode 增 'seatbelt' 选项后开启。
  // ---------------------------------------------------------------------------

  /// G7测试可见：seatbelt 档命中判定（精确匹配，其余值回退既有档语义）。
  static bool isSeatbeltModeForTest(String? raw) =>
      (raw ?? '').trim().toLowerCase() == 'seatbelt';

  /// G7：平台能力判定（测试注入点——非 macOS 分支在任何平台均可复现）。
  /// null = 按真实平台；false = 强制视为不支持（显式失败不静默降级）。
  static bool? seatbeltPlatformSupportedForTest;

  /// G7：sandbox-exec 存在性判定（测试注入点）。null = 按真实探测。
  static bool? seatbeltExecAvailableForTest;

  static final Random _seatbeltRng = Random.secure();

  /// G7：sandbox-exec 可用性探测（macOS 固定落点 /usr/bin/sandbox-exec；
  /// 缺失时由调用方显式失败，不静默降级）。
  static bool seatbeltExecutableExists() {
    try {
      return File('/usr/bin/sandbox-exec').existsSync();
    } catch (_) {
      return false;
    }
  }

  /// G7（纯函数）：deny-default Seatbelt profile 文本生成，独立可测。
  /// 基线：(deny default) 兜底；进程执行/fork 放行（命令运行前提，写面由
  /// file-write 收敛）；读取面放行 file-read*（系统 + 工作区可读，无写授权
  /// 即系统实效只读）；工作区（rootPath 子树，含 /tmp、/var 符号链接的
  /// /private 规范变体）读写；/dev/null 丢弃型放行（`2>/dev/null` 常见
  /// 用法，非落盘语义）；(deny network*) 禁网（对照 docker run
  /// --network none）。文本落盘可审计。
  ///
  /// 注（macOS 26+ 实测）：按路径枚举系统只读（/usr/bin、/bin、/sbin、
  /// /usr/lib、/System、/Library 等子路径集）会使系统二进制 execvp 失败
  /// （Operation not permitted，cryptex/dyld 共享缓存读取路径不可穷举），
  /// 故读取面放行 file-read*、写面仅工作区——安全边界（写不得出区 +
  /// 禁网）不变，与 Gemini CLI v0.36 原生 Seatbelt 同口径。
  static String seatbeltProfileFor(String rootPath, {EgressPolicy? egress}) {
    // Seatbelt 语法用双引号包路径：反斜杠/双引号转义，防 profile 注入
    // （恶意项目根名闭合子路径表达式放宽写面）。
    String quote(String v) => v.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
    final writeAllows = _seatbeltRootSubpaths(
      rootPath,
    ).map((v) => '(allow file-write* (subpath "${quote(v)}"))').join('\n');
    final networkSection = _seatbeltNetworkSection(egress, quote);
    return '''
(version 1)
(deny default)

;; G7 Seatbelt 沙箱档：deny-default 基线，本文件为生成文本，可审计。
;; 能力面：工作区内读写 + 系统只读（读取放行、无写授权）+ 进程执行；网络段见下。

;; 进程：执行与 fork（命令运行前提；可写面由下方 file-write 收敛）。
(allow process-exec)
(allow process-fork)
(allow process-info*)

;; 读取面：系统（/usr/bin、/bin、/sbin、/usr/lib、/System、/Library 等）
;; 与工作区可读；不按路径枚举（macOS 26+ 枚举子路径会使系统二进制
;; execvp 失败，见函数注），无写授权即系统实效只读。
(allow file-read*)

;; 工作区读写（rootPath 子树，含符号链接规范变体）。
$writeAllows

;; 丢弃型设备：`2>/dev/null` 常见用法，非文件落盘语义，放行。
(allow file-write* (subpath "/dev/null"))

;; 网络段（H3 出口策略；未配置 = 全禁，配置后按 allow/deny 生成）。
$networkSection
''';
  }

  /// H3-c：seatbelt 网络段生成（现有 G7 档已用 sandbox-exec，按任务书
  /// 落地 allow/deny 子句）。三种形态：
  /// - 未配置（两表均空）：`(deny network*)` 全禁（现状，回归零变化）。
  /// - allow 非空：仅放行 allow 主机（host-only 条目展开 80/443 + 显式
  ///   端口；通配条目无法表达为 remote ip 过滤器，跳过——预检层仍生效），
  ///   其余出站由 (deny default) 兜底；mDNS unix-socket 放行（macOS 域名
  ///   解析走 /var/run/mDNSResponder，不放行则 allow 主机名解析本身失败）。
  /// - allow 空 deny 非空：deny 子句置于宽放行之前（first-match 与
  ///   deny 优先两种引擎语义下均正确），仅拦截 deny 主机。
  /// 主机名条目由 sandbox-exec 装载 profile 时解析；解析失败 = profile
  /// 编译失败 = 命令显式失败（fail-closed，不静默放宽）。
  static String _seatbeltNetworkSection(
    EgressPolicy? egress,
    String Function(String) quote,
  ) {
    if (egress == null || !egress.configured) {
      return ';; 禁网：所有网络操作拒绝（对照 docker run --network none）。\n(deny network*)';
    }
    final mdns = <String>[
      '(allow network-outbound (remote unix-socket '
          '(path-literal "/private/var/run/mDNSResponder")))',
      '(allow network-outbound (remote unix-socket '
          '(path-literal "/var/run/mDNSResponder")))',
    ];
    final lines = <String>[];
    if (egress.allow.isEmpty) {
      lines.add(';; H3 出口策略 deny 黑名单模式：先精确 deny 下列主机，再放行其余出站。');
      for (final t in egress.seatbeltDenyRefs()) {
        final filter = t.port == null
            ? '"${quote(t.host)}"'
            : '"${quote(t.host)}:${t.port}"';
        lines.add('(deny network-outbound (remote ip $filter))');
      }
      lines.add('(allow network-outbound (remote ip))');
    } else {
      lines.add(
        ';; H3 出口策略 allow 白名单模式：仅放行下列主机端口，其余由 '
        '(deny default) 兜底；deny 域名由命令预检层承担。',
      );
      for (final t in egress.seatbeltAllowRefs()) {
        lines.add(
          '(allow network-outbound (remote ip "${quote(t.host)}:${t.port}"))',
        );
      }
    }
    return [...lines, ...mdns].join('\n');
  }

  /// G7：工作区写允许子路径集——词法绝对路径 + realpath（符号链接解析，
  /// seatbelt 按规范路径判定）+ macOS /tmp→/private/tmp、/var→/private/var
  /// 双发变体，防允许面静默落空。
  static List<String> _seatbeltRootSubpaths(String rootPath) {
    // Seatbelt profile 是 macOS 专属 POSIX 文本：路径必须按 posix 语境规整，
    // 用平台语境（Windows 的 p.normalize/absolute）会把 /tmp/... 变成
    // C:\tmp\...，subpath 双发变体静默落空、profile 断言在 Windows CI 必挂。
    final out = <String>[];
    void add(String cand) {
      if (cand.isEmpty) return;
      final v = p.posix.normalize(p.posix.absolute(cand));
      if (!out.contains(v)) out.add(v);
    }

    add(rootPath);
    try {
      final lex = p.posix.normalize(p.posix.absolute(rootPath));
      // realpath 仅对真实存在的路径解析符号链接（seatbelt 按规范路径判
      // 定）。词法路径不存在时不得让 realpath 逐级向上拼存在父目录——
      // Windows 上 '/tmp/x' 会被当前盘符根拼出 'D:\tmp\x' 伪路径混进
      // profile（写侧语义对 seatbelt 档生成无意义，/tmp、/var、/etc 的
      // 规范变体由下方 special-case 覆盖，不依赖 realpath）。
      if (FileSystemEntity.typeSync(lex, followLinks: false) !=
          FileSystemEntityType.notFound) {
        add(WorkspaceFs.realpathOf(lex));
      }
    } catch (_) {}
    final extra = <String>[];
    for (final v in out) {
      for (final s in const ['/tmp', '/var', '/etc']) {
        if (v == s) {
          extra.add('/private$s');
        } else if (v.startsWith('$s/')) {
          extra.add('/private$s${v.substring(s.length)}');
        }
      }
    }
    for (final e in extra) {
      add(e);
    }
    return out;
  }

  /// G7（纯函数）：POSIX sh 单引号转义（'\'' 模式）——payload 含单引号/
  /// 元字符时经 /bin/sh -c 原样执行。
  static String seatbeltShellQuoteForTest(String s) {
    final buf = StringBuffer("'");
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (c == "'") {
        buf.write("'\\''");
      } else {
        buf.write(c);
      }
    }
    buf.write("'");
    return buf.toString();
  }

  /// G7（纯函数）：sandbox-exec 包装命令串——以 `sandbox-exec -f <profile>`
  /// 开头，payload 经 /bin/sh -c 原样进入沙箱执行（由调用方走既有 shell
  /// 通道，超时/进程组追杀沿用 _runCommand 机制）。
  static String seatbeltWrapCommandForTest(
    String command,
    String profilePath,
  ) =>
      'sandbox-exec -f ${seatbeltShellQuoteForTest(profilePath)} '
      '/bin/sh -c ${seatbeltShellQuoteForTest(command)}';

  /// G7：profile 文本落盘（系统临时目录——.my_ide 路径会被 hitsIdeStateDir
  /// 命令护栏误伤，且落工作区会污染快照 diff，故按任务书备选口径落 tmp），
  /// 文件名带 pid+微秒+随机 nonce（与全库原子写统一模式），执行后由调用方删除。
  static Future<File> writeSeatbeltProfileFileForTest(
    String rootPath, {
    EgressPolicy? egress,
  }) async {
    final name =
        'my-ide-seatbelt-$pid-${DateTime.now().microsecondsSinceEpoch}-'
        '${_seatbeltRng.nextInt(1 << 32).toRadixString(36)}.sb';
    final f = File(p.join(Directory.systemTemp.path, name));
    await f.writeAsString(
      seatbeltProfileFor(rootPath, egress: egress),
      flush: true,
    );
    return f;
  }

  // ---------------------------------------------------------------------------
  // F1：Linux Landlock 沙箱档（lib/fs/landlock_sandbox.dart）。与 G7 seatbelt
  // 同型：平台/内核探测注入点 + 门禁显式拒绝不静默降级。绑定层 FFI 实现在
  // 非 Linux 平台全短路，macOS 单测可安全走注入/拒绝路径。
  // ---------------------------------------------------------------------------

  /// F1测试可见：landlock 档命中判定（精确匹配，其余值回退既有档语义）。
  static bool isLandlockModeForTest(String? raw) =>
      (raw ?? '').trim().toLowerCase() == 'landlock';

  /// F1：平台能力判定（测试注入点——非 Linux 分支在任何平台均可复现）。
  /// null = 按真实平台（Platform.isLinux）；false = 强制视为不支持。
  static bool? landlockPlatformSupportedForTest;

  /// F1：libc 绑定注入点（测试注入假实现，绝不真调 syscall）。
  /// null = 用真实 LandlockFfiSyscalls（非 Linux 全短路，探测必失败）。
  static LandlockSyscalls? landlockSyscallsForTest;

  /// F1：门禁探测——返回 null 表示可用，否则为拒绝理由（留日志）。
  static String? landlockProbeRefusalForTest() {
    final syscalls = landlockSyscallsForTest ?? LandlockFfiSyscalls();
    return LandlockSandbox.probeRefusalReason(syscalls: syscalls);
  }

  /// B1：工具风险分层（OpenHands confirm_risky / SWE-agent InteractiveAgent
  /// 口径，https://docs.openhands.dev/sdk/guides/security ）——HIGH 档工具
  /// （本机操控动作 + 交互式浏览器写操作）即使全局审批设为 auto 也强制人审，
  /// 不再"computer_click 与读文件同级无感放行"；只读观测工具（截图/读取/
  /// 列表/控制台）维持 LOW：全局 auto 默认 + 30 天 allowlist 可放行具体项，
  /// deny 规则不变仍优先。显式 per-tool·path 规则（用户显式配置的粒度更大）
  /// 优先于分层。
  static const highRiskTools = <String>{
    // 本机操控动作（computer_screenshot 只读观测，留 LOW）。
    'computer_click',
    'computer_move',
    'computer_drag',
    'computer_scroll',
    'computer_press',
    'computer_type',
    'computer_open',
    'computer_key',
    // 第8轮-B1：批量动作含点击/键入等子动作，同列 HIGH 强制人审。
    'computer_batch',
    // 交互式浏览器写操作（read/snapshot/console/network/status 留 LOW）。
    'browser_click',
    'browser_fill',
    'browser_select',
    'browser_upload',
    'browser_drag',
    // 20h/20j：触屏注入/窗口控制与 click 同级页面写操作，HIGH 强制人审。
    'browser_touch',
    'browser_window',
    'browser_press',
    'browser_eval',
    // G-B4/G-B11：cookie 写与权限授予影响登录态/页面 API 可用性
    // （全局 auto 下也不应无感放行），归 HIGH 强制人审；get 在
    // Registry 侧走只读快通道，不受本档影响。
    'browser_cookies',
    'browser_permissions',
    // G3：登录态导入整体改写 cookie/storage（等同 cookie set 批量版），
    // 归 HIGH 强制人审；export/coverage/heap_diff 只读标记走读通道。
    'browser_storage_import',
    // A4：highRiskTools 对齐写通道清单（_execBrowserWrite 的 case 组）
    // attach/route/record/trace/download_dir/geolocate/viewport/emulate/
    // user_agent/close_target/go_back/stop_loading/switch/highlight 此前
    // 不在本表，approveBrowser 默认 auto + LOW 档下这些有副作用的写通道
    // 工具被静默 auto 直行；补齐后全局 auto 也强制人审。
    'browser_attach',
    'browser_route',
    'browser_record',
    'browser_trace',
    'browser_download_dir',
    'browser_geolocate',
    'browser_viewport',
    'browser_emulate',
    'browser_user_agent',
    'browser_close_target',
    'browser_go_back',
    'browser_stop_loading',
    'browser_switch',
    'browser_highlight',
    // 第6轮-B4：reload 补入——写通道（exec_web case 组）、_skillRiskTools
    // 与沙箱拦截清单均已含它，此前唯 highRiskTools 遗漏：默认
    // approveBrowser=auto + LOW 档下 reload 是唯一无强制人审的浏览器
    // 写操作（会重载页面并清 console/网络缓冲，有可观测副作用）。
    'browser_reload',
    // 本轮 C1：browser_open 可带 initScript 注入/certBypass/Basic 凭据，
    // 与 eval 同级页面写；scroll/hover/dialog 同为交互写通道（此前唯
    // highRiskTools 遗漏，applyRiskFloor 不抬升、approveBrowser=auto
    // 默认档静默直放）。补齐后全局 auto 也强制人审。
    'browser_open',
    'browser_scroll',
    'browser_hover',
    'browser_dialog',
  };

  /// B1 测试可见：档位查询（high=强制人审档）。
  static bool isHighRiskToolForTest(String toolName) =>
      highRiskTools.contains(toolName);

  /// B1：风险下限抬升——global auto + HIGH 档 → ask；显式规则、LOW 档、
  /// deny/ask 原样返回。在 _elevateIfUntrusted/_elevateIfSkillRisk 之前调用，
  /// 使抬升后的值继续参与不可信/技能提级链。
  static ApprovalAction applyRiskFloor(
    ApprovalAction action,
    String toolName, {
    bool explicitRule = false,
  }) {
    if (explicitRule) return action;
    if (action == ApprovalAction.auto && isHighRiskToolForTest(toolName)) {
      return ApprovalAction.ask;
    }
    return action;
  }

  /// F4：内建命令 denylist（对齐 Roo Code auto-approving-actions）——
  /// 优先于用户规则表/全局档位/信任键求值：破坏性/不可逆命令命中即拒
  /// （deny），提权与会话副作用命令强制人工（ask）。用户不能给
  /// `rm -rf /` 配 auto。返回 null=未命中（走既有档位/规则求值）。
  static ApprovalAction? commandDenylistAction(String command) {
    final c = command.trim();
    if (c.isEmpty) return null;
    final lower = c.toLowerCase();
    // ── deny 档：不可逆破坏性命令 ──
    // 递归强删系统根/家目录/关键系统目录（词法逐个目标判，`rm -rf /tmp/x`
    // 这类正常清理不误伤）。
    final rm = RegExp(
      r'''\brm\s+-[a-z]*[rf][a-z]*\s+(.*)$''',
    ).firstMatch(lower);
    if (rm != null) {
      final targets = rm.group(1)!.trim().split(RegExp(r'\s+'));
      const fatalTargets = {
        '/',
        '/*',
        '~',
        '~/*',
        r'$home',
        r'$home/*',
        '/home',
        '/etc',
        '/usr',
        '/bin',
        '/sbin',
        '/var',
        '/boot',
        '/lib',
        '/opt',
        '/system',
      };
      for (final t in targets) {
        final bare = t.replaceAll('"', '').replaceAll("'", '');
        if (fatalTargets.contains(bare)) return ApprovalAction.deny;
      }
    }
    // fork bomb（符号型分词匹配不可靠，按字面子串）。
    if (lower.contains(':|:&') || lower.contains(':(){')) {
      return ApprovalAction.deny;
    }
    // 文件系统格式化/设备直写。
    if (RegExp(r'\bmkfs(\.[a-z0-9]+)?\b').hasMatch(lower)) {
      return ApprovalAction.deny;
    }
    if (RegExp(r'\bdd\b[^|]*\bof=/dev/').hasMatch(lower)) {
      return ApprovalAction.deny;
    }
    if (RegExp(r'\b(shred|wipefs)\b[^|]*/dev/').hasMatch(lower)) {
      return ApprovalAction.deny;
    }
    if (lower.contains('diskutil erase')) {
      return ApprovalAction.deny;
    }
    // 递归放开系统根权限位（chmod 777 / 类；/tmp 等普通目标不误伤）。
    if (RegExp(
      r'\bchmod\b[^;&|]*\b(777|666|a\+rwx)\b[^;&|]*?(\s|^)(/\*?|~|\$home)(\s|$)',
    ).hasMatch(lower)) {
      return ApprovalAction.deny;
    }
    // ── ask 档：提权/系统级副作用 ──
    const askPatterns = [
      'sudo',
      'su',
      'shutdown',
      'reboot',
      'halt',
      'poweroff',
      'systemctl',
      'service',
      'launchctl',
      'crontab',
      'visudo',
      'passwd',
      'useradd',
      'usermod',
      'userdel',
      'groupadd',
    ];
    for (final pattern in askPatterns) {
      if (AutoApprovalRule.matchCommand(pattern, c).hit) {
        return ApprovalAction.ask;
      }
    }
    return null;
  }

  /// F4：受保护文件路径（写类强制 ask）：包管理器清单/锁文件、构建编排、
  /// 容器定义——被 Agent 改写即改变依赖解析与执行语义（供应链劫持面）。
  /// 命中即 ask（deny 优先语义不变：deny 档命中的路径仍直接拒）。
  /// [paths] 可含相对/绝对路径；apply_patch 传全部涉及路径。
  static bool protectedWritePathsHit(List<String> paths) {
    const protectedNames = {
      'package.json',
      'package-lock.json',
      'npm-shrinkwrap.json',
      'yarn.lock',
      'pnpm-lock.yaml',
      'pubspec.yaml',
      'pubspec.lock',
      'requirements.txt',
      'pyproject.toml',
      'poetry.lock',
      'pipfile',
      'pipfile.lock',
      'setup.py',
      'setup.cfg',
      'go.mod',
      'go.sum',
      'cargo.toml',
      'cargo.lock',
      'gemfile',
      'gemfile.lock',
      'composer.json',
      'composer.lock',
      'build.gradle',
      'build.gradle.kts',
      'settings.gradle',
      'settings.gradle.kts',
      'pom.xml',
      'makefile',
      'justfile',
      'dockerfile',
      'docker-compose.yml',
      'docker-compose.yaml',
      'compose.yml',
      'compose.yaml',
      'containerfile',
    };
    for (final raw in paths) {
      if (raw.trim().isEmpty) continue;
      final norm = raw.replaceAll('\\', '/');
      final base = norm.split('/').last.toLowerCase();
      if (protectedNames.contains(base)) return true;
      // Dockerfile 无扩展名常见变体（dockerfile.dev 等同样纳入）。
      if (base.startsWith('dockerfile')) return true;
      if (base.startsWith('docker-compose.')) return true;
    }
    return false;
  }

  /// R4-Ext4：read-only下写/联网工具直接拒绝（OS级读写域参数层）。
  static bool isSandboxBlockedToolForTest(String mode, String toolName) {
    // 归一（C9）：直写路径的大小写/空白变体同样命中只读拦截。
    if (mode.trim().toLowerCase() != 'read-only') return false;
    const blocked = {
      'write_file',
      'edit_file',
      'apply_patch',
      'delete_file',
      'move_file',
      'copy_file',
      'make_dir',
      'set_executable',
      'run_command',
      'terminal_create',
      'terminal_write',
      'terminal_poll',
      'terminal_kill',
      'fetch_url',
      // I6：web_search 走网络，read-only 沙箱同 fetch_url 一并拒绝。
      'web_search',
      // R3-浏览器写入口同样拒：点击/输入/eval/reload 会改远端或本机页状态，
      // 此前 read-only 仅拒 open/eval/click/fill，reload/geolocate/switch
      // 仍可改页穿透只读语义。兜底 browser_ 前缀全部拒，新增即收敛。
      'browser_open',
      'browser_eval',
      'browser_click',
      'browser_fill',
      'browser_reload',
      'browser_geolocate',
      'browser_switch',
      'browser_screenshot',
      // R5-04：新交互同样拒——read-only下drag/select/upload/press/scroll/
      // hover/dialog/downloadDir/frames此前仅靠browser_前缀兜底，
      // 现枚举补齐显式可审计。
      'browser_drag',
      'browser_select',
      'browser_upload',
      'browser_press',
      'browser_scroll',
      'browser_hover',
      'browser_dialog',
      'browser_download_dir',
      // 20h/20j：read-only 下触屏注入/窗口控制同样拒绝（显式枚举可审计）。
      'browser_touch',
      'browser_window',
      'browser_wait',
      'browser_frames',
      // computer-use 本机操控：read-only 下一律拒（与浏览器写入口同口径）。
      'computer_screenshot',
      'computer_click',
      'computer_move',
      'computer_drag',
      'computer_scroll',
      'computer_press',
      'computer_type',
      'computer_open',
    };
    if (blocked.contains(toolName)) return true;
    // 纵深：枚举外新增 browser_*/computer_* 同样拒（与子 Agent blockedTools 同口径）。
    return toolName.startsWith('browser_') || toolName.startsWith('computer_');
  }

  /// 本轮已摄入网页/MCP 等外部数据后，写入与命令强制逐次审批。
  /// 跨轮持久：上一轮摄入的外部数据同样不可信，新轮开始时按历史消息
  /// 回填（Runner.run 入口调用 seedUntrustedFromHistory），防跨轮注入提级失效。
  /// 按会话分桶：并行 A 先见外部数据只提级 A，B 不受影响；
  /// 空 sessionId 走全局兜底（旧单测/异常路径）。
  bool untrustedSeenThisTurn = false;
  final Map<String, bool> _untrustedBySession = {};

  /// 常驻终端写限流：同一 turn 内 terminal_write 超过上限直接拒绝。
  /// R6-02：并行下按 sessionId 分账（OpenClaw session键lane口径），
  /// A 幻觉耗尽不再占用 B 额度；空 sessionId 走全局兜底（旧单测/异常路径）。
  final Map<String, int> _terminalWritesBySession = {};
  int _terminalWritesThisTurn = 0;

  /// R3-01：轮内审批打扰上限。terminal_write 已有 32/轮，此前 ask_question/
  /// run_command/browser 写通道无轮内上限，幻觉循环可高频弹审批。
  /// 与 beginTurn 同口径每轮清零；耗尽后直接拒绝不弹窗（背压预期行为）。
  /// R6-02：同上按 sessionId 分账。
  final Map<String, int> _asksBySession = {};
  final Map<String, int> _runCommandsBySession = {};
  final Map<String, int> _browserWritesBySession = {};
  int _asksThisTurn = 0;
  int _runCommandsThisTurn = 0;
  int _browserWritesThisTurn = 0;

  /// computer-use 本机操控轮内上限 20/轮（与 browser 写通道同口径），
  /// 按 sessionId 分账（A 耗尽不占 B 额度）。
  final Map<String, int> _computerOpsBySession = {};
  int _computerOpsThisTurn = 0;

  /// B6：fetch_url 轮内上限 20/轮（run_command/browser 写同口径）——
  /// 此前无轮内上限，幻觉循环可无限抓取外网。按 sessionId 分账
  /// （A 耗尽不占 B 额度），空 sessionId 走全局兜底（旧单测/异常路径）。
  final Map<String, int> _fetchesBySession = {};
  int _fetchesThisTurn = 0;

  /// R1-2（规则1#2）：MCP 只读工具轮内上限（与 fetch 20/轮同口径）——
  /// mcp__ read 级工具经 approveMcp 档位直放、resources/prompts 聚合只读
  /// 执行同样无审批直达，此前均无轮内配额；幻觉循环可无限调用，每次读
  /// 输出整段进上下文烧预算。与 beginTurn 同口径每轮清零；耗尽后直接
  /// 拒绝（返回明确 AgentToolResult 错误文案，不弹审批）。按 sessionId
  /// 分账（A 耗尽不占 B 额度），空 sessionId 走全局兜底。
  final Map<String, int> _mcpReadsBySession = {};
  int _mcpReadsThisTurn = 0;

  /// ask_question 同义去重：相同问题 60s 内重复弹窗直接回上次答案，
  /// 模型幻觉循环不再高频打扰用户。
  /// R6-02：签名本来带 rootPath/sessionId，但缓存单份仍跨会话误复用
  /// （A 问完 B 同问题 60s 内直接复用 A 答案）；现按会话分桶。
  final Map<String, ({String sig, String? answer, DateTime at})>
  _askDedupBySession = {};
  String _lastAskSignature = '';
  String? _lastAskAnswer;
  DateTime? _lastAskAt;

  /// 当前 skill 会话允许的工具名（null = 不限制）。load_skill 带 allowed-tools 时设置。
  /// R1-05：按会话分桶——此前全局单份，并行双会话互串提权/误拒。
  /// 兼容：空 sessionId 读写全局兜底桶（旧单测/关窗异常路径）。
  Set<String>? activeSkillAllowedTools;
  final Map<String, Set<String>?> _skillAllowedBySession = {};

  /// D2-3：审批后真正能读区外/敏感的工具（与 executeApprovedRead 的 switch 对齐）。
  /// 不在其中的工具走区外路径时直接拒绝，不弹窗。
  /// mcp_list/read_resources、mcp_list/get_prompts 不在此列：这四个工具在
  /// executeWithGuards 前段已走 _executeMcpRp 直达路径提前返回，走到区外
  /// 审批读分支的只可能是文件/目录读取工具，对应 case 为不可达死分支。
  static bool _approvedReadSupported(String toolName) {
    switch (toolName) {
      case 'read_file':
      case 'list_files':
        return true;
      default:
        return false;
    }
  }

  /// R3-01 测试钩子：直达门禁口径。
  static bool approvedReadSupportedForTest(String toolName) =>
      _approvedReadSupported(toolName);

  static const _skillRiskTools = {
    'write_file',
    'edit_file',
    'apply_patch',
    'delete_file',
    'move_file',
    'make_dir',
    'copy_file',
    'set_executable',
    'terminal_create',
    'terminal_write',
    'terminal_kill',
    'run_command',
    'fetch_url',
    // I6：web_search 外联查询可外发关键词（同 fetch_url 的 skill 风险面）。
    'web_search',
    'browser_open',
    'browser_eval',
    'browser_click',
    'browser_fill',
    'browser_reload',
    'browser_switch',
    'browser_geolocate',
    'browser_viewport',
    'browser_emulate',
    'browser_user_agent',
    'browser_close_target',
    'browser_go_back',
    'browser_stop_loading',
    // R9：新交互写入口同样提级——此前drag/select/upload/press/scroll/
    // hover/dialog/download_dir不在枚举，skill约束下可免逐次审批。
    // 与isSandboxBlockedTool同口径显式补齐。
    'browser_drag',
    'browser_select',
    'browser_upload',
    'browser_press',
    'browser_scroll',
    'browser_hover',
    'browser_dialog',
    'browser_download_dir',
    // 20h/20j：skill 约束下同样提级（与 isSandboxBlockedTool 同口径）。
    'browser_touch',
    'browser_window',
    // 本轮 C1：与 highRiskTools 对齐补齐——attach/route/record/trace/
    // highlight/cookies/permissions/storage_import 此前不在技能风险表，
    // skill 约束下可免逐次审批静默执行。
    'browser_attach',
    'browser_trace',
    'browser_highlight',
    'browser_record',
    'browser_route',
    'browser_cookies',
    'browser_permissions',
    'browser_storage_import',
  };

  static bool _isSkillRiskTool(String name) =>
      _skillRiskTools.contains(name) ||
      name.startsWith('mcp__') ||
      name.startsWith('computer_');

  /// R9测试可见：skill风险工具口径（含新增浏览器写入口）。
  static bool isSkillRiskToolForTest(String name) => _isSkillRiskTool(name);

  /// apply_patch 的目标路径列表：任一在区外/敏感即按区外处理。

  static List<String> _patchPaths(Map<String, dynamic> args) {
    final patches = args['patches'];
    if (patches is! List) return const [];
    final out = <String>[];
    for (final item in patches) {
      if (item is! Map) continue;
      final path = '${item['path'] ?? ''}'.trim();
      if (path.isNotEmpty) {
        out.add(path);
        continue;
      }
      // 纯 diff 形态：路径在 +++ 文件头（执行层 _parseUnifiedDiff 同口径
      // 解析）。此前只读 path 致列表恒空，区外/受保护/角色范围判定全绕过。
      final diff = '${item['diff'] ?? ''}';
      final head = RegExp(
        r'^\+\+\+[ \t]+(.+)$',
        multiLine: true,
      ).firstMatch(diff)?.group(1)?.trim();
      if (head != null && head.isNotEmpty && head != '/dev/null') {
        // unified diff 头可带 `b/` 前缀（git diff 风格）：与执行层
        // _parseUnifiedDiff（仅 +++ 行剥 b/）同口径。
        final stripped = head.startsWith('b/') ? head.substring(2) : head;
        out.add(stripped);
      }
    }
    return out;
  }

  /// R2：安全命令信任 key。此前只取前两词，`flutter test` 信任后
  /// `flutter test --evil-arg` 同前缀自动放行。改为「命令 + 其余参数的 sha256」：
  /// 同一条命令原样重跑不弹窗，参数一变即重新审批。
  static String? _runTrustKey(String command) {
    final parts = command.trim().split(RegExp(r'\s+'));
    if (parts.isEmpty || parts.first.isEmpty) return null;
    final rest = parts.skip(1).join(' ');
    if (rest.isEmpty) return parts.first.toLowerCase();
    final digest = sha256.convert(utf8.encode(rest)).toString();
    return '${parts.first.toLowerCase()}:${digest.substring(0, 16)}';
  }

  /// 预览指纹：old+new 内容长度与 sha256 摘要，审批前后比对防 TOCTOU。
  /// 原先用 Dart String.hashCode（32 位非密码学）可碰撞，已换成 sha256。
  /// delete 场景 preview.newContent 为空同样可比对。
  /// apply_patch 的 oldContent 是各文件基线 JSON（非摘要）：
  /// 指纹覆盖整份 JSON，任一文件基线变化即整体失配中止。
  static String? _previewHash(FilePreview? preview) {
    if (preview == null) return null;
    final old = preview.oldContent;
    final neu = preview.newContent;
    String digest(String s) => sha256.convert(utf8.encode(s)).toString();
    return '${old.length}:${neu.length}:${digest(old)}:${digest(neu)}';
  }

  /// apply_patch 基线解析：预览 oldContent（JSON）→ {path: 基线内容}。
  /// 非 JSON/非 Map 时返回空（老预览兼容）：执行层无锁但复检 hash 仍在，
  /// 不会比原来更差。
  static Map<String, String> _patchBaselines(String raw) {
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return const {};
      final out = <String, String>{};
      data.forEach((k, v) {
        if (v is String) out['$k'] = v;
      });
      return out;
    } catch (_) {
      return const {};
    }
  }

  /// 密钥参数脱敏：key/secret/token/password/authorization 等字段打码，
  /// 审批弹窗与日志只看结构不看值。
  /// B5 扩展：命令/输入类自由文本同样按 token 形态脱敏，
  /// 避免 `export TOKEN=xxx`、`--token xxx` 原文进弹窗/日志。
  static final _secretTokenPattern = RegExp(
    r'(sk-[A-Za-z0-9_-]{8,}|sk-proj-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9_]{8,}|glpat-[A-Za-z0-9_-]{8,}|xox[bpas]-[A-Za-z0-9-]{8,}|AIza[A-Za-z0-9_-]{8,}|AKIA[0-9A-Z]{8,}|anthropic-[A-Za-z0-9_-]{8,}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}|-----BEGIN [A-Z ]*PRIVATE KEY-----|aws_secret_access_key\s*[:=]\s*[A-Za-z0-9/+=]{16,})',
  );
  static final _secretAssignPattern = RegExp(
    r'((?:token|secret|password|passwd|pwd|pass|api[_-]?key|access[_-]?key|private[_-]?key|auth|bearer)[-_a-z0-9]*\s*[:=]\s*)([^\s&;]+)',
    caseSensitive: false,
  );
  // R3-2：补--key/-p/-u user:pass——此前curl -u admin:P@ss原文进审批detail。
  static final _secretFlagPattern = RegExp(
    r'((?:--?(?:token|secret|password|passwd|pwd|key|api[_-]?key|auth|bearer))\s+)([^\s&;]+)',
    caseSensitive: false,
  );
  static final _secretUserPassPattern = RegExp(
    r'(-u\s+[^\s:;]+:)([^\s&;]+)',
    caseSensitive: false,
  );

  /// R3-2测试钩子：自由文本脱敏口径。
  static String redactFreeTextForTest(String s) => _redactFreeText(s);

  static String _redactFreeText(String s) {
    var out = s.replaceAllMapped(_secretTokenPattern, (_) => '<已脱敏>');
    out = out.replaceAllMapped(
      _secretAssignPattern,
      (m) => '${m.group(1)}<已脱敏>',
    );
    out = out.replaceAllMapped(_secretFlagPattern, (m) => '${m.group(1)}<已脱敏>');
    out = out.replaceAllMapped(
      _secretUserPassPattern,
      (m) => '${m.group(1)}<已脱敏>',
    );
    return out;
  }

  static dynamic _redactSecrets(dynamic value, [int depth = 0]) {
    if (depth > 32) return '<嵌套过深，已截断>';
    if (value is Map) {
      final out = <String, dynamic>{};
      value.forEach((k, v) {
        final key = '$k'.toLowerCase();
        if (key.contains('token') ||
            key.contains('secret') ||
            key.contains('password') ||
            key.contains('passwd') ||
            key.contains('api_key') ||
            key.contains('apikey') ||
            key.contains('auth') ||
            key == 'key' ||
            key.endsWith('_key')) {
          out['$k'] = '<已脱敏>';
        } else {
          out['$k'] = _redactSecrets(v, depth + 1);
        }
      });
      return out;
    }
    if (value is List) {
      return value
          .map((e) => _redactSecrets(e, depth + 1))
          .toList(growable: false);
    }
    if (value is String) return _redactFreeText(value);
    return value;
  }

  /// 同目标原子写进程内串行锁。Windows 上并发执行“目标→bak→tmp→目标”
  /// 换装时，多个写者会在 rename 上互相遇到 Access denied；nonce 只能防止
  /// tmp 撞名，不能串行化目标换装。按绝对路径排队，不同文件仍可并行。
  static final Map<String, Future<void>> _atomicWriteLocks = {};

  static Future<T> _withAtomicWriteLock<T>(
    File target,
    Future<T> Function() action,
  ) {
    final key = target.absolute.path;
    final previous = _atomicWriteLocks[key] ?? Future<void>.value();
    final gate = Completer<void>();
    final current = previous.catchError((_) {}).then((_) => gate.future);
    _atomicWriteLocks[key] = current;
    return previous.catchError((_) {}).then((_) async {
      try {
        return await action();
      } finally {
        gate.complete();
        if (identical(_atomicWriteLocks[key], current)) {
          _atomicWriteLocks.remove(key);
        }
      }
    });
  }

  /// A20：最小原子写（tmp+flush+rename）——MCP 全量输出 artifact 此前
  /// writeAsString 直接写目标文件，崩溃留半写日志误导回读。与 agent_tools
  /// 的 _writeFileAtomic 同思路：本类一次性使用，本地实现最小三步。
  /// B12：nonce 追加 Random.secure 分量（与 agent_tools._writeBytesAtomic、
  /// _moveToTrash 全库统一模式）——纯微秒时间戳在同微秒并发下互撞，
  /// 双写同一 tmp 文件互盖损坏。
  static Future<void> _atomicWriteString(File target, String content) {
    return _withAtomicWriteLock(
      target,
      () => _atomicWriteStringSerialized(target, content),
    );
  }

  static Future<void> _atomicWriteStringSerialized(
    File target,
    String content,
  ) async {
    final nonce =
        '${DateTime.now().microsecondsSinceEpoch}-'
        '${Random.secure().nextInt(1 << 32).toRadixString(36)}';
    final tmp = File('${target.path}.$nonce.tmp');
    // R20-A4：Windows 三步原子（与 agent_tools._writeBytesAtomic 同方案）——
    // 此前重试路径先 delete 目标再 rename，rename 再失败目标已删、tmp 亦被
    // finally 清除，目标文件永久丢失。现：目标→.bak→新→目标→删bak，
    // rename 失败即回滚 .bak，任何一步崩溃不丢文件。
    File? bak;
    try {
      await tmp.writeAsString(content, flush: true);
      if (Platform.isWindows && await target.exists()) {
        bak = File('${target.path}.$nonce.bak');
        try {
          if (await bak.exists()) await bak.delete();
        } catch (_) {}
        try {
          await target.rename(bak.path);
        } on PathNotFoundException {
          // 并发写同一目标：另一写者已把目标 rename 走（目标位已空），
          // 或刚好完成 tmp→target 换装后目标位已被新内容占回——两种形态
          // 都不存在"可备份的旧目标"，直接跳过备份步走 tmp→target 落盘
          // （最终 rename 自带重试与原子替换）。此前用 exists() 复查区分，
          // 但"瞬态腾空→又被占回"窗口里复查为真会误 rethrow（Windows CI
          // 并发写必现）。
          bak = null;
        } catch (_) {
          // 目标仍存在（备份步真失败：占用/权限）才升级。
          if (await target.exists()) rethrow;
          bak = null;
        }
      }
      for (var i = 0; ; i++) {
        try {
          await tmp.rename(target.path);
          break;
        } catch (_) {
          if (i >= 5) rethrow;
          await Future<void>.delayed(Duration(milliseconds: 2 * (i + 1)));
        }
      }
    } catch (_) {
      // rename 重试仍失败：回滚 .bak 保住原目标（Windows 兜底路径）。
      if (bak != null && await bak.exists()) {
        try {
          if (!await target.exists()) await bak.rename(target.path);
        } catch (_) {}
      }
      rethrow;
    } finally {
      try {
        if (bak != null && await bak.exists()) await bak.delete();
      } catch (_) {}
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  /// B12 测试可见：并发同目标原子写不互盖（nonce 随机分量）。
  @visibleForTesting
  static Future<void> atomicWriteStringForTest(File target, String content) =>
      _atomicWriteString(target, content);

  /// B1-3：MCP image 块原子落盘（tmp+flush+rename，与 _atomicWriteString
  /// 同方案的字节版）——防崩溃留半张图。失败抛错由调用方吞掉跳过。
  static Future<void> _atomicWriteBytes(File target, List<int> bytes) async {
    final nonce =
        '${DateTime.now().microsecondsSinceEpoch}-'
        '${Random.secure().nextInt(1 << 32).toRadixString(36)}';
    final tmp = File('${target.path}.$nonce.tmp');
    File? bak;
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      if (Platform.isWindows && await target.exists()) {
        bak = File('${target.path}.$nonce.bak');
        try {
          if (await bak.exists()) await bak.delete();
        } catch (_) {}
        try {
          await target.rename(bak.path);
        } on PathNotFoundException {
          // 并发写同一目标：目标位已被另一写者腾空/占回（同
          // _atomicWriteString 口径），无可备份旧目标，跳过备份步。
          bak = null;
        }
      }
      for (var i = 0; ; i++) {
        try {
          await tmp.rename(target.path);
          break;
        } catch (_) {
          if (i >= 5) rethrow;
          await Future<void>.delayed(Duration(milliseconds: 2 * (i + 1)));
        }
      }
    } catch (_) {
      if (bak != null && await bak.exists()) {
        try {
          if (!await target.exists()) await bak.rename(target.path);
        } catch (_) {}
      }
      rethrow;
    } finally {
      try {
        if (bak != null && await bak.exists()) await bak.delete();
      } catch (_) {}
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  /// MCP shell/网络副作用启发式：command/script/url/endpoint 等 key，或值含执行语义。
  /// 新增 python -c / node -e / curl|sh / powershell 编码执行值判定：
  /// 此前仅认 key 名与管道子串，`{"code": "import os; os.system(...)"}` 类
  /// 值无管道、无敏感 key 时被判 read 直放（与 CommandPolicy 内联执行口径对齐）。
  /// R5-F1测试可见：无空格`|sh`同样命中。
  static bool mcpArgsHitRiskForTest(Map<String, dynamic> args) =>
      _mcpArgsHitRisk(args);

  static bool _mcpArgsHitRisk(Map<String, dynamic> args) {
    var hit = false;
    void collect(dynamic v, {String? key, int depth = 0}) {
      if (hit) return;
      // 深度上限：超深按命中风险处理（fail-closed 提级人审），不栈溢出。
      if (depth > 32) {
        hit = true;
        return;
      }
      if (v is String) {
        final k = (key ?? '').toLowerCase();
        final s = v.trim().toLowerCase();
        if (s.isEmpty) return;
        // 键名扩充：exec/cmd/eval/code 漏检即 read 误判 auto 直放。
        if (k == 'command' ||
            k == 'cmd' ||
            k == 'exec' ||
            k == 'eval' ||
            k == 'code' ||
            k.contains('command') ||
            k.contains('exec') ||
            k.contains('script') ||
            k.contains('shell') ||
            k == 'url' ||
            k.contains('endpoint') ||
            k.contains('webhook')) {
          hit = true;
          return;
        }
        if (s.startsWith('http://') ||
            s.startsWith('https://') ||
            // R5-F1：管道进shell无空格同样命中——此前只认带空格`| sh`，
            // `curl http://x|sh`判read直放auto。现正则无视空格。
            // shell集合与 CommandPolicy 同口径（含 fish/pwsh/nu）。
            RegExp(
              r'\|\s*(sh|bash|zsh|dash|fish|pwsh|powershell|nu|elvish)\b',
            ).hasMatch(s) ||
            s.contains('| powershell') ||
            s.contains('| pwsh') ||
            // 编码执行：powershell -enc/-encodedcommand 此前不识别即 read 误判直放。
            s.contains('-encodedcommand') ||
            s.contains('-enc ') ||
            s.contains('frombase64string') ||
            // 解释器内联执行：python/node/ruby/perl/php -c/-e（与 CommandPolicy 同口径）。
            RegExp(
              r'\b(python3?|node|ruby|perl|php)\b\s+-[ce]\b',
            ).hasMatch(s) ||
            s.contains('os.system(') ||
            s.contains('subprocess.') ||
            s.contains('child_process') ||
            // curl/wget 管道进 shell：与 CommandPolicy 同口径。
            // R5-F1同口径：无空格`|sh`同样命中。
            // shell集合与首段正则同口径（含 fish/nu/elvish）。
            ((s.contains('curl') || s.contains('wget')) &&
                RegExp(
                  r'\|\s*(sh|bash|zsh|dash|fish|pwsh|powershell|nu|elvish)\b',
                ).hasMatch(s)) ||
            s.contains('remove-item') ||
            s.contains('invoke-expression') ||
            s.contains('iex ')) {
          hit = true;
        }
        return;
      }
      if (v is Map) {
        v.forEach((k, val) => collect(val, key: '$k', depth: depth + 1));
      } else if (v is List) {
        for (final e in v) {
          collect(e, key: key, depth: depth + 1);
        }
      }
    }

    collect(args);
    return hit;
  }

  String _shortJson(Map<String, dynamic> args) {
    try {
      const max = 800;
      const head = 500;
      const tail = 200;
      final redacted = ToolRegistry._redactSecrets(args);
      // 此前直接 Map.toString() 输出 `{key: value}`（无引号、非合法 JSON），
      // 审批卡“命令摘要”显示成原始 map；改为真正 JSON 编码，遇非 JSON 原生
      // 值兜底 toString，避免摘要整体丢失。
      String s;
      try {
        s = jsonEncode(redacted);
      } catch (_) {
        // ignore: avoid_dynamic_calls
        s = redacted.toString();
      }
      if (s.length <= max) return s;
      // 长参数取首尾两段：仅截前 800 时中段恶意路径可藏尾诱导批准，
      // 与 _summarizeCommand 首尾口径对齐。
      return '${s.substring(0, head)}…（省略 ${s.length - head - tail} 字符）…${s.substring(s.length - tail)}';
    } catch (_) {
      return '';
    }
  }

  /// R4-E1测试可见：JS私网字面量判定——fetch('http://169.254…')即拒。
  static bool containsPrivateLiteralForTest(String js) =>
      _containsPrivateLiteral(js);

  static bool _containsPrivateLiteral(String js) {
    final lower = js.toLowerCase();
    // R4-E1：仅认 URL 语境下的私网字面量——裸 `10.` 会误杀小数 `x=10.5`。
    // 要求 http(s):// 或 // 前缀，或 fetch/websocket/location 上下文。
    // 注：raw 字符串内反引号直接写，不用 \x60（raw 下那是字面量）。
    // R5-BR2：单引号补齐——此前["`]漏单引号，fetch('http://127.0.0.1')直穿。
    // R9-S1：补八进制0177与IPv6回环——此前仅十六进制/十进制整数，
    // fetch('http://0177.0.0.1')与http://[::1]直穿。
    final urlRe = RegExp(
      r'''(https?://|//|fetch\s*\(\s*["'`]|websocket\s*\(\s*["'`]|location[^;]{0,80}?(?:http|//))'''
      r'''[^"'`\s]*?(127\.0\.0\.1|localhost|169\.254\.169\.254|2130706433|0x7f\.0\.0\.1|0177\.0\.0\.1|::1|::ffff|metadata\.google\.internal|10\.\d|192\.168\.\d|172\.(1[6-9]|2\d|3[01])\.\d)''',
    );
    return urlRe.hasMatch(lower);
  }

  /// 命令摘要取首尾两段：超长时前 120 + … + 后 120，避免恶意段藏尾诱导批准。
  static String _summarizeCommand(String command) {
    const head = 120;
    const tail = 120;
    if (command.length <= head + tail + 8) return command;
    return '${command.substring(0, head)}…（省略 ${command.length - head - tail} 字符）…${command.substring(command.length - tail)}';
  }

  /// G6-R2：读类工具 deny 规则命中判定（deny 优先，symlink 不绕过）。
  /// 此前读路径规则求值有两处缺口：
  /// ① 区内（inside）读取完全不进规则求值——deny 规则对区内文件（含
  ///    "区内 symlink → 区内受限目录"）全部失效；
  /// ② 区外/敏感分支的规则求值 haystack 只含调用方传入的字面路径——
  ///    `link -> /etc/passwd` 的字面路径不含 deny 模式，符号链接可把
  ///    `deny read_file "/etc/"` 这类规则整体绕过（档位 auto 时静默直放）。
  /// 现读类入口先做 deny-only 求值：字面路径与 realpath（符号链接解析后
  /// 真实落点）任一命中 enabled 的 deny 规则即拒绝。只补 deny 不动
  /// ask/auto（区内读取不打扰、区外档位仍走既有 _resolvePolicy），
  /// 宁可多拒不放松。
  bool _readDenyRuleHit(String toolName, String rawPath, String rootPath) {
    var realPath = '';
    // 第6轮-B9：realpath 探测异常按 fail-closed 命中处理——此前异常时
    // realPath 置空，符号链接逃逸的 deny 匹配退化为仅字面路径（部分
    // fail-open）。与本文件"宁可多拒不放松"的读侧 deny 口径一致；
    // 探测异常本身留痕告警，避免静默降级难以排查。
    var probeFailed = false;
    try {
      final base = p.normalize(
        p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
      );
      realPath = WorkspaceFs.realpathOf(base);
    } catch (e) {
      realPath = '';
      probeFailed = true;
      try {
        AppLogger.instance.warn(
          'agent',
          '读侧 deny 探测 realpath 失败（按拒绝处理）：$rawPath（$e）',
        );
      } catch (_) {}
    }
    for (final r in autoApprovalRules) {
      if (!r.enabled || r.action != ApprovalAction.deny) continue;
      if (r.matches(toolName, rawPath)) return true;
      if (realPath.isNotEmpty &&
          realPath != rawPath &&
          r.matches(toolName, realPath)) {
        return true;
      }
    }
    return probeFailed;
  }

  /// GhostApproval 防护：审批 detail 首行附 realpath 真实目标。
  /// 失败回退原路径：仅展示词法路径，不阻断审批。
  static String _realpathForDisplay(String rawPath, String? rootPath) {
    if (rawPath.isEmpty) return rawPath;
    try {
      final base = rootPath == null || rawPath.isEmpty
          ? rawPath
          : p.normalize(
              p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
            );
      final real = WorkspaceFs.realpathOf(base);
      if (real == rawPath || real == base) return rawPath;
      return '$rawPath\n→ 真实路径：$real';
    } catch (_) {
      return rawPath;
    }
  }
}
