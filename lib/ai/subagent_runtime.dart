import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'agent_client.dart';
import 'agent_tool_schemas.dart';
import 'subagent_step.dart';
import 'agent_tools.dart';
import 'command_process_manager.dart';
import 'context_compactor.dart';
import 'provider_config.dart';
// R1-6：复用 Registry 层参数校验纯函数（ToolArgs.validate），
// 子 Agent 执行侧与主循环同口径钳制。
import 'tool_registry.dart' show ToolArgs;

/// B1：写档子 Agent 的守卫执行通道——写类工具经父循环注册表守卫链
/// （八档审批 + 写串行锁 + 档位白名单/fileRegex）执行，不旁路。
/// 返回 null = 被用户拒绝/会话取消。
typedef GuardedToolExecute =
    Future<AgentToolResult?> Function(
      String toolName,
      Map<String, dynamic> args,
    );

/// 子 Agent 独立运行时：只读调研，独立 client / 取消标记 / 上下文。
/// 不再与主 Runner 共享 _currentTool / _cancelRequested，避免状态交错。
/// depth 固定为 1：只读工具集天然不含 spawn_subagent，不可再套娃。
class SubAgentProgress {
  SubAgentProgress({
    required this.task,
    this.step = '',
    this.thought = '',
    this.output = '',
    this.steps = const [],
  });

  /// 子 Agent 任务描述（spawn 时的 task）。
  final String task;

  /// 到目前为止的步骤轨迹（Trae 子任务展开后的步骤清单口径）：
  /// 每步带工具动作、该步思考/正文与成败，UI 直接按步渲染时间线。
  /// 与 step/thought/output 三段平铺并存——旧入口（远控、悬浮窗）继续
  /// 读平铺字段，新 UI 读 steps，互不依赖。
  final List<SubAgentStep> steps;

  /// 子 Agent 到目前为止的思考原文（reasoning 累积）。此前整段丢弃，UI 只能
  /// 看到"第 N 步调研中"一行——用户口径「子 Agent 思考和输出也要显示」。
  final String thought;

  /// 子 Agent 到目前为止的正文输出（content 累积，工具调用前/步末的文本）。
  final String output;

  /// 当前步文本摘要（最近一条 content/工具名，格式 "toolName path"）。
  /// R-PROG-TOOL：原 tool 字段与 step 文本重复且全库无消费，已删除——
  /// UI 嵌套行直接展示 step 即可见正在用的工具。
  final String step;
}

class SubagentRuntime {
  SubagentRuntime({
    AgentClient? client,
    // 步数上限：0 = 不限（默认），与主循环 agentMaxSteps 同口径。
    //
    // 此前硬编码 6：调研类子任务（"读一遍项目结构/找某个实现"）光读文件
    // 就要 5~10 步，第 6 步还带 tool_calls → 判「超步数截断」且摘要为空
    // → ok:false，UI 上就是"子 Agent 失败（无输出）"。用户根本没设步数，
    // 却被默认值卡死。真正的兜底是 tokenBudget（20000）与 timeoutSeconds
    // （300s / 异步看门狗），步数不该当第一道闸。
    this.maxSteps = 0,
    // A5：默认 300s 对齐写审批等待（approval 5min）——此前 60s 会在
    // 写档子 Agent 逐笔写审批等待中途掐断（写审批本就不做 30s 熔断，
    // 外层却仍生效），任务截断但审批随后放行、摘要分叉。
    this.timeoutSeconds = 300,
    this.tokenBudget = defaultTokenBudget,
    this.ownerSessionId = '',
    // G4-R2：本运行时所处的派生深度（主循环直派=1）。默认 1：达到
    // maxSubagentSpawnDepth 上限后 _runInner 工具门拒绝 spawn_subagent。
    this.spawnDepth = 1,
    // 读文件跟随打开：子 Agent 的 read_file 同样驱动编辑器预览位打开，
    // 由父 Runner 注入（与主循环 onFileRead 同一回调）。
    this.onFileRead,
  }) : _client = client ?? AgentClient();

  /// 读文件命中后回调绝对路径（父 Runner 注入，可能为 null）。
  final void Function(String absolutePath)? onFileRead;

  /// 默认 token 预算：父循环 spawn 前按此值预占，防止并行超支。
  static const int defaultTokenBudget = 20000;

  /// G4-R2：spawn_subagent 嵌套深度上限（默认 1：子 Agent 不得再派生）。
  /// 子 Agent 的 spawn 入口是 _runInner 工具门（子 Agent 经 AgentTools.execute
  /// 调 spawn_subagent 本就被「需经 Runner 调度」挡住，且 schema 供给层已滤除；
  /// 此处在执行门再显式拦截）：调用方 spawnDepth 达上限即直接拒绝并返回明确
  /// 错误信息，不进审批（子 Agent 无审批通道）。可配置：放宽上限需同步让
  /// Registry 侧按 depth 派生更深层运行时，当前生产恒为默认值。
  static int maxSubagentSpawnDepth = 1;

  /// G4-R2：异步子 Agent 时长上限——Runner 侧 spawn_subagent(async:true)
  /// 看门狗，任务超过该时长即 requestCancel 并以「超限终止」失败占位入池，
  /// pending/归属与正常完成同口径清理（poll_task 返回失败态不谎报运行中）。
  /// token 预算上限由运行时自身 tokenBudget 熔断承担，此处只补时长维度。
  static Duration asyncSubagentMaxDuration = const Duration(minutes: 10);

  final AgentClient _client;
  final int maxSteps;
  final String ownerSessionId;

  /// G4-R2：本运行时的派生深度（主循环直派=1）。与
  /// maxSubagentSpawnDepth 配合实现嵌套上限守卫。
  final int spawnDepth;

  /// 全程超时兜底（秒），默认 60。
  final int timeoutSeconds;

  /// token 预算，默认 20000；超预算即截断返回已有摘要。
  /// 0/负数 = 不限（设置页「子 Agent 预算」调成不限时），此时只靠步数与
  /// 时长兜底；判定点全部按 `tokenBudget > 0 &&` 短路。
  final int tokenBudget;
  bool _cancelRequested = false;

  /// 超时取消后底层 [_runInner] 仍未收敛时为 true；此时不能提前 dispose client。
  bool _orphanActive = false;
  bool _clientDisposeRequested = false;
  bool _clientDisposed = false;

  /// R18-05：孤儿强制释放总上限（秒）——超时后 5s 收敛等待再加这么久，
  /// 孤儿（MCP hang 等无取消句柄场景）仍不退出即按 ownerSessionId 强制
  /// 兜底释放，防 whenComplete 兜底在孤儿永不完成时永不执行、子 Agent
  /// 私有终端仓/后台任务句柄永久泄漏。生产默认 30s，测试可调小。
  int orphanGraceSeconds = 30;

  /// R1-1：取消态可见——onAbandon空id回退文本匹配时调用方需跳过已取消实例，
  /// 否则同批同task双spawn单超时全杀。只读暴露，不破坏封装。
  bool get isCancelled => _cancelRequested;

  /// 子 Agent 自带的 AgentTools 句柄：复用同一 processManager，
  /// dispose 时统一释放后台任务/终端，避免每 spawn 泄漏一套。
  AgentTools? _tools;

  /// 超时记账快照：_runInner 内每步更新，timeout 分支取回，
  /// 否则超时前已烧 token 全丢致父循环预算低估。
  int? _lastPromptTokens;
  int? _lastCompletionTokens;

  /// 上一步的结束原因（length=被输出上限截断 / stop=正常收尾）。
  /// 只用于空产出时的可查诊断：思考型模型把预算全花在 reasoning 上时，
  /// 卡片此前只有一句「未产出任何内容」，看不出是截断还是模型就这么回。
  String? _lastFinishReason;

  /// 继承父循环 client 的请求预算。
  ///
  /// 子 Agent 用的是自建 [AgentClient]：此前只继承了 maxRetries，输出上限、
  /// 首包/空闲超时全是 client 默认值。思考型模型（尤其高思考档）会把默认
  /// 输出预算整块花在 reasoning 上，正文与 tool_calls 双双为空——卡片表现
  /// 成「1 步 · 14s · 未产出任何内容」或「已完成但没有正文结论」。
  void inheritClientBudget({
    int? maxOutputTokens,
    int? idleTimeoutSec,
    int? connectTimeoutSec,
  }) {
    if (maxOutputTokens != null && maxOutputTokens > 0) {
      _client.maxOutputTokens = maxOutputTokens;
    }
    if (idleTimeoutSec != null && idleTimeoutSec > 0) {
      _client.idleTimeoutSec = idleTimeoutSec;
    }
    if (connectTimeoutSec != null && connectTimeoutSec > 0) {
      _client.connectTimeoutSec = connectTimeoutSec;
    }
  }

  /// 测试用：确认父预算确实落到了自建 client 上。
  @visibleForTesting
  int get debugMaxOutputTokens => _client.maxOutputTokens;

  @visibleForTesting
  int get debugIdleTimeoutSec => _client.idleTimeoutSec;

  @visibleForTesting
  int get debugConnectTimeoutSec => _client.connectTimeoutSec;

  /// 空产出的可查线索：思考字数 · 结束原因 · 本次输出上限。
  String _emptyDiagnosis(int thoughtChars) {    final parts = <String>[];
    if (thoughtChars > 0) parts.add('思考 $thoughtChars 字');
    final finish = _lastFinishReason;
    if (finish != null && finish.isNotEmpty) parts.add('finish=$finish');
    final cap = _client.maxOutputTokens;
    parts.add(cap > 0 ? '输出上限 $cap tokens' : '未设输出上限（按服务端默认）');
    return parts.join(' · ');
  }

  /// B21：异步路径的外层时长超限占位也要带用量——此前只有同步 run 的
  /// timeout 分支读快照，异步派生超限时预占/已烧 token 全丢，父循环
  /// 预算与 UsageLedger 系统性漏计异步子 Agent 消耗。
  int? get lastPromptTokens => _lastPromptTokens;
  int? get lastCompletionTokens => _lastCompletionTokens;

  /// 规则1 #5：上次 run() 的结构化结局——调用方（Runner 结算留痕）按
  /// 字段定性 status，取代按 output.contains('超时'/'已取消') 文本猜测
  /// （与 FanoutResult.timedOut/interrupted 结构化标记同口径：占位文案
  /// 可随意改，定性不失配）。每次 run() 入口复位，finally 读到的必是
  /// 本次运行的真实结论。
  bool _lastRunTimedOut = false;
  bool _lastRunInterrupted = false;

  /// 上次 run() 是否以全程超时截断收尾（run() 的 TimeoutException 分支）。
  bool get lastRunTimedOut => _lastRunTimedOut;

  /// 上次 run() 是否以取消占位收尾（_runInner 的取消出口）。
  bool get lastRunInterrupted => _lastRunInterrupted;

  /// D2：最近一次 run() 的消息轨迹。_runInner 内 messages 的同一引用
  /// （随循环原地增长），结算后由 Runner 取用落续跑快照
  /// （SubagentResumeStore），供 poll_task(resume:true) 取回上下文。
  List<Map<String, dynamic>> _lastMessages = const [];

  /// D2：最近一次 run() 的消息轨迹只读快照。
  List<Map<String, dynamic>> get lastMessages =>
      List.unmodifiable(_lastMessages);

  /// 最近一次 run() 的步骤轨迹（结算后由 Runner 取走，落盘进嵌套记录，
  /// 历史消息里也能按步展开——Trae 子任务"步骤清单"口径）。
  List<SubAgentStep> get lastSteps => List.unmodifiable(_lastStepTrace);
  List<SubAgentStep> _lastStepTrace = const [];

  void requestCancel() {
    _cancelRequested = true;
    try {
      // 按归属会话中断：子 Agent 自带独立 client，abort 只标本会话，
      // 不关闭共享连接（主 Runner 的 AgentClient 与此独立，无串扰）。
      // R-SUBCANCEL：空 ownerSessionId 会命中 AgentClient 全局 abort 分支，
      // 污染所有并行会话的在途流——旧测试/异常路径可能传空，此处跳过。
      if (ownerSessionId.isNotEmpty) {
        _client.abort(sessionId: ownerSessionId);
      }
    } catch (_) {}
    // 取消传播到在途 search_text：底层 isolate 不再跑到自然结束。
    try {
      _tools?.cancelSessionWork(ownerSessionId);
    } catch (_) {}
  }

  /// 子 Agent 实时动态：UI 嵌套显示"在干什么"用。
  /// 流式回调每步推送，Runner 侧经 onProgress 转发后 notifyListeners。
  void Function(SubAgentProgress progress)? onProgress;

  /// 只读调研并返回摘要。非只读工具名直接拒绝，不透给执行层。
  /// [allowedTools] 为父循环的 activeSkillAllowedTools：非空时取交集收紧，
  /// 避免子 Agent 拿全量只读工具造成特权提升。
  /// [processManager] 由父循环注入复用：子 Agent 的后台任务/终端挂同一管理器，
  /// 父循环取消/退出时统一终止，不再每 spawn 泄漏一套。
  Future<AgentToolResult> run({
    required String task,
    required List<String> files,
    required AiProviderConfig provider,
    required AiModelOption model,
    required String rootPath,
    int? maxRetries,
    Set<String>? allowedTools,
    CommandProcessManager? processManager,
    List<String> todos = const [],
    // R7-S1：plan/research 承接——plan 只出方案不落 diff。
    // B1-3：architect 同属只规划模式（Aider architect/editor 分层口径）——
    // mode='architect' 或 task 以 'architect:' 前缀触发，见
    // normalizeSubagentModeForTest；执行期仍由主循环走现行审批。
    String mode = 'research',
    // R20-A1：非超时异常收敛开关——同步单 spawn 路径无外层捕获，异常直接
    // 穿透炸父循环且 token 漏记账，默认收敛为 ok:false 占位；异步派生路径
    // 外层有完整 catch/清理（失败不入结果池契约，agent_core_subagents A4），
    // 传 throwOnError:true 保持异常上抛走既有口径。
    bool throwOnError = false,
    // B1：写档守卫通道——mode='write' 时写类工具经父循环注册表守卫链执行
    //（八档审批+写串行+档位策略）；null 且 mode='write' 时写工具按只读
    // 底线拒绝（不旁路放行）。
    GuardedToolExecute? guardedExecute,
    // E3：模板 permission deny 拒绝清单（写类工具名，如 write: deny 展开
    // 的全集）——生效于工具注册层（不进请求 schema）与执行门禁层（调用
    // 直接返回被拒结果，与审批 deny 同口径）。null/空=未声明，行为不变。
    Set<String>? deniedTools,
  }) async {
    // A4：持有 _runInner Future——超时后孤儿仍在途（abort 感知需数秒），
    // finally 立即 disposeTools 会与孤儿在途 tools.execute/流读取构成
    // use-after-dispose 竞态（杀掉的终端/搜索句柄可能被孤儿复用）。
    Future<AgentToolResult>? inner;
    // 规则1 #5：每次 run() 复位结构化结局——晚到的上一次结论不得污染
    // 本次结算定性。
    _lastRunTimedOut = false;
    _lastRunInterrupted = false;
    // D2：轨迹随每次 run 复位——上一轮的残留不得被本轮结算误落快照。
    _lastMessages = const [];
    // R-ORPHAN-DISPOSE：超时且孤儿未收敛时置位，finally 让路。
    var orphanUnconverged = false;
    try {
      final fut = _runInner(
        task: task,
        files: files,
        provider: provider,
        model: model,
        rootPath: rootPath,
        maxRetries: maxRetries,
        allowedTools: allowedTools,
        processManager: processManager,
        todos: todos,
        mode: mode,
        guardedExecute: guardedExecute,
        deniedTools: deniedTools,
      );
      inner = fut;
      // B4：上限放宽到 7200s——异步派生路径显式传 timeoutSeconds =
      // asyncSubagentMaxDuration+1（默认 601s）使外层时长看门狗真正兜底，
      // 原 600s 上限会把显式值钳回与看门狗相等，外层退化成与内层竞速。
      return await fut.timeout(
        Duration(seconds: timeoutSeconds.clamp(5, 7200)),
      );
    } on TimeoutException {
      // 超时即 abort：此前只返回截断结果，后台流式请求继续烧 token 直到服务端结束。
      // 记账保留：超时前已烧 prompt/completion 不丢，否则父循环预算低估。
      requestCancel();
      // 规则1 #5：结构化标记本次为超时收尾（调用方按字段定性，不再猜文本）。
      _lastRunTimedOut = true;
      // A4：先等孤儿 _runInner 感知取消退出（5s 上限防挂死）再释放工具。
      final orphan = inner;
      if (orphan != null) {
        _orphanActive = true;
        try {
          await orphan.timeout(const Duration(seconds: 5));
          _orphanActive = false;
        } catch (_) {
          // R-ORPHAN-DISPOSE：区分"孤儿已收敛"与"孤儿仍在途"——后者
          // 立即 disposeTools/client 会让其对已释放终端/句柄继续 execute
          // （use-after-dispose）。未收敛时把释放责任转挂到孤儿自身完成点：
          // 工具与 client 都等孤儿结算后再释放。
          orphanUnconverged = true;
          // R1-A3：whenComplete 透传孤儿错误——取消后 socket 异常等最终
          // 冒泡即未处理异步异常。转挂释放责任的同时以 then<void> 收敛
          // 错误通道，与下方 grace 兜底分支同口径。
          unawaited(
            orphan.then<void>(
              (_) async {
                await disposeTools();
                _orphanActive = false;
                _disposeClientIfRequested();
              },
              onError: (Object e) async {
                await disposeTools();
                _orphanActive = false;
                _disposeClientIfRequested();
              },
            ),
          );
          // R18-05：孤儿工具句柄收敛总上限——whenComplete 兜底依赖孤儿自然
          // 完成，孤儿永不完成（MCP hang 等无取消句柄场景）时 disposeTools
          // 永不执行，私有终端仓/后台任务句柄永久泄漏。grace 到点强制释放
          // 工具；client 仍等孤儿 Future 真正结算，避免 use-after-dispose。
          final grace = Duration(seconds: orphanGraceSeconds.clamp(1, 600));
          unawaited(
            Future<void>.delayed(
              grace,
            ).then((_) => disposeTools()).catchError((_) {}),
          );
        }
      }
      if (orphanUnconverged) {
        return AgentToolResult(
          ok: false,
          output:
              '子 Agent 超时（${timeoutSeconds}s）已截断；取消未在 5s 内收敛，'
              '工具释放延迟至后台孤儿退出（期间勿复用本会话终端）',
          touchedFiles: const [],
          promptTokens: _lastPromptTokens,
          completionTokens: _lastCompletionTokens,
        );
      }
      return AgentToolResult(
        ok: false,
        output: '子 Agent 超时（${timeoutSeconds}s）已截断',
        // R6-02 只读断言口径：touchedFiles 恒空。
        touchedFiles: const [],
        promptTokens: _lastPromptTokens,
        completionTokens: _lastCompletionTokens,
      );
    } catch (e) {
      // R20-A1：非超时异常同样收敛为 ok:false 占位——此前 run() 只接
      // TimeoutException，单 spawn 路径 _runInner 内部异常（非"已取消"
      // StateError 重抛、client socket 等运行时异常）直接穿透炸掉父循环
      // 整轮；且异常路径 result 为 null，已烧 token 漏记账。fanout 路径
      // 闭包本就有兜底，此处对齐同口径。_runInner 出错即已完成，finally
      // 正常释放工具，无孤儿悬挂。异步派生传 throwOnError:true 保持
      // 外层 catch/失败不入结果池的既有契约（agent_core_subagents A4）。
      if (throwOnError) rethrow;
      return AgentToolResult(
        ok: false,
        output: '子 Agent 异常终止：$e',
        touchedFiles: const [],
        promptTokens: _lastPromptTokens,
        completionTokens: _lastCompletionTokens,
      );
    } finally {
      // 超时/正常/取消任一路径都释放：此前 dispose 只关 client，
      // AgentTools 的后台任务/终端每 spawn 泄漏一套。
      // R-ORPHAN-DISPOSE：孤儿未收敛的超时路径跳过——释放责任已由
      // 上述返回说明移交孤儿 finally，此处抢先释放即 use-after-dispose。
      if (!orphanUnconverged) {
        await disposeTools();
      }
    }
  }

  /// 子代理禁用工具表（测试可见）：fetch/browser/MCP 外联与调度型工具。
  /// R1-01：补齐 browser_targets/browser_switch——readOnly 含 targets 但此前
  /// 未禁，子代理经 AgentTools.execute 走“未知工具”空转烧步数。
  /// R13R2：readOnly 集不再含 browser_screenshot（截图落盘/需 Chrome），
  /// 此处保留 browser_screenshot 禁用项做纵深（blocked 口径与 readOnly 解耦，
  /// 即使将来 readOnly 加回也不会穿透）。
  static const blockedTools = {
    'fetch_url',
    'mcp_list_resources',
    'mcp_read_resource',
    'mcp_list_prompts',
    'mcp_get_prompt',
    // 自研浏览器同样禁用：子 Agent 走 AgentTools.execute 直接执行，
    // 不支持 browser_*（它们由 ToolRegistry 经 BrowserService 调度），
    // 避免“未知工具”空转；主循环输出已包 untrusted，无需子代理再抓。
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
    // B6-01 新增写工具同样禁：子 Agent 无 BrowserService 调度，走未知工具空转。
    'browser_geolocate',
    // R8-03：新交互同样显式禁——前缀兜底已覆盖，此处枚举补齐可审计。
    'browser_drag',
    // 20h/20j：子 Agent 无 BrowserService 调度，显式禁（枚举可审计）。
    'browser_touch',
    'browser_window',
    'browser_select',
    'browser_upload',
    'browser_press',
    'browser_scroll',
    'browser_hover',
    'browser_dialog',
    'browser_download_dir',
    'browser_wait',
    'browser_wait_network_idle',
    'browser_pdf',
    'browser_go_back',
    'browser_stop_loading',
    'browser_viewport',
    'browser_user_agent',
    'browser_close_target',
    'browser_frames',
    // computer-use 本机操控同样禁：子 Agent 走 AgentTools.execute 直接执行，
    // 不支持 computer_*（它们由 ToolRegistry 经 AgentComputerTools 调度），
    // 避免“未知工具”空转；与 browser_ 前缀兜底同口径显式补齐可审计。
    'computer_screenshot',
    'computer_click',
    'computer_move',
    'computer_drag',
    'computer_scroll',
    'computer_press',
    'computer_type',
    'computer_open',
  };

  static bool isBlockedForTest(String name) =>
      blockedTools.contains(name) ||
      name.startsWith('browser_') ||
      name.startsWith('computer_');

  /// R7-02 子 Agent 允许集纯函数（测试可见）：readOnly - blocked - allowedTools
  /// 交集三层收紧。此前收紧逻辑散在 _runInner 内联，口径漂移不可测。
  /// R6-1：三处合一——allowedForTest/isDeniedForTest/内联供给判据
  /// 统一走 isDeniedForTest 任改一处即分裂的风险已收敛。
  static List<String> allowedForTest(
    List<String> readOnly, {
    Set<String>? allowedTools,
  }) {
    var out = readOnly.where((n) => !isDeniedForTest(n)).toList();
    if (allowedTools != null) {
      out = out.where((n) => allowedTools.contains(n)).toList();
    }
    return out;
  }

  /// R4-执行判据（测试可见）：blocked枚举或browser_/computer_前缀一律拒，
  /// 新增browser_*/computer_*无需改枚举。
  static bool isDeniedForTest(String name, {Set<String>? allowedTools}) {
    if (blockedTools.contains(name) ||
        name.startsWith('browser_') ||
        name.startsWith('computer_')) {
      return true;
    }
    if (allowedTools != null && !allowedTools.contains(name)) return true;
    return false;
  }

  /// B1-3（测试可见）：architect→executor 分层的模式归一纯函数。
  /// 触发口径（Aider architect/editor 分层）：mode 显式传 'architect'，
  /// 或 task 以 'architect:' 前缀——两种入口都归一到 architect 模式：
  /// 子 Agent 只做规划（分步执行方案+涉及文件+风险点），工具快照只含
  /// 只读工具，写入仍由主循环（executor）走现行审批执行。
  /// 只读派生底线不变：architect/plan 均不落 diff，research 维持原行为。
  /// B1：mode='write' 为写档——文件写工具经 guardedExecute 守卫链放行，
  /// 其余与 research 同底（research 归一口径不变，缺省仍 research）。
  /// 空产出兜底文案（纯函数，测试可见）：正文空缺时按真实轨迹合成
  /// 「它的思考 / 它执行过的步骤」，保证子 Agent 卡片永远有内容可读。
  /// 顺序有讲究：思考比步骤更接近"结论"，步骤只在连思考都没有时出场。
  @visibleForTesting
  static String digestOfForTest(
    List<SubAgentStep> stepTrace,
    String thought,
    int steps,
  ) => _digestOf(stepTrace, thought, steps);

  static String _digestOf(
    List<SubAgentStep> stepTrace,
    String thought,
    int steps,
  ) {
    final think = thought.trim();
    if (think.isNotEmpty) {
      final clipped = think.length > 1200
          ? '${think.substring(0, 1200)}\n…（思考过长，已截断）'
          : think;
      return '（本步没有正文结论，以下是子 Agent 的思考过程）\n$clipped';
    }
    final lines = <String>[];
    for (final s in stepTrace) {
      final action = s.action.trim();
      if (action.isNotEmpty) {
        lines.add('${s.index}. $action${s.status == 'fail' ? '（失败）' : ''}');
        continue;
      }
      final brief = s.preview();
      if (brief.isNotEmpty) {
        lines.add(
          '${s.index}. ${brief.length > 80 ? '${brief.substring(0, 80)}…' : brief}',
        );
      }
    }
    if (lines.isEmpty) return '';
    // 步骤很多时保留最近 24 条（前面加一行省略），避免卡片被刷屏。
    var kept = lines;
    if (kept.length > 24) {
      kept = ['…（前 ${kept.length - 24} 步略）', ...kept.sublist(kept.length - 24)];
    }
    return '（子 Agent 跑完 $steps 步但没有文字结论，以下是它实际执行过的动作）\n'
        '${kept.join('\n')}';
  }

  static String normalizeSubagentModeForTest(String mode, String task) {
    final m = mode.trim().toLowerCase();
    if (m == 'architect' ||
        task.trim().toLowerCase().startsWith('architect:')) {
      return 'architect';
    }
    if (m == 'plan') return 'plan';
    if (m == 'write') return 'write';
    return 'research';
  }

  /// R5-占位有界纯函数（测试可见）：未预载文件最多列5个+溢出单行，
  /// 此前skip(5)全量占位，100文件即上下文膨胀。
  static String unpreloadedPlaceholderForTest(List<String> files) {
    if (files.length <= 5) return '';
    final buf = StringBuffer();
    for (final f in files.skip(5).take(5)) {
      buf.writeln('--- $f ---（未预载）');
    }
    if (files.length > 10) {
      buf.writeln('（另有 ${files.length - 10} 个文件未列出：超出上限 10）');
    }
    return buf.toString();
  }

  /// R5-约束行纯函数（测试可见）：前30+溢出计数，与_runInner同口径。
  static String skillLineForTest(Set<String> allowedTools) {
    if (allowedTools.isEmpty) return '';
    final sorted = allowedTools.toList()..sort();
    final shown = sorted.take(30).join(', ');
    final suffix = sorted.length > 30 ? ' 等共 ${sorted.length} 个' : '';
    return '父任务 Skill 约束下你仅可用：$shown$suffix。\n';
  }

  /// R6-01 测试钩子：todos上下文拼接纯函数（最多10条各80字截断）。
  static String todosContextForTest(List<String> raw) {
    final clean = raw
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .take(10)
        .map((e) => e.length > 80 ? '${e.substring(0, 80)}…' : e)
        .toList();
    if (clean.isEmpty) return '';
    return '子任务清单（仅供参考，按序调研）：\n${clean.map((e) => '- $e').join('\n')}\n';
  }

  /// B1：本地工具执行（读类工具与 research 底线路径原样保留）——
  /// 单 Future + 1s 分片轮询：同一执行只发一次 tools.execute，取消/超时
  /// 只等当前分片，不再重调 execute 造成 30 路并发泄漏。子 Agent 终端归属
  /// spawn 会话（ownerSessionId）：父按 spawn 会话清理可达。
  Future<AgentToolResult> _executeLocalTool({
    required AgentTools tools,
    required String toolName,
    required Map<String, dynamic> effectiveToolArgs,
  }) async {
    // A2：fut 提升到外层作用域——熔断/取消分支需对在途 fut 做收敛
    // 等待与错误通道收敛（见下方两处 finally 处理）。
    Future<AgentToolResult>? fut;
    try {
      fut = tools.execute(
        toolName,
        effectiveToolArgs,
        sessionId: ownerSessionId,
      );
      var elapsed = 0;
      while (true) {
        if (_cancelRequested) {
          throw StateError('子 Agent 已取消');
        }
        try {
          return await fut.timeout(const Duration(seconds: 1));
        } on TimeoutException {
          elapsed += 1;
          if (elapsed >= 30) {
            throw TimeoutException('子 Agent 工具 $toolName 执行超时（30s）');
          }
        }
      }
    } on TimeoutException {
      // 30s 熔断传播取消：此前只丢 fut 结果，挂死的 search_text isolate
      // 无人杀、继续扫盘。cancelActiveSearch 按 token 置位，底层
      // _runSearchIsolate 轮询命中即 kill（search_text 路径必被杀）。
      // R7诚实口径：MCP hang的fut无取消句柄——cancelSessionWork仅停
      // search isolate，MCP在途仍等各自超时（stdio/HTTP _timeout）。
      // 不谎称fail-fast，调用方靠外层30s熔断占位续轮，服务端侧由
      // McpClient背压熔断+超时兜底。
      try {
        tools.cancelSessionWork(ownerSessionId);
      } catch (_) {}
      // A2：孤儿 fut 收敛等待——此前熔断即放弃在途 fut 返回，_runInner
      // 收尾后 run() finally 的 disposeTools 与在途 execute 构成
      // use-after-dispose，fut 迟以错误完成即未处理异步异常。与超时
      // 路径同口径：cancelSessionWork 后等 5s 收敛；未收敛只收敛错误
      // 通道（then 透传），强制释放由 run() 的 grace 兜底承担。
      try {
        await fut!.timeout(const Duration(seconds: 5));
      } catch (_) {}
      unawaited(fut!.then<void>((_) {}, onError: (Object _) {}));
      return AgentToolResult(
        ok: false,
        output: '子 Agent 工具 $toolName 执行超时（30s）已熔断',
      );
    } on StateError catch (e) {
      if ('$e'.contains('已取消')) {
        // 取消路径同样传播：被放弃的 fut 背后挂死的搜索一并杀。
        try {
          tools.cancelSessionWork(ownerSessionId);
        } catch (_) {}
        // A2：与熔断路径对称的孤儿收敛处理（见上方注释）。
        try {
          await fut!.timeout(const Duration(seconds: 5));
        } catch (_) {}
        unawaited(fut!.then<void>((_) {}, onError: (Object _) {}));
        rethrow;
      }
      return AgentToolResult(ok: false, output: '子 Agent 工具失败：$e');
    }
  }

  Future<AgentToolResult> _runInner({
    required String task,
    required List<String> files,
    required AiProviderConfig provider,
    required AiModelOption model,
    required String rootPath,
    int? maxRetries,
    Set<String>? allowedTools,
    CommandProcessManager? processManager,
    List<String> todos = const [],
    String mode = 'research',
    GuardedToolExecute? guardedExecute,
    // E3：模板 permission deny 拒绝清单（见 run() 注释）。
    Set<String>? deniedTools,
  }) async {
    // 思考/输出累积缓冲 + 节流推送：UI 要能看到子 Agent 在推什么，而不是
    // 只有"第 N 步调研中"。文本 delta 每个 token 都来，节流 150ms 合并推送，
    // 避免 notifyListeners 打爆重建。工具/换步等关键节点不节流。
    final thoughtBuf = StringBuffer();
    final outputBuf = StringBuffer();
    // 步骤轨迹：每步一条，随流式增量化（该步思考/正文/工具动作/成败）。
    // 与三段平铺缓冲并存——平铺给旧入口看整体，轨迹给对话流看"它做了什么"。
    // 必须声明在 emitProgress 闭包之前（闭包捕获该变量）。
    final stepTrace = <SubAgentStep>[];
    var stepHint = '启动中…';
    DateTime? lastEmitAt;
    void emitProgress(String step, {bool throttle = false}) {
      final trimmed = step.trim();
      if (trimmed.isNotEmpty) stepHint = trimmed;
      final now = DateTime.now();
      if (throttle &&
          lastEmitAt != null &&
          now.difference(lastEmitAt!) < const Duration(milliseconds: 150)) {
        return;
      }
      lastEmitAt = now;
      try {
        onProgress?.call(
          SubAgentProgress(
            task: task,
            step: stepHint,
            thought: thoughtBuf.toString(),
            output: outputBuf.toString(),
            steps: List<SubAgentStep>.unmodifiable(stepTrace),
          ),
        );
      } catch (_) {}
    }

    // B1-3：architect→executor 分层归一口径——mode='architect' 或 task
    // 以 'architect:' 前缀均归一为 architect（与 Registry 侧 spawn case 同口径）。
    final effectiveMode = normalizeSubagentModeForTest(mode, task);
    if (maxRetries != null) _client.maxRetries = maxRetries;
    // 复用父循环的 processManager：子 Agent 的后台任务/终端挂同一管理器，
    // 父循环 cancelCommands 时统一终止；外部未注入时才新建并记入 _tools 待释放。
    final tools = AgentTools(
      rootPath: rootPath,
      processManager: processManager,
    );
    _tools = tools;
    // 复用父管理器时同样登记 _tools：disposeTools 只清私有终端仓与后台任务，
    // 不释放共享 _processManager（AgentTools.disposeBackgroundTasks 只动自有仓）。
    // 父循环 skill 约束取交集：allowedTools 非空时，子 Agent 只读集再收紧。
    // R8：子代理禁用 fetch_url——外联只允许主循环经 UrlFetchPolicy +
    // untrusted 包裹；子代理输出直接拼进主上下文，无标记会有注入放大风险。
    // MCP resources/prompts 也禁用：子代理走 AgentTools.execute 直接执行，
    // 不支持这 4 个（它们由 ToolRegistry 调度），避免"未知工具"空转。
    const subagentBlocked = blockedTools;
    // S1-供给执行同口径：此前仅滤blocked枚举，新增browser_工具仍进
    // requestTools致模型调未知工具空转烧步。现前缀一律拒，与执行侧一致。
    // R6-1：走统一判据 isDeniedForTest，与纯函数同口径。
    bool supplied(String name) => !isDeniedForTest(name);
    // B1：写档供给面 = 只读集 + 文件写集（写工具每笔走守卫链审批）；
    // 其余模式维持纯只读供给。
    final supplySchemas = effectiveMode == 'write'
        ? [...AgentToolSchemas.readOnly(), ...AgentToolSchemas.writeSubagent()]
        : AgentToolSchemas.readOnly();
    var readOnlySchemas = supplySchemas
        .where((t) {
          final fn = t['function'] as Map<String, dynamic>?;
          return supplied('${fn?['name'] ?? ''}');
        })
        .toList(growable: false);
    if (allowedTools != null) {
      readOnlySchemas = readOnlySchemas
          .where((t) {
            final fn = t['function'] as Map<String, dynamic>?;
            final name = '${fn?['name'] ?? ''}';
            return allowedTools.contains(name);
          })
          .toList(growable: false);
    }
    // E3：permission deny 生效于工具注册层——被拒工具不进请求 schema
    //（模型不可见）；执行门禁层同口径兜底（见下方 deniedTools 判定）。
    if (deniedTools != null && deniedTools.isNotEmpty) {
      readOnlySchemas = readOnlySchemas
          .where((t) {
            final fn = t['function'] as Map<String, dynamic>?;
            return !deniedTools.contains('${fn?['name'] ?? ''}');
          })
          .toList(growable: false);
    }
    // B1-3：architect 工具快照显式收口到只读集合——schema 源本就是
    // readOnly()，此处按 readOnlyNames 与 blockedTools 再收一层（纵深
    // 防御）：即便将来 readOnly() 混入写工具 schema、或 allowedTools
    // 白名单含写工具名，architect 请求体的 tools 也绝不出现 edit/write
    // 类工具（任务清单 B1-3 安全校验的单测断言点）。
    if (effectiveMode == 'architect') {
      readOnlySchemas = readOnlySchemas
          .where((t) {
            final fn = t['function'] as Map<String, dynamic>?;
            final name = '${fn?['name'] ?? ''}';
            return AgentToolSchemas.isReadOnly(name) &&
                !blockedTools.contains(name);
          })
          .toList(growable: false);
    }
    var context = effectiveMode == 'write'
        ? '你是写档子 Agent：可写文件完成本子任务（每笔写盘走主循环审批链放行），'
              '完成后只回传变更摘要，不要粘贴大段代码。\n'
        : '你是子 Agent，只做只读调研并返回摘要，不要写文件。\n';
    var preloadToolTokens = 0;
    context += '你不能再派生子 Agent（无 spawn_subagent 工具）。\n';
    // R7-S1：plan 模式只出方案不落 diff——此前 mode 仅参数校验，
    // plan/research 同行为空转。现 plan 加方案前缀约束，主循环审后执行。
    if (effectiveMode == 'plan') {
      context += '当前为 plan 模式：只输出分步方案与涉及文件，不做任何写入假设，主循环审核后才会执行。\n';
    }
    // B1-3：architect 模式（Aider architect/editor 分层口径）——mode=
    // 'architect' 或 task 以 'architect:' 前缀触发（归一见
    // normalizeSubagentModeForTest）。子 Agent 只做规划：产出分步执行
    // 方案（含涉及文件与风险点），不调用任何写工具；执行由主循环
    // （executor）审核方案后走现行审批落地，本层不落 diff。
    if (effectiveMode == 'architect') {
      context +=
          '当前为 architect 模式：你只负责产出分步执行方案（含涉及文件与风险点），'
          '不要调用任何写工具；主循环审核你的方案后才会执行写入。\n';
    }
    // 并行隔离声明：同批多个子 Agent 共享同一工作区读视图、无 worktree 隔离，
    // 不要假设其它并发子任务的输出已落盘；只读各自 files 范围，避免结论互相覆盖。
    // 对齐 Claude Code worktree 隔离与 Cline 生产约束（mistakeLimit/loopDetect/tokenLimit）：
    // 本运行时以 maxSteps + tokenBudget 双熔断代替无限循环。
    context += '注意：你与其他子 Agent 并发执行但互不可见，不要等待或引用其它子任务的结果。\n';
    // R6-01：父循环透传的子任务清单（仅上下文声明，最多10条各80字），
    // 对齐 Roo Code subtask todo lists，不做执行语义。
    final cleanTodos = todos
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .take(10)
        .map((e) => e.length > 80 ? '${e.substring(0, 80)}…' : e)
        .toList();
    if (cleanTodos.isNotEmpty) {
      context +=
          '子任务清单（仅供参考，按序调研）：\n${cleanTodos.map((e) => '- $e').join('\n')}\n';
    }
    if (allowedTools != null && allowedTools.isNotEmpty) {
      // R5-约束行有界：此前全量join，超大Skill允许集一行即压爆上下文。
      // 现经skillLineForTest取前30+溢出计数；行文本同步计入
      // preloadToolTokens，与read_file预载记账一致防预算低估。
      final line = skillLineForTest(allowedTools);
      context += line;
      preloadToolTokens += TokenEstimator.estimate(line);
    }
    if (files.isNotEmpty) {
      // S1-相关文件行有界：此前全量join，千文件一行即压爆上下文。
      // 现取前10+溢出计数，与预载上限同口径。
      // R5-同约束行：文件行文本同步计入preloadToolTokens防预算低估。
      final shown = files.take(10).join(', ');
      final filesLine = files.length > 10
          ? '相关文件：$shown 等共 ${files.length} 个\n'
          : '相关文件：$shown\n';
      context += filesLine;
      preloadToolTokens += TokenEstimator.estimate(filesLine);
      // 子 Agent 文件预算：最多拼 8000 token，超量截断，避免 5 个大文件直接压爆。
      var fileBudget = 8000;
      // R11R9：预载失败可观测——此前 `if (!r.ok) continue` 静默吞掉越界/
      // 不存在文件，主循环以为子 Agent 已读该文件致结论不可信。
      // 失败记一条占位进上下文，子 Agent 按"文件不可读"继续而非按已读推理。
      for (final f in files.take(5)) {
        // R20-A10：预载每轮循环头检查取消——此前无感知，requestCancel 后
        // 最多 5×10s 预载期间不退出，取消传播延迟近 60s 上限。此处位于
        // R9-01 try 之外，直接按取消占位返回（与内部取消转占位同口径）。
        if (_cancelRequested) {
          // 规则1 #5：取消占位出口打结构化标志（调用方按字段定性结算）。
          _lastRunInterrupted = true;
          return AgentToolResult(
            ok: false,
            output: '子 Agent 已取消',
            touchedFiles: const [],
            promptTokens: _lastPromptTokens,
            completionTokens: _lastCompletionTokens,
          );
        }
        if (fileBudget <= 0) break;
        final preloadArgs = {'path': f};
        preloadToolTokens += TokenEstimator.estimate(
          'read_file ${jsonEncode(preloadArgs)}',
        );
        // R9-1：预载期同步记账快照——此前 _lastPromptTokens 仅进 while 后更新，
        // 60s 超时卡在预载/首步前即按 null/0 结算，父循环预算低估。
        _lastPromptTokens =
            TokenEstimator.estimate(context + task) + preloadToolTokens;
        _lastCompletionTokens ??= 0;
        // R-PRELOAD-TIMEOUT：单文件预载 10s 上限——任一 read_file hang
        // 此前会吃满子代理 60s 全程，与主循环只读熔断同口径。
        final AgentToolResult r;
        try {
          r = await tools
              .execute('read_file', preloadArgs, sessionId: ownerSessionId)
              .timeout(const Duration(seconds: 10));
        } on TimeoutException {
          context += '\n--- $f ---\n（文件 $f 预载超时(10s)，已跳过）\n';
          continue;
        }
        if (!r.ok) {
          final note = '（文件 $f 预载失败：${r.output}）';
          context += '\n--- $f ---\n$note\n';
          continue;
        }
        var snippet = r.output;
        var cost = TokenEstimator.estimate(snippet);
        if (cost > fileBudget) {
          // 按字符粗裁到预算内：estimate 反推字符数（英文 4/token）。
          // R2-S1：CJK可观测——中文1字≈1-2token，按英文估截断不告警。
          // 现占位带已读字节/预算数字，调用方知截断规模。
          final keepChars = fileBudget * 4;
          final kept = keepChars.clamp(0, snippet.length);
          snippet =
              '${snippet.substring(0, kept)}\n…（子 Agent 文件预算截断：已读 $kept/${snippet.length} 字符，预算 $fileBudget token）';
          cost = fileBudget;
        }
        context += '\n--- $f ---\n$snippet\n';
        fileBudget -= cost;
      }
      // R12R10：超预算文件占位——files 上限 10 但预载只读前 5，
      // 6-10 项此前静默丢弃，子 Agent 按“已读全部”推理。
      // 未预载文件记占位，与 R11R9 预载失败占位同口径。
      // R5-占位有界：files超10直接截断记单行（100文件全占位即上下文膨胀）。
      // 收敛：占位走纯函数——此前内联拼接与 unpreloadedPlaceholderForTest
      // 口径分裂（单测断言上限10，内联恒追加6-10全量）。现统一调纯函数。
      if (files.length > 5) {
        context += unpreloadedPlaceholderForTest(files);
      }
    }
    final messages = <Map<String, dynamic>>[
      <String, dynamic>{'role': 'system', 'content': context},
      <String, dynamic>{'role': 'user', 'content': task},
    ];
    // D2：轨迹挂到实例字段（同一引用，循环内原地增长即同步更新）。
    _lastMessages = messages;
    _lastStepTrace = stepTrace;
    final buf = StringBuffer();
    var steps = 0;
    var keepGoing = true;
    // 末步是否产生过工具调用：steps 打满时区分"模型仍要继续（截断）"与
    // "最后一步即正常无工具调用的终答（完成）"，后者不再误标超步数截断。
    var lastStepHadToolCalls = false;
    // 写档派生：聚合各次守卫链执行结果的真实落盘路径，随最终结果返回
    // （父轮 checkpoint/消息 files/onFilesTouched 由此感知子代理写入）；
    // 只读派生不进守卫链，恒为空。
    final touched = <String>{};
    // R9-01：_runInner 全程包取消转占位：流内/工具内抛出的"已取消"
    // 不再穿透 run()（此前 run 只接 TimeoutException，StateError
    // 穿透致父循环 fanout 异常）。此处统一收敛为 ok:false 占位。
    try {
      var usedTokens =
          TokenEstimator.estimate(context + task) + preloadToolTokens;
      var promptTokens = usedTokens;
      var completionTokens = 0;
      // 服务端 prompt 到达前的工具输出累计：promptDelta 到达重算预算时加回，
      // 否则此前 addTokens 的工具输出被丢弃导致低估、熔断延迟。
      var toolOutputTokens = 0;
      var budgetHit = tokenBudget > 0 && usedTokens >= tokenBudget;
      final requestTools = readOnlySchemas.isEmpty ? null : readOnlySchemas;

      int addTokens(String text) {
        final cost = TokenEstimator.estimate(text);
        toolOutputTokens += cost;
        usedTokens += cost;
        if (tokenBudget > 0 && usedTokens >= tokenBudget) budgetHit = true;
        return cost;
      }

      String clipToBudget(String text) {
        // 0/负数 = 不限预算：不截断工具输出。
        if (tokenBudget <= 0) return text;
        final remaining = tokenBudget - usedTokens;
        if (remaining <= 0) return '';
        if (TokenEstimator.estimate(text) <= remaining) return text;
        const marker = '…（预算截断）';
        budgetHit = true;
        if (TokenEstimator.estimate(marker) > remaining) return '';
        // 按估算反推字符上限后单次截断：二分每次 substring+全量 estimate 即 O(n²)，
        // 长工具输出（MB 级 read）下裁剪本身卡顿。估算按 ~4字符/token 线性，
        // 先算上限再一次 estimate 校验收敛。
        final totalCost = TokenEstimator.estimate(text);
        if (totalCost <= 0) return '';
        var keep = (text.length * remaining) ~/ (totalCost + 1);
        keep = keep.clamp(0, text.length);
        while (keep > 0 &&
            TokenEstimator.estimate('${text.substring(0, keep)}$marker') >
                remaining) {
          keep = (keep * 3) ~/ 4;
        }
        return keep == 0 ? '' : '${text.substring(0, keep)}$marker';
      }

      while (keepGoing &&
          (maxSteps <= 0 || steps < maxSteps) &&
          !_cancelRequested &&
          !budgetHit) {
        steps++;
        keepGoing = false;
        lastStepHadToolCalls = false;
        // 新步建档：本步的工具/思考/正文都写进这条，步末定性成败。
        final curStep = SubAgentStep(index: steps);
        stepTrace.add(curStep);
        // B5：子Agent 独立压缩（zed #64135 口径）——长派生任务此前无压缩，
        // 先于父任务爆上下文，budgetHit 即整任务作废。现步进循环接入压缩
        // 触发（模型上下文阈值 shouldCompact 或自有预算 80%）：清旧工具结果
        // 占位（保留最近2条）+ 保尾截断（从最靠后 user 消息起保留后缀，
        // tool_calls/tool 成对完整），裁剪后重算预算继续执行。
        if (steps > 1) {
          final subCompactor = ContextCompactor(client: _client);
          final modelCtxTrigger = subCompactor.shouldCompact(
            messages: messages,
            model: model,
          );
          final budgetTrigger =
              tokenBudget > 0 && usedTokens >= tokenBudget * 0.8;
          if (modelCtxTrigger || budgetTrigger) {
            ContextCompactor.clearOldToolResults(messages, keepRecent: 2);
            // B17：移除"从最靠后 user 消息起裁剪中段"的死分支——子代理
            // messages 全程只有初始一条 user（任务描述，index 0），循环
            // 自尾部向上在 i>=1 找 user 永不命中，cut 恒 1，removeRange
            // 永不触发。清旧工具结果占位（clearOldToolResults）为有效路径
            // 保留；消息裁剪由 clearOldToolResults 的占位替换承担。
            usedTokens =
                TokenEstimator.estimateMessages(messages) + completionTokens;
            toolOutputTokens = 0;
            budgetHit = tokenBudget > 0 && usedTokens >= tokenBudget;
          }
        }
        _lastPromptTokens = promptTokens;
        _lastCompletionTokens = completionTokens;
        // 实时动态推送：每步开始报一次，UI 嵌套显示子 Agent 在干什么。
        emitProgress('第 $steps 步调研中');
        // 本步 content 聚合缓冲：delta 只累加，工具调用前/步末一次性单条写入。
        final stepContent = StringBuffer();
        await for (final event in _client.streamChatWithTools(
          provider: provider,
          model: model,
          messages: messages,
          tools: requestTools,
          sessionId: ownerSessionId,
        )) {
          // R9-01：取消即停不再消化流：此前仅 break 内层 await-for，
          // 外层 while(keepGoing) 在 budgetHit/steps 未满时继续下一轮
          // 发起新 streamChatWithTools，取消后仍烧一步。取消直接抛，
          // 统一走外层取消分支返回占位。
          if (_cancelRequested) throw StateError('子 Agent 已取消');
          final promptDelta = event.promptTokens;
          if (promptDelta != null) {
            // 服务端 prompt 计入预算：直接覆盖会绕过 tokenBudget，
            // 大文件预载 + 服务端全量 prompt 可达 100k。超量即截断。
            // R3-A4：服务端为准本地只加增量——此前重算再叠本地预估，
            // 基座计两次致首包后即误截断。现服务端值+工具输出增量。
            // R5-1：服务端值到达后本地增量清零——promptDelta 已含历史
            // 工具输出对应 token，再叠 toolOutputTokens 即双计，长工具输出
            // 必提前 budgetHit。现服务端为准一次性结算，本地增量归零。
            promptTokens = promptDelta;
            usedTokens = promptTokens + completionTokens + toolOutputTokens;
            toolOutputTokens = 0;
            if (tokenBudget > 0 && usedTokens >= tokenBudget) budgetHit = true;
            _lastPromptTokens = promptTokens;
          }
          final completionDelta = event.completionTokens;
          if (completionDelta != null) {
            completionTokens += completionDelta;
            _lastCompletionTokens = completionTokens;
          }
          final finish = event.finishReason;
          if (finish != null && finish.isNotEmpty) _lastFinishReason = finish;
          final deltaReasoning = event.reasoning;
          if (deltaReasoning != null && deltaReasoning.isNotEmpty) {
            // 子 Agent 的思考此前完全丢弃：只把 reasoning 记进 messages 的话
            // UI 看不到，只能看到"第 N 步调研中"。这里累积并节流推送。
            thoughtBuf.write(clipToBudget(deltaReasoning));
            // 思考同样归到本步（Trae 步骤展开里的"思考"段），思考落步内
            // 才能和该步的工具动作对上号；整体 thoughtBuf 只服务旧入口。
            curStep.thought += deltaReasoning;
            emitProgress(stepHint, throttle: true);
          }
          final deltaContent = event.content;
          if (deltaContent != null) {
            final content = clipToBudget(deltaContent);
            buf.write(content);
            addTokens(content);
            // assistant 文本按步聚合：delta 只累加进本步缓冲，工具调用前/
            // 步末一次性写入单条 assistant 消息。此前每 delta 单独
            // messages.add，一步响应产生多条连续 assistant 消息，
            // Anthropic 供应商下 _toAnthropicMessages 不合并相邻同角色消息必 400。
            if (content.isNotEmpty) {
              stepContent.write(content);
              outputBuf.write(content);
              curStep.text += content;
              emitProgress(stepHint, throttle: true);
            }
            if (budgetHit) break;
          }
          final toolCall = event.toolCall;
          if (toolCall != null) {
            lastStepHadToolCalls = true;
            final toolName = toolCall.name;
            final toolArgs = toolCall.arguments;
            final argumentsJson = jsonEncode(toolArgs);
            // 工具动作落本步：Trae 步骤行展示的是「工具 + 目标」这一行，
            // 精确到文件/关键词，用户不展开也知道它在读什么。
            final actionHint =
                '$toolName ${toolArgs['path'] ?? toolArgs['file_path'] ?? toolArgs['query'] ?? toolArgs['pattern'] ?? toolArgs['command'] ?? ''}'
                    .trim();
            curStep.action = actionHint;
            // 工具动态推送：主列表实时显示子 Agent 在读哪个文件/搜什么。
            emitProgress(
              '$toolName ${toolArgs['path'] ?? toolArgs['query'] ?? ''}'.trim(),
            );
            addTokens('$toolName ${toolCall.id} $argumentsJson');
            if (budgetHit) break;
            // E3：permission deny 生效于执行门禁层——被拒工具调用直接返回
            // 被拒结果（与审批 deny 同口径：ok:false 占位续轮，不经守卫链、
            // 不弹审批）。schema 供给层已滤除，此处兜底模型幻觉直呼。
            if (deniedTools != null && deniedTools.contains(toolName)) {
              final deniedResult = clipToBudget(
                '子 Agent 写工具已被角色模板 permission 拒绝（deny）：'
                '$toolName，未执行。',
              );
              addTokens(deniedResult);
              // 拒绝占位同样先补 assistant tool_calls 再补 tool（与只读
              // 拒绝分支同口径，防 OpenAI/Anthropic 400 断链）。
              messages.add(<String, dynamic>{
                'role': 'assistant',
                'content': stepContent.toString(),
                'tool_calls': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': toolCall.id,
                    'type': 'function',
                    'function': <String, dynamic>{
                      'name': toolName,
                      'arguments': argumentsJson,
                    },
                  },
                ],
              });
              stepContent.clear();
              messages.add({
                'role': 'tool',
                'tool_call_id': toolCall.id,
                'name': toolName,
                'content': deniedResult,
              });
              keepGoing = !budgetHit;
              continue;
            }
            // B1：写档放行面——write 模式下文件写工具不受只读门拦截，
            // 改走守卫链通道；guardedExecute 缺失时仍按只读底线拒绝。
            final writeAllowed =
                effectiveMode == 'write' &&
                AgentToolSchemas.writeSubagentNames.contains(toolName) &&
                guardedExecute != null;
            if ((!writeAllowed && !AgentToolSchemas.isReadOnly(toolName)) ||
                subagentBlocked.contains(toolName) ||
                // G4-R2：嵌套派生守卫——子 Agent（spawnDepth 已达上限）内再
                // spawn 直接拒绝并返回明确错误，不进审批（子 Agent 无审批
                // 通道；独立于 isReadOnly 判定，防止将来只读集误纳 spawn）。
                (toolName == 'spawn_subagent' &&
                    spawnDepth >= maxSubagentSpawnDepth) ||
                // R4-同allowedForTest：browser_/computer_前缀一律拒，新增无需改枚举。
                toolName.startsWith('browser_') ||
                toolName.startsWith('computer_') ||
                (allowedTools != null && !allowedTools.contains(toolName))) {
              // G4-R2：spawn 深度超限给专属明确报错（含当前深度与上限），
              // 其余维持原只读拒绝文案。
              final denied =
                  toolName == 'spawn_subagent' &&
                      spawnDepth >= maxSubagentSpawnDepth
                  ? '子 Agent 嵌套深度已达上限（$spawnDepth/$maxSubagentSpawnDepth）：'
                        '不得再派生子 Agent，请直接用只读工具完成本任务。'
                  : '子 Agent 仅允许只读工具，已拒绝。';
              final deniedResult = clipToBudget(denied);
              addTokens(deniedResult);
              // 拒工具同样先补 assistant tool_calls 再补 tool：
              // 此前只加 tool 无前导，OpenAI/Anthropic/Responses 会 400 断链。
              // 本步已聚合文本并入该 assistant 消息，保持一步一条 assistant。
              messages.add(<String, dynamic>{
                'role': 'assistant',
                'content': stepContent.toString(),
                'tool_calls': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': toolCall.id,
                    'type': 'function',
                    'function': <String, dynamic>{
                      'name': toolName,
                      'arguments': argumentsJson,
                    },
                  },
                ],
              });
              stepContent.clear();
              messages.add({
                'role': 'tool',
                'tool_call_id': toolCall.id,
                'name': toolName,
                'content': deniedResult,
              });
              keepGoing = !budgetHit;
              continue;
            }
            // R1-6：执行前先过 ToolArgs.validate——此前子 Agent 直连
            // AgentTools，绕过挂在 ToolRegistry.executeWithGuards 的
            // 参数校验（read_file limit/offset、search maxResults 上限等），
            // 幻觉 limit=999999 直透执行层。校验失败按拒绝口径回填不发起执行。
            final checkedArgs = ToolArgs.validate(toolName, toolArgs);
            if (!checkedArgs.ok) {
              final deniedResult = clipToBudget(checkedArgs.error);
              addTokens(deniedResult);
              messages.add(<String, dynamic>{
                'role': 'assistant',
                'content': stepContent.toString(),
                'tool_calls': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': toolCall.id,
                    'type': 'function',
                    'function': <String, dynamic>{
                      'name': toolName,
                      'arguments': argumentsJson,
                    },
                  },
                ],
              });
              stepContent.clear();
              messages.add({
                'role': 'tool',
                'tool_call_id': toolCall.id,
                'name': toolName,
                'content': deniedResult,
              });
              keepGoing = !budgetHit;
              continue;
            }
            final effectiveToolArgs = Map<String, dynamic>.from(
              checkedArgs.args,
            );
            // 单工具超时熔断：search isolate / MCP hang 时此前只能等外层
            // timeoutSeconds（默认 60s），取消感知延迟整整一轮。
            // 取消感知：await 工具期间 _cancelRequested 到达即不等满 30s，
            // 此前取消最长延迟 30s，与主循环 50ms 粒度不匹配。
            AgentToolResult r;
            // B1：写档写工具走父循环守卫链（审批/写串行/档位策略在链上）；
            // 审批可能长等用户决策，不做 30s 工具熔断（取消经守卫链的
            // 会话取消检查传播：null 即拒绝/取消，回填占位续轮）。
            if (writeAllowed) {
              final g = await guardedExecute(toolName, effectiveToolArgs);
              r =
                  g ??
                  AgentToolResult(
                    ok: false,
                    output: '写操作被用户拒绝或会话已取消：$toolName',
                  );
              if (g != null) touched.addAll(g.touchedFiles);
            } else {
              r = await _executeLocalTool(
                tools: tools,
                toolName: toolName,
                effectiveToolArgs: effectiveToolArgs,
              );
            }
            // 子 Agent 读文件也让编辑器跟随打开（与主循环 onFileRead 同口径）；
            // 相对路径按本运行时的 rootPath 拼绝对，uri 形态不驱动编辑器。
            if (onFileRead != null && toolName == 'read_file' && r.ok) {
              var raw =
                  (effectiveToolArgs['path'] ??
                          effectiveToolArgs['file_path'] ??
                          effectiveToolArgs['filePath'] ??
                          '')
                      .toString()
                      .trim()
                      .replaceAll('\\', '/');
              if (raw.isNotEmpty && !raw.contains('://')) {
                while (raw.startsWith('./')) {
                  raw = raw.substring(2);
                }
                if (!raw.startsWith('/') &&
                    !RegExp(r'^[A-Za-z]:/').hasMatch(raw)) {
                  raw = '$rootPath/$raw';
                }
                try {
                  onFileRead!(raw);
                } catch (_) {}
              }
            }
            // 失败输出经下方 clipToBudget 统一裁剪计入预算，不在此处重复记账。
            final result = clipToBudget(r.output);
            curStep.status = r.ok ? 'ok' : 'fail';
            addTokens(result);
            // 本步已聚合文本并入 tool_calls 的 assistant 消息（一步一条）。
            messages.add(<String, dynamic>{
              'role': 'assistant',
              'content': stepContent.toString(),
              'tool_calls': <Map<String, dynamic>>[
                <String, dynamic>{
                  'id': toolCall.id,
                  'type': 'function',
                  'function': <String, dynamic>{
                    'name': toolName,
                    'arguments': argumentsJson,
                  },
                },
              ],
            });
            stepContent.clear();
            messages.add({
              'role': 'tool',
              'tool_call_id': toolCall.id,
              'name': toolName,
              'content': result,
            });
            keepGoing = !budgetHit;
          }
          if (event.done) break;
        }
        // 步末落盘：本步聚合文本单条 assistant 消息写回上下文（多步后
        // 上步推理不丢）。有工具调用时文本已随 tool_calls 消息写入、
        // 缓冲已清空，此处为空不重复；无工具调用时即最终回复文本。
        if (stepContent.isNotEmpty) {
          messages.add(<String, dynamic>{
            'role': 'assistant',
            'content': stepContent.toString(),
          });
          stepContent.clear();
        }
        // 步末定性：本步没跑工具（纯文本步）或工具已毕但仍是 running 时收口
        // 为 ok——否则轨迹里该步永远挂"进行中"，展开后状态点不收敛。
        if (curStep.status == 'running') curStep.status = 'ok';
        emitProgress(stepHint);
      }
      if (_cancelRequested) {
        // 取消前守卫链已真实落盘的路径必须随结果返回（父轮 checkpoint
        // 感知），只读派生此处为空集。
        // 规则1 #5：取消占位出口打结构化标志（调用方按字段定性结算）。
        _lastRunInterrupted = true;
        return AgentToolResult(
          ok: false,
          output: '子 Agent 已取消',
          touchedFiles: touched.toList(growable: false),
          promptTokens: promptTokens,
          completionTokens: completionTokens,
        );
      }
      // 超步数截断判定收窄：仅当末步仍产生 tool_calls（模型还要继续，只是
      // 步数打满无法执行后续动作）才标"超步数截断"；末步为正常无工具调用的
      // 最终回复时落完成分支，不再误标截断（正常终答可能恰好发生在第 maxSteps 步）。
      // maxSteps ≤ 0 = 不限步数（默认），永不因步数判截断。
      final stepCapped = maxSteps > 0 && steps >= maxSteps;
      if (budgetHit || (stepCapped && lastStepHadToolCalls)) {
        final summary = buf.toString().trim();
        // 空预算误成功修复：初始 usedTokens 即超预算时 while 不进，
        // summary 为空此前仍 ok:true 污染嵌套区。空输出一律 ok:false。
        final emptyOut = summary.isEmpty;
        return AgentToolResult(
          ok: !emptyOut,
          untrusted: true,
          source: 'subagent',
          // 截断前已真实落盘的路径随结果返回（见上方 touched 聚合）。
          touchedFiles: touched.toList(growable: false),
          output:
              '【子 Agent 摘要（${budgetHit ? '超预算' : '超步数'}截断，仅供参考）】\n'
              '${summary.isEmpty ? (budgetHit ? '（预算已用尽，未产出可用结果；可在 设置 → Agent → 子 Agent 预算 调高或设为不限）' : '（步数用尽，未产出可用结果；可在 设置 → Agent → 子 Agent 步数 调大或设为不限）') : summary}',
          promptTokens: promptTokens,
          completionTokens: completionTokens,
        );
      }
      final summary = buf.toString().trim();
      // 空产出修复：模型跑完却一个字正文都没回（只调工具，或答案全落在
      // reasoning 里）时，此前卡片只剩「（无输出）」，用户看到"已完成"却
      // 什么都没有，只能认定子 Agent 白跑一趟。改为按真实发生的事实兜底：
      // 正文 → 思考 → 步骤轨迹（读过什么、搜了什么、每步成败），仍空才报
      // 明确原因（ok:false，不假装成功）。
      final fallback = _digestOf(stepTrace, thoughtBuf.toString(), steps);
      final body = summary.isNotEmpty ? summary : fallback;
      // R8：摘要标注来源，主循环可知这是子代理（不可完全信任）的调研结果。
      return AgentToolResult(
        ok: body.isNotEmpty,
        untrusted: true,
        source: 'subagent',
        // 守卫链真实落盘的路径随结果返回（见上方 touched 聚合）。
        touchedFiles: touched.toList(growable: false),
        output:
            '【子 Agent 摘要，仅供参考，涉敏感操作请自行核实】\n'
            '${body.isEmpty ? '（未产出任何内容：$steps 步里既没有正文也没有工具动作；${_emptyDiagnosis(thoughtBuf.toString().trim().length)}；可重试一次）' : body}',
        promptTokens: promptTokens,
        completionTokens: completionTokens,
      );
    } on StateError catch (e) {
      if ('$e'.contains('已取消')) {
        // 规则1 #5：取消占位出口打结构化标志（调用方按字段定性结算）。
        _lastRunInterrupted = true;
        return AgentToolResult(
          ok: false,
          output: '子 Agent 已取消',
          touchedFiles: touched.toList(growable: false),
          promptTokens: _lastPromptTokens,
          completionTokens: _lastCompletionTokens,
        );
      }
      rethrow;
    }
  }

  void dispose() {
    _clientDisposeRequested = true;
    // 孤儿仍在跑时关闭 client 会让流回调/工具访问已释放客户端；延迟到孤儿
    // 结算回调中真正 dispose。孤儿永不完成时保留 client（优于 use-after-free），
    // 工具句柄仍有 grace 强制释放兜底。
    if (!_orphanActive) _disposeClient();
  }

  void _disposeClientIfRequested() {
    if (_clientDisposeRequested) _disposeClient();
  }

  void _disposeClient() {
    if (_clientDisposed) return;
    _clientDisposed = true;
    try {
      _client.dispose();
    } catch (_) {}
  }

  /// R18-05（测试可见）：disposeTools 实际执行次数——超时孤儿强制兜底
  /// 释放是否真实跑到的验活指针。
  int disposeToolsCallsForTest = 0;

  /// 释放自建的 AgentTools 私有终端仓与后台任务：_tools 每次新建（私有仓），
  /// 复用父管理器也必须释放，否则每 spawn 泄漏一个终端仓；
  /// disposeBackgroundTasks 只动自有仓/任务，不释放共享 _processManager。
  /// N5：按 ownerSessionId 传参——此前传 null 走"全局兜底全清"分支，
  /// 隔离靠实例边界而非参数边界，实例一旦共享即全清他会话终端/后台任务。
  /// 现非空只杀本会话，父循环常驻终端保留；空会话仍传 null 兼容旧路径。
  ///
  /// R18-05（测试可见）：[disposeToolsCallsForTest] 计实际执行次数——
  /// 孤儿强制兜底释放验活（幂等：_tools 已摘时二次调用直接返回）。
  Future<void> disposeTools() async {
    disposeToolsCallsForTest++;
    final owned = _tools;
    _tools = null;
    if (owned == null) return;
    try {
      await owned.disposeBackgroundTasks(
        sessionId: ownerSessionId.isEmpty ? null : ownerSessionId,
        markSessionDisposed: true,
      );
    } catch (_) {}
  }
}
