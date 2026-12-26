part of 'agent_runner.dart';

/// Runner 数据模型（模式/熔断/待审批/提问/审批档位/在途工具/cron上下文）。
/// Chat：纯对话不调工具；Agent：可读写文件与执行命令；Plan：只读调研出方案，不落盘。
enum AgentMode { chat, agent, plan }

/// H1 Focus Chain（Cline Focus Chain，任务清单 H1）回注判定——库内顶层
/// 声明遮蔽 context_compactor 导入的同名函数，冻结的 turn 域既有调用点
/// （agent_runner_turn 轮首组装）无需改动即走本口径：
/// - 开关 [AgentRunner.focusChainEnabled]（prefs `agentFocusChain`，默认开，
///   每轮 _prepareTurnState 同步）关闭即不回注；
/// - 周期取 [AgentRunner.focusChainReinjectInterval]（默认 6）：会话消息数
///   （含本轮 user 消息）满足 `count > 1 && (count - 1) % interval == 0`
///   时回注（首条 user 不注入——首轮尚无 todo 可注）。
/// [enabled]/[interval] 显式传参仅供测试覆盖，缺省读上述静态配置；
/// interval <= 0 视为关闭。
bool todosReinjectDueForTest(int messageCount, {bool? enabled, int? interval}) {
  final on = enabled ?? AgentRunner.focusChainEnabled;
  if (!on) return false;
  final n = interval ?? AgentRunner.focusChainReinjectInterval;
  if (n <= 0) return false;
  return messageCount > 1 && (messageCount - 1) % n == 0;
}

class AgentFailureCircuit {
  AgentFailureCircuit({
    this.sameKeyLimit = 3,
    this.sameOutputLimit = 2,
    this.globalLimit = 8,
  });

  var consecutiveFailures = 0;
  String? lastFailureKey;
  var lastFailureOutput = '';
  // R12R4：全局连续失败（不分 key）：换工具/换参绕同 key 熔断时兜底。
  // 阈值 8 高于同 key 3 次，正常试错不误杀（对标 Roo mistakeLimit）。
  var globalConsecutiveFailures = 0;

  /// 同 key 连败上限（可配，prefs agentCircuitSameKeyLimit）。
  final int sameKeyLimit;
  /// 同输出连败上限（可配，prefs agentCircuitSameOutputLimit）。
  final int sameOutputLimit;
  /// 全局连败上限（可配，prefs agentCircuitGlobalLimit）。
  final int globalLimit;

  bool record({required String key, required AgentToolResult result}) {
    if (result.ok) {
      consecutiveFailures = 0;
      lastFailureKey = null;
      lastFailureOutput = '';
      globalConsecutiveFailures = 0;
      return false;
    }
    // 阈值 <=0 视为关闭该类连败熔断；三者全 <=0 时不再因连败中止本轮。
    if (globalLimit <= 0 && sameKeyLimit <= 0 && sameOutputLimit <= 0) {
      return false;
    }
    globalConsecutiveFailures++;
    final sameAsLast = lastFailureKey == key;
    consecutiveFailures = sameAsLast ? consecutiveFailures + 1 : 1;
    final sameOutput = sameAsLast && lastFailureOutput == result.output;
    lastFailureKey = key;
    lastFailureOutput = result.output;
    if (globalLimit > 0 && globalConsecutiveFailures >= globalLimit) return true;
    return (sameKeyLimit > 0 && consecutiveFailures >= sameKeyLimit) ||
        (sameOutputLimit > 0 && sameOutput && consecutiveFailures >= sameOutputLimit);
  }
}

// A22：旧名 loadProjectRules 已删除，测试统一走 rules_hooks.loadRules。

/// 待审批项：文件写入 / 命令执行。
class PendingApproval {
  PendingApproval({
    required this.kind,
    required this.title,
    required this.detail,
    this.diffOld,
    this.diffNew,
    this.filePath,
    // R2：可信任 key（如安全命令首词）。UI 提供"本轮都允许"时用它记住选择。
    this.trustKey,
    // R4中断checkpoint：审批等待先落检查点（thread/node/payload），恢复用
    // resume值语义分离（超时/拒绝/取消）。来源 LangGraph interrupts
    // https://docs.langchain.com/oss/python/langgraph/interrupts（采纳：中断即
    // 快照退出+Command(resume)恢复；不采纳：云checkpointer）。
    this.interruptId,
    // F6：单行文本输入（MCP elicitation）——非 null 时审批卡渲染单输入框，
    // 用户输入经此通知器实时回传；调用方在决议后读取 value。
    this.textInput,
    // 静态模糊项：规则层无法定性（兜底放行、非白名单只读、非明确高危），
    // auto 直放前可交 LLM 后台再分类一次。
    this.uncertain = false,
  });

  final String kind;
  final String title;
  final String detail;
  final String? diffOld;
  final String? diffNew;
  final String? filePath;
  final String? trustKey;
  final String? interruptId;
  final ValueNotifier<String>? textInput;
  final bool uncertain;
}

class AgentQuestion {
  AgentQuestion({
    required this.question,
    required this.options,
    this.manualCommand,
    this.reason,
    this.expected,
  });

  final String question;
  final List<String> options;

  /// 接管命令（非空即"行动型提问"）：UI 渲染为一行一对话接管卡
  /// （`$ command` + 已完成/执行失败/跳过三钮），不走 options/自由输入。
  /// 语义：agent 无法亲自执行（登录态/硬件/外网身份/沙箱拦截的替代路径），
  /// 请用户在自己终端手动执行后回报结果。
  final String? manualCommand;

  /// 为何需要用户手动执行（展示在接管卡标题下）。
  final String? reason;

  /// 期望用户回报的结果说明（可选；空时按 command 成功执行对待）。
  final String? expected;

  bool get isManualCommand => (manualCommand ?? '').trim().isNotEmpty;
}

/// 完整 Agent 循环（参考 Cline/Roo/Pi）：
/// 审批 + bash询问 + ask_question + 子Agent + 中断 + Plan/Act + 可配步数 + 上下文治理。
/// 操作审批策略：自动通过 / 提问 / 拒绝。
enum ApprovalAction { auto, ask, deny }

/// H5 配额终态异常：会话/日费用上限触发后的终态错误（Gemini CLI PR
/// #29961 配额错误归类口径——配额类错误为终态，不进重试）。
/// 本类型不在 isTransient* 瞬态集合内（天然不被重试），
/// [isQuotaError] 供错误分级显式识别（含服务端配额错误体文案）。
class AgentQuotaExceededException implements Exception {
  AgentQuotaExceededException({
    required this.kind,
    required this.limit,
    required this.cost,
  });

  /// 上限类别：'session'（会话累计）/'day'（当日累计）。
  final String kind;
  final double limit;
  final double cost;

  @override
  String toString() => kind == 'day'
      ? '今日费用已达上限 $limit（当前累计 ${cost.toStringAsFixed(2)}）'
      : '会话费用已达上限 $limit（当前累计 ${cost.toStringAsFixed(2)}）';

  /// 配额终态错误归类（测试可见）：类型命中，或错误文案含费用/配额
  /// 关键字（服务端配额错误体如 insufficient_quota/resource_exhausted）。
  static bool isQuotaError(Object e) {
    if (e is AgentQuotaExceededException) return true;
    final m = '$e'.toLowerCase();
    return m.contains('费用已达上限') ||
        m.contains('费用超限') ||
        m.contains('insufficient_quota') ||
        m.contains('resource_exhausted') ||
        m.contains('quota exceeded');
  }
}

/// 单步内收集到的待执行工具调用，保持流式到达顺序。
class _PendingToolCall {
  _PendingToolCall({
    required this.id,
    required this.name,
    required this.args,
    required this.argsJson,
  });

  final String id;
  final String name;
  final Map<String, dynamic> args;
  final String argsJson;
}

class _CronContext {
  const _CronContext({
    required this.sessionId,
    required this.provider,
    required this.model,
    required this.rootPath,
  });

  final String sessionId;
  final AiProviderConfig provider;
  final AiModelOption model;
  final String? rootPath;
}
