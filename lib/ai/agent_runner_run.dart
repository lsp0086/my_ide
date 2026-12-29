part of 'agent_runner.dart';
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member

/// 断点续跑的用户文本占位：不作为对话消息落盘（resume 轮跳过 user 消息），
/// 仅参与 promptQuery/skill 路由等本地判定——不以 '/' 开头、不含 '@'，
/// 避免触发硬路由或 @引用展开改写历史消息。
const String kResumeUserText = '（断点续跑：从上次中断处继续执行未完成的工具调用）';

/// 会话运行入口：硬路由（/review、/skill）+ 轮次循环 + 收尾。
extension AgentRunnerRun on AgentRunner {
  /// A2：回合状态回调统一防御——onTurnStatus 是 UI 注入的观察者
  /// （手机端 WS status），任何调用点（入口 running/终态 finished/failed/
  /// 兜底 catch 内 failed）抛错都不得逃逸轮次：逃逸点位于 try/finally
  /// 之外或兜底 catch 内时，会话登记（_runningSessions/_running）永不
  /// 回收，后续 run 全部入队饿死；catch 内再抛则直接穿透 run()。
  void _emitTurnStatusSafe(String sessionId, String status, {String? reason}) {
    try {
      onTurnStatus?.call(sessionId, status, reason: reason);
    } catch (_) {}
  }

  /// P2-#4：跨入口在途互斥的拒绝开跑——同会话正被另一入口（远控 Runner /
  /// 另一 Runner 实例）跑回合时，本入口不并发开跑（否则消息交错）。
  /// 与 H5 费用超限拒绝同构：assistant 占位消息（明确文案，远控入口经
  /// 最后一条 assistant 文本回传 IM）+ failed 终态 + 桌面通知。
  static const String kOtherEntryRunningNotice =
      '该会话正在另一入口执行，'
      '已拒绝本次开跑；请等待那一侧结束后重试。';

  Future<void> _rejectRunForOtherEntry(String sessionId) async {
    try {
      await _chats.addMessageTo(
        sessionId: sessionId,
        msg: ChatMessage(
          role: 'assistant',
          text: '（$kOtherEntryRunningNotice）',
          stopReason: '另一入口执行中',
        ),
      );
    } catch (_) {}
    _emitTurnStatusSafe(sessionId, 'failed', reason: '另一入口执行中');
    unawaited(
      _turnNotifier.notifyTurnFinished(
        sessionId: sessionId,
        title: _chats.sessionById(sessionId)?.title ?? '',
        ok: false,
        reason: '另一入口执行中',
      ),
    );
  }

  /// B7：/context 用量分解硬路由（run 入口与排队 drain 共用）。
  /// 打印 system/工具 schema/历史/末条四桶 token 与占比，不调模型。
  /// 优先取上一轮真实请求的分桶记录（含工具 schema，_runAgentTurn 轮中
  /// 记录），首轮无记录按会话消息本地估算（tools=0 并注明）。
  Future<void> _runContextHardRoute(
    String sessionId,
    AiModelOption model,
  ) async {
    final session = _chats.sessionById(sessionId);
    if (session == null) return;
    final recorded = _contextBreakdownBySession[sessionId];
    final b =
        recorded ??
        TokenEstimator.contextBreakdown([
          for (final m in session.messages) {'role': m.role, 'content': m.text},
        ], null);
    final total = b.system + b.tools + b.history + b.latest;
    final limit = model.contextLength ?? defaultContextWindowTokens;
    String pct(int v) => total <= 0 ? '0%' : '${(v * 100 / total).round()}%';
    final buf = StringBuffer('【上下文用量分解】\n')
      ..writeln('- 系统提示+规则：${b.system} tok（${pct(b.system)}）')
      ..writeln('- 工具 schema：${b.tools} tok（${pct(b.tools)}）')
      ..writeln('- 历史消息：${b.history} tok（${pct(b.history)}）')
      ..writeln('- 末条消息：${b.latest} tok（${pct(b.latest)}）')
      ..write(
        '合计约 $total tok / 窗口 $limit tok'
        '（${total <= 0 ? 0 : (total * 100 / limit).clamp(0, 999).round()}%），'
        '自动压缩触发线 ${(compactTriggerRatio * 100).round()}%',
      );
    if (recorded == null) {
      buf.write(
        '；首轮无真实请求记录，以上为本地估算'
        '（工具 schema 未计入，跑完一轮后再查更准）',
      );
    }
    try {
      await _chats.addMessageTo(
        sessionId: sessionId,
        msg: ChatMessage(role: 'assistant', text: buf.toString()),
      );
    } catch (_) {}
  }

  /// F5：取或建本会话 Lead/Worker 路由器（K/M 按当前设置同步）。
  AgentLeadWorkerRouter _leadWorkerRouterOf(String sessionId) {
    final router = _leadWorkerBySession.putIfAbsent(
      sessionId,
      () => AgentLeadWorkerRouter(),
    );
    router
      ..routeAfterOrdinaryTurns = leadWorkerRouteK
      ..maxWorkerFailures = leadWorkerFailM;
    return router;
  }

  // ── H5 请求级成本核算与会话费用上限 ─────────────────────────────────
  // 日上限沿用 turn 循环既有 step0/步中复检（dayCostAtTurnStartOf）；
  // 此处补会话上限：请求发出前 + 排队续轮前拦截，越线即终态拒绝。

  /// H5：(provider, model) 定价解析——定价表命中用分档单价，未命中
  /// 回落全局 usagePricePer1K（与 UsageLedger.recordAndSave 记账同口径，
  /// 会话侧估算与账本不分叉）。
  Future<(double, double)> _modelPriceOf(
    String providerId,
    String modelId,
  ) async {
    try {
      final hit = UsageLedger.resolveModelPrice(
        await UsageLedger.loadModelPrices(),
        providerId,
        modelId,
      );
      if (hit != null) return hit;
    } catch (_) {}
    try {
      final global = await UsageLedger.loadPricePer1K();
      return (global, global);
    } catch (_) {
      return (0.0, 0.0);
    }
  }

  /// H5 会话费用快照：桶缺失时按会话历史 assistant 消息 token 重估初值
  /// （消息未存模型名，统一按当前模型定价近似——较 0 起算更早触发上限，
  /// 保守方向；跨重启自愈）。桶建立后每轮增量累加，不重复重估。
  Future<double> _sessionCostSnapshotOf(
    String sessionId, {
    required AiProviderConfig provider,
    required AiModelOption model,
  }) async {
    final cached = _sessionCostBySession[sessionId];
    if (cached != null) return cached;
    var total = 0.0;
    try {
      final (pp, cp) = await _modelPriceOf(provider.id, model.id);
      final session = _chats.sessionById(sessionId);
      if (session != null) {
        for (final m in session.messages) {
          if (m.role != 'assistant') continue;
          final prompt = m.promptTokens ?? 0;
          final completion = m.completionTokens ?? 0;
          if (prompt <= 0 && completion <= 0) continue;
          total += prompt / 1000.0 * pp + completion / 1000.0 * cp;
        }
      }
    } catch (_) {}
    if (!total.isFinite || total < 0) total = 0;
    _sessionCostBySession[sessionId] = total;
    return total;
  }

  /// B10：会话累计成本读取（UI 呈现数据源，Cline task cost 口径）——
  /// 与 H5 会话费用上限同源：直接复用 [_sessionCostSnapshotOf]（桶缺失
  /// 按会话历史重估初值，桶建立后读每轮增量累计值），不做第二套估算。
  Future<double> sessionCostOf(
    String sessionId, {
    required AiProviderConfig provider,
    required AiModelOption model,
  }) => _sessionCostSnapshotOf(sessionId, provider: provider, model: model);

  /// H5：按轮累计会话费用——落盘 assistant 消息的 token 为该轮全部请求
  /// 累计用量，加本会话子代理用量，按当轮模型定价折算入桶。
  Future<void> _accumulateSessionCost(
    String sessionId, {
    required AiProviderConfig provider,
    required AiModelOption model,
  }) async {
    try {
      final session = _chats.sessionById(sessionId);
      ChatMessage? last;
      if (session != null) {
        for (var i = session.messages.length - 1; i >= 0; i--) {
          if (session.messages[i].role == 'assistant') {
            last = session.messages[i];
            break;
          }
        }
      }
      final prompt = last?.promptTokens ?? 0;
      final completion = last?.completionTokens ?? 0;
      final subPrompt = _subagentPromptTokensOf(sessionId);
      final subCompletion = _subagentCompletionTokensOf(sessionId);
      if (prompt <= 0 &&
          completion <= 0 &&
          subPrompt <= 0 &&
          subCompletion <= 0) {
        return;
      }
      final (pp, cp) = await _modelPriceOf(provider.id, model.id);
      final cost =
          (prompt + subPrompt) / 1000.0 * pp +
          (completion + subCompletion) / 1000.0 * cp;
      if (!cost.isFinite || cost <= 0) return;
      _sessionCostBySession[sessionId] =
          (_sessionCostBySession[sessionId] ?? 0) + cost;
    } catch (_) {}
  }

  /// H5 会话费用上限判定：未配置（<=0）/未越线返回 null 放行；越线返回
  /// 终态拒绝文案（文案由配额异常 toString 生成，isQuotaError 可归类）。
  Future<String?> _sessionCostBreachNotice(
    String sessionId, {
    required AiProviderConfig provider,
    required AiModelOption model,
  }) async {
    try {
      final limit = await UsageLedger.loadSessionCostLimit();
      if (limit <= 0) return null;
      final cost = await _sessionCostSnapshotOf(
        sessionId,
        provider: provider,
        model: model,
      );
      if (!UsageLedger.sessionCostExceededForTest(cost, limit)) return null;
      final quota = AgentQuotaExceededException(
        kind: 'session',
        limit: limit,
        cost: cost,
      );
      return '$quota，本次请求已拒绝（终态，不重试）。'
          '可在设置中调整会话费用上限后继续。';
    } catch (_) {
      return null;
    }
  }

  /// H5：终态拒绝落盘——assistant 消息带「会话费用超限」stopReason
  /// （非中断语义，归类终态失败），配合 onTurnStatus failed 下发。
  Future<void> _rejectTurnForQuota(String sessionId, String notice) async {
    try {
      await _chats.addMessageTo(
        sessionId: sessionId,
        msg: ChatMessage(
          role: 'assistant',
          text: '（$notice）',
          stopReason: '会话费用超限',
        ),
      );
    } catch (_) {}
  }

  /// A1-4：/review 硬路由执行体——run 入口与轮末 drain 排队消费共用
  /// （排队 /review 此前当普通文本直送模型）。审查路由规划绑定、记账与
  /// 入口分支逐字一致。
  Future<void> _runReviewHardRoute({
    required String runSessionId,
    required AiProviderConfig effectiveProvider,
    required AiModelOption effectiveModel,
    required String? rootPath,
  }) async {
    // F5：/review 属关键动作——回切 lead 并清计数（下轮主链恒 lead）。
    _leadWorkerRouterOf(
      runSessionId,
    ).recordTurn(const LeadWorkerTurnSummary(critical: true));
    // G2-A：审查请求按会话规划绑定路由（并行 run() 互不覆盖）。
    final planBinding = _planBindingBySession[runSessionId];
    await _runReviewTurn(
      sessionId: runSessionId,
      provider: planBinding?.provider ?? effectiveProvider,
      model: planBinding?.model ?? effectiveModel,
      rootPath: rootPath,
    );
    // /review 轮同样记账（审查子 Agent 用量已结算进会话桶，此处并入
    // 账本与日费用口径，避免下一轮 _prepareTurnState 清零漏计）。
    await _recordTurnUsage(
      runSessionId: runSessionId,
      stopReason: '完成',
      fileCount: 0,
      turnPromptTokensTotal: 0,
      turnPromptTokens: null,
      calibratedUsed: 0,
      completionTokens: 0,
      providerId: (planBinding?.provider ?? effectiveProvider).id,
      modelId: (planBinding?.model ?? effectiveModel).id,
    );
  }

  Future<void> run({
    required String sessionId,
    required String userText,
    required AiProviderConfig provider,
    required AiModelOption model,
    required String? rootPath,
    int? maxSteps,
    List<String> imageDataUrls = const [],
    List<String> imageRefsForStorage = const [],
    List<AiProviderConfig>? providers,
    // 断点续跑：非空时本轮不追加 user 消息，先从中断批次的首个未完成
    // 工具调用重放（见 _runAgentTurn）；由 [resumeSession] 传入。
    ChatResumeCheckpoint? resumeCheckpoint,
    // 失败重试原位重跑：本轮不追加 user 消息（沿用保留的原提问气泡），
    // 仅以原提示重放一轮；由 UI 重试入口传入。
    bool retryTurn = false,
  }) async {
    // R10：已删会话直接返回——此前 cron 上下文绑定已删会话后，
    // 定时触发仍全套空转（锁不存在的会话、loadRules/loadHooks/_runHook
    // 全跑，_runAgentTurn 才因 session null 返回），无模型调用但烧 hooks
    // 与规则加载。UI 侧只用 active 会话，此处只拦 cron/孤儿路径。
    if (_chats.sessionById(sessionId) == null) return;
    // 读文件跟随打开：相对路径要拼绝对，先记住本会话工作区根。
    _rootPathBySession[sessionId] = rootPath;
    // A2-1：轮入口复位会话取消标记——上一轮子 Agent 超时/取消置位的
    // _cancelledSessions 标记若延续，本轮 search_text 取消谓词恒真，
    // 工作区搜索静默返回空。轮内取消由在途搜索令牌承担，不依赖此标记。
    _registry.resetSessionCancel(sessionId);
    // R5-01 多对话并行：同会话重复 run 仍入队；不同会话可并行推进，
    // 同文件写由 AgentTools 文件锁串行。_running 退化为"是否有任一在途"。
    if (_runningSessions.contains(sessionId)) {
      // 运行中不再抛错：入队保留消息，本 run 轮末（工具循环正常结束后）
      // 由 _drainQueuedFollowUps 消费为下一轮输入，避免吞消息。
      // 按会话分桶入队：取消只清对应会话的桶，并行会话排队互不牵连。
      // R1-A5 带图追问保图：排队文本缀图片标记，轮末合并时图片随文本续轮。
      final queuedText = imageDataUrls.isNotEmpty
          ? '$userText\n\n（排队追问附 ${imageDataUrls.length} 张图片，已随本轮图片续传）'
          : userText;
      // T-ROUND-CFG：这条排队追问带上本次 run 传入的模型 + 会话当前模式，
      // 轮末按它起跑（另一入口/远控入队也不会被前一轮绑定顶替）。
      queueMessage(
        queuedText,
        sessionId: sessionId,
        config: QueuedTurnConfig(
          provider: provider,
          model: model,
          mode: modeOfSession(sessionId),
        ),
      );
      // 图片引用同样续传：首轮图片在 turnImages，排队轮图片经 refs 续传。
      if (imageRefsForStorage.isNotEmpty) {
        _pendingImageRefsBySession[sessionId] = [
          ...(_pendingImageRefsBySession[sessionId] ?? const []),
          ...imageRefsForStorage,
        ];
        // R7-A3 图片桶有界：文本队列50有界而图片桶此前无限append，
        // 幻觉循环带图追问即内存膨胀。现截尾20保最新可用。
        final refs = _pendingImageRefsBySession[sessionId]!;
        if (refs.length > 20) {
          _pendingImageRefsBySession[sessionId] = refs.sublist(
            refs.length - 20,
          );
        }
      }
      if (imageDataUrls.isNotEmpty) {
        _pendingImagesBySession[sessionId] = [
          ...(_pendingImagesBySession[sessionId] ?? const []),
          ...imageDataUrls,
        ];
        // R7-A3同口径：dataUrl桶同样截尾20。
        final urls = _pendingImagesBySession[sessionId]!;
        if (urls.length > 20) {
          _pendingImagesBySession[sessionId] = urls.sublist(urls.length - 20);
        }
      }
      return;
    }
    // P2-#4：跨入口同会话在途互斥——远控 Runner 与主窗口 Runner 双实例
    // 共享主 ChatStore/审批门，但 _runningSessions 仅实例内互斥，两个
    // 入口可对同一会话并发跑回合、消息交错。在途声明下沉到共享层
    // （ChatStore.tryAcquireSession/releaseSession）：拿不到声明的第二
    // 入口直接拒绝开跑，落明确文案。
    // 此处只做早退拒绝——与同实例入队语义对齐（另一入口在执行时，本
    // 入口不抢先改会话历史，/compact 也一并拒绝）；真正的声明获取放在
    // 所有本地早退分支之后、与 _runningSessions.add 同点（两者之间无
    // await，单线程模型下无竞态；万一声明被抢同样走拒绝文案）。
    // 同实例重复 run 仍走上方的入队语义（队列归属本实例，跨实例无法
    // 代为排队，拒绝时以文案告知用户另一侧正在执行）。
    if (_chats.isSessionInFlight(sessionId)) {
      await _rejectRunForOtherEntry(sessionId);
      return;
    }
    // /compact 手动压缩：只做压缩不调模型。
    if (userText.trim() == '/compact') {
      final session = _chats.sessionById(sessionId);
      if (session != null) {
        await _chats.compactManual(sessionId, keepRecent: compactKeepRecent);
      }
      return;
    }
    // B7 /context 用量分解（Claude Code /context 口径）：打印
    // system/工具/历史各档占比，不调模型。优先取上一轮真实请求的分桶
    // 记录（含工具 schema），首轮无记录按会话消息本地估算（tools=0）。
    // D5：分支本体下移到绑定解析之后——此处只能拿到会话原始 model，
    // Plan 模式实际请求走 planBinding 模型，展示窗口与实际口径分叉。
    var effectiveProvider = provider;
    var effectiveModel = model;
    // profile 绑定覆盖：按 activeProfileId 取绑定，fallback 失败重试一次。
    AiProviderConfig? fallbackProvider;
    AiModelOption? fallbackModel;
    // B4：有序回退链（fallbacks 非空优先；单条 fallback 为链长 1 兼容），
    // 空链行为与旧版零差异。
    List<(AiProviderConfig, AiModelOption)> fallbackChain = const [];
    // F5：worker 模型绑定（本地解析，仅主链 Lead/Worker 路由用；
    // Plan/Review 走 planBinding，未配置 worker 时恒 null 行为不变）。
    AiProviderConfig? workerBindingProvider;
    AiModelOption? workerBindingModel;
    final binding = activeProfileId == null
        ? null
        : agentProfileBindings[activeProfileId];
    if (binding != null) {
      final resolved = AgentProfiles.resolveBinding(
        binding,
        provider,
        model,
        providers: providers,
      );
      effectiveProvider = resolved.provider;
      effectiveModel = resolved.model;
      fallbackProvider = resolved.fallbackProvider;
      fallbackModel = resolved.fallbackModel;
      fallbackChain = resolved.fallbackChain;
      final profile = AgentProfiles.byId(activeProfileId!);
      if (profile != null) {
        // A1-10：兜底语义修正——此前把 profile.recommendedBudget（token
        // 预算语义，如 500000）写进 contextLength，压缩阈值/熔断按 50 万
        // 上下文计算，压缩系统性晚触发。改用与 contextLimitOf 回退同口径的
        // defaultContextWindowTokens（128000），预算语义不混入上下文窗口。
        effectiveModel.contextLength ??= defaultContextWindowTokens;
      }
      // G2-A：规划模型绑定解析——planProviderId/planModelId 任一非空才
      // 启用（皆空=沿用会话模型）。解析复用主绑定同一套 resolveBinding
      // （容错/可观测口径一致），未配置供应商 id 时落回会话供应商。
      final planPid = (binding.planProviderId ?? '').trim();
      final planMid = (binding.planModelId ?? '').trim();
      if (planPid.isNotEmpty || planMid.isNotEmpty) {
        final planResolved = AgentProfiles.resolveBinding(
          AgentProfileBinding(
            providerId: planPid.isEmpty ? null : planPid,
            modelId: planMid.isEmpty ? null : planMid,
          ),
          provider,
          model,
          providers: providers,
        );
        // 与主模型同口径：绑定模型兜底上下文窗口（A1-10 同因）。
        planResolved.model.contextLength ??= defaultContextWindowTokens;
        _planBindingBySession[sessionId] = (
          provider: planResolved.provider,
          model: planResolved.model,
        );
      } else {
        // R20-A2：profile 绑定存在但 plan 字段被用户清空——同轮也清残留，
        // 此前仅 binding==null 分支才清，字段皆空时残留上一轮规划绑定，
        // Plan/Review 轮继续路由到已弃用模型。
        _planBindingBySession.remove(sessionId);
      }
      // F5：worker 模型绑定解析——workerProviderId/workerModelId 任一非空
      // 才启用（皆空=不启用 worker，主链恒 lead）。解析复用主绑定同一套
      // resolveBinding（容错/可观测口径一致），未配置供应商 id 时落回会话供应商。
      final workerPid = (binding.workerProviderId ?? '').trim();
      final workerMid = (binding.workerModelId ?? '').trim();
      if (workerPid.isNotEmpty || workerMid.isNotEmpty) {
        final workerResolved = AgentProfiles.resolveBinding(
          AgentProfileBinding(
            providerId: workerPid.isEmpty ? null : workerPid,
            modelId: workerMid.isEmpty ? null : workerMid,
          ),
          provider,
          model,
          providers: providers,
        );
        workerBindingProvider = workerResolved.provider;
        workerBindingModel = workerResolved.model;
        // 与主模型同口径：绑定模型兜底上下文窗口（A1-10 同因）。
        workerBindingModel.contextLength ??= defaultContextWindowTokens;
      }
      // B3：editor 模型绑定——Agent 执行跳（写文件编辑落盘主链）路由到
      // editor 绑定模型，Plan/Review 跳由 planBinding 承担（两跳 token
      // 分别按模型入账）。皆空=沿用会话/主绑定，行为与旧版零差异。
      final editorPid = (binding.editorProviderId ?? '').trim();
      final editorMid = (binding.editorModelId ?? '').trim();
      if (editorPid.isNotEmpty || editorMid.isNotEmpty) {
        final editorResolved = AgentProfiles.resolveBinding(
          AgentProfileBinding(
            providerId: editorPid.isEmpty ? null : editorPid,
            modelId: editorMid.isEmpty ? null : editorMid,
          ),
          provider,
          model,
          providers: providers,
        );
        effectiveProvider = editorResolved.provider;
        effectiveModel = editorResolved.model;
        // 与主模型同口径：绑定模型兜底上下文窗口（A1-10 同因）。
        effectiveModel.contextLength ??= defaultContextWindowTokens;
      }
    } else {
      // G2-A：无 profile 绑定的轮次清残留——上一轮的规划绑定不得渗漏进
      // 未配置 profile 的新轮次（只清本会话桶，不污染并行会话）。
      _planBindingBySession.remove(sessionId);
    }
    // D5：/context 展示口径对齐实际请求模型——原分支在绑定解析之前，
    // Plan 模式实际请求走 planBinding 模型而展示会话模型窗口，两处分叉。
    // 移动到绑定解析后按同口径取模型（轮内 lead/worker 降级是逐轮路由
    // 细节，诊断口径取 planBinding/effectiveModel 两档即可）。
    if (userText.trim() == '/context') {
      final planBinding = _planBindingBySession[sessionId];
      final contextModel = turnModeOf(sessionId) == AgentMode.plan
          ? (planBinding?.model ?? effectiveModel)
          : effectiveModel;
      await _runContextHardRoute(sessionId, contextModel);
      return;
    }
    _cronContext = _CronContext(
      sessionId: sessionId,
      provider: effectiveProvider,
      model: effectiveModel,
      rootPath: rootPath,
    );
    // B3：本轮供应商/模型绑定快照——LLM 风险评分器在工具执行期被审批门
    // 回调（不在 run() 调用栈上），凭此发起评分；快照缺失（无 Key）时
    // 评分器返回 null → 审批门 fail-closed 转人工。
    _turnBindingBySession[sessionId] = (
      provider: effectiveProvider,
      model: effectiveModel,
    );
    // E5-MODEL：本轮可用的 provider 集合快照（按会话分桶，spawn model
    // 解析与压缩摘要模型解析经 _activeProvidersOf 读取）。
    _activeProvidersBySession[sessionId] = providers ?? const [];
    // R5-01：多对话并行只差最后登记——AgentTools 文件锁已串行同文件写，
    // 审批队列串行展示，终端/后台按 sessionId 隔离，版本带 chatId 可归因回滚。
    // 此前 _runningSessions 只加不删且 _running/_cancelRequested/_client 等
    // 全局单份，多 run() 会互踩流式/取消/预算。本轮改为按会话登记在途，
    // 取消与 client 中断仍全局广播（任一对话点取消即停全部，避免孤儿烧 token）。
    // P2-#4：共享层在途声明与实例内登记同点获取（中间无 await，无竞态）——
    // 拿不到即拒绝开跑（正常情况下早退检查已拦过，这里是双保险）；此后
    // 一切路径（正常结束/异常/取消）都在下方 try/finally 内，finally 统一
    // releaseSession，三路径都不泄漏声明。
    if (!_chats.tryAcquireSession(sessionId)) {
      await _rejectRunForOtherEntry(sessionId);
      return;
    }
    // 本轮锁定的会话：全程按 sessionId 读写，运行中切换 active 也不错位。
    // UI 可丢，但此字段是“对话逻辑不能丢”的锚点。
    final runSessionId = sessionId;
    _runningSessions.add(sessionId);
    if (retryTurn) _retryingSessions.add(sessionId);
    _running = true;
    try {
      _cancelledRunSessions.remove(sessionId);
      // B1：连续校验失败计数按新一轮复位——上轮遗留的失败计数不得让新
      // 一轮首次校验失败即转人工。
      _lintRetryCountBySession.remove(sessionId);
      // 上一轮 abort 残留的中断标记清掉：否则中断一次后新一轮 _sendWithRetry
      // 首行即抛 StateError，再无成功请求可清零，永久卡死。
      _client.resetAbort(sessionId: sessionId);
      // A1：同步摘全局 `''` 标记——无参 abort（全局取消/关窗）写入的 '' 此前
      // 全库无人清（resetAllAbort 零调用），一次全局取消后 isAborted 对所有
      // 新会话永真：网络错被当用户中断、429/5xx 不再重试，重启前 maxRetries 失效。
      _client.resetGlobalAbort();
      // D1-S2：全局取消闩锁按新一轮语义在 run 入口复位——此前 _cancelRequested
      // 仅在 finally 的 _runningSessions.isEmpty 分支复位：并行 A/B 在途时
      // （分支只摘本会话态）或空闲期一次全局取消后无 finally 兜底，闩锁常驻
      // true，isRunSessionCancelled 对新会话 C 恒真、新轮首步即"用户中断"。
      // 与上方 resetGlobalAbort 同口径：新轮入口清全局取消残留；已广播的
      // 客户端 abort 已中断在途流，在途旧轮不再依赖本闩锁续命。
      _cancelRequested = false;
      // D1-S2：Gate 侧全局闩锁同步释放——Gate._cancelRequested 原仅
      // beginRun(sessionId:'') 能清，而生产入口恒 per-session 开轮，全局
      // 取消（关窗/无参停止）后常驻，新会话审批/工具经 isSessionCancelled
      // 全拒。per-session 取消态（_cancelledSessions）不受影响，并行在途
      // 会话的取消语义由各会话轮起/轮末自行摘除，不依赖全局闩锁。
      _gate.releaseGlobalCancel();
      // 本轮锁定的会话：全程按 sessionId 读写，运行中切换 active 也不错位。
      // UI 可丢，但此字段是“对话逻辑不能丢”的锚点。
      _chats.lockSession(runSessionId);
      // A1-1：入口钉会话 mode——已分桶（composer 预设/模型 switch_mode）保留，
      // 否则采纳当前全局默认；此后并行会话 setMode 不影响本会话只读闸。
      _modeBySession[runSessionId] ??= mode;
      // T-ROUND-CFG：本轮模式快照——执行路径读 turnModeOf（快照优先），
      // 用户在对话流执行中切模式只改会话桶，留给排队下一轮；排队轮按其
      // 条目自带的模式快照起跑（见轮末 drain）。一轮自己记自己的模式。
      _turnModeBySession[runSessionId] = modeOfSession(runSessionId);
      // #71 会话钉权限：开轮首次钉入审批档快照，后续改全局档不翻本会话。
      // 先同步 runner 字段到 registry：pin 直接读 registry 九档，若此处
      // 不同步，本轮钉进去的是**上一次同步时**的旧档（例如调用方刚把
      // approveCreateInside 改成 ask，pin 仍按 auto 放行整轮）。
      _syncRegistryPolicy();
      _registry.pinApprovalPolicy(runSessionId);
      _gate.beginRun(workspaceRoot: rootPath, sessionId: runSessionId);
      // 手机端 WS status：running（回合起）。
      // A25：监听器回调防御——本段在 try/finally 建立之前，UI 监听器缺陷或
      // dispose 后回调抛错即从 run() 逃逸，会话登记（_runningSessions/_running）
      // 永不回收，后续 run 全部入队饿死。吞掉监听器异常，轮次照常进入 try。
      _emitTurnStatusSafe(runSessionId, 'running');
      try {
        notifyListeners();
      } catch (_) {}
    } catch (_) {
      // 第6轮-A1：注册窗口兜底回收——tryAcquireSession 到 beginRun/
      // notifyListeners 之间任何同步抛错此前都会从 run() 逃逸：
      // _runningSessions 永不摘除、共享层 tryAcquireSession 声明永不
      // release，该会话此后永久被“正在运行”拒绝（饿死）。此处按逆序
      // 回收 Gate/会话锁/在途登记/共享层声明后原样抛出（run 未进入
      // 主 try，无 UI 态可清；失败语义由调用方观察）。
      try {
        _gate.endRun(sessionId: sessionId);
      } catch (_) {}
      try {
        _chats.unlockSession(sessionId);
      } catch (_) {}
      _runningSessions.remove(sessionId);
      _retryingSessions.remove(sessionId);
      _turnModeBySession.remove(sessionId);
      _running = _runningSessions.isNotEmpty;
      try {
        _chats.releaseSession(sessionId);
      } catch (_) {}
      rethrow;
    }

    // 排队追问轮次循环：单轮正常完成后轮末检查本会话队列，非空则 drain
    // （单轮最多合并 5 条）拼接为新的用户消息继续下一轮；队列空即正常退出。
    // 此前运行中 queueMessage 入队的追问无人消费、被永久吞掉。
    // 取消/异常/预算熔断轮不消费（队列保留待后续 run 轮末继续），
    // 连跑满 10 轮强制退出防无限。
    // B11：长任务防系统休眠（zed #53130 口径，macOS）——Agent 运行期间
    // 启动 caffeinate -dimsu，全部运行结束/异常退出即在下方 finally 终止。
    // Win/Linux 需平台通道（SetThreadExecutionState/systemd-inhibit），
    // 后续评估。
    _startCaffeinate();
    try {
      // H5 会话费用上限（终态拒绝）：请求发出前拦截——越线即不进任何模型
      // 调用与子代理（含 /review），落盘终态 stopReason，不进重试。
      final preBreach = await _sessionCostBreachNotice(
        runSessionId,
        provider: effectiveProvider,
        model: effectiveModel,
      );
      if (preBreach != null) {
        await _rejectTurnForQuota(runSessionId, preBreach);
        _emitTurnStatusSafe(runSessionId, 'failed', reason: '会话费用超限');
        unawaited(
          _turnNotifier.notifyTurnFinished(
            sessionId: runSessionId,
            title: _chats.sessionById(runSessionId)?.title ?? '',
            ok: false,
            reason: '会话费用超限',
          ),
        );
        return;
      }
      // G1-R2：/review 内置硬路由——内置命令不走 skill 发现（SkillManager
      // 路由只认 /skill-name，见 parseSkillRoute），也不进主循环模型工具流：
      // 直接派生只读子 Agent 审查当前轮 diff，发现清单以普通助手气泡回显。
      // 在途登记已完成（上方 _runningSessions/beginRun/lockSession），本分支
      // return 后 finally 统一收尾；取消经既有 requestCancel 广播（子 Agent
      // 按 ownerSessionId 精确取消），审查零写路径、不新增审批分支。
      if (userText.trim() == '/review') {
        // G1-R2：/review 内置硬路由——内置命令不走 skill 发现（SkillManager
        // 路由只认 /skill-name，见 parseSkillRoute），也不进主循环模型工具流：
        // 直接派生只读子 Agent 审查当前轮 diff，发现清单以普通助手气泡回显。
        // 在途登记已完成（上方 _runningSessions/beginRun/lockSession），本分支
        // return 后 finally 统一收尾；取消经既有 requestCancel 广播（子 Agent
        // 按 ownerSessionId 精确取消），审查零写路径、不新增审批分支。
        // A1-4：执行体抽为 _runReviewHardRoute（轮末 drain 排队 /review 共用）。
        await _runReviewHardRoute(
          runSessionId: runSessionId,
          effectiveProvider: effectiveProvider,
          effectiveModel: effectiveModel,
          rootPath: rootPath,
        );
        _emitTurnStatusSafe(runSessionId, 'finished');
        // A3：入口直发 /review 同样发桌面完成通知——其余终态路径
        //（正常收尾/兜底 catch/费用拒绝）均发，仅此分支漏发，行为不一致。
        unawaited(
          _turnNotifier.notifyTurnFinished(
            sessionId: runSessionId,
            title: _chats.sessionById(runSessionId)?.title ?? '',
            ok: true,
          ),
        );
        return;
      }
      var turnUserText = userText;
      // SYS-NUDGE：本轮的 prompt 是否来自 Runner 自己注入的排队续跑
      //（写后自动校验回注等）。首轮恒 false（用户原文）；轮末 drain 按
      // 批次来源置位，供完成证据闸门区分“用户要求”与“系统续跑”。
      var turnSystemPrompt = false;
      var turnImages = imageDataUrls;
      var turnImageRefs = imageRefsForStorage;
      var drainedTurns = 0;
      // G2-A：规划绑定 run 入口解析一次（按会话分桶），轮次循环只读本地。
      final planBinding = _planBindingBySession[runSessionId];
      // T-ROUND-CFG：排队轮自带配置生效——入队时快照的模型/模式只作用于
      // 该条排队轮本身（本轮 run 入口的 provider/model 只属于首轮）。
      // 先按键切换本会话在途轮的模式快照与主绑定基准，再由循环顶部按
      // 新基准重新计算 plan/worker 路由。
      final profileBinding = activeProfileId == null
          ? null
          : agentProfileBindings[activeProfileId];
      void applyQueuedTurnConfig(QueuedTurnConfig cfg) {
        if (cfg.mode != null) {
          // 只钉本轮快照，不改会话桶——composer 上永远是用户最新选择
          // （那份选择属于更后面的队列/下一次发送）。
          _turnModeBySession[runSessionId] = cfg.mode!;
        }
        if (!cfg.hasModel) return;
        effectiveProvider = cfg.provider!;
        effectiveModel = cfg.model!;
        // 排队条目选的供应商可能来自更新的设置快照：补进本轮可用集合，
        // 子 Agent 派生/压缩摘要按 id 解析时不落回旧集合；风险评分器的
        // 轮绑定快照同步换成排队轮的绑定（审批门回调读它）。
        final activeProviders = _activeProvidersBySession[runSessionId];
        if (activeProviders != null &&
            !activeProviders.any((p) => p.id == cfg.provider!.id)) {
          _activeProvidersBySession[runSessionId] = [
            ...activeProviders,
            cfg.provider!,
          ];
        }
        _turnBindingBySession[runSessionId] = (
          provider: cfg.provider!,
          model: cfg.model!,
        );
        // profile 绑定存在时以绑定为准（绑定可指定 editor/plan/worker 跳的
        // 模型），但主绑定基准换成排队条目的选择，fallback 链随之重解析，
        // 与 run 入口同一套 resolveBinding（容错口径一致）。
        if (profileBinding == null) return;
        final resolved = AgentProfiles.resolveBinding(
          profileBinding,
          cfg.provider!,
          cfg.model!,
          providers: providers,
        );
        final editorPid = (profileBinding.editorProviderId ?? '').trim();
        final editorMid = (profileBinding.editorModelId ?? '').trim();
        if (editorPid.isEmpty && editorMid.isEmpty) {
          effectiveProvider = resolved.provider;
          effectiveModel = resolved.model;
        }
        fallbackProvider = resolved.fallbackProvider;
        fallbackModel = resolved.fallbackModel;
        fallbackChain = resolved.fallbackChain;
      }

      // 手机端 WS status：失败原因随终态下发（finish/failed 二选一）。
      var turnFailReason = '';
      while (true) {
        // G2-A：Plan 模式主链请求路由到规划模型绑定（未配置沿用会话模型）；
        // Agent/Chat 模式主链保持会话模型不变（双模型只影响 Plan/Review）。
        // A1-1：按会话桶读 mode，并行会话 setMode/switch_mode 不再互串。
        final planBindingActive = turnModeOf(runSessionId) == AgentMode.plan;
        // F5 Lead/Worker：路由本轮主链模型。未配置 worker 或关键动作
        // （Plan 模式）恒 lead；连续 K 轮普通执行步才降级 worker。
        final leadWorkerRole = _leadWorkerRouterOf(runSessionId).route(
          workerConfigured: workerBindingProvider != null,
          criticalAction: planBindingActive,
        );
        final useWorkerModel =
            leadWorkerRole == AgentModelRole.worker &&
            workerBindingProvider != null &&
            workerBindingModel != null;
        final turnProvider = planBindingActive
            ? (planBinding?.provider ?? effectiveProvider)
            : (useWorkerModel ? workerBindingProvider : effectiveProvider);
        final turnModel = planBindingActive
            ? (planBinding?.model ?? effectiveModel)
            : (useWorkerModel ? workerBindingModel : effectiveModel);
        // F5：压缩快照——轮后对比判定本轮是否发生压缩（关键动作回切 lead）。
        final preTurnCompactionSummary =
            _lastCompactionSummaryBySession[runSessionId];
        final turnStopReason = await _runAgentTurn(
          runSessionId: runSessionId,
          userText: turnUserText,
          effectiveProvider: turnProvider,
          effectiveModel: turnModel,
          fallbackProvider: fallbackProvider,
          fallbackModel: fallbackModel,
          // B4：有序回退链透传（链空=旧行为）。
          fallbackChain: fallbackChain,
          rootPath: rootPath,
          maxSteps: maxSteps,
          imageDataUrls: turnImages,
          imageRefsForStorage: turnImageRefs,
          resumeCheckpoint: resumeCheckpoint,
          retryTurn: retryTurn,
          systemInjectedPrompt: turnSystemPrompt,
        );
        // B5：post-edit 门禁移到每轮 AgentTurn 返回后的轮末点——此前在
        // while(true) 外只跑一次且只看末轮 assistant 消息的 files：排队
        // 续轮（drain）时中间轮写盘的口观察全部丢失，末轮没写盘则整轮
        // 分对话都看不到检查结果。轮末调用后，_lastAssistantTouchedFiles
        // 取到的正是本轮落盘的那条 assistant 消息；围栏化观察由下一轮
        // _loadTurnInputs 经 _takePendingPostEditNotice 消费（排队续轮
        // 的 prompt 组装即可取用），末轮残留的观察留给下次 run 同一口径。
        await _runPostEditGate(runSessionId, rootPath ?? '');
        // H5：本轮费用入会话累计桶（按当轮模型定价折算，含子代理用量）；
        // 先于排队续轮判定，轮间上限复检读到含本轮的最新累计。
        await _accumulateSessionCost(
          runSessionId,
          provider: turnProvider,
          model: turnModel,
        );
        // H7 卡死检测（OpenHands Stuck Detector）——检测不硬停，只置下一轮
        // 轮首一次性换策略提示（_loadTurnInputs 注入即清）：
        // - 连续 3 次同工具+近同参数失败（失败熔断）与同指纹连续重复
        //   （循环检测熔断）：按本轮 stopReason 识别，putIfAbsent 保证一次
        //   检测只提示一次；
        // - 5 步内同对事件交替：上一轮守卫 stuckTripped 闩锁（record 逐步
        //   喂指纹判定），本轮守卫在下一轮 _runAgentTurn 内才重建，此处读到的
        //   即上一轮的判定结果。
        if (turnStopReason == '连续失败熔断' ||
            turnStopReason == '循环检测熔断' ||
            (_loopGuardsBySession[runSessionId]?.stuckTripped ?? false)) {
          _pendingStuckNotices.putIfAbsent(
            runSessionId,
            () => AgentRunner.stuckChangeStrategyNotice,
          );
        }
        // F5：记录本轮摘要驱动下轮路由（普通执行步累计、失败/卡壳计数、
        // Plan/压缩等关键动作回切）。
        _leadWorkerRouterOf(runSessionId).recordTurn(
          LeadWorkerTurnSummary(
            ordinary: turnStopReason == '完成',
            failed:
                turnStopReason == null ||
                turnStopReason == '连续失败熔断' ||
                turnStopReason == '循环检测熔断',
            critical:
                planBindingActive ||
                (_lastCompactionSummaryBySession[runSessionId] != null &&
                    _lastCompactionSummaryBySession[runSessionId] !=
                        preTurnCompactionSummary),
          ),
        );
        if (turnStopReason == null) {
          // _runAgentTurn 异常/中断收尾返回 null：区分取消与请求失败。
          // A13：会话已被删除（session null 收尾/轮中删除）时静默——
          // 此前一概定性"请求失败"广播 failed，会话都没了还弹失败通知。
          if (isRunSessionCancelled(runSessionId)) {
            turnFailReason = '用户中断';
            break;
          } else if (_chats.sessionById(runSessionId) == null) {
            break;
          }
          turnFailReason = '请求失败';
          // T-RETRY：（Codex / Trae 口径）失败不自动续轮——此前失败后把
          // "继续完成任务清单…"当一条新的 user 消息续进去再跑，于是失败一次就
          // 多一条用户消息、还容易在限流/余额耗尽时连环撞 429，看着像"重试
          // 变成开新对话"。现在失败即收尾：原轮次的 user 提问与失败气泡原位
          // 保留，失败气泡上的「重试」原位重跑同一条请求（同一会话 id、同一
          // 历史前缀，不追加消息、不新建会话）。清单续轮只走下方
          // "清单未完成"分支（那是成功的轮子，语义不同）。
          break;
        }
        if (isRunSessionCancelled(runSessionId)) break;
        if (turnStopReason == '清单未完成') {
          // T-TODO-INLOOP：续做已改在同一轮内完成（见 _runAgentTurn 的
          // 完成度守卫）。走到这里说明同轮续做次数用尽：本轮就此收尾、
          // 清单原样留待下次继续，**不再伪造一条 user 消息开新一轮**。
          // 此前那样做会把用户的一批问题在对话里拆成 N 轮（每次续做都
          // 多一条用户气泡），也是「重试/继续变成开新对话」的同源问题。
          turnFailReason = '清单未完成';
          break;
        } else if (turnStopReason != '完成') {
          break;
        }
        // A2-R2：轮次上限判定移到 drain 之前——此前先 drain（队列已删
        // 最多 5 条）再判 break，达上限时 merged 被直接丢弃：5 条排队消息
        // 被吞、图片桶滞留错绑（后续无关消息轮次会把旧排队图片当自己的
        // 续传消费）。先判上限再 drain：达上限时队列与图片桶原样保留，
        // 待下次 run 轮末按配对语义继续消费。
        if (drainedTurns >= AgentRunner.maxQueuedFollowUpTurnsForTest) break;
        // H5 会话费用上限轮间复检：仅当确有排队续轮待消费时才拦截
        // （无排队不打扰已完成轮；在 drain 之前判定，队列原样保留，
        // 调高上限后重发即可续跑）。无排队时的越线由下次 run() 的
        // 轮首拦截承接。
        final hasQueuedFollowUp =
            (_pendingQueuesBySession[runSessionId] ?? const <String>[])
                .isNotEmpty;
        if (hasQueuedFollowUp) {
          final quotaBreach = await _sessionCostBreachNotice(
            runSessionId,
            provider: turnProvider,
            model: turnModel,
          );
          if (quotaBreach != null) {
            await _rejectTurnForQuota(runSessionId, quotaBreach);
            turnFailReason = '会话费用超限';
            break;
          }
        }
        // A12-补：队首为硬命令时单条消费（不与后续条目合并批）——drain
        // 一次合并 ≤5 条使纯硬命令批（'/compact\n\n/compact'）与混合批
        // 整体不匹配硬路由，被当普通文本直送模型白烧调用。逐条取保持
        // 图片标记配对完整（带图文本条目不被拆散）。
        final q0 = _pendingQueuesBySession[runSessionId] ?? const <String>[];
        final headIsHard =
            q0.isNotEmpty &&
            (q0.first.trim() == '/compact' ||
                q0.first.trim() == '/review' ||
                q0.first.trim() == '/context');
        final merged = _drainQueuedFollowUps(
          runSessionId,
          singleEntry: headIsHard,
        );
        if (merged == null) {
          // A1-3：轮末 drain 返 null（队列空，无排队消息可绑）即清空本会话
          // 图片余量桶——此前中途转向 >4 张时回填的第 5 张起此后再无消费点
          // （MB 级 base64 滞留至删会话）。有排队消息时不走此分支：桶按
          // 配对语义留给下一条排队消息（A2-R2/A13 轮末取图口径不变）。
          _pendingImagesBySession.remove(runSessionId);
          _pendingImageRefsBySession.remove(runSessionId);
          break;
        }
        drainedTurns++;
        // A1-4：排队硬路由——/compact、/review 运行中入队后此前当普通
        // 文本直送模型（功能失效且白烧一次调用）。轮末 drain 识别并走与
        // run 入口一致的硬路由；连续硬命令逐一消费，配对图片桶按队列是否
        // 取尽同步消费/保留；队列以硬命令收尾即结束轮次循环（不携带旧
        // 文本重入轮）。
        // T-ROUND-CFG：本批排队轮按条目快照的模型/模式起跑（先应用再走
        // 硬路由，/review 也按排队时选的模型审）。
        applyQueuedTurnConfig(merged.config);
        turnSystemPrompt = merged.systemInjected;
        String? pendingMerged = merged.text;
        while (pendingMerged != null &&
            (pendingMerged.trim() == '/compact' ||
                pendingMerged.trim() == '/review' ||
                pendingMerged.trim() == '/context')) {
          final isCompact = pendingMerged.trim() == '/compact';
          final isContext = pendingMerged.trim() == '/context';
          final queueNowEmpty =
              (_pendingQueuesBySession[runSessionId] ?? const <String>[])
                  .isEmpty;
          if (queueNowEmpty) {
            _pendingImagesBySession.remove(runSessionId);
            _pendingImageRefsBySession.remove(runSessionId);
          }
          if (isCompact) {
            final session = _chats.sessionById(runSessionId);
            if (session != null) {
              await _chats.compactManual(
                runSessionId,
                keepRecent: compactKeepRecent,
              );
            }
          } else if (isContext) {
            await _runContextHardRoute(runSessionId, turnModel);
          } else {
            await _runReviewHardRoute(
              runSessionId: runSessionId,
              effectiveProvider: turnProvider,
              effectiveModel: turnModel,
              rootPath: rootPath,
            );
          }
          if (drainedTurns >= AgentRunner.maxQueuedFollowUpTurnsForTest) {
            // A26：上限触发退出时 pendingMerged 仍是刚消费完的硬命令，
            // 直落 turnUserText 会被当普通用户消息直送模型白烧一次调用。
            // 置空走既有 null 退出路径，剩余队列保留待后续 run 轮末继续。
            pendingMerged = null;
            break;
          }
          // A12-补：后续同样按队首硬命令逐条取（与首次 drain 同口径）。
          final qNext =
              _pendingQueuesBySession[runSessionId] ?? const <String>[];
          final headHard =
              qNext.isNotEmpty &&
              (qNext.first.trim() == '/compact' ||
                  qNext.first.trim() == '/review' ||
                  qNext.first.trim() == '/context');
          final next = _drainQueuedFollowUps(
            runSessionId,
            singleEntry: headHard,
          );
          if (next == null) {
            pendingMerged = null;
            break;
          }
          drainedTurns++;
          // T-ROUND-CFG：后续批次同样按该批批首条目的配置起跑。
          applyQueuedTurnConfig(next.config);
          turnSystemPrompt = next.systemInjected;
          pendingMerged = next.text;
        }
        if (pendingMerged == null) break;
        turnUserText = pendingMerged;
        // A13：queueEmptied 守卫（与中途注入同口径）——图片桶
        // 按 append 有序与文本条目成对，只随被取走的文本条目一起移除：
        // 队列未取尽时残留条目的图片留在桶内，待其归属文本被取走的那一
        // drain 消费；此前整桶 remove 把第 6 条起的图片错绑进本批前 5 条。
        // 未取图时同步改写续传标记，防文本宣称"已随本轮图片续传"而实际未带图。
        // A1-8：run 入口已拦空会话（sessionById('')==null 即返回），
        // runSessionId 恒非空——删除不可达的 pendingQueue 兜底分支。
        final queueEmptied =
            (_pendingQueuesBySession[runSessionId] ?? const <String>[]).isEmpty;
        if (queueEmptied) {
          // R1-A5：排队图片随合并文本续轮，取后清空本会话暂存桶。
          turnImages = List.unmodifiable(
            _pendingImagesBySession.remove(runSessionId) ?? const [],
          );
          turnImageRefs = List.unmodifiable(
            _pendingImageRefsBySession.remove(runSessionId) ?? const [],
          );
        } else {
          turnImages = const [];
          turnImageRefs = const [];
          final pendingImgs = _pendingImagesBySession[runSessionId];
          if (pendingImgs != null && pendingImgs.isNotEmpty) {
            turnUserText = turnUserText.replaceAllMapped(
              RegExp(r'（排队追问附 \d+ 张图片[^）]*）'),
              (m) =>
                  '（排队追问附 ${pendingImgs.length} 张图片，'
                  '将在队列取尽后随该轮图片续传）',
            );
          }
        }
      }
      // B5：post-edit 门禁已移到轮次循环内每轮末尾（见上方轮末调用点），
      // 此处不再整轮只跑一次。
      // A13：会话已删时静默收尾——不发终态、不发桌面通知（失败定性已
      // 在上方区分，此处兜住"正常完成但会话没了"的路径）。
      if (_chats.sessionById(runSessionId) == null) {
        debugPrint('[agent] 会话已删除，静默收尾：$runSessionId');
      } else {
        // 手机端 WS status：终态（finished/failed，带原因）。
        _emitTurnStatusSafe(
          runSessionId,
          turnFailReason.isEmpty ? 'finished' : 'failed',
          reason: turnFailReason.isEmpty ? null : turnFailReason,
        );
        // B1：桌面完成通知——与 WS 终态同一漏斗，排队续轮的末态也经此。
        unawaited(
          _turnNotifier.notifyTurnFinished(
            sessionId: runSessionId,
            title: _chats.sessionById(runSessionId)?.title ?? '',
            ok: turnFailReason.isEmpty,
            reason: turnFailReason.isEmpty ? null : turnFailReason,
          ),
        );
      }
    } catch (e, st) {
      // A1-3：整轮兜底 catch——轮末 _persistAssistantMessage/catch 内
      // addMessageTo 等抛错此前穿透 run()，onTurnStatus 终态与桌面通知被
      // 跳过，UI/WS 永远停在 running（finally 只清态不发终态）。现统一
      // 广播 failed 终态；会话已删则静默（与正常收尾同口径）。
      try {
        AppLogger.instance.warn('agent', 'run 兜底异常：$e\n$st');
      } catch (_) {}
      if (_chats.sessionById(runSessionId) != null) {
        // A2：兜底 catch 内的状态回调同样经统一防御——此处再抛会直接
        // 穿透 run()（测试注入抛错监听器实测命中）。
        _emitTurnStatusSafe(runSessionId, 'failed', reason: '内部异常：$e');
        unawaited(
          _turnNotifier.notifyTurnFinished(
            sessionId: runSessionId,
            title: _chats.sessionById(runSessionId)?.title ?? '',
            ok: false,
            reason: '内部异常',
          ),
        );
      }
    } finally {
      // 收尾清理失败不得跳过 unlock：endSession/endSessionLedger 抛错
      // 会让会话锁永不释放，后续该会话 run 全部被"已在运行"拒绝饿死。
      // 包 try/catch 留痕后照常解锁。
      try {
        if (isRunSessionCancelled(runSessionId)) {
          await _registry.endSession(runSessionId);
        } else {
          // R-END-SESSION-NORMAL：正常收尾同样摘会话台账——此前只在取消
          // 路径清理，_readKnownAt/_toolStepBySession/_asksBySession 等
          // 按会话键滞留到会话删除或下次取消轮。只清台账不动后台任务：
          // 常驻终端本就设计为跨轮存活，随轮清理即失去"常驻"语义。
          _registry.endSessionLedger(runSessionId);
        }
      } catch (e, st) {
        try {
          AppLogger.instance.warn(
            'agent',
            'run 收尾清理会话台账失败（$runSessionId）：$e\n$st',
          );
        } catch (_) {}
      }
      try {
        _chats.unlockSession(runSessionId);
      } catch (e) {
        // 解锁失败不得中断后续清理链：_gate.endRun/_stopCaffeinate/
        // 全局闩锁复位都在后面，跳过即会话永久"在途"。
        try {
          AppLogger.instance.warn('agent', 'unlockSession 失败：$e');
        } catch (_) {}
      }
      // R5-01：按会话摘除在途；_running 退化为"是否有任一在途"，
      // 任一对话取消广播后其它在途对话也在 finally 收尾时清标记，
      // 避免全局 _cancelRequested 常 true 卡死后续新对话。
      _runningSessions.remove(runSessionId);
      _retryingSessions.remove(runSessionId);
      // T-ROUND-CFG：本轮模式快照随轮收尾摘除，下一轮重新快照。
      _turnModeBySession.remove(runSessionId);
      // P2-#4：共享层在途声明与实例内登记成对释放——finally 覆盖正常
      // 结束/异常/用户取消三条路径，声明不泄漏（泄漏会让两个入口都被
      // "另一入口执行中"误拒，会话饿死）。幂等释放，未持有时无操作。
      // 第N轮：同样包 try——releaseSession 内部 notify 监听器抛错时
      // 此前直接穿透 finally，_cancelledRunSessions.remove/_running 复位/
      // _gate.endRun/_stopCaffeinate 全部被跳过（在途态与全局闩锁泄漏）。
      try {
        _chats.releaseSession(runSessionId);
      } catch (e) {
        try {
          AppLogger.instance.warn('agent', 'releaseSession 失败：$e');
        } catch (_) {}
      }
      _cancelledRunSessions.remove(runSessionId);
      _running = _runningSessions.isNotEmpty;
      if (_runningSessions.isEmpty) {
        _cancelRequested = false;
        _streamContentBySession.clear();
        _streamReasoningBySession.clear();
        _streamPartsBySession.clear();
        _currentToolBySession.clear();
        // 进度行计时桶同清：跨轮残留会让下一轮首请求显示上一轮的总时长。
        _turnStartedAtBySession.clear();
        _phaseStartedAtBySession.clear();
        _streamRetryAttemptBySession.clear();
        // A5：最后会话收尾同步清节流时间戳桶，避免下一轮首 delta 被上轮时间戳节流。
        _lastStreamNotifyAt.clear();
        // A9：最后会话全局收尾补清两个残留桶——else 分支按会话清了
        // _turnCommandsBySession/_toolStepStartedAtBySession，本分支此前
        // 漏清：命令轨迹/工具步计时跨轮滞留，并发散成"上次会话的轨迹"。
        _turnCommandsBySession.clear();
        _toolStepStartedAtBySession.clear();
        // T1：活动计数桶同口径清空，防跨轮滞留。
        _toolActivityBySession.clear();
        _turnToolTraceBySession.clear();
        // 读取文件清单桶同口径清空，防跨轮滞留。
        _readFilesBySession.clear();
        _changedFilesBySession.clear();
        _searchQueriesBySession.clear();
        _rootPathBySession.clear();
        // A1：只结算本会话残留审批——双入口共享 Gate 时全局 endRun()
        // 会误拒他入口在途审批（complete(false) 当拒绝占位）。
        _gate.endRun(sessionId: runSessionId);
        // B11：全部运行结束即终止 caffeinate（异常退出同路径）。
        _stopCaffeinate();
        // R4-1：轮空后补跑排队 cron（fire-and-forget，不阻塞 finally）。
        if (_cronPending.isNotEmpty && !_drainingCron) {
          final st = _settings;
          final sched = _cronScheduler;
          if (st != null && sched != null) {
            _drainingCron = true;
            unawaited(() async {
              try {
                while (_cronPending.isNotEmpty && !_running) {
                  final next = _cronPending.removeAt(0);
                  // A4：入队时无上下文的 job 轮空时重解析（绑定查桶/唯一桶
                  // 取用），仍无则丢弃（可观测），不再取 lastOrNull 错跑。
                  final c = next.context ?? _resolveCronContext(next.job);
                  final s = _settings;
                  final sc = _cronScheduler;
                  if (s == null || sc == null) break;
                  if (c == null) {
                    AppLogger.instance.warn(
                      'agent',
                      '定时任务无可用会话上下文，丢弃：${next.job.id}',
                    );
                    continue;
                  }
                  await run(
                    sessionId: c.sessionId,
                    userText: next.job.prompt,
                    provider: c.provider,
                    model: c.model,
                    rootPath: c.rootPath,
                  );
                  await s.setString(
                    'agentCronJobs',
                    CronJob.encodeList(sc.jobs),
                  );
                }
              } catch (e) {
                // A10-R2：cron 排空补跑失败必须留痕——此前 catch(_){} 无声
                // 吞掉，排队任务丢拍/落盘失败无迹可查；_drainingCron 仍由
                // finally 复位（不因记录失败卡死后续排空）。
                try {
                  AppLogger.instance.warn('agent', 'cron 排空补跑失败：$e');
                } catch (_) {}
              } finally {
                _drainingCron = false;
              }
            }());
          }
        }
      } else {
        // 仍有在途对话：只摘除本会话流式态，审批队列由在途对话继续消费，
        // 不 endRun（否则在途对话的 await 悬挂被 complete 打断）。
        // R6-01：按会话结算本会话残留审批，他会话在途审批保留。
        _gate.endRun(sessionId: runSessionId);
        _streamContentBySession.remove(runSessionId);
        _streamReasoningBySession.remove(runSessionId);
        _streamPartsBySession.remove(runSessionId);
        // E60：节流时间戳同摘（会话级收尾）。
        _lastStreamNotifyAt.remove(runSessionId);
        _currentToolBySession.remove(runSessionId);
        _turnStartedAtBySession.remove(runSessionId);
        _phaseStartedAtBySession.remove(runSessionId);
        _streamRetryAttemptBySession.remove(runSessionId);
        _turnCommandsBySession.remove(runSessionId);
        // T1：按会话摘除活动计数桶（与命令轨迹同口径）。
        _toolActivityBySession.remove(runSessionId);
        _turnToolTraceBySession.remove(runSessionId);
        _readFilesBySession.remove(runSessionId);
        _changedFilesBySession.remove(runSessionId);
        _searchQueriesBySession.remove(runSessionId);
        _rootPathBySession.remove(runSessionId);
      }
      // A2：finally 里的 notifyListeners 同样不得逃逸收尾（run 签名已
      // 返回但监听器抛错仍会向调用方冒泡）。
      try {
        notifyListeners();
      } catch (_) {}
    }
  }

  /// 断点续跑入口（Cline task resume / OpenHands pause-and-resume 口径）：
  /// 会话存在、挂有"可继续"检查点且未在途时，以中断轮原文为上下文，
  /// 从首个未完成的工具调用重放后续跑。返回 false = 无会话 / 无检查点 /
  /// 会话在途（UI 据此禁用入口）；返回 true = 已发起（异步执行，结果经
  /// onTurnStatus/桌面通知漏斗，与普通 run 完全一致）。
  Future<bool> resumeSession({
    required String sessionId,
    required AiProviderConfig provider,
    required AiModelOption model,
    required String? rootPath,
    List<AiProviderConfig>? providers,
  }) async {
    final session = _chats.sessionById(sessionId);
    if (session == null) return false;
    final checkpoint = session.resumeCheckpoint;
    if (checkpoint == null || checkpoint.toolCalls.isEmpty) return false;
    // P2-#4：在途判据含共享层声明——另一入口在跑时本入口不得续跑
    // （否则两个入口对同会话并发回合）；run() 内亦有同口径拒绝兜底。
    if (_runningSessions.contains(sessionId) ||
        _chats.isSessionInFlight(sessionId)) {
      return false;
    }
    await run(
      sessionId: sessionId,
      userText: kResumeUserText,
      provider: provider,
      model: model,
      rootPath: rootPath,
      providers: providers,
      resumeCheckpoint: checkpoint,
    );
    return true;
  }

  /// 会话是否可断点续跑（UI「继续」入口启用判据）：挂有未收尾检查点且
  /// 当前未在途。
  bool canResumeSession(String sessionId) {
    // P2-#4：同 resumeSession——另一入口在途同样禁用续跑入口。
    if (_runningSessions.contains(sessionId) ||
        _chats.isSessionInFlight(sessionId)) {
      return false;
    }
    final session = _chats.sessionById(sessionId);
    final cp = session?.resumeCheckpoint;
    return cp != null && cp.toolCalls.isNotEmpty;
  }
}
