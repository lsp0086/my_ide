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

/// 收尾前需要真实工具证据支撑的验证类型。
enum AgentVerificationKind { tests, analyze, diagnostics }

class AgentVerificationRequirement {
  const AgentVerificationRequirement({
    required this.kind,
    required this.reason,
  });

  final AgentVerificationKind kind;
  final String reason;
}

/// 完成闸门：todo/用户/项目规则明确要求验证时，不能只凭模型把 todo 标成
/// completed 就收尾。这里只做轻量文本分类与成功轨迹匹配，不替代测试断言。
class AgentVerificationGate {
  static const codeExtensions = <String>{
    '.dart', '.ts', '.tsx', '.js', '.jsx', '.py', '.java', '.kt', '.swift',
    '.go', '.rs', '.c', '.cc', '.cpp', '.h', '.hpp',
  };

  static bool isCodePath(String path) {
    final normalized = path.replaceAll('\\', '/').toLowerCase();
    final dot = normalized.lastIndexOf('.');
    if (dot < 0) return false;
    return codeExtensions.contains(normalized.substring(dot));
  }

  static bool _isTestText(String text) => RegExp(
    r'(flutter|dart)\s+test|npm\s+test|pytest|\btest\b|单测|测试|回归',
    caseSensitive: false,
  ).hasMatch(text);

  static bool _isAnalyzeText(String text) => RegExp(
    r'flutter\s+analyze|dart\s+analyze|\banalyze\b|静态分析|静态检查|lint|门禁',
    caseSensitive: false,
  ).hasMatch(text);

  static bool _isDiagnosticsText(String text) =>
      text.contains('get_diagnostics') ||
      text.contains('诊断') ||
      RegExp(r'\bdiagnostic', caseSensitive: false).hasMatch(text);

  static bool _isGenericVerificationText(String text) =>
      text.contains('验证') ||
      text.contains('校验') ||
      text.contains('自检') ||
      text.contains('回归');

  /// 用户明确说“不要测试/无需测试”时，不把同句里的“测试”当成要求。
  static bool _hasPositiveTestRequest(String text) {
    if (!_isTestText(text)) return false;
    final negated = RegExp(
      r'(不要|不用|无需|不必|别|禁止).{0,16}(跑|执行|运行)?\s*'
      r'(测试|单测|回归|test)',
      caseSensitive: false,
    ).hasMatch(text);
    return !negated;
  }

  static List<AgentVerificationRequirement> detect({
    String userText = '',
    List<TodoEntry> todos = const [],
    List<String> touchedFiles = const [],
    String projectRules = '',
  }) {
    final hasCodeChanges = touchedFiles.any(isCodePath);
    final reasons = <AgentVerificationKind, String>{};

    void add(AgentVerificationKind kind, String reason) {
      reasons.putIfAbsent(kind, () => reason);
    }

    if (_hasPositiveTestRequest(userText)) {
      add(AgentVerificationKind.tests, '用户本轮明确要求测试/回归');
    }
    if (_isAnalyzeText(userText)) {
      add(AgentVerificationKind.analyze, '用户本轮明确要求静态检查/analyze');
    }
    if (_isDiagnosticsText(userText)) {
      add(AgentVerificationKind.diagnostics, '用户本轮明确要求诊断检查');
    }

    for (final todo in todos) {
      // 只检查已完成项：未完成项由既有 todo 闸门负责。
      if (!todo.isCompleted) continue;
      final text = todo.content;
      if (_hasPositiveTestRequest(text)) {
        add(AgentVerificationKind.tests, '已完成清单要求测试/回归：$text');
      }
      if (_isAnalyzeText(text)) {
        add(AgentVerificationKind.analyze, '已完成清单要求 analyze/静态检查：$text');
      }
      if (_isDiagnosticsText(text)) {
        add(AgentVerificationKind.diagnostics, '已完成清单要求诊断：$text');
      }
      if (hasCodeChanges && _isGenericVerificationText(text)) {
        add(
          AgentVerificationKind.diagnostics,
          '已完成清单要求代码自检/验证：$text',
        );
      }
    }

    // 项目 AGENTS 是用户仓库内的常驻门禁。只自动承接 analyze（较快且项目
    // 明确写了“改完必须过”）；测试仍由用户、清单或具体改动相关要求触发，
    // 避免普通文档/小改动被强制跑全量测试。
    if (hasCodeChanges && projectRules.contains('flutter analyze')) {
      add(AgentVerificationKind.analyze, '项目规则要求代码改动后执行 flutter analyze');
    }

    return [
      for (final entry in reasons.entries)
        AgentVerificationRequirement(kind: entry.key, reason: entry.value),
    ];
  }

  static bool _successful(CommandRecord r) =>
      r.ok && (r.exitCode == null || r.exitCode == 0);

  static bool _isTestCommand(String command) => RegExp(
    r'(flutter|dart)\s+test\b|test_serial\.sh|scripts/test_serial',
    caseSensitive: false,
  ).hasMatch(command);

  static bool _isAnalyzeCommand(String command) => RegExp(
    r'(flutter|dart)\s+analyze\b',
    caseSensitive: false,
  ).hasMatch(command);

  static bool _diagnosticsPassed(CommandRecord r) {
    final text = '${r.command}\n${r.output}';
    if (RegExp(r'发现\s*[1-9]\d*\s*处问题').hasMatch(r.output)) return false;
    if (RegExp(r'\[\s*error\s*\]', caseSensitive: false).hasMatch(r.output)) {
      return false;
    }
    return text.contains('本地完整性检查通过') ||
        text.contains('No issues found') ||
        text.contains('无诊断问题') ||
        text.contains('"diagnostics":[]') ||
        text.contains('diagnostics: []');
  }

  static bool hasEvidence(
    AgentVerificationKind kind,
    List<CommandRecord> trace,
  ) {
    for (final r in trace) {
      if (!_successful(r)) continue;
      final command = r.command;
      switch (kind) {
        case AgentVerificationKind.tests:
          if (_isTestCommand(command)) return true;
          break;
        case AgentVerificationKind.analyze:
          if (_isAnalyzeCommand(command)) return true;
          break;
        case AgentVerificationKind.diagnostics:
          if (_isAnalyzeCommand(command)) return true;
          if (command.contains('get_diagnostics') && _diagnosticsPassed(r)) {
            return true;
          }
          break;
      }
    }
    return false;
  }

  static String nudgeBlock(List<AgentVerificationRequirement> missing) {
    final lines = missing.map((r) {
      final label = switch (r.kind) {
        AgentVerificationKind.tests => '测试/回归成功记录',
        AgentVerificationKind.analyze => 'flutter analyze 成功记录',
        AgentVerificationKind.diagnostics => '诊断/静态检查通过记录',
      };
      return '- 缺少$label：${r.reason}';
    }).join('\n');
    return '【完成证据不足（系统核查）】你已把相关清单标为完成，但本轮工具轨迹中'
        '没有对应的成功验证记录：\n$lines\n\n'
        '请选择一种处理后再收尾：\n'
        '1. 用 run_command 实际执行对应验证；Flutter 测试必须一次只跑一个'
        '测试文件，禁止无参数全量执行；\n'
        '2. 若该项确实不适用或被外部条件阻塞，用 todo_write 改成准确口径，'
        '并在最终回复中明确“未验证/阻塞原因”，不得声称测试或分析已通过。';
  }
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
