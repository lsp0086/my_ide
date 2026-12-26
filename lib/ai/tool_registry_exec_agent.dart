part of 'tool_registry.dart';

/// Agent 会话类工具执行（todo/问答/子Agent/poll）
extension ToolRegistryExecAgent on ToolRegistry {
  /// todo_write：Chat/Plan 不落盘。
  Future<AgentToolResult?> _execTodoWrite({
    required String toolName,
    required Map<String, dynamic> effectiveArgs,
    required String rootPath,
    required String sessionId,
    required AgentMode mode,
    required AgentTools tools,
  }) async {
    // Chat/Plan 不落盘：todo_write 写 .my_ide/todos.json，以往无模式门禁，
    // Chat 模式仍可落盘。Plan 下同样只读回显，不执行替换。
    if (mode == AgentMode.chat) {
      return AgentToolResult(ok: false, output: 'Chat 模式禁止写文件，请切换到 Agent');
    }
    if (mode == AgentMode.plan) {
      return AgentToolResult(
        ok: false,
        output: 'Plan 模式只做只读调研，不落盘。请先出方案，用户切到 Agent 后再执行。',
      );
    }
    // G8（Gemini CLI memory inbox 人工审查对照）：todo_write 写路径
    // 用户拍板：任务清单写入默认自动审核——不逐次弹审批（todo 只写
    // .my_ide/todos 会话侧车，无用户文件风险）。显式 deny 规则仍直接
    // 拒绝；显式 ask 规则保留审批入口（用户主动要求时才问）。
    // 不带 todos 参数为只读回显（读当前清单），不进审批。
    // （memory 侧无模型写工具 schema——memory.json 仅 UI 面板可写，
    // A6 围栏已在 buildMemoryStatusBlock 包 wrapUntrustedToolOutput。）
    final todoIsWrite = effectiveArgs['todos'] != null;
    // TASK-LIST：会话待办落盘路径（审批展示与 filePath 与实际写入口径一致）。
    final todoTargetFile = sessionId.isNotEmpty
        ? p.join(rootPath, '.my_ide', 'todos', todoSessionFileName(sessionId))
        : p.join(rootPath, '.my_ide', 'todos.json');
    var todoGatePassed = true;
    if (todoIsWrite) {
      final todoRule = _matchAutoApprovalRule(toolName, effectiveArgs);
      if (todoRule == ApprovalAction.deny ||
          approveCreateInside == ApprovalAction.deny) {
        return null;
      }
      if (todoRule == ApprovalAction.ask) {
        todoGatePassed = await _gate.shouldProceed(
          ApprovalAction.ask,
          PendingApproval(
            // kind='file'：与 write_file 同档——只读超时继续白名单不含
            // file（写类超时恒拒绝，fail-closed）。
            kind: 'file',
            title: '写入待办清单',
            detail:
                '${ToolRegistry._realpathForDisplay(todoTargetFile, rootPath)}\n'
                '${_shortJson(effectiveArgs)}',
            filePath: todoTargetFile,
          ),
          sessionId: sessionId,
        );
      }
      if ((todoRule == ApprovalAction.ask && !todoGatePassed) ||
          _gate.isSessionCancelled(sessionId)) {
        // 与 write_file 同口径：超时/背压可区分占位，拒绝回 null（用户拒绝语义）。
        if (_gate.takeApprovalTimeout(sessionId)) {
          return AgentToolResult(ok: false, output: '审批超时未决，已跳过：待办清单写入（未落盘）');
        }
        if (_gate.takeBackpressured(sessionId)) {
          return AgentToolResult(
            ok: false,
            output: '审批队列已满，本次未送审：待办清单写入\n请先处理在途审批后重试。',
          );
        }
        return null;
      }
    }
    final stTodo = statusBegin('正在执行 $toolName', sessionId: sessionId);
    try {
      return await tools.execute(toolName, effectiveArgs, sessionId: sessionId);
    } finally {
      statusEnd(stTodo, sessionId: sessionId);
    }
  }

  /// poll_task：异步子 Agent 结果取回。
  Future<AgentToolResult?> _execPollTask({
    required String toolName,
    required Map<String, dynamic> effectiveArgs,
    // D2：续跑快照挂在 <root>/.my_ide/subagent_resume 下，需工作区根。
    required String rootPath,
    required String sessionId,
    required AgentMode mode,
    required AgentTools tools,
  }) async {
    // T36：异步子 Agent 结果取回——id 命中异步派生池时走 Runner 侧
    // （bgTasks 里没有该 id，旧路径会报"后台任务不存在"）。
    final asyncPick = await _pickAsyncSubagent(
      effectiveArgs,
      sessionId,
      rootPath,
    );
    if (asyncPick != null) return asyncPick;
    // Chat/Plan 门禁补齐：此前无 mode 门禁，直调可在 Chat 下 poll 上轮后台任务。
    if (mode == AgentMode.chat) {
      return AgentToolResult(ok: false, output: 'Chat 模式禁止后台任务操作，请切换到 Agent');
    }
    if (mode == AgentMode.plan) {
      return AgentToolResult(
        ok: false,
        output: 'Plan 模式只做只读调研，不操作后台任务。请先出方案，用户切到 Agent 后再执行。',
      );
    }
    final stPollTask = statusBegin('正在执行 $toolName', sessionId: sessionId);
    try {
      final result = await tools.pollTask(effectiveArgs, sessionId: sessionId);
      // 提级修复：后台/终端输出可能含 curl 外部数据，此前不标 untrusted，
      // 同轮 poll→write 不提级。输出恒标不可信，与 fetch_url 对齐。
      _markUntrusted(
        AgentToolResult(ok: true, output: '', untrusted: true),
        sessionId: sessionId,
      );
      if (result.ok) {
        return AgentToolResult(
          ok: result.ok,
          output: result.output,
          touchedFiles: result.touchedFiles,
          preview: result.preview,
          untrusted: true,
          source: 'poll_task:$sessionId',
          promptTokens: result.promptTokens,
          completionTokens: result.completionTokens,
        );
      }
      // B15：失败分支同样包裹——后台任务失败输出（shell 报错/进程注入文本）
      // 此前裸返回不进 UNTRUSTED 围栏，同轮 poll→write 不提级风险与成功
      // 分支同源（_markUntrusted 已统一标脏，这里补输出围栏口径一致）。
      return AgentToolResult(
        ok: result.ok,
        output: wrapUntrustedToolOutput(
          source: 'poll_task:$sessionId',
          body: result.output,
        ),
        touchedFiles: result.touchedFiles,
        preview: result.preview,
        untrusted: true,
        source: 'poll_task:$sessionId',
        promptTokens: result.promptTokens,
        completionTokens: result.completionTokens,
      );
    } finally {
      statusEnd(stPollTask, sessionId: sessionId);
    }
  }

  /// ask_question：向用户提问（同义去重+轮内上限）。
  Future<AgentToolResult?> _execAskQuestion({
    required Map<String, dynamic> effectiveArgs,
    required String rootPath,
    required String sessionId,
  }) async {
    // R3-01：同义去重前先计轮内上限：不同问题幻觉循环此前可无限弹窗。
    // 上限 5/轮：正常澄清 1-2 次足够，超限直接拒绝不打扰用户。
    // R6-02：按 sessionId 分账判定。
    _bumpTurnCount(sessionId, _asksBySession, () {
      _asksThisTurn++;
    });
    if (_overTurnLimit(sessionId, _asksBySession, _asksThisTurn, 5)) {
      return AgentToolResult(
        ok: false,
        output: '本轮 ask_question 提问超过上限，已拒绝（请基于已有信息继续）',
      );
    }
    final question = '${effectiveArgs['question'] ?? ''}';
    final options = ((effectiveArgs['options'] as List?) ?? [])
        .map((e) => '$e')
        .toList();
    // 同义去重：同问题+同选项+同会话 60s 内重复问，直接回上次答案不再弹窗。
    // 签名带 rootPath/sessionId：此前跨项目/跨会话同问题误复用。
    // R6-02：按会话分桶查（空 sessionId 走旧单份兼容）。
    final askSig =
        '$rootPath\x02$sessionId\x00$question\x00${options.join('\x01')}';
    final bucket = sessionId.isEmpty
        ? (sig: _lastAskSignature, answer: _lastAskAnswer, at: _lastAskAt)
        : _askDedupBySession[sessionId];
    final lastAt = sessionId.isEmpty ? _lastAskAt : bucket?.at;
    final lastSig = sessionId.isEmpty ? _lastAskSignature : bucket?.sig;
    final lastAnswer = sessionId.isEmpty ? _lastAskAnswer : bucket?.answer;
    if (askSig == lastSig &&
        lastAt != null &&
        DateTime.now().difference(lastAt) < const Duration(seconds: 60) &&
        lastAnswer != null) {
      return AgentToolResult(ok: true, output: '用户回答：$lastAnswer（同义去重复用）');
    }
    final answer = await _gate.askUser(
      AgentQuestion(
        question: question.isEmpty ? '请补充信息' : question,
        options: options,
      ),
      sessionId: sessionId,
    );
    if (answer == null || _gate.isSessionCancelled(sessionId)) {
      // A1-4：提问超时与用户拒绝/取消区分——超时不中断整轮，回一条
      // 可继续的结果（此前同返 null，被上游按取消截断整轮）。
      if (answer == null &&
          !_gate.isSessionCancelled(sessionId) &&
          _gate.takeApprovalTimeout(sessionId)) {
        return AgentToolResult(
          ok: false,
          output:
              '提问超时（用户未在时限内回答），已跳过；'
              '请基于已有信息继续，或稍后用更具体的方式再问。',
        );
      }
      return null;
    }
    if (sessionId.isEmpty) {
      _lastAskSignature = askSig;
      _lastAskAnswer = answer;
      _lastAskAt = DateTime.now();
    } else {
      _askDedupBySession[sessionId] = (
        sig: askSig,
        answer: answer,
        at: DateTime.now(),
      );
    }
    return AgentToolResult(ok: true, output: '用户回答：$answer');
  }

  /// request_manual_command：接管命令提示——请用户在自己终端手动执行一条
  /// 命令，等回报后继续对话。复用 askUser 提问队列（同一 60s 去重/轮内
  /// 上限/超时口径），区别仅在 AgentQuestion.manualCommand 非空 → UI 渲染
  /// 接管卡（一行一对话：`$ command` + 已完成/执行失败/跳过三钮）。
  /// 场景：命令需要用户本机登录态/硬件/外网身份/GUI 授权，或被沙箱策略
  /// 拦截时让用户走替代路径（Claude Code 停下等用户决议 + Cline 拒绝后
  /// 回报给 agent 继续 + ngrok 交接用户本地执行的混合语义）。
  Future<AgentToolResult?> _execRequestManualCommand({
    required Map<String, dynamic> effectiveArgs,
    required String rootPath,
    required String sessionId,
  }) async {
    // 与 ask_question 共用轮内上限桶（_asksBySession/_asksThisTurn）：
    // 接管请求同为"停下等用户"交互，防止模型把它当免费重试通道刷屏。
    _bumpTurnCount(sessionId, _asksBySession, () {
      _asksThisTurn++;
    });
    if (_overTurnLimit(sessionId, _asksBySession, _asksThisTurn, 5)) {
      return AgentToolResult(
        ok: false,
        output: '本轮 request_manual_command 请求超过上限，已拒绝（请基于已有信息继续）',
      );
    }
    final command = '${effectiveArgs['command'] ?? ''}'.trim();
    final reason = ('${effectiveArgs['reason'] ?? ''}').trim();
    final expected = ('${effectiveArgs['expected'] ?? ''}').trim();
    if (command.isEmpty) {
      return AgentToolResult(ok: false, output: 'command 不能为空：请提供需要用户手动执行的命令');
    }
    final question = reason.isEmpty ? '请在你的终端手动执行以下命令' : reason;
    // 去重签名：同命令+同理由 60s 内复用上次结果（与 ask_question 同一
    // 签名族，避免跨工具同问句互相串味）；空 sessionId 兼容路径复用旧字段。
    final askSig = '$rootPath\x02$sessionId\x00MCMD\x01$command\x01$reason';
    final bucket = sessionId.isEmpty
        ? (sig: _lastAskSignature, answer: _lastAskAnswer, at: _lastAskAt)
        : _askDedupBySession[sessionId];
    final lastAt = sessionId.isEmpty ? _lastAskAt : bucket?.at;
    final lastSig = sessionId.isEmpty ? _lastAskSignature : bucket?.sig;
    final lastAnswer = sessionId.isEmpty ? _lastAskAnswer : bucket?.answer;
    if (askSig == lastSig &&
        lastAt != null &&
        DateTime.now().difference(lastAt) < const Duration(seconds: 60) &&
        lastAnswer != null) {
      return AgentToolResult(ok: true, output: '用户回报：$lastAnswer（同义去重复用）');
    }
    final answer = await _gate.askUser(
      AgentQuestion(
        question: question,
        options: const [],
        manualCommand: command,
        reason: reason.isEmpty ? null : reason,
        expected: expected.isEmpty ? null : expected,
      ),
      sessionId: sessionId,
    );
    if (answer == null || _gate.isSessionCancelled(sessionId)) {
      // 与 ask_question 同口径：超时不中断整轮（可继续文案），拒绝/取消
      // 返回 null 由上游按取消截断。
      if (answer == null &&
          !_gate.isSessionCancelled(sessionId) &&
          _gate.takeApprovalTimeout(sessionId)) {
        return AgentToolResult(
          ok: false,
          output:
              '等待用户手动执行命令超时，已跳过；'
              '请基于已有信息继续，或稍后用更具体的方式再请求。',
        );
      }
      return null;
    }
    if (sessionId.isEmpty) {
      _lastAskSignature = askSig;
      _lastAskAnswer = answer;
      _lastAskAt = DateTime.now();
    } else {
      _askDedupBySession[sessionId] = (
        sig: askSig,
        answer: answer,
        at: DateTime.now(),
      );
    }
    // 用户回报的三种动作：已完成/执行失败/跳过（UI 接管卡按钮文案）。
    return AgentToolResult(ok: true, output: '用户回报：$answer');
  }

  /// spawn_subagent：子 Agent 派生（同步/异步）。
  Future<AgentToolResult?> _execSpawnSubagent({
    required Map<String, dynamic> effectiveArgs,
    required String rootPath,
    required String sessionId,
    required AgentMode mode,
    required AiProviderConfig provider,
    required AiModelOption model,
    String? spawnId,
    required AgentTools tools,
  }) async {
    final task = '${effectiveArgs['task'] ?? ''}';
    final files = ((effectiveArgs['files'] as List?) ?? [])
        .map((e) => '$e')
        .toList();
    // B1-3/B1：模式归一提前到门禁前——写档恒审批与后续 runtime.run 都要用。
    // 归一口径与 SubagentRuntime.normalizeSubagentModeForTest 一致
    //（单测对该纯函数断言），此处内联避免 Registry→Runtime 循环依赖。
    final rawSubMode = '${effectiveArgs['mode'] ?? 'research'}'
        .trim()
        .toLowerCase();
    var subMode =
        rawSubMode == 'architect' ||
            task.trim().toLowerCase().startsWith('architect:')
        ? 'architect'
        : (rawSubMode == 'plan'
              ? 'plan'
              : (rawSubMode == 'write' ? 'write' : 'research'));
    // Plan 会话只读承诺：spawn_subagent 被 Runner 层只读闸放行（调研档
    // 派生），但 write 档子代理经守卫链真实落盘即绕过只读承诺。Plan 会话
    // 在审批弹窗前直接拒绝 write 档派生，明确错误文本给模型（agent 会话
    // 不受影响）。
    if (mode == AgentMode.plan && subMode == 'write') {
      return AgentToolResult(
        ok: false,
        output:
            '当前会话为 Plan（规划）模式：仅允许只读调研，已拒绝 write 档子 Agent 派生。'
            '请先切回 Agent（Act）模式再派生写档子 Agent，或改用 research 档完成只读调研。',
      );
    }
    // 委派不升级（DSH readonly < default < full 口径）：子 Agent 权限不得
    // 宽于父级。父级命令 / 区内写 / 删除被 deny 封死时，write 档子 Agent
    // 强制降为 research 只读，避免委派链向上提权；降档在审批摘要留痕。
    final parentLockedDown =
        approveCommand == ApprovalAction.deny ||
        approveCreateInside == ApprovalAction.deny ||
        approveDelete == ApprovalAction.deny;
    var downgradedReadOnly = false;
    if (parentLockedDown && subMode == 'write') {
      subMode = 'research';
      downgradedReadOnly = true;
    }
    // F5：引用既有调研记录——同会话 + 同任务（同 mode/同 files）已有成功
    // 完成的调研记录时直接返回其摘要引用，不重跑、不烧 token、不占名额；
    // 写档派生不参与引用（必须真实执行）。异步崩溃后留下的 running/失败
    // 记录不满足引用条件（status != ok）。
    if (subMode != 'write' && rootPath.trim().isNotEmpty) {
      try {
        final store = SubagentResearchStore.forRoot(rootPath);
        await store.loadSession(sessionId);
        final reusable = store.findReusable(
          sessionId: sessionId,
          task: task,
          files: files,
          mode: subMode,
        );
        if (reusable != null) {
          _markUntrusted(
            AgentToolResult(ok: true, output: '', untrusted: true),
            sessionId: sessionId,
          );
          return AgentToolResult(
            ok: true,
            untrusted: true,
            source: 'subagent-research:${reusable.spawnId}',
            output:
                '已引用既有子 Agent 调研记录（spawnId=${reusable.spawnId}，'
                '未重跑、未烧 token）：\n${reusable.summary}\n'
                '（如需最新数据，请修改任务描述或补充 files 后重新派生）',
          );
        }
      } catch (_) {
        // 留痕查询失败不影响派生：按无记录继续正常 spawn。
      }
    }
    // R4-04 task级门禁（OpenCode permission.task口径）：任务文本含危险
    // shell语义（删根/管道执行/外发）即强制走审批，不再直放进子Agent。
    // 子Agent只读但会烧token+占名额，恶意task不应无感通过。
    // B1：写档派生同样不直进——恒走委派级审批（下方 isWriteSpawn 分支）。
    if (CommandPolicy.judge(task, rootPath: rootPath) == CommandVerdict.deny) {
      // 经 shouldProceed 走 ask 队列：策略文件对二次审批域同样生效。
      final taskOk = await _gate.shouldProceed(
        ApprovalAction.ask,
        PendingApproval(
          kind: 'subagent-task',
          title: '子 Agent 任务含敏感操作',
          detail: '任务描述命中危险命令语义，仍要派生只读子 Agent 调研吗？\n$task',
        ),
        sessionId: sessionId,
      );
      if (!taskOk || _gate.isSessionCancelled(sessionId)) return null;
    }
    // E5-SWITCH：委派豁免开关关闭时，委派动作先走一次主循环审批
    // （子代理无交互通道，逐工具审批不可行，落为委派级审批）。
    // B1：写档派生恒走委派级审批——写权限下放属敏感操作，委派豁免
    // 开关不覆盖写档（写盘仍逐笔过八档审批，双闸）。
    final isWriteSpawn = subMode == 'write';
    if (isWriteSpawn || !subagentExemptApproval) {
      // 经 shouldProceed 走 ask 队列：策略文件对委派审批域同样生效。
      final okDelegate = await _gate.shouldProceed(
        ApprovalAction.ask,
        PendingApproval(
          kind: 'subagent-delegate',
          title: isWriteSpawn ? '派生写档子 Agent' : '派生子 Agent',
          detail: isWriteSpawn
              ? '即将派生写档子 Agent 执行写文件任务（每笔写盘仍走逐次审批）：\n$task'
              : '即将派生只读子 Agent 执行调研任务：\n$task'
                    '${downgradedReadOnly ? '\n委派不升级：父级命令/写/删除已被 deny 封死，write 档已强制降为只读，不得越权。' : ''}',
        ),
        sessionId: sessionId,
      );
      if (!okDelegate || _gate.isSessionCancelled(sessionId)) return null;
    }
    // R6-01：子任务清单透传（仅上下文声明，最多10条各120字，执行层再钳80）。
    final todos = ((effectiveArgs['todos'] as List?) ?? [])
        .map((e) => '$e'.trim())
        .where((e) => e.isNotEmpty)
        .take(10)
        .map((e) => e.length > 120 ? '${e.substring(0, 120)}…' : e)
        .toList();
    final runner = _runSubagent;
    if (runner == null) {
      return AgentToolResult(ok: false, output: '子 Agent 未挂载');
    }
    // A1 文件预检：敏感/区外直接失败，不烧子 Agent token。
    // 与子 Agent 内 read_file 门禁同口径，只做快速失败不弹窗。
    if (rootPath.trim().isNotEmpty) {
      final fs = WorkspaceFs(rootPath: rootPath);
      for (final f in files) {
        if (f.trim().isEmpty) continue;
        try {
          if (fs.zoneOf(f) != FsZone.inside) {
            return AgentToolResult(ok: false, output: '子 Agent 相关文件越界，已拒绝：$f');
          }
        } catch (_) {
          return AgentToolResult(ok: false, output: '子 Agent 相关文件越界，已拒绝：$f');
        }
      }
    }
    // R1-05：按会话取桶透传子Agent。
    // R8：子代理摘要带 untrusted 标记，计入本轮不可信输入统计。
    // R7-S1：mode 透传——此前仅参数校验，plan/research 同行为空转。
    // B1-3：architect→executor 双模型分层（Aider architect/editor 口径）——
    // mode='architect' 或 task 以 'architect:' 前缀触发：子 Agent 只做
    // 规划（只读工具快照 + "只产出分步执行方案，不要调用任何写工具"的
    // 系统提示约束，见 SubagentRuntime._runInner），执行期仍由主循环
    // 走现行审批落地；只读派生底线不变（architect 同样不落 diff）。
    // G-R2-9：role 命中角色模板 → 以模板提示+工具白名单派生；
    // 未命中 → 返回可用角色清单（不派生，不烧 token）。
    // 白名单与 skillAllowedFor 求交；写工具即便在模板里声明，子 Agent
    // 执行层仍拒绝（无写通道），写入只能由主循环走审批执行。
    final role = '${effectiveArgs['role'] ?? ''}'.trim();
    String? promptAppendix;
    var effectiveAllowedTools = skillAllowedFor(sessionId);
    var effectiveModelId = '${effectiveArgs['model'] ?? ''}'.trim();
    // E3：模板 permission deny 拒绝清单（spawn 时生效于子代理工具注册/
    // 门禁层——被拒写工具调用直接返回被拒结果，与审批 deny 同口径）。
    Set<String>? effectiveDeniedTools;
    if (role.isNotEmpty) {
      final templates = await AgentTemplateManager().discover(rootPath);
      final tpl = AgentTemplateManager.findByName(templates, role);
      if (tpl == null) {
        return AgentToolResult(
          ok: false,
          output:
              '未找到子 Agent 角色「$role」。可用角色：\n'
              '${AgentTemplateManager.formatAvailableRoles(templates)}',
        );
      }
      promptAppendix = tpl.promptAppendix;
      effectiveAllowedTools =
          AgentTemplateManager.intersectWithSkillAllowedForTest(
            tpl.allowedTools,
            skillAllowedFor(sessionId),
          );
      // 交集为空集（模板 tools 与 Skill 约束无交集）→ 派生也只会空转，
      // 直接拒绝并给出两边清单，不烧子 Agent token。
      if (effectiveAllowedTools != null && effectiveAllowedTools.isEmpty) {
        return AgentToolResult(
          ok: false,
          output:
              '角色「${tpl.name}」的 tools 白名单与当前 Skill 约束无交集，'
              '子 Agent 无可执行工具，已拒绝派生。'
              '请调整模板 tools 或放宽当前 Skill 约束。',
        );
      }
      // E3：模板 permission（如 write: deny）拒绝清单透传。
      effectiveDeniedTools = tpl.deniedTools;
      // 模型优先级：调用方显式 model > 模板默认 model > 当前模型。
      if (effectiveModelId.isEmpty && (tpl.model ?? '').isNotEmpty) {
        effectiveModelId = tpl.model!;
      }
    }
    final subResult = await runner(
      task: task,
      files: files,
      provider: provider,
      model: model,
      rootPath: rootPath,
      sessionId: sessionId,
      allowedTools: effectiveAllowedTools,
      todos: todos,
      mode: subMode,
      // R1-2：spawnId 透传——扇出超时按id精确取消。
      spawnId: spawnId,
      // E5-MODEL：子任务模型 id 透传，Runner 侧按已启用模型解析。
      modelId: effectiveModelId,
      // E3：模板 permission deny 拒绝清单透传（Runtime 侧注册/门禁双层生效）。
      deniedTools: effectiveDeniedTools,
      // G-R2-9：角色模板系统提示附加段透传。
      promptAppendix: promptAppendix,
      // T36：async=true 异步派生，立即返回 spawnId 不阻塞主流；
      // 结果进 Runner 异步池，poll_task 按 id 取回。
      async: effectiveArgs['async'] == true,
      // B1-2：继承父会话近期对话摘要（Runner 侧构建有界前导）。
      inheritContext: effectiveArgs['inherit_context'] == true,
    );
    _markUntrusted(subResult, sessionId: sessionId);
    return subResult;
  }

  /// B4：set_goal——Goal mode 长目标自驱循环入口。
  /// 只读编排档：本工具自身不落盘不执行命令，循环内每轮 Agent 回合与
  /// 验证命令经 GoalModeDriver（Runner 注入的 GoalModeHooks）走既有
  /// 审批链；轮间输出按读通道口径标 untrusted（防轮输出注入提权）。
  Future<AgentToolResult?> _execSetGoal({
    required Map<String, dynamic> effectiveArgs,
    required String sessionId,
    required AgentMode mode,
  }) async {
    // Chat 无工具执行语义；Plan 只读调研——自驱循环会连续驱动多轮执行，
    // 两档一律拒绝（与 todo_write 的 Chat/Plan 分支同口径）。
    if (mode == AgentMode.chat) {
      return AgentToolResult(
        ok: false,
        output: 'Chat 模式禁止 set_goal，请切换到 Agent',
      );
    }
    if (mode == AgentMode.plan) {
      return AgentToolResult(
        ok: false,
        output: 'Plan 模式只做只读调研，set_goal 自驱循环请切到 Agent 后使用。',
      );
    }
    final driver = _runGoalMode;
    if (driver == null) {
      // 未注入驱动回调（如子 Agent/无头环境）：与 switch_mode 未挂载同口径，
      // 占位返回不静默（模型可回退为普通逐轮推进）。
      return AgentToolResult(ok: false, output: 'set_goal 未启用（无 runner 回调）');
    }
    final spec = GoalSpec(
      goal: '${effectiveArgs['goal'] ?? ''}'.trim(),
      verifyCommand: '${effectiveArgs['verify_command'] ?? ''}'.trim(),
      // ToolArgs 已钳 1..50 / 1..1e8，此处兜底取整防直调绕过校验。
      maxRounds: (effectiveArgs['max_rounds'] as num?)?.toInt() ?? 5,
      tokenBudget: (effectiveArgs['token_budget'] as num?)?.toInt() ?? 200000,
    );
    final st = statusBegin('Goal mode 自驱循环运行中', sessionId: sessionId);
    final GoalReport report;
    try {
      report = await driver(spec, sessionId: sessionId);
    } finally {
      statusEnd(st, sessionId: sessionId);
    }
    final result = AgentToolResult(
      // 达成才算工具成功；熔断/取消按失败返回（模型据此向用户如实转述）。
      ok: report.reason == GoalStopReason.achieved,
      output: report.render(),
      untrusted: true,
      source: 'set_goal',
    );
    _markUntrusted(result, sessionId: sessionId);
    return result;
  }
}
