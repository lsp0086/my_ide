import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
// A11：整轮 catch 的瞬态错误分类需认得 package:http 的网络层异常
// （与 isTransientStreamErrorStatic 的消息匹配口径同源同库）。
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import '../fs/workspace_fs.dart';
import '../settings/secret_vault.dart';
import '../settings/settings_store.dart';
import '../skills/skill_manager.dart';
// B11：skill 参数模型/渲染（SkillParams/SkillParamException）——硬路由
// 带参注入用，skill_manager.dart 不转出口。
import '../skills/skill_model.dart';
import '../version/checkpoint_store.dart';
import 'agent_client.dart';
import 'agent_computer_tools.dart';
import 'subagent_step.dart';
import 'agent_lead_worker.dart';
import 'agent_profile_yaml.dart';
import 'agent_profiles.dart';
import 'child_process_registry.dart';
import 'agent_tools.dart';
// H2：Plan 模式 Runner 层只读口径需读 AgentToolSchemas.readOnlyNames
// （schema 只读集是 Plan 模式"模型可见工具集"，与放行口径必须同源）。
import 'agent_tool_schemas.dart';
import 'approval_gate.dart';
import 'command_process_manager.dart';
import 'at_mentions.dart';
import 'chat_store.dart';
import 'context_compactor.dart';
import 'trajectory_recorder.dart';
import 'external_content.dart';
import 'llm_risk_scoring.dart';
import 'local_notifier.dart';
import 'memory_store.dart';
import 'post_edit_gate.dart';
import 'provider_config.dart';
// Windows hook 脚本（.sh）经 bash 启动（直起报 "%1 is not a valid
// Win32 application"）——启动器解析共用。
import 'process_launch.dart';
import 'responses_delta.dart';
import 'rules_hooks.dart';
import 'subagent_fanout.dart';
// F5：子 Agent 调研留痕（spawnId/任务/摘要/token 会话内可检索）。
import 'subagent_research_store.dart';
import 'subagent_resume_store.dart';
import 'subagent_runtime.dart';
// B3：流预算配额异常类型——isTransientStreamErrorStatic/isTransientTurnErrorStatic
// 的"本地配额熔断"分流判据（与 agent_client 侧 StreamBudget 同库同源）。
import 'stream_budget.dart';
import 'terminal_session.dart';
import 'tool_registry.dart';
import 'usage_ledger.dart';
import 'cron_scheduler.dart';
import '../diagnostics/app_logger.dart';
import '../diagnostics/telemetry.dart';
import '../diagnostics/turn_notifier.dart';
import '../lsp/symbol_index.dart';
part 'agent_runner_models.dart';
part 'agent_runner_hooks.dart';
part 'agent_runner_cron.dart';
part 'agent_runner_compaction.dart';
part 'agent_runner_streaming.dart';
part 'agent_runner_queue.dart';
part 'agent_runner_lifecycle.dart';
part 'agent_runner_approvals.dart';
part 'agent_runner_prompts.dart';
part 'agent_runner_caffeinate.dart';
part 'agent_runner_post_edit.dart';
part 'agent_runner_readonly_exec.dart';
part 'agent_runner_subagents.dart';
part 'agent_runner_attachments.dart';
part 'agent_runner_budget.dart';
part 'agent_runner_settings.dart';
part 'agent_runner_cmdtrace.dart';
// G组：/review 只读审查闭环 + Plan 计划工件（G1/G2）。
part 'agent_runner_review.dart';
part 'agent_runner_helpers.dart';
part 'agent_runner_run.dart';
part 'agent_runner_turn.dart';
part 'agent_runner_resume.dart';
part 'agent_runner_loop_guard.dart';
part 'agent_runner_tool_security.dart';
part 'agent_runner_turn_prep.dart';
part 'agent_runner_turn_request.dart';
part 'agent_runner_turn_finalize.dart';
part 'agent_runner_plans.dart';
part 'agent_runner_lint_gate.dart';
part 'agent_runner_risk_score.dart';

/// T-ROUND-CFG：排队条目的轮配置快照——用户按发送那一刻选中的供应商/模型
/// 与模式。轮末 drain 开下一轮时按它起跑；在途轮始终用自己入轮时的配置，
/// 对话流执行中切换只影响排队下一轮（一轮对话自己记录自己的配置）。
class QueuedTurnConfig {
  const QueuedTurnConfig({this.provider, this.model, this.mode});

  final AiProviderConfig? provider;
  final AiModelOption? model;
  final AgentMode? mode;

  /// 无快照（cron/测试/无头入队）：轮末沿用该 run 的当前绑定，行为同旧版。
  static const none = QueuedTurnConfig();

  bool get hasModel => provider != null && model != null;
}

class AgentRunner extends ChangeNotifier {
  AgentRunner({
    required ChatStore chats,
    required CheckpointStore checkpoints,
    AgentClient? client,
    ApprovalGate? approvals,
    ToolRegistry? tools,
    this.onFilesTouched,
    this.onFileRead,
    this.readDiagnostics,
    this.readHover,
    this.fileDirtyCheck,
    this.onReadTimeoutCancel,
    this.onStreamDelta,
    this.onToolStep,
    this.onTurnStatus,
    TurnNotifier? turnNotifier,
  }) : _chats = chats,
       _checkpoints = checkpoints,
       _client = client ?? AgentClient(),
       _gate = approvals ?? ApprovalGate(),
       _turnNotifier = turnNotifier ?? TurnNotifier() {
    // 请求层重试可见性：client 的 429/5xx 退避接进进度行「第 N 次重试」。
    _client.onRetryAttempt = handleClientRetryAttempt;
    // B3：LLM 风险评分器注入审批门——开关开启时 auto 直放前经本评分器
    // 做轻量 LLM 风险分析（低风险放行/高风险转人工/不可用 fail-closed）。
    _gate.llmRiskScorer = _scoreApprovalRisk;
    _registry =
        tools ??
        ToolRegistry(
          gate: _gate,
          fileDirtyCheck: fileDirtyCheck,
          // R2-06 restore 互斥探针：写盘前等待在途 restore，审批授权不跨 restore。
          // R3-1：取实例世代——此前取静态全局，双项目同进程时A恢复推进全局致B误等/误放行。
          restoreBusyCheck: () => _checkpoints.busy,
          restoreGenCheck: () => _checkpoints.restoreGen,
          onStatusWithSession: (s, sid) {
            // 按调用点 sessionId 归属：不再用 _runningSessionId 锚点，
            // 并行 A/B 工具状态各记各的，不再串到最后开轮的会话。
            // 兼容空 session：只落 _registryLastStatus 观测，不写入任何会话映射。
            // R1-F2：按sid作用域抑制——此前全局_activeSubagents非空即return，
            // A会话子Agent在途时B会话只读状态被吞。现仅本会话有在途才抑制。
            _registryLastStatus = s;
            final scopedBusy = sid.isEmpty
                ? _activeSubagents.isNotEmpty
                : _activeSubagents.any((r) => r.ownerSessionId == sid);
            if (scopedBusy) return;
            if (sid.isNotEmpty) {
              _setCurrentTool(sid, s);
            }
            notifyListeners();
          },
          onStatus: (s) {
            // 旧单参数兼容路径：无会话归属，只记全局观测，不污染会话映射。
            // R1-F2同口径：无归属时全局有在途才抑制，避免误盖会话态。
            _registryLastStatus = s;
            if (_activeSubagents.isNotEmpty) return;
            notifyListeners();
          },
          // T37：模型自主切换模式（agent↔plan）。写会话桶（A1-1：按会话
          // 分桶，模型切模式不再改写全局默认、不影响并行会话），同轮后续
          // 工具/写盘门禁即时生效（工具分发点经 modeOfSession 读取）。
          onSwitchMode: (target, reason, sessionId) async {
            final next = target == 'agent' ? AgentMode.agent : AgentMode.plan;
            if (sessionId.isEmpty) {
              mode = next;
            } else {
              _modeBySession[sessionId] = next;
            }
            // T-ROUND-CFG：模型自主切换（switch_mode）是轮内动作，必须同轮
            // 生效——同步改写本会话在途轮的 mode 快照，否则钉住旧模式后
            // 只读闸/工具门禁仍按旧档判定（切换形同失效）。
            if (sessionId.isEmpty) {
              _turnModeBySession.clear();
            } else if (_turnModeBySession.containsKey(sessionId)) {
              _turnModeBySession[sessionId] = next;
            }
            notifyListeners();
            try {
              AppLogger.instance.info(
                'agent',
                'runner mode → ${next.name}（${reason.isEmpty ? 'no reason' : reason}）',
              );
            } catch (_) {}
            return true;
          },
          // T36：poll_task 命中异步子 Agent 派生池时取回结果。
          // D2：实现体提取为 _pickAsyncSubagentResult（测试可直达同一路径）。
          onPickAsyncSubagent: (taskId, sessionId, rootPath, resume) =>
              _pickAsyncSubagentResult(taskId, sessionId, rootPath, resume),
          onFilesTouched: (paths) => onFilesTouched?.call(paths),
          // B1-2：诊断回退链——UI 内存诊断（LSP/本地检查合并）未挂载
          // （无头/cron/测试）时返回 null，Registry 回退本地完整性检查，
          // 不得回"服务未挂载"死路，保证自检闭环在任何路径可用。
          readDiagnostics: (path) async => readDiagnostics?.call(path),
          hoverReader: (args) =>
              readHover?.call(args) ??
              Future.value('lsp_hover 暂未挂载编辑器通道，请改用 read_file 查看。'),
          runSubagent:
              ({
                required String task,
                required List<String> files,
                required AiProviderConfig provider,
                required AiModelOption model,
                required String rootPath,
                required String sessionId,
                Set<String>? allowedTools,
                CommandProcessManager? processManager,
                List<String>? todos,
                String? mode,
                String? spawnId,
                String? modelId,
                // G-R2-9：角色模板附加段透传。
                String? promptAppendix,
                // T36：typedef 形参不给默认值，可空即可省略；
                // null/false 都是同步阻塞语义。
                bool? async,
                // B1-2：继承父会话摘要透传。
                bool? inheritContext,
                // E3：模板 permission deny 拒绝清单透传。
                Set<String>? deniedTools,
              }) => _runSubagent(
                task: task,
                files: files,
                provider: provider,
                model: model,
                rootPath: rootPath,
                sessionId: sessionId,
                allowedTools: allowedTools,
                processManager: processManager,
                todos: todos ?? const [],
                mode: mode ?? 'research',
                spawnId: spawnId,
                modelId: modelId,
                promptAppendix: promptAppendix,
                async: async == true,
                inheritContext: inheritContext == true,
                deniedTools: deniedTools,
              ),
        );
    _syncRegistryPolicy();
    // R9：挂载会话删除清理钩子——ChatStore.deleteChat/clearChats/clearAll/
    // loadForProject 切项目时自动清本 Runner 侧该会话残留，无需 UI 逐个接线。
    try {
      _chats.addSessionDropHook(dropSessionState);
    } catch (_) {}
    // H7：会话删除时同步清理待注入卡死提示（与 dropSessionState 同触发点）。
    try {
      _chats.addSessionDropHook(_dropStuckNoticeState);
    } catch (_) {}
    // A4：项目关闭/切换钩子——摘除 ToolRegistry 按 rootPath 缓存的
    // _workspaceTools/_browserTools（含其中的终端仓/后台任务/进程管理器）。
    try {
      _chats.addWorkspaceDropHook(_dropWorkspaceTools);
    } catch (_) {}
  }

  Future<void> _dropWorkspaceTools(String rootPath) async {
    try {
      await _registry.dropWorkspace(rootPath);
    } catch (_) {}
  }

  final ChatStore _chats;
  final CheckpointStore _checkpoints;
  final AgentClient _client;
  final ApprovalGate _gate;

  /// B1：轮次终态桌面通知（可注入以便测试）。
  final TurnNotifier _turnNotifier;

  /// B2：post-edit 观察——上一轮跑 lint/test 的输出（已围栏化），下一轮
  /// turn 组装 prompt 时经 _takePendingPostEditNotice 取用即清（一次性）；
  /// 连续失败超 maxRounds 停止注入。
  final Map<String, String> _pendingPostEditNotice = {};
  final Map<String, int> _postEditFailRounds = {};

  /// H7 卡死检测（OpenHands Stuck Detector）一次性换策略提示（按会话
  /// 分桶）：run 轮间从会话 loopGuard 取走，下一轮轮首 _loadTurnInputs
  /// 注入即清（与 _pendingPostEditNotice 同范式）；不硬停。
  final Map<String, String> _pendingStuckNotices = {};

  /// H7（测试可见）：卡死换策略提示文案——两条检测路径（重复失败/循环
  /// 熔断、交替循环）共用同一文案，注入断言以此为口径。
  static const String stuckChangeStrategyNotice =
      '【卡死检测】上一轮检测到疑似卡死循环（相同工具与近似参数连续失败，'
      '或同对操作交替重复且结果不变）。本轮请更换策略：换用其它工具、'
      '修改参数、拆解或绕过当前步骤，不要原样重复上一轮的调用序列。';

  /// H7（测试可见）：本会话待注入的卡死换策略提示（无则 null）。
  @visibleForTesting
  String? pendingStuckNoticeForTest(String sessionId) =>
      _pendingStuckNotices[sessionId];

  /// H7：会话删除时清理待注入卡死提示（与 dropSessionState 同触发点）。
  Future<void> _dropStuckNoticeState(String sessionId) async {
    _pendingStuckNotices.remove(sessionId);
  }

  late final ToolRegistry _registry;

  /// 第8轮 测试钩子：registry 实例（computer 桩注入/设置同步断言用）。
  @visibleForTesting
  ToolRegistry get registryForTest => _registry;
  final Set<SubagentRuntime> _activeSubagents = {};

  /// 在途子 Agent 快照：供对话区嵌套显示"在干什么"。
  /// key 为 runtime，value 为任务描述；UI 侧订阅 Runner 刷新。
  final Map<SubagentRuntime, String> _activeSubagentTasks = {};

  /// R1-2：在途 spawnId：扇出超时按id精确取消，不按task文本误杀同名分支。
  final Map<SubagentRuntime, String> _activeSubagentSpawnIds = {};

  /// 在途子 Agent 实时动态：runtime -> 最近一步摘要，流式更新。
  /// 按 runtime 键（不用 task 文本）：同批同名 spawn 不再互盖，
  /// 先完成者只清自己的条目，不影响在途同名任务。
  final Map<SubagentRuntime, String> _activeSubagentSteps = {};

  /// 子 Agent 的思考与输出累积（用户口径「子 Agent 思考和输出也要显示」）。
  /// 与 _activeSubagentSteps 同生命周期：spawn 建档、progress 覆盖、回收清理。
  final Map<SubagentRuntime, String> _activeSubagentThoughts = {};
  final Map<SubagentRuntime, String> _activeSubagentOutputs = {};

  /// 在途步骤轨迹：progress 覆盖、结算回收——对话流里子 Agent 卡按步展开
  /// （此前只有一句"第 N 步调研中"，用户看不到它到底读了什么、哪步失败）。
  final Map<SubagentRuntime, List<SubAgentStep>> _activeSubagentTraces = {};

  /// T36：异步子 Agent 结果池（spawnId → 结果）。poll_task 按 id 取回
  /// 后即消费（幂等：重复 poll 返回"已取回"而非二次给同内容）。
  final Map<String, AgentToolResult> _asyncSubagentResults = {};

  /// T36：异步子 Agent 仍在跑的 spawnId 集合（完成后移除，
  /// 用于 poll_task 区分"在途中"与"已出结果"）。
  final Set<String> _asyncSubagentPending = {};

  /// A4：异步结果池/在途的会话归属（spawnId → sessionId）——删会话时按
  /// 会话摘除，此前无归属导致删除会话后结果对象常驻至进程退出。
  /// 结果池有界 200 条（超出丢最旧），poll_task 已消费项即时移除。
  final Map<String, String> _asyncSubagentSessions = {};
  static const int _asyncSubagentPoolCap = 200;

  /// B8：已消费结果 tombstone（幂等重复 poll 返"已取回"），有界防堆积。
  final Set<String> _asyncSubagentConsumed = {};

  DateTime? _lastSubagentNotifyAt;
  bool _subagentNotifyScheduled = false;

  /// B21：shutdown 短路标志（见 _notifySubagentProgress）。
  bool _subagentShutdownFlag = false;

  // A22：@Deprecated getter activeSubagentTasks 与全局版 activeSubagentEntries
  // 均已删除（零调用，UI 统一用按会话过滤的 activeSubagentEntriesOf；
  // 同名任务在旧映射下不可区分）。

  /// registry 最近一次状态（栈顶语义已在 registry 内收敛），子 Agent 空闲时透出。
  String? _registryLastStatus;

  /// 写/删文件后刷新资源管理器与已打开编辑器；参数为相对路径列表。
  final void Function(List<String> paths)? onFilesTouched;

  /// 只读工具命中文件后回调绝对路径——用户口径「agent 读哪个文件就打开
  /// 哪个」：UI 侧注册后以预览位打开（不抢焦点、不堆正式 tab）。
  final void Function(String absolutePath)? onFileRead;

  /// 编辑器脏缓冲探测（绝对路径），写入工具遇到脏目标时强制人工确认。
  final bool Function(String absolutePath)? fileDirtyCheck;

  /// 只读工具超时：调用方注入以停止搜索等在途只读工作。
  final void Function(String sessionId)? onReadTimeoutCancel;

  /// 流式文本增量观察者（手机端 WS delta 事件用；桌面 UI 走 notifyListeners）。
  final void Function(String sessionId, String text)? onStreamDelta;

  /// 工具步骤摘要观察者（手机端 WS step 事件用；不分工具类型，
  /// run_command/browser_* 等 CommandRecord 之外的 file 工具同样上报）。
  final void Function(
    String sessionId, {
    required String tool,
    required String args,
    required String status,
    required int ms,
  })?
  onToolStep;

  /// 回合状态观察者（手机端 WS status 事件用）：running / finished / failed。
  final void Function(String sessionId, String status, {String? reason})?
  onTurnStatus;

  /// 每会话当前工具步开始时间（onToolStep 的 ms 口径；执行入口
  /// _executeToolWithGuards 登记，_pushCommandTrace 消费）。
  /// B6：键为 `sessionId` 或 `sessionId#toolCallId` 复合键——并行只读批
  /// 同会话 6 工具同步计时，此前按 sessionId 单键写入互相覆写、remove 后
  /// 其余工具 ms 恒 0。
  final Map<String, DateTime> _toolStepStartedAtBySession = {};

  /// 诊断读取：UI 侧注入 DiagnosticsStore，get_diagnostics 走它读内存诊断。
  /// B1-2：返回 null = 未挂载（无头/cron/测试），Registry 回退本地完整性检查。
  final Future<String?> Function(String? path)? readDiagnostics;

  /// Hover 读取：UI/编辑器侧注入，lsp_hover 走它读真实 hover。
  final Future<String> Function(Map<String, dynamic> args)? readHover;

  bool _running = false;

  /// B12：最近一次请求的上下文分解（system/tools/history/latest 四桶 token
  /// 估算）。每轮请求构造后刷新，UI/诊断可展示"哪部分在吃上下文"。
  /// A8：按会话分桶——此前全局单槽被并行会话互踩（后完成者覆盖先完成者，
  /// 读取侧拿到错会话的分解），对齐校准/压缩的同款分桶模式。
  final Map<String, ({int system, int tools, int history, int latest})>
  _contextBreakdownBySession = {};

  /// A3：写工具看门狗 stall 观测（会话 → 工具名）。看门狗到期即登记并
  /// 告警，写工具真实返回即摘除——不强杀执行中的写操作（.timeout 熔断
  /// 会让底层 IO 中断留下半写文件，比挂死更糟）。
  final Map<String, String> _writeStallBySession = {};

  /// A3：写工具看门狗上限（测试注入缩短）；生产 300s，与只读批审批类
  /// 工具上限同口径。到期只登记 stall+日志，不熔断不强杀。
  @visibleForTesting
  Duration writeToolWatchdogForTest = const Duration(seconds: 300);

  /// A3（测试可见）：本会话写工具看门狗 stall 标记（无即 null）。
  @visibleForTesting
  String? writeStallOfForTest(String sessionId) =>
      _writeStallBySession[sessionId];

  /// R5-01 多对话并行：在途会话集合。单 Runner 仍一次一模型请求（_running 为
  /// 是否有任一在途），但不同 sessionId 可各自 run() 并行推进；同文件落盘
  /// 由 AgentTools.serializeFileWrites 按文件排队串行，不再互盖。
  /// 审批/终端/processManager 仍全局共享：并行对话的 ask 弹窗按队列串行，
  /// 终端会话按 sessionId 隔离（CommandProcessManager 已按会话键）。
  final Set<String> _runningSessions = {};

  /// 本轮为失败重试原位重跑的会话（空态占位文案显示「重试中」）。
  final Set<String> _retryingSessions = {};

  /// 流中断自动重试的当前次数（0/缺省=未在重试）：只用于进度行
  /// 「第 N 次重试」可见性——此前流断重试全程静默，用户只看到界面卡住
  /// 然后突然"请求失败"，误以为没有重试。
  final Map<String, int> _streamRetryAttemptBySession = {};

  AgentMode mode = AgentMode.agent;
  // A1-1：mode 按会话分桶——此前实例级单字段被并行会话互写：A 会话 Plan
  // 长轮进行中，B 会话 setMode/switch_mode 改写同一字段，A 的只读闸即时
  // 失效（写工具不再被 Runner 层拒绝）或 A 的 Agent 轮被误拦。桶值优先，
  // 无桶回落全局字段（旧 UI/测试直读 .mode 语义不变）；run 入口钉桶。
  final Map<String, AgentMode> _modeBySession = {};

  /// A1-1：本会话生效 mode（桶值优先，未分桶回落全局默认）。
  /// UI 展示口径（composer 标签/工具提示）读这里，永远是用户最新选择。
  AgentMode modeOfSession(String sessionId) =>
      _modeBySession[sessionId] ?? mode;

  /// T-ROUND-CFG：正在执行的轮钉住的 mode（run 入口快照，轮内固定）。
  /// 执行路径（只读闸/工具分发/Plan 路由/续轮判定）一律读这里——
  /// 用户在对话流执行中切模式只改会话桶，留给排队下一轮；在途轮不被
  /// 中途改写（一轮对话自己记录自己的模式）。switch_mode 工具属轮内
  /// 主动切换，会同步改写本快照，保持"同轮生效"语义不变。
  final Map<String, AgentMode> _turnModeBySession = {};

  /// T-ROUND-CFG：执行路径用的 mode——在途轮取入轮快照，空闲取最新选择。
  AgentMode turnModeOf(String sessionId) =>
      _turnModeBySession[sessionId] ?? modeOfSession(sessionId);

  /// 最大步数封顶；<=0 表示不限（默认不封顶，由模型自主跑完任务）。
  int maxSteps = 0;

  /// 子 Agent 步数封顶（prefs agentSubagentMaxSteps）；<=0 表示不限（默认）。
  ///
  /// 此前 spawn 处硬编码 6，导致"只读调研 xx"这类常规派生任务在读文件阶段
  /// 就把步数打满 → 判超步数截断、摘要为空 → UI 显示"子 Agent 失败（无输出）"，
  /// 而用户从未设置过步数。子任务的真实兜底是 token 预算与时长看门狗。
  int subagentMaxSteps = 0;

  /// 子 Agent token 预算（prefs agentSubagentTokenBudget）；<=0 表示不限。
  ///
  /// 与 [SubagentRuntime.defaultTokenBudget] 同默认（20000）：预算本身是子
  /// 任务的真实兜底，但硬编码后「超预算截断：调高 token 预算」的提示无处可
  /// 执行。现在设置 → Agent → 子 Agent 预算可调，0 档不限。
  int subagentTokenBudget = SubagentRuntime.defaultTokenBudget;

  /// 子 Agent 时长上限（分钟，prefs agentSubagentMaxMinutes）；0 = 用默认 10。
  /// 同步 timeout 与异步看门狗同源，避免只改一处时内层先到期。
  int subagentMaxMinutes = 10;

  /// 每轮子 Agent 名额（prefs agentSubagentsPerTurn）；0 = 不限。
  ///
  /// 此前硬编码 3（spawn 内 `3 - _subagentsThisTurnOf`）：长任务想一次并行
  /// 4+ 个调研只能拆轮，报「本轮子 Agent 已达上限（3 个）」却无处可调。
  int subagentsPerTurnLimit = 3;

  /// 子 Agent 总开关（设置 → Agent，「启用子 Agent」，默认开）。
  bool subagentEnabled = true;

  /// 子 Agent 写权限（设置 → Agent，「子 Agent 写权限」，默认开 = 跟随父级）。
  /// 关掉即强制只读：父级 write 档、模型传 mode=write 也在派生入口降级，
  /// 因为子 Agent 没有逐笔审批通道，只能比父级更严、绝不更宽。
  bool subagentWriteAllowed = true;

  /// 子 Agent 在途预占单位（= 实际预算；不限时 0，即不占当轮 turn 预算）。
  int get subagentReserveUnit =>
      subagentTokenBudget <= 0 ? 0 : subagentTokenBudget;

  /// 异步子 Agent 看门狗时长。默认（10 分钟）沿用静态
  /// [SubagentRuntime.asyncSubagentMaxDuration]——测试靠注入它验证看门狗；
  /// 用户在设置里改成别的分钟数时才以设置为准。
  Duration get _subagentWatchdogDuration => subagentMaxMinutes == 10
      ? SubagentRuntime.asyncSubagentMaxDuration
      : Duration(minutes: subagentMaxMinutes);

  /// 同步子 Agent 内层超时（秒）：默认沿用 300s（与扇出 taskTimeout 同档），
  /// 显式改过设置才跟设置。
  int get _subagentSyncTimeoutSeconds => subagentMaxMinutes == 10
      ? 300
      : Duration(minutes: subagentMaxMinutes).inSeconds;
  int contextLimit = 20;
  int compactKeepRecent = 8;
  double compactTriggerRatio = defaultCompactTriggerRatio;
  int retryRounds = 5;
  // 5.1 token 预算熔断：单轮 prompt+completion 累计超限即停；<=0 表示不限
  // （默认不限制，不再因 token 预算主动中止本轮）。
  // 走服务端 usage，有就累加；无 usage 时按本地估算兜底。
  int turnTokenBudget = 0;

  /// R8-01 日费用熔断：<=0 关闭；>0 时 step0 按轮首当日累计判停。
  double dayCostLimit = 0;

  /// A3：_dayCostAtTurnStart 原为全局单字段——并行会话轮首互相覆盖，
  /// step==0 判据失真。按会话分桶（与其余轮首态同口径）。
  final Map<String, double> _dayCostAtTurnStartBySession = {};

  /// A3：单价进程缓存+TTL——此前每步 await loadPricePer1K 读 prefs IO，
  /// 45 步长轮最坏累计近 3 分钟额外延迟。
  double? _cachedPricePer1K;
  DateTime _cachedPriceAt = DateTime.fromMillisecondsSinceEpoch(0);

  static const _priceCacheTtl = Duration(minutes: 5);

  Future<double> loadPricePer1KCached() async {
    final now = DateTime.now();
    final cached = _cachedPricePer1K;
    if (cached != null && now.difference(_cachedPriceAt) < _priceCacheTtl) {
      return cached;
    }
    final price = await UsageLedger.loadPricePer1K();
    _cachedPricePer1K = price;
    _cachedPriceAt = now;
    return price;
  }

  /// 轮首快照读写（按会话分桶）。
  double dayCostAtTurnStartOf(String sessionId) =>
      _dayCostAtTurnStartBySession[sessionId] ?? 0;

  void setDayCostAtTurnStart(String sessionId, double value) =>
      _dayCostAtTurnStartBySession[sessionId] = value;

  void forgetDayCostState(String sessionId) =>
      _dayCostAtTurnStartBySession.remove(sessionId);

  // H5 会话费用累计桶（按会话分桶，进程内累计）：每轮按当轮模型定价把
  // 落盘 assistant 消息 token（该轮全部请求累计）+ 子代理用量折算入桶；
  // 首个访问点按会话历史消息重估初值（跨重启自愈），见
  // AgentRunnerRun._sessionCostSnapshotOf。
  final Map<String, double> _sessionCostBySession = {};

  /// 会话累计费用当前值（未累计返回 0）。UI 用它做缓存键的一部分：
  /// 桶每轮增长即换 key，成本角标不会停在首次快照上。
  double sessionCostValueOf(String sessionId) =>
      _sessionCostBySession[sessionId] ?? 0;

  /// H5 测试钩子：会话累计费用读取（未累计返回 0）。
  @visibleForTesting
  double sessionCostForTest(String sessionId) => sessionCostValueOf(sessionId);

  /// G1-R2：/review 报告条数上限（报告发现条数上限，非自动审批上限）。
  /// loadSettings 从 prefs agentReviewMaxFindings 读取（默认 10，1~50）。
  int reviewReportMaxFindings = 10;

  /// F4 LLM 循环检测阈值：同指纹（工具名+规范化参数）连续 N 次熔断本轮
  /// （0=关闭，默认 0 关闭硬熔断）。loadSettings 从 prefs agentLoopDetectThreshold 读取。
  int loopDetectThreshold = 0;

  /// H1 Focus Chain（Cline Focus Chain，任务清单 H1）回注间隔常量：
  /// 每 N 条会话消息（含本轮 user 消息）在轮首回注一次 todo 快照，
  /// 与 E6 注入口径一致；测试可见。
  static const int focusChainReinjectInterval = 6;

  /// H1 Focus Chain 设置开关（默认开；prefs `agentFocusChain`，每轮
  /// `_prepareTurnState` 同步）：关闭后长任务轮首不再回注 todo 快照。
  /// 经本库同名顶层函数 `todosReinjectDueForTest`（agent_runner_models.dart，
  /// 库内顶层声明优先于 context_compactor 导入）在既有注入点生效，
  /// 冻结的 turn 域无需改动。注入块由既有 buildTodosStatusBlock 构造
  /// （UNTRUSTED_DATA 围栏，含 [ ]/[~]/[x] 完成态标记）。
  static bool focusChainEnabled = true;

  /// F4 循环检测守卫（按会话分桶，轮首重建即重置计数）。
  final Map<String, AgentLoopGuard> _loopGuardsBySession = {};

  /// F2 动作级 LLM 安全分析器开关（默认关）+ 可配工具清单（空=默认
  /// 外部数据源清单 fetch/browser/read）。loadSettings 快照。
  bool toolSecurityAnalyzer = false;
  Set<String> securityAnalyzeTools = const {};

  /// F2（A4 测试注入）：LLM 分类调用上限；生产 15s，到期取消分类流
  /// （断开底层连接，服务端停止生成不再烧 token），按启发式结果兜底。
  @visibleForTesting
  Duration toolSecurityClassifyTimeoutForTest = const Duration(seconds: 15);

  /// A26：LLM 风险评分内部超时（与 F2 分类同款口径）。外层审批门的
  /// scorer(...).timeout 只放弃等待、不取消底层流，慢评分会后台跑满
  /// streamDeadline 持续烧 token；内部到期即取消订阅断开连接，按
  /// 失败返回 null 走 fail-closed。生产 10s。
  @visibleForTesting
  Duration riskScoreTimeoutForTest = const Duration(seconds: 10);

  /// E60：流式通知合帧节流——此前每个 content/reasoning delta 都直接
  /// notifyListeners，长回复（数十 KB）时 UI isolate 每帧多次 O(N) 全文
  /// 复制（StringBuffer.toString + compactBlankLines + split）掉帧。现按
  /// 会话记录上次通知时刻，窗内（[streamNotifyInterval]）的 delta 合并为
  /// 一次补刷通知；流收尾（_flushStreamNotify）与取消路径强制同步最终态。
  /// 悬浮对话已有 100ms 节流先例（ide_shell_float_chat），主链路对齐。
  static const Duration streamNotifyInterval = Duration(milliseconds: 100);

  final Map<String, DateTime> _lastStreamNotifyAt = <String, DateTime>{};
  Timer? _streamNotifyTimer;
  // 第6轮-A6：补刷定时器的归属会话——到期只摘本会话键，不再 clear 全表
  // （并行 A/B 流式时 B 的补刷清掉 A 的节流时间戳，A 后续 delta 退化为
  // 逐帧 notify，节流失效）。
  String _streamNotifyTimerFor = '';

  void _streamNotifyThrottled(String sessionId) {
    final now = DateTime.now();
    final last = _lastStreamNotifyAt[sessionId];
    if (last == null || now.difference(last) >= streamNotifyInterval) {
      _lastStreamNotifyAt[sessionId] = now;
      // A1-NOTIFY：UI 监听器抛错不得穿出流循环折叠整轮——与 turn 域
      // _notifyListenersSafe 同口径（本类同库扩展，见 agent_runner_turn.dart）。
      _notifyListenersSafe();
      return;
    }
    // 窗内：单一补刷定时器（notifyListeners 对全部 UI 生效，无需按会话
    // 分开）；到期只清本会话键——时间戳比较本身自然放过窗，其他会话
    // 的节流窗口不受本定时器影响。
    if (_streamNotifyTimer?.isActive ?? false) return;
    _streamNotifyTimerFor = sessionId;
    _streamNotifyTimer = Timer(streamNotifyInterval, () {
      _streamNotifyTimer = null;
      _lastStreamNotifyAt.remove(_streamNotifyTimerFor);
      _streamNotifyTimerFor = '';
      // A1-NOTIFY：定时器内通知同样走安全入口（异步抛错即成未处理异常）。
      _notifyListenersSafe();
    });
  }

  /// E60：流收尾/取消路径的强制 flush——取消补刷定时器并同步最终态
  /// （半截文本/工具/usage 必须完整通知到 UI）。
  void _flushStreamNotify(String sessionId) {
    // A3：仅当定时器归属本会话时才取消/清空，避免取消他人会话的补刷定时器。
    if (_streamNotifyTimerFor == sessionId) {
      _streamNotifyTimer?.cancel();
      _streamNotifyTimer = null;
      _streamNotifyTimerFor = '';
    }
    _lastStreamNotifyAt.remove(sessionId);
    // A1-NOTIFY：flush 在轮次收尾/取消路径执行，监听器抛错同样只吞不穿。
    _notifyListenersSafe();
  }

  /// F5 Lead/Worker 策略参数：K=连续普通执行轮数路由 worker、
  /// M=worker 连续失败轮数回切 lead（prefs agentLeadWorkerRouteK /
  /// agentLeadWorkerFailM，默认 3/2）。
  int leadWorkerRouteK = AgentLeadWorkerRouter.defaultRouteAfterOrdinaryTurns;
  int leadWorkerFailM = AgentLeadWorkerRouter.defaultMaxWorkerFailures;

  /// F5 Lead/Worker 路由状态（按会话分桶，跨轮累计）。
  final Map<String, AgentLeadWorkerRouter> _leadWorkerBySession = {};

  /// 每 tool 写后记 checkpoint：写死恒开，不允许关闭（配置项已移除）。
  /// 每次写盘落 ai-edit-step 节点，单步可回退；关闭会导致部分改动无版本可回滚。
  static const bool checkpointPerTurn = true;

  // 默认档位：除删除文件外全部自动审核（用户口径）。
  ApprovalAction approveCreateInside = ApprovalAction.auto;
  ApprovalAction approveCreateOutside = ApprovalAction.auto;
  ApprovalAction approveDelete = ApprovalAction.ask;
  ApprovalAction approveCommand = ApprovalAction.auto;
  ApprovalAction approveMcp = ApprovalAction.auto;
  ApprovalAction approveBrowser = ApprovalAction.auto;
  // computer-use 本机操控：默认 ask（系统级动作逐次确认）。
  ApprovalAction approveComputer = ApprovalAction.ask;

  /// 第8轮-C2：电脑控制执行参数（设置页分组，prefs computerAutoScreenshot/
  /// computerShotSettleMs/computerShotMaxEdge/computerBlockedApps）。
  bool computerAutoScreenshot = true;
  int computerShotSettleMs = AgentComputerTools.defaultShotSettleMs;
  int computerShotMaxEdge = AgentComputerTools.defaultShotMaxEdge;
  List<String>? computerBlockedApps;
  ApprovalAction approveFetch = ApprovalAction.auto;
  ApprovalAction approveReadOutside = ApprovalAction.auto;

  /// 连续失败熔断阈值（prefs agentCircuitSameKeyLimit/SameOutputLimit/
  /// GlobalLimit，0=关闭，默认 0 不再因连败熔断本轮；>0 时按连败上限熔断）。
  int circuitSameKeyLimit = 0;
  int circuitSameOutputLimit = 0;
  int circuitGlobalLimit = 0;

  /// 模型流空闲超时（秒，prefs agentModelIdleTimeoutSec）：两次响应间隔上限，
  /// 下发到 AgentClient；整条流不设绝对总时长上限。
  int modelIdleTimeoutSec = 45;

  /// 模型首包超时（秒，prefs agentModelConnectTimeoutSec）：连接+响应头等待
  /// 上限，下发到 AgentClient；推理模型首字节慢时按此放宽（默认 60s）。
  int modelConnectTimeoutSec = 60;

  /// 单次回复输出上限（tokens，prefs agentMaxOutputTokens，0=不设置即按
  /// 服务端默认）。主对话路径此前**完全不发**该字段：OpenAI 兼容网关多半
  /// 默认 4096，大文件 write_file 的整段内容超限即被 finish_reason=length
  /// 截断，简洁重试 3 次仍是截断——用户看到的就是"改一半就停了"。
  int maxOutputTokens = 0;

  /// 外部内容提级开关：读通道输出恒标 untrusted，恒开会把"全部自动审核"
  /// 架空成处处弹窗。默认关闭；需要注入防护时在设置里打开。
  bool untrustedElevation = false;

  /// E5-SWITCH 委派豁免开关（prefs agentSubagentExemptApproval，默认开）：
  /// 开=spawn_subagent 委派直放、子 Agent 只读工具豁免逐工具审批；
  /// 关=每次委派先走一次主循环审批。经 _syncRegistryPolicy 下发 Registry。
  bool subagentExemptApproval = true;

  /// Mode/角色绑模型：profile -> provider/model + fallback（失败重试一次）。
  /// loadSettings 从 agentProfileBindings JSON 读取，run() 按 profile 覆盖。
  Map<String, AgentProfileBinding> agentProfileBindings = {};
  String? activeProfileId;

  /// G2-A Architect 双模型管线：本轮 Plan/Review 请求的规划模型绑定
  /// （run() 入口按 profile.planProviderId/planModelId 解析；未配置为 null，
  /// Plan/Review 落回会话模型）。Agent 主链不读，恒用会话模型。
  /// 按会话分桶——实例级单份时并行 run() 的 B 会话入口（尤其无 profile
  /// 绑定走清残留分支）会改写 A 正在读取的绑定，A 的下一轮 Plan/Review
  /// 路由静默回落会话模型（与 _cronContexts 分桶同因同解）。
  final Map<String, ({AiProviderConfig provider, AiModelOption model})?>
  _planBindingBySession = {};
  String? agentSandboxMode = 'local';
  String? agentSummaryModel;

  /// B9：自定义压缩摘要指令（prefs agentCompactPrompt，空=默认要求块）。
  String? agentCompactPrompt;
  String? agentCronJobsRaw;

  /// B1-1：编辑后自动 lint/test 自愈配置（prefs agentAutoLint/agentLintCommand/
  /// agentAutoTest/agentTestCommand，默认关）。落盘在 SettingsStore，这里仅在
  /// loadSettings 快照；写后自检提醒（batchWroteFiles 处）据它点名校验命令，
  /// 指示模型用 run_command 执行并自愈（走现行命令审批，不旁路执行）。
  bool agentAutoLint = false;
  String agentLintCommand = '';
  bool agentAutoTest = false;
  String agentTestCommand = '';

  /// B1：写后自动校验闭环的自动重试上限（agentLintMaxRetries，1-5，
  /// 默认 2）——连续失败达上限即转人工。
  int agentLintMaxRetries = 2;

  /// B1：按会话的连续校验失败计数（成功清零；run 入口复位）。达上限转人工。
  final Map<String, int> _lintRetryCountBySession = {};

  /// B3：按会话的当前轮供应商/模型绑定快照（run() 入口解析后写入）。
  /// LLM 风险评分器在工具执行期被审批门回调（不在 run() 调用栈上），
  /// 无法取当轮局部变量，凭此快照发起评分调用；快照缺失（无 Key/
  /// 未发起过请求）即返回 null → 审批门 fail-closed 转人工。
  final Map<String, ({AiProviderConfig provider, AiModelOption model})>
  _turnBindingBySession = {};

  /// B1 测试钩子：替换校验命令执行器（注入失败/成功序列，不起真实
  /// 进程）。返回 (exitCode, 输出)；null = 未执行。
  @visibleForTesting
  static Future<(int code, String output)?> Function(
    String command,
    String rootPath,
  )?
  debugLintExecutorForTest;

  /// B6（测试可见）：工具步计时时钟——生产取 DateTime.now()，测试注入
  /// 可控时钟验证并行只读批逐个 pairing（各工具 ms>0，不被 0 耗时掩盖）。
  @visibleForTesting
  static DateTime Function()? debugStepClockForTest;

  /// /skill 硬路由正文加载测试钩子：注入抛错验证失败回退全量 schema
  ///（生产为 null 走 SkillManager.loadSkillBody）。
  @visibleForTesting
  static Future<String> Function(String skillName)? debugSkillBodyLoaderForTest;
  CronScheduler? _cronScheduler;
  SettingsStore? _settings;
  // R2-01：cron上下文按会话分桶——此前全局单份，后开轮覆盖先开轮，
  // A长任务中B开轮即把A定时任务跑到B会话。现每会话独立上下文。
  final Map<String, _CronContext> _cronContexts = {};

  /// R4-1：cron 排队——在途时触发不再丢弃，按序等轮空再跑，上限 8 防爆。
  /// R1-5：入队结构附带 _CronContext 快照——补跑时用入队时的上下文，
  /// 不再 drain 时取 _cronContexts.values.lastOrNull（并行会话下错跑到
  /// 最后开轮的会话/工作区/模型）。
  /// A4：context 可空——fire 时按 job 归属解析不出上下文（未绑定且多桶/
  /// 桶缺失）先入队，轮空 drain 时重解析，仍无则丢弃，不取 lastOrNull 猜。
  final List<({CronJob job, _CronContext? context})> _cronPending = [];
  bool _drainingCron = false;

  // 上下文压缩状态
  // D1-M4：compacting 按会话分桶——此前全局 bool 单份，并行 A/B 同时
  // 压缩互覆盖：A 置 true 后 B 置 false，A 的压缩中态丢失、UI 转圈错乱；
  // 摘要数字（_last* ）同样全局单份，B 的压缩结果覆盖 A 的，UI 显示
  // 错会话的数字。全局 getter compacting 保留聚合口径（任一会话在压缩），
  // 分桶态经 compactingOf/last*Of 供 UI/测试按会话读取。
  final Map<String, bool> _compactingBySession = {};
  // A2：轮首自动压缩失败冷却——摘要失败后 60s 窗内跳过自动压缩，
  // 防每轮重复烧必然失败的 condense 调用（手动 compactNow 不受冷却）。
  final Map<String, DateTime> _compactFailAtBySession = {};
  static const Duration compactFailCooldown = Duration(seconds: 60);
  // _last* 保留全局镜像（"最近一次压缩"展示口径，供旧 UI 全局读取），
  // 分桶真值在下方三个 BySession 映射。
  String? _lastCompactionSummary;
  int? _lastTokensBefore;
  int? _lastTokensAfter;
  final Map<String, String?> _lastCompactionSummaryBySession = {};
  final Map<String, int?> _lastTokensBeforeBySession = {};
  final Map<String, int?> _lastTokensAfterBySession = {};

  // usage 校准系数：服务端 prompt_tokens / 本地估算。
  // A3：按会话分桶——此前全局单份，并行 A/B 会话互相污染：B 的校准比
  // 覆盖 A 的，A 的压缩/裁剪阈值随之失真（虚高提前熔断或虚低不裁剪）。
  final Map<String, double> _usageCalibrationBySession = {};

  /// A3：本会话 usage 校准系数（未校准会话为 1.0）。
  double usageCalibrationOf(String sessionId) =>
      _usageCalibrationBySession[sessionId] ?? 1.0;

  void setMode(AgentMode value, {String sessionId = ''}) {
    mode = value;
    // A1-1：带会话 id 的切换（UI composer/Plan→Act 按钮）写会话桶，
    // 并行运行中的其他会话不受影响；无会话 id（旧调用/测试）为全局切换，
    // 清空全部会话桶——否则二次 run 沿用旧桶，全局切换不生效。
    if (sessionId.isEmpty) {
      _modeBySession.clear();
    } else {
      _modeBySession[sessionId] = value;
    }
    // T-ROUND-CFG：UI/composer 的切换只作用于"排队下一轮"——本会话若有在途
    // 轮，其模式快照（_turnModeBySession）保持不动，执行中的对话流不因中途
    // 切模式被改写（一轮自己记自己的模式）。排队轮的模式在入队时随条目
    // 快照，轮末 drain 后按条目起跑。
    notifyListeners();
  }

  /// B17：流式增量缓冲改用 StringBuffer——此前每条 delta 全量字符串拼接
  /// （O(n²) 拷贝），长回复流式期反复全量复制叠加 UI notify 造成卡顿。
  final Map<String, StringBuffer> _streamContentBySession = {};
  final Map<String, StringBuffer> _streamReasoningBySession = {};
  // 流式有序片段桶：与 content/reasoning 缓冲同生命周期，按段类型实时追加，
  // 供流式尾块步间交织渲染；轮末快照直接作为落盘 ChatMessage.parts。
  final Map<String, List<ChatMessagePart>> _streamPartsBySession = {};
  final Map<String, String?> _currentToolBySession = {};
  // 运行中进度行计时（按会话）：本轮起点 + 当前阶段起点。写点统一在
  // _setCurrentTool（工具起止）与 _prepareTurnState（轮首等模型），
  // UI 只读差值显示「阶段名 · Ns（本轮 Ms）」，不自己猜阶段。
  final Map<String, DateTime> _turnStartedAtBySession = {};
  final Map<String, DateTime> _phaseStartedAtBySession = {};
  bool _cancelRequested = false;
  final Set<String> _cancelledRunSessions = {};

  /// 运行中队列：run() 入口若 _running 则入队不再抛错，轮末由 UI 依次重发。
  /// 空会话沿用此列表（兼容旧 UI/测试直读），其余按会话分桶。
  final List<String> pendingQueue = [];

  /// 按会话分桶的运行中队列：requestCancel 只清对应会话的桶，
  /// 并行会话的排队追问不再被其他会话取消连带丢弃。
  final Map<String, List<String>> _pendingQueuesBySession = {};

  /// R1-A5 排队图片续传桶：运行中带图追问入队时图片随会话暂存，
  /// 轮末 drain 时随合并文本续轮，不再丢图。
  final Map<String, List<String>> _pendingImagesBySession = {};
  final Map<String, List<String>> _pendingImageRefsBySession = {};

  /// T-ROUND-CFG 排队条目自带的轮配置快照（供应商/模型/模式）：入队时记下
  /// 用户当时的选择，轮末 drain 开下一轮时按它起跑。与文本队列等长、下标
  /// 一一对应（无配置的条目补空位）——执行中的轮用自己入轮时的配置，
  /// 中途切换只作用于排队下一轮。
  final Map<String, List<QueuedTurnConfig>> _queuedTurnConfigsBySession = {};

  /// SYS-NUDGE：系统注入的排队追问文本（写后自动校验回注等）。这类条目
  /// 不是用户请求，轮末 drain 起跑的该轮按“用户没提要求”过完成证据闸门，
  /// 否则回注文本里自带的 `flutter analyze` 会被当成本轮用户明确要求。
  final Set<String> _systemInjectedQueueTexts = <String>{};

  /// 轮末消费上限：单轮最多合并的排队追问条数。
  static const _queuedFollowUpsPerTurn = 5;

  /// 同一文本在这么短的间隔内再次入队，视为同一次发送动作的重入（快捷键
  /// 双绑/回调重入），不再追加；超过这个窗口的同文本是用户真的连发两条
  /// 相同追问（"继续"点两次），必须都留在队列里。
  static const _enqueueReentryWindowMicros = 150000;

  /// 最近一次同文本入队时刻（微秒），键为 trim 后的文本；只会留最近几条。
  final Map<String, int> _recentTextEnqueueAt = {};

  /// 整次 run 最多连续消费队列的轮数：防止追问不断入队导致 run 永不退出。
  static const _maxQueuedFollowUpTurns = 10;

  /// A2-R2：上限测试覆盖点——默认即生产值；回归测试置 0 验证
  /// 上限判定先于 drain（达上限时队列保留、图片桶不被错绑消费）。
  @visibleForTesting
  static int maxQueuedFollowUpTurnsForTest = _maxQueuedFollowUpTurns;

  /// T-TODO-INLOOP：同一轮内「清单未完成→继续做」的续做次数上限。
  /// 只是空转保护（模型反复给终答又不推进清单时收尾），不是轮次切分：
  /// 一批问题仍在这一条用户消息对应的同一轮里跑完，不新增 user 消息。
  static const int maxTodoContinuationsPerTurn = 12;

  /// C2 压缩后重读上限：最多 3 个文件、单文件 ≤1MB、内容截断 4KB。
  static const int rereadMaxFiles = 3;
  static const int rereadMaxFileBytes = 1024 * 1024;
  static const int rereadMaxChars = 4096;

  /// C2（对齐 Claude Code compaction）：压缩摘要注入后重读最近触碰的活跃
  /// 文件恢复工作区感知。取压缩前会话历史末条 assistant 的 files（按触碰
  /// 顺序最多 [rereadMaxFiles] 个），只读磁盘上仍存在且 ≤[rereadMaxFileBytes]
  /// 的文件，内容截断 [rereadMaxChars] 字符，拼成一条 system 消息——与
  /// 【历史摘要】同口径注入，不走工具、不触发审批。文件不存在/超限/读取
  /// 失败（二进制等）一律静默跳过；一个都读不到返回 null。
  /// A15：改异步——existsSync/lengthSync/readAsStringSync 卡 UI isolate，
  /// 压缩后续跑的大文件读取期间对话区冻结。
  static Future<String?> rereadActiveFilesBlock(
    List<String> files,
    String? rootPath,
  ) async {
    final buf = StringBuffer('【压缩后自动重读活跃文件】\n');
    var included = 0;
    for (final f in files) {
      if (included >= rereadMaxFiles) break;
      try {
        final abs = p.isAbsolute(f)
            ? f
            : (rootPath == null ? null : p.join(rootPath, f));
        if (abs == null) continue;
        final file = File(abs);
        if (!await file.exists()) continue;
        if (await file.length() > rereadMaxFileBytes) continue;
        // A4：length 判定与读取之间存在 TOCTOU 窗口，文件被外部涨大时
        // readAsString 会全量进内存。改为 openRead(0, cap+1) 流式只读
        // 上限+1 字节：累计超 cap 即判超限跳过该文件，绝不把涨大后的
        // 全文读入内存（与全仓有界读 B1 口径一致）。
        final chunks = <int>[];
        var total = 0;
        var overflow = false;
        try {
          await for (final part in file.openRead(0, rereadMaxFileBytes + 1)) {
            chunks.addAll(part);
            total += part.length;
            if (total > rereadMaxFileBytes) {
              overflow = true;
              break;
            }
          }
        } catch (_) {
          continue;
        }
        if (overflow) continue;
        var text = utf8.decode(chunks, allowMalformed: true);
        if (text.length > rereadMaxChars) {
          var cut = rereadMaxChars;
          // 不截在 UTF-16 代理对中间，避免产生孤代理破坏后续 JSON 编码。
          final cu = text.codeUnitAt(cut - 1);
          if (cu >= 0xD800 && cu <= 0xDBFF) cut--;
          text = '${text.substring(0, cut)}\n…（内容过长已截断）';
        }
        buf
          ..writeln('<file path="$f">')
          ..writeln(text)
          ..writeln('</file>');
        included++;
      } catch (_) {
        // 读取失败静默跳过，不阻断压缩续跑。
      }
    }
    return included == 0 ? null : buf.toString();
  }

  /// F1：压缩后为被摘要的最近访问文件生成"代码折叠地图"（签名/类型大纲），
  /// 与 [rereadActiveFilesBlock] 并排注入压缩后续跑请求，模型据此仍知道
  /// 关键函数签名而不必全文重读。无可用大纲返回 null（不注入空块）。
  /// A15：随 buildCodeFoldMap 改异步（同步读盘卡 UI isolate）。
  static Future<String?> codeFoldMapBlock(
    List<String> files,
    String? rootPath,
  ) => buildCodeFoldMap(rootPath, files);

  /// 折叠 3+ 连续空行为单个段落间隔（含空格/制表空行）。
  /// 模型每个工具步的文本常以多换行收尾，`reply += stepText` 逐步累积后
  /// 步骤间可出现 3~12 行连续空行：流式块用普通 Text 逐行渲染即成大段空白，
  /// 落盘对话文件同样膨胀。与 MarkdownBody 的 CommonMark 口径对齐
  /// （连续空行 = 单个段落间隔），流式与完成后显示一致。
  static String compactBlankLines(String text) =>
      text.replaceAll(RegExp(r'(?:\n[ \t]*){3,}'), '\n\n');

  /// 熔断 key 归一化：同工具+同路径/同命令/同问题只计一次，
  /// 微调 offset/limit/tail/空格不重置计数，否则换个参数即绕过熔断。
  /// R2-06测试可见：default分支同样可断言不混池。
  static String failureKeyForTest(String toolName, Map<String, dynamic> args) =>
      _failureKey(toolName, args);

  /// 无 usage 步的兜底 token 增量（测试可见）：只累加较上次全量估算的
  /// 新增差值，此前每步全量 estimateMessages(messages) 重复累计历史，
  /// 多步后 token 虚高提前熔断。有 usage（服务端已计全量 prompt）或
  /// 无增量（含裁剪后估算回落）时不累加。
  static int estimateStepDelta({
    required int previousEstimate,
    required int currentEstimate,
    required bool stepHadUsage,
  }) {
    if (stepHadUsage) return 0;
    final cur = currentEstimate.clamp(0, 200000);
    return cur > previousEstimate ? cur - previousEstimate : 0;
  }

  /// B1：流中断瞬态错误分类（cline §4.1.19/4.1.23 口径）——HTTP 200
  /// 建立后流中途失败。429/5xx 请求层错误由 agent_client._sendWithRetry
  /// 退避重试，此处只兜流中断场景。
  @visibleForTesting
  static bool isTransientStreamErrorStatic(Object e) {
    // B3：本地配额熔断（StreamBudget 超限）不是网络瞬态——原请求原链
    // 重发只会再烧一遍同等预算，直接终态不重试。
    if (e is StreamBudgetExceededException) return false;
    final m = '$e';
    // 半截 SSE/JSON 解析失败是"流中途断"最典型的表现（网关静默切断、
    // 代理截断响应体）：此前只有文案命中词表才算瞬态，FormatException
    // 直接穿成"请求失败"不重试。
    if (e is FormatException) return true;
    // A5-R1（本轮修正）：流空闲超时改为可重试——重发安全（本条流没有任何
    // 已输出内容），而"不重试直接终态"的代价是整轮排查成果作废、只能手点
    // 重试从头再来（用户实测反馈"有时候没重试就直接中断了"）。成本由 turn
    // 侧单独限次（空闲超时最多重发 1 次，其余瞬态 3 次）。
    return m.contains('流空闲超时') ||
        // 首包超时（响应头已到、首个字节迟迟不到——推理模型长思考期）
        // 同属"这条流一条数据都没给"，重发安全，按瞬态处理。
        m.contains('首包超时') ||
        m.contains('Connection closed') ||
        m.contains('Connection reset') ||
        m.contains('Connection terminated') ||
        m.contains('SocketException') ||
        m.contains('ClientException') ||
        m.contains('IncompleteRead') ||
        m.contains('TimeoutException');
  }

  /// B2 校验钩子（公开便于单测）：上下文溢出错误分类（zed #63596 口径）。
  @visibleForTesting
  static bool isContextOverflowErrorStatic(Object e) {
    final m = '$e'.toLowerCase();
    return m.contains('prompt is too long') ||
        m.contains('context length') ||
        m.contains('maximum context') ||
        m.contains('context_length_exceeded') ||
        m.contains('context window') ||
        m.contains('input length exceeds');
  }

  /// A11（公开便于单测）：整轮 catch 的瞬态错误分类——取消/超时/网络类
  /// （含 package:http 的 ClientException，与 isTransientStreamErrorStatic
  /// 对同一网络层异常的认定保持一致）走原收尾不落"疑似实现缺陷"日志；
  /// 其余（TypeError/RangeError 等编程错误）先带栈留痕。
  @visibleForTesting
  static bool isTransientTurnErrorStatic(Object e) {
    // B3：本地配额熔断归"预期终态"——不是编程缺陷，不得落"疑似实现缺陷"
    // error 日志（用户气泡文案由异常自身 message 直出，保持可读）；
    // 同时不重试（与 isTransientStreamErrorStatic 同口径判 false）。
    if (e is StreamBudgetExceededException) return true;
    return e is TimeoutException ||
        e is SocketException ||
        e is http.ClientException ||
        // A10：中断哨兵类型直达瞬态集（不再认含"中断"文案的 StateError
        // ——文本匹配可被上游错误体污染，编程类 StateError 反被漏记）。
        e is RequestAbortedException ||
        (e is StateError && '$e'.contains('中断')) ||
        e is HandshakeException ||
        e is HttpException;
  }

  // B11：长任务防系统休眠（zed #53130 口径，macOS）——run 期间启动
  // caffeinate -dimsu（阻止 display/idle/system 睡眠 + 用户断言），
  // 全部运行结束/异常退出即终止。Win/Linux 需平台通道，后续评估。
  Process? _caffeinate;
  bool _caffeinateWanted = false;
  // A1：spawn 代次——每次 _startCaffeinate 自增。快速 start→stop→start 时
  // 两次 spawn 的 then 回调都见 wanted==true，旧代次进程后到即覆盖
  // _caffeinate（先到的句柄被顶成孤儿永不 kill）；then 回调仅接受当前
  // 代次进程，旧代次直接杀。
  int _caffeinateGen = 0;

  /// 测试注入点：caffeinate 可执行文件与参数。
  @visibleForTesting
  String caffeinateCommandForTest = 'caffeinate';
  @visibleForTesting
  List<String> caffeinateArgsForTest = const ['-dimsu'];

  /// 写批 touched 收集：混合批写串行落盘后，供 _refreshStaleReads 判定
  /// 哪些只读结果已过期（同文件读旧→写新）。
  /// R7-01 测试钩子：单测走公开口径验路径收集与复核替换，不碰私有 _PendingToolCall。
  static Set<String> writeBatchTouchedPathsForTest(
    List<Map<String, dynamic>> batchArgs,
  ) {
    final out = <String>{};
    for (final args in batchArgs) {
      // R5-1：只收目标路径——落盘toolResult.touchedFiles对move/copy
      // 只含目标to（源from未被写入）。此前连from一起收，源旧读被误判过期
      // 触发多余重读（源已删/未变，重读失败即跳过，浪费一次IO）。
      for (final key in ['path', 'to', 'newPath']) {
        final v = '${args[key] ?? ''}'.trim();
        if (v.isNotEmpty) out.add(v);
      }
      final patches = args['patches'];
      if (patches is List) {
        for (final item in patches.whereType<Map>()) {
          final v = '${item['path'] ?? ''}'.trim();
          if (v.isNotEmpty) out.add(v);
        }
      }
    }
    return out;
  }

  /// R7-01 测试钩子：tool 消息旧读替换（复核写后新值回填 messages 的最小口径）。
  /// 返回被替换条数，调用方再断言内容。
  static int replaceStaleReadForTest({
    required List<Map<String, dynamic>> messages,
    required String toolCallId,
    required String freshOutput,
  }) {
    var n = 0;
    for (var k = messages.length - 1; k >= 0; k--) {
      final m = messages[k];
      if (m['role'] == 'tool' && m['tool_call_id'] == toolCallId) {
        m['content'] = freshOutput;
        n++;
        break;
      }
    }
    return n;
  }

  /// R1-1测试钩子：空id回退按文本匹配时，只杀首个未取消在途。
  /// 返回应取消的下标，无可取消返回-1。调用方onAbandon同口径（首个即停）。
  static int firstCancellableIndexForTest(
    List<String> tasks,
    List<bool> cancelled,
    String wantTask,
  ) {
    for (var i = 0; i < tasks.length; i++) {
      if (tasks[i] == wantTask && !cancelled[i]) return i;
    }
    return -1;
  }

  /// R1-2回填口径：空id缺失回填。取消态回中断，非取消回失败占位，
  /// 永不回null（此前非取消回null被下游误记为用户拒绝）。
  /// A22：由 emptySpawnFallbackForTest 更名——生产 spawnResultOf 在用，
  /// 非 test 专属钩子。
  static AgentToolResult spawnResultFallback({required bool cancelled}) {
    return cancelled
        ? AgentToolResult(ok: false, output: '用户中断，已取消。')
        : AgentToolResult(ok: false, output: '子Agent无结果，已跳过。');
  }

  /// R1-11：工具调用指纹桶（会话 → 指纹 → 次数），成功失败都计。
  /// 达到 [_toolCallRepeatThreshold] 注入系统提示；会话删除/新轮不重清
  /// （跨轮重复同样需提示，OpenHands 同口径为会话级）。
  final Map<String, Map<String, int>> _toolCallFingerprints = {};
  static const int _toolCallRepeatThreshold = 5;

  /// R1-11（测试可见）：指纹 = 工具名 + 规范化 args JSON（键排序、序无关）。
  @visibleForTesting
  static String toolCallFingerprintForTest(
    String toolName,
    Map<String, dynamic> args,
  ) => _toolCallFingerprint(toolName, args);

  static String _toolCallFingerprint(
    String toolName,
    Map<String, dynamic> args,
  ) {
    Object? canon(Object? v) {
      if (v is Map) {
        final keys = v.keys.map((k) => '$k').toList()..sort();
        return <String, Object?>{for (final k in keys) k: canon(v[k])};
      }
      if (v is List) return [for (final e in v) canon(e)];
      return v;
    }

    try {
      return '$toolName ${jsonEncode(canon(args))}';
    } catch (_) {
      return '$toolName $args';
    }
  }

  int _bumpToolCallFingerprint(String sessionId, String fingerprint) {
    final bucket = _toolCallFingerprints.putIfAbsent(sessionId, () => {});
    final n = (bucket[fingerprint] ?? 0) + 1;
    bucket[fingerprint] = n;
    return n;
  }

  /// 子 Agent：委托独立运行时，不再共享主循环的 client / 取消标记 / 状态。
  /// 5.2 父级总量上限：每轮最多 3 个子 Agent，避免父 45-100 步顺序 spawn 上百个。
  /// 并发计数：同一批次多个 spawn_subagent 可并行执行，_subagentsThisTurn 预占名额，
  /// 执行完（成功/失败/拒绝）均不归还，保证每轮总量上限不变。
  /// 新轮窗口：run 入口只重置本轮名额计数，上轮在途孤儿仍占 _activeSubagents
  /// 活跃位——新轮 spawn 前先扣掉在途数。口径（R-QUOTA-DOC）：每会话每轮
  /// ≤3 个；孤儿未收敛时新轮让路，瞬时全局并发软上限 6（孤儿由超时/取消
  /// 自摘收敛），与 _runSubagent 内 newTurnQuotaLeft 分支一致。
  /// A2：三项计数按 sessionId 分桶（与 _subagentGenBySession 同模式）——
  /// 此前全局单值，并行 A/B 会话互相重置/累计，A 轮首清零把 B 的在途
  /// 名额/用量一并清掉，B 的预算熔断失真。
  final Map<String, int> _subagentsThisTurn = {};
  final Map<String, int> _subagentPromptTokensThisTurn = {};
  final Map<String, int> _subagentCompletionTokensThisTurn = {};

  /// 子 Agent 预算预留：在途 spawn 按 [subagentReserveUnit]（设置里的子 Agent
  /// 不进账本；完成按实际结算后释放。防止 3 个子 Agent 并发各烧 20k，
  /// 执行中绕过 turnTokenBudget 熔断。A2：同按会话分桶。
  final Map<String, int> _subagentReservedTokens = {};

  /// D1：Goose 式子 Agent 排队——会话维度的待启动队列（元素为排队 id）。
  /// 超出并发硬顶时 spawn 不直接拒绝，而是入队返回 queued；runtime 释放
  /// 时出队并启动下一个。取消/删会话时清空，防孤儿 runtime。
  final Map<String, Queue<String>> _subagentQueueBySession = {};
  final Map<String, _QueuedSubagentRequest> _subagentQueuedRequests = {};

  /// 本轮子 Agent 摘要：轮末收敛为嵌套记录，不再拼入正文 markdown。
  /// 对话区以嵌套结构显示（任务标题常显、摘要默认折叠），主 Agent 只露结论。
  /// 带世代号：取消后晚到的旧轮分支不再污染新一轮。
  /// R1-06：加sessionId——此前只按gen隔离，并行A/B同代互串嵌套区。
  /// status：完成结局（done/failed/timeout/cancelled）——失败不再静默丢弃，
  /// 历史嵌套区如实展示，UI 按状态着色。
  /// steps：子 Agent 的步骤轨迹（Trae 子任务步骤清单口径，历史消息可展开）；
  /// ms：本次派生耗时（在途卡片与完成卡都显示「N 步 · Ns」）。
  final List<
    ({
      int gen,
      String sessionId,
      String task,
      String output,
      String status,
      List<SubAgentStep> steps,
      int? ms,
    })
  >
  _subagentReports = [];

  /// 子 Agent 世代：每轮 run 入口只推进本会话世代，finally 里按
  /// (sessionId,gen) 复合键结算，上一轮被取消的分支晚到时直接丢弃，
  /// 不污染新轮报告/记账。
  /// R1-1：按会话分桶——此前全局 int，并行会话互相推进世代即互作废旧轮。
  final Map<String, int> _subagentGenBySession = {};

  /// 本世代已登记的在途子 Agent（按会话分桶）：新轮 spawn 时只把本会话
  /// 旧世代残留计为拥塞，同批同世代的在途已有 _subagentsThisTurn 名额
  /// 预占，不重复扣减，避免同批 3 并发把自己误判为“在途已满”。
  final Map<String, Set<SubagentRuntime>> _subagentsOfGen = {};

  /// 子 Agent 启动时刻：在途卡片显示「进行中 N 秒」、完成记录落盘耗时。
  /// 按 runtime 实例记录，回收时移除（不按任务名，避免同名互盖）。
  final Map<SubagentRuntime, DateTime> _subagentStartedAt = {};

  /// E5-MODEL：本轮 run 传入的 provider 集合快照（spawn model 解析、压缩
  /// 摘要模型解析用）。按会话分桶——实例级单份时并行 run() 互踩（与
  /// _planBindingBySession 同因同解）。
  final Map<String, List<AiProviderConfig>> _activeProvidersBySession = {};

  List<AiProviderConfig> _activeProvidersOf(String sessionId) =>
      _activeProvidersBySession[sessionId] ?? const [];

  /// E5-MODEL：按模型 id 解析子 Agent 的 (provider, model)。
  /// 顺序：当前 provider 优先，再遍历本轮已配置 provider；仅接受
  /// enabled 的模型（未在设置勾选的模型不可被子任务越权使用）。
  static (AiProviderConfig, AiModelOption)? resolveSubagentModel(
    String id, {
    required AiProviderConfig preferred,
    List<AiProviderConfig> providers = const [],
  }) {
    for (final p in [preferred, ...providers]) {
      for (final m in p.models) {
        if (m.id == id && m.enabled) return (p, m);
      }
    }
    return null;
  }

  /// B12（测试可见）：指定会话最近一次请求的上下文分解，跑过一轮后应非空。
  /// A8：改按会话取桶——并行会话各自读各自的，不再互串。
  @visibleForTesting
  ({int system, int tools, int history, int latest})?
  lastContextBreakdownForTest(String sessionId) =>
      _contextBreakdownBySession[sessionId];

  /// 本轮进行中的命令轨迹（流式块嵌套显示用，只读快照）：
  /// 与 _turnCommands 镜像，记录时同步更新并 notify，轮末随 ChatMessage 落盘。
  /// 按会话分桶：并行 A/B 各看各的命令轨迹，不再串到最后开轮的会话；
  /// 空 session 走旧全局兜底（旧单测/异常路径）。
  List<CommandRecord> _turnCommands = const [];
  final Map<String, List<CommandRecord>> _turnCommandsBySession = {};

  /// T1：本轮工具活动计数桶（reads/searches/computers/browsers）——
  /// Trae 对话流「已读取 N 个文件，搜索 N 次 ›」摘要行的数据源。
  /// `_pushCommandTrace` 是全工具统一钩子，在此按工具名分桶；
  /// 生命周期与命令轨迹桶同口径（turn_prep/run/lifecycle 同步重置），
  /// 轮末随 ChatMessage.toolCounts 落盘，历史会话回看不再依赖内存桶。
  final Map<String, Map<String, int>> _toolActivityBySession = {};

  /// 本轮读取过的文件路径桶（按会话去重保序）——摘要行展开后逐行列出
  /// 读了哪几个文件，与改动文件 [ChatMessage.files] 分开维护。
  final Map<String, List<String>> _readFilesBySession = {};

  /// 本轮已更改（写/编辑/新建/删除/移动）的文件路径（去重保序）——对话流
  /// 最底部的「已更改 xxx」行用它，与读取清单同生命周期。
  final Map<String, List<String>> _changedFilesBySession = {};

  /// 本轮搜索过的关键词桶（按会话去重保序）——摘要行 searches 组展开
  /// 后逐行列出搜了什么，不再只给一个次数。
  final Map<String, List<String>> _searchQueriesBySession = {};

  /// 各会话当前工作区根（读文件跟随打开时相对路径要拼成绝对路径）。
  /// 生命周期与读取清单桶同口径（轮首写入、轮末/会话回收摘除）。
  final Map<String, String?> _rootPathBySession = {};

  /// C-CTX-4：本轮**全部**工具调用轨迹桶（名+参数摘要+结果开头）。
  /// 与 _turnCommandsBySession 的区别：命令桶只收 run_command/terminal/
  /// browser 等有 UI 命令卡的调用，文件读写/搜索根本不进；而跨轮历史需要
  /// "做过什么、看到了什么"，缺了这些模型下一轮就是失忆。
  /// 只喂 [_historyText]，不参与 UI；生命周期与命令桶同口径。
  final Map<String, List<CommandRecord>> _turnToolTraceBySession = {};

  /// 本轮工具轨迹只读快照（落盘/历史重建共用）。
  List<CommandRecord> toolTraceOf(String sessionId) => sessionId.isEmpty
      ? const []
      : (_turnToolTraceBySession[sessionId] ?? const []);

  static void recordCommandTraceForTest(
    List<CommandRecord> out,
    String toolName,
    Map<String, dynamic> args,
    AgentToolResult result,
  ) => _recordCommandTrace(out, toolName, args, result);
}
