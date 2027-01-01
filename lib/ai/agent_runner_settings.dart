part of 'agent_runner.dart';
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
// 拆分说明：AgentRunner 原为单一 ChangeNotifier 子类，类内调用 notifyListeners()
// 合法；按功能拆为同库 part（扩展成员与类成员同库），调用点行为不变，
// 此处忽略"扩展内不得调用 protected 成员"的静态告警。

/// 沙箱模式归一（C9）：trim+小写后白名单校验，非法/空回落 local。
String _normalizeSandboxMode(String? raw) {
  final v = (raw ?? '').trim().toLowerCase();
  const allowed = {
    'read-only',
    'workspace-write',
    'full',
    'local',
    'docker',
    'seatbelt',
    'landlock',
  };
  return allowed.contains(v) ? v : 'local';
}

/// 设置加载/运行态查询
extension AgentRunnerSettings on AgentRunner {
  void loadSettings(SettingsStore settings) {
    _settings = settings;
    // C9：不再每次 dispose+重建调度器——重建会丢 _timers 相位/_running/
    // _pendingCount，设置面板每次保存都重置在途 cron 状态。已存在实例时
    // 仅增量同步 jobs（replaceJobs），仅首载才新建。
    _cronScheduler ??= CronScheduler(
      onFire: (job) async {
        // C9：fire 先持久化 lastFire 再执行——此前 lastFire 随 _runCronJob
        // 完成后才落盘，触发中途崩溃/退出即丢拍（重启按旧 lastFire 误补跑）。
        // 从 _settings 取实例而非闭包捕获：loadSettings 换 SettingsStore
        // 实例后旧闭包不再写旧 store。
        final st = _settings;
        try {
          final sc = _cronScheduler;
          if (st != null && sc != null) {
            await st.setString('agentCronJobs', CronJob.encodeList(sc.jobs));
          }
        } catch (_) {}
        // A4：按 job 归属会话取上下文（绑定查桶；未绑定仅唯一桶时无歧义
        // 取用），不再取 lastOrNull 错跑并行会话。找不到上下文或在途时
        // 统一入 _cronPending 排队等轮空补跑。
        final context = _resolveCronContext(job);
        if (context == null || _running) {
          if (_cronPending.length >= 8) {
            // A21：排队满不再静默丢弃，warn 可观测。
            AppLogger.instance.warn('agent', '定时任务排队已满，丢弃本次触发：${job.id}');
            return;
          }
          // R6：同 job 在队即丢弃——忙时同一 job 可积多份，轮空后连跑 N 次。
          if (_cronPending.any((e) => e.job.id == job.id)) return;
          // R1-5：随 job 快照当前上下文（可空），补跑轮空时重解析。
          _cronPending.add((job: job, context: context));
          return;
        }
        await _runCronJob(job, context, st ?? settings);
      },
      // D6-S1：接线 misfire 跳过落盘钩子——跳过分支只改内存 job.lastFire/
      // missedFires，不落盘则崩溃/重启或设置面板 replaceJobs 按盘上旧
      // lastFire 二次进入跳过分支，missedFires 按拖延时间反复重算膨胀、
      // 相位回退。此处同步写盘（与 onFire 内 lastFire 前置落盘同口径）。
      onPersist: (jobs) async {
        final st = _settings;
        if (st == null) return;
        try {
          await st.setString('agentCronJobs', CronJob.encodeList(jobs));
        } catch (_) {}
      },
    );
    maxSteps = (settings.getInt('agentMaxSteps') ?? 0).clamp(0, 100);
    // 子 Agent 权限开关（设置 → Agent）：
    // · agentSubagentEnabled 默认开；关掉后 schema 不供给 spawn_subagent，
    //   执行侧同时早拒（见 _runSubagent）。
    // · agentSubagentWriteAllowed 默认开 = 跟随父级（父级 write 档且过守卫链
    //   审批才可写）；关掉 = 强制只读，模型传 write 也降级 research。
    //   权限上限永远取自父级，开关只能收紧、不能放宽（子 Agent 无审批通道）。
    final subEnabled = settings.getBool('agentSubagentEnabled') ?? true;
    AgentToolSchemas.subagentEnabled = subEnabled;
    subagentEnabled = subEnabled;
    subagentWriteAllowed = settings.getBool('agentSubagentWriteAllowed') ?? true;
    // 子 Agent 步数：0 = 不限（默认）。此前 spawn 硬编码 6，调研类子任务
    // 必然在第 6 步被判超步数、摘要为空 → 卡片显示"失败（无输出）"。
    subagentMaxSteps = (settings.getInt('agentSubagentMaxSteps') ?? 0).clamp(
      0,
      100,
    );
    // 子 Agent token 预算（默认 20000；0 = 不限）。此前只有常量
    // SubagentRuntime.defaultTokenBudget，超预算截断后提示「调高 token 预算」
    // 却没有任何地方能调 —— 用户实际只能拆任务。现与步数同口径走设置。
    final rawSubBudget =
        settings.getInt('agentSubagentTokenBudget') ??
        SubagentRuntime.defaultTokenBudget;
    subagentTokenBudget = rawSubBudget <= 0
        ? 0
        : rawSubBudget.clamp(2000, 2000000);
    // 子 Agent 时长上限（分钟，默认 10；0 = 不限由调用方 fallback 到默认）。
    // 异步 watch dog 与同步 timeout 同源，避免只改一处、内层先到期。
    final rawSubMinutes = settings.getInt('agentSubagentMaxMinutes') ?? 10;
    subagentMaxMinutes = rawSubMinutes <= 0 ? 0 : rawSubMinutes.clamp(1, 120);
    // 每轮子 Agent 名额（默认 3；0 = 不限）。此前硬编码 3，长任务里想一次
    // 并行 5 个调研只能分几轮——与子 Agent 预算同属「用户想调却没入口」。
    final rawSubPerTurn = settings.getInt('agentSubagentsPerTurn') ?? 3;
    subagentsPerTurnLimit = rawSubPerTurn <= 0 ? 0 : rawSubPerTurn.clamp(1, 20);
    // 电脑操控每轮次数上限（默认 20；0 = 不限）。此前固定常量，动作多一点的
    // 场景（点菜单+拖动+批量）会在中途报「次数超过上限」而无处可调。
    final rawCompOps = settings.getInt('agentComputerOpsPerTurn') ?? 20;
    _registry.computerOpsPerTurnLimit = rawCompOps <= 0
        ? 0
        : rawCompOps.clamp(1, 200);
    contextLimit = (settings.getInt('agentContextLimit') ?? 20).clamp(4, 100);
    compactKeepRecent = (settings.getInt('agentCompactKeep') ?? 8).clamp(2, 20);
    final pct =
        settings.getInt('agentCompactRatioPct') ??
        (defaultCompactTriggerRatio * 100).round();
    compactTriggerRatio = (pct.clamp(50, 95) / 100.0);
    retryRounds = (settings.getInt('agentRetryRounds') ?? 5).clamp(0, 20);
    _client.maxRetries = retryRounds;
    // 0/负数 = 不限制预算（无限）：turnTokenBudget 置 0，熔断条件按 >0 判定。
    final rawBudget = settings.getInt('agentTurnTokenBudget') ?? 0;
    turnTokenBudget = rawBudget <= 0 ? 0 : rawBudget.clamp(50000, 2000000);
    // R8-01：日费用上限（美元），<=0 关闭；prefs无该键即0不限制。
    // R2-05：与UsageLedger.loadDayCostLimit同口径双读——此前只读getString，
    // UI若调setDouble写double即读不到限额致熔断分叉。现经SettingsStore同步双读。
    try {
      dayCostLimit = settings.dayCostLimitSync();
    } catch (_) {
      dayCostLimit = 0;
    }
    if (dayCostLimit < 0) dayCostLimit = 0;
    // AgentRunner.checkpointPerTurn 写死恒开（static const），不再从 prefs 读取：
    // "每轮改动记版本"设置项已移除，版本记录不允许关闭。
    final modeStr = settings.getString('agentMode') ?? 'agent';
    // 兼容旧值 act
    mode = modeStr == 'chat'
        ? AgentMode.chat
        : modeStr == 'plan'
        ? AgentMode.plan
        : AgentMode.agent;
    // 默认档位：除删除文件外全部自动审核（用户口径）；
    // 旧 prefs 里已存的档位仍优先生效，缺失才落默认。
    approveCreateInside = _parseApproval(
      settings.getString('approveCreateInside'),
      ApprovalAction.auto,
    );
    approveCreateOutside = _parseApproval(
      settings.getString('approveCreateOutside'),
      ApprovalAction.auto,
    );
    approveDelete = _parseApproval(
      settings.getString('approveDelete'),
      ApprovalAction.ask,
    );
    approveCommand = _parseApproval(
      settings.getString('approveCommand'),
      ApprovalAction.auto,
    );
    approveMcp = _parseApproval(
      settings.getString('approveMcp'),
      ApprovalAction.auto,
    );
    approveBrowser = _parseApproval(
      settings.getString('approveBrowser'),
      ApprovalAction.auto,
    );
    approveComputer = _parseApproval(
      settings.getString('approveComputer'),
      ApprovalAction.ask,
    );
    // 第8轮-C2：电脑控制执行参数（空禁用列表=null 走默认：自身+密码管理器）。
    computerAutoScreenshot = settings.getBool('computerAutoScreenshot') ?? true;
    computerShotSettleMs =
        (settings.getInt('computerShotSettleMs') ??
                AgentComputerTools.defaultShotSettleMs)
            .clamp(100, 2500);
    computerShotMaxEdge =
        (settings.getInt('computerShotMaxEdge') ??
                AgentComputerTools.defaultShotMaxEdge)
            .clamp(640, 2560);
    final blockedRaw = (settings.getString('computerBlockedApps') ?? '').trim();
    computerBlockedApps = blockedRaw.isEmpty
        ? null
        : blockedRaw
              .split(RegExp(r'[\n,，;；]+'))
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toList();
    approveFetch = _parseApproval(
      settings.getString('approveFetch'),
      ApprovalAction.auto,
    );
    approveReadOutside = _parseApproval(
      settings.getString('approveReadOutside'),
      ApprovalAction.auto,
    );
    untrustedElevation = settings.getBool('agentUntrustedElevation') ?? false;
    // F4 循环检测阈值（0=关闭，默认 0 关闭硬熔断）：同指纹连续 N 次熔断本轮。
    loopDetectThreshold = (settings.getInt('agentLoopDetectThreshold') ?? 0)
        .clamp(0, 50);
    // 连续失败熔断阈值（0=关闭，默认 0 不再因连败熔断；>0 时按连败上限）。
    circuitSameKeyLimit = (settings.getInt('agentCircuitSameKeyLimit') ?? 0)
        .clamp(0, 20);
    circuitSameOutputLimit =
        (settings.getInt('agentCircuitSameOutputLimit') ?? 0).clamp(0, 20);
    circuitGlobalLimit = (settings.getInt('agentCircuitGlobalLimit') ?? 0)
        .clamp(0, 30);
    // 模型流空闲超时（秒）：两次响应间隔上限，下发到客户端；整条流不设总时长上限。
    modelIdleTimeoutSec = (settings.getInt('agentModelIdleTimeoutSec') ?? 45)
        .clamp(5, 600);
    _client.idleTimeoutSec = modelIdleTimeoutSec;
    // 模型首包（连接+响应头）超时：此前硬编码 15s，推理模型思考阶段首字节
    // 晚于 15s 即被本地掐断并重试，表现为「对话老是中断」。默认 60s 可调。
    modelConnectTimeoutSec =
        (settings.getInt('agentModelConnectTimeoutSec') ?? 60).clamp(5, 600);
    _client.connectTimeoutSec = modelConnectTimeoutSec;
    // 单次回复输出上限（tokens）：0=不设置（按服务端默认）。默认 0 保持旧
    // 行为零差异；大文件写入被 length 截断时用户可在此调高（上限 32768，
    // 超过多数模型单次输出能力只会被服务端再夹紧或直接 400，故设硬顶）。
    maxOutputTokens = (settings.getInt('agentMaxOutputTokens') ?? 0).clamp(
      0,
      32768,
    );
    _client.maxOutputTokens = maxOutputTokens;
    // F2 动作级安全分析器：默认关；清单为逗号分隔工具名，空=默认
    // 外部数据源清单（fetch/browser/read）。
    toolSecurityAnalyzer =
        settings.getBool('agentToolSecurityAnalyzer') ?? false;
    try {
      final secRaw = (settings.getString('agentSecurityAnalyzeTools') ?? '')
          .trim();
      securityAnalyzeTools = secRaw.isEmpty
          ? const {}
          : secRaw
                .split(RegExp('[,，;；\\s]+'))
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)
                .toSet();
    } catch (_) {
      securityAnalyzeTools = const {};
    }
    // F5 Lead/Worker 策略参数：K/M 均钳制 1~10。
    leadWorkerRouteK =
        (settings.getInt('agentLeadWorkerRouteK') ??
                AgentLeadWorkerRouter.defaultRouteAfterOrdinaryTurns)
            .clamp(1, 10);
    leadWorkerFailM =
        (settings.getInt('agentLeadWorkerFailM') ??
                AgentLeadWorkerRouter.defaultMaxWorkerFailures)
            .clamp(1, 10);
    // E5-SWITCH：委派豁免开关（默认开=豁免）。
    subagentExemptApproval =
        settings.getBool('agentSubagentExemptApproval') ?? true;
    // 自动审批规则表：prefs agentAutoApprovalRules JSON，下轮 run() 生效。
    // 为空时保持旧行为（仅全局档位），不改变任何默认策略。
    try {
      _registry.autoApprovalRules = AutoApprovalRule.parseList(
        settings.getString(ToolRegistry.autoApprovalRulesPrefsKey),
      );
    } catch (_) {
      _registry.autoApprovalRules = const [];
    }
    agentProfileBindings = AgentProfiles.parseBindings(
      settings.getString('agentProfileBindings'),
    );
    // B8：activeProfileId 不在此处校验清空——自定义档（.my_ide/agents/*.yaml）
    // 每轮轮首 AgentProfileYamls 重载后才可见，loadSettings 时刻 byId 未命中
    // 不代表档位不存在；轮首校验不命中即回默认（agent_runner_turn_prep）。
    // 空串归一为 null（UI 下拉"默认档"落 '' 即切回默认）。
    activeProfileId =
        (settings.getString('agentActiveProfile') ?? '').trim().isEmpty
        ? null
        : settings.getString('agentActiveProfile')!.trim();
    // 枚举归一：毒 prefs 大小写/空白变体（Read-Only）此前精确匹配失效
    // 使只读沙箱整体放行且无告警。读取即 trim+小写，非法值回落 local。
    agentSandboxMode = _normalizeSandboxMode(
      settings.getString('agentSandboxMode'),
    );
    agentSummaryModel = settings.getString('agentSummaryModel');
    // B9：自定义压缩摘要指令（空串归一为 null=默认要求块）。
    agentCompactPrompt = settings.agentCompactPrompt;
    // B1-1：编辑后 lint/test 自愈配置——开关打开且命令非空时，写后自检
    // 提醒点名命令，指示模型用 run_command 执行并修复失败项。命令执行天然
    // 走现行命令审批/自动批准链（run_command 本就需审批），不新增执行路径。
    agentAutoLint = settings.agentAutoLint;
    agentLintCommand = settings.agentLintCommand;
    agentAutoTest = settings.agentAutoTest;
    agentTestCommand = settings.agentTestCommand;
    // B1：写后自动校验闭环重试上限（1-5，默认 2）。
    agentLintMaxRetries = settings.agentLintMaxRetries;
    // G1-R2：/review 报告条数上限（报告发现条数，非自动审批上限）。
    reviewReportMaxFindings = (settings.getInt('agentReviewMaxFindings') ?? 10)
        .clamp(1, 50);
    agentCronJobsRaw = settings.getString('agentCronJobs');
    // I6：web_search 可选注册——仅当用户配置 searxngUrl（本地 SearXNG）
    // 后注入主循环 schema；空 = 不注册（模型不可见，幻觉直调由执行层拒绝）。
    AgentToolSchemas.webSearchEnabled = settings.searxngUrl != null;
    // C9：增量同步——已存在实例不重建（保留在途/相位），首载新建后同样
    // replaceJobs（空表时语义与 load 等同）。
    _cronScheduler!.replaceJobs(CronJob.parseList(agentCronJobsRaw));
    _syncRegistryPolicy();
    notifyListeners();
  }

  /// G-R2-5：审批卡“永久允许（入库规则）”——委托 registry 把命令信任键
  /// 落库为持久 AutoApprovalRule（auto 档，内存表同步 + prefs 持久化，
  /// 重启后经 loadSettings 恢复）。文件/写类 kind 返回 false 不落库。
  Future<bool> persistCommandTrustRule({
    required String kind,
    required String trustKey,
  }) => _registry.persistCommandTrustRule(kind: kind, trustKey: trustKey);
}
