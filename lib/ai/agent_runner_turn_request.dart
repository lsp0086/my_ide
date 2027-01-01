part of 'agent_runner.dart';
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member

/// 请求构造域：探针载荷、上下文压缩决策与执行、真实请求消息组装。
/// 从 [_runAgentTurn] 抽出的三段（同属块搬移+显式参数，无共享可变状态）。
/// [_TurnEnv] 承载轮次稳定输入，避免长参数列表；参数名在方法顶部解构，
/// 使搬出的代码逐字保持不变。
extension AgentRunnerTurnRequest on AgentRunner {
  /// 请求前置 system 块（**唯一**组装入口）：顺序即注入顺序，空块自动省略。
  ///
  /// 探针（压缩估算）与真实请求都必须走这里——此前两处各写一遍块列表，
  /// 探针少了「自动加载的 Skill」一大块，压缩判定系统性偏晚，长会话中途
  /// 直接撞上下文上限；任何新增块只改这一处，两侧不可能再漂移。
  /// 探针侧只是不传 [rereadActiveBlock]/[codeFoldMapBlock]（压缩之后才生成）。
  List<Map<String, dynamic>> _headerSystemBlocks({
    required AgentMode mode,
    required String? rootPath,
    required String projectRules,
    String patchResidueNotice = '',
    String postEditNotice = '',
    String? routedSkill,
    String? routedSkillBody,
    String? compactionSummary,
    String? memoryBlock,
    String? todosFocusBlock,
    String? planSummaryBlock,
    String? hookContextBlock,
    String? rereadActiveBlock,
    String? codeFoldMapBlock,
  }) => [
    {
      'role': 'system',
      'content': _systemPrompt(
        mode,
        rootPath,
        projectRules,
        patchResidueNotice: patchResidueNotice,
        postEditNotice: postEditNotice,
      ),
    },
    if (routedSkillBody != null && routedSkillBody.isNotEmpty)
      {
        'role': 'system',
        'content': '【已自动加载 Skill：$routedSkill】\n$routedSkillBody',
      },
    if (compactionSummary != null && compactionSummary.isNotEmpty)
      {'role': 'system', 'content': '【历史摘要】\n$compactionSummary'},
    // B3-4：长期记忆块在待办块之前（规则>记忆>待办固定顺序）。
    if (memoryBlock != null && memoryBlock.isNotEmpty)
      {'role': 'system', 'content': memoryBlock},
    if (todosFocusBlock != null && todosFocusBlock.isNotEmpty)
      {'role': 'system', 'content': todosFocusBlock},
    // G2-R2：最近计划摘要（位于待办块之后）。
    if (planSummaryBlock != null && planSummaryBlock.isNotEmpty)
      {'role': 'system', 'content': planSummaryBlock},
    // H6：轮首生命周期 hook stdout 围栏块（与计划摘要同槽位，已围栏化）。
    if (hookContextBlock != null && hookContextBlock.isNotEmpty)
      {'role': 'system', 'content': hookContextBlock},
    // 压缩后的旁路补偿块：工作区重读块 → 代码折叠地图。
    if (rereadActiveBlock != null && rereadActiveBlock.isNotEmpty)
      {'role': 'system', 'content': rereadActiveBlock},
    if (codeFoldMapBlock != null && codeFoldMapBlock.isNotEmpty)
      {'role': 'system', 'content': codeFoldMapBlock},
  ];

  /// 测试用：直接取前置 system 块列表（验证探针与真实请求逐块同构）。
  @visibleForTesting
  List<Map<String, dynamic>> headerSystemBlocksForTest({
    required AgentMode mode,
    String? rootPath,
    String projectRules = '',
    String? routedSkill,
    String? routedSkillBody,
    String? compactionSummary,
    String? memoryBlock,
    String? todosFocusBlock,
    String? planSummaryBlock,
    String? hookContextBlock,
    String? rereadActiveBlock,
    String? codeFoldMapBlock,
  }) => _headerSystemBlocks(
    mode: mode,
    rootPath: rootPath,
    projectRules: projectRules,
    routedSkill: routedSkill,
    routedSkillBody: routedSkillBody,
    compactionSummary: compactionSummary,
    memoryBlock: memoryBlock,
    todosFocusBlock: todosFocusBlock,
    planSummaryBlock: planSummaryBlock,
    hookContextBlock: hookContextBlock,
    rereadActiveBlock: rereadActiveBlock,
    codeFoldMapBlock: codeFoldMapBlock,
  );

  /// 探针载荷：压缩窗口原文 + 图片展开体积补估 + 系统提示拼接。
  Future<
      ({
        int probeImageExtraTokens,
        List<Map<String, dynamic>> probe,
      })>
  _buildProbePayload(
    _TurnEnv env, {
    required ChatSession session,
    required int keep,
    required String? compactionSummary,
    required String? memoryBlock,
    required String? todosFocusBlock,
    required String? planSummaryBlock,
    // H6：轮首生命周期 hook stdout 围栏块（null/空=未注入）。
    String? hookContextBlock,
    // 自动路由命中的 Skill 与正文：真实请求里是紧随系统提示的那块 system
    // 消息，探针此前完全不计——Skill 正文动辄上万 token，探针不看它，
    // 压缩判定系统性偏晚，中途直接撞上下文上限 400（表现为莫名断掉）。
    String? routedSkill,
    String? routedSkillBody,
  }) async {
    final mode = env.mode;
    final rootPath = env.rootPath;
    final projectRules = env.projectRules;
    final patchResidueNotice = env.patchResidueNotice;
    final postEditNotice = env.postEditNotice;
      // 探针必须与压缩窗口对齐：用 compactKeepRecent 最近 N 条原文做探针，
      // 此前用 70% budget 切片做探针，而 compact 对全量做 sliceForCompaction，
      // untilMessageId 与 budget 窗口不对齐，中间段两头丢。
      // 探针口径按引用计小头（asset 引用只计路径），不再按 base64 全量估，
      // 否则迁移后探针永远高估、压缩过早触发。
      final probeMessages = session.messages.length <= keep
          ? session.messages
          : session.messages.sublist(session.messages.length - keep);
      // R-PROBEIMG：探针按“图片解析后 dataUrl 体积”补估——真实请求把
      // asset: 引用读盘转 base64（≈bytes×1.37+头），探针只按引用路径
      // 计小头，历史图片会话压缩系统性晚触发、靠溢出重试多烧一次 400。
      // 此处 stat 估展开长度（不读内容），单消息 ≤4 张与真实请求同口径。
      var probeImageExtraTokens = 0;
      try {
        final seenRefs = <String>{};
        for (final m in probeMessages) {
          if (m.role != 'user' || m.images.isEmpty) continue;
          for (final ref in m.images.take(4)) {
            if (!seenRefs.add(ref)) continue;
            final chars = await _chats.chatImageResolvedLength(ref);
            if (chars <= 0) continue;
            // ascii ≈ 4 字符/token + 每图结构开销 64 字符。
            probeImageExtraTokens += chars ~/ 4 + 16;
          }
        }
      } catch (_) {}
      final probe = <Map<String, dynamic>>[
        // 前置 system 块与真实请求走同一个组装入口（_headerSystemBlocks）：
        // 探针只少了"压缩之后才会生成"的重读块/折叠地图。
        ..._headerSystemBlocks(
          mode: mode,
          rootPath: rootPath,
          projectRules: projectRules,
          patchResidueNotice: patchResidueNotice,
          postEditNotice: postEditNotice,
          routedSkill: routedSkill,
          routedSkillBody: routedSkillBody,
          compactionSummary: compactionSummary,
          memoryBlock: memoryBlock,
          todosFocusBlock: todosFocusBlock,
          planSummaryBlock: planSummaryBlock,
          hookContextBlock: hookContextBlock,
        ),
        for (final m in probeMessages)
          if (m.role == 'user')
            {
              'role': 'user',
              'content': m.images.isNotEmpty
                  ? <Map<String, dynamic>>[
                      {'type': 'text', 'text': m.text},
                      for (final ref in m.images)
                        {
                          'type': 'image_url',
                          'image_url': {'url': ref},
                        },
                    ]
                  : m.text,
            }
          else if (m.role == 'assistant')
            {
              'role': 'assistant',
              'content': AgentRunnerCommandTrace.historyTextForPrompt(m),
            },
      ];
    // 压缩回填的旁路块（工作区重读块 + 代码折叠地图）在压缩**之后**才生成，
    // 探针阶段看不到；已有摘要的会话每轮真实请求都会多出这两块，探针却一
    // 直不算，导致频繁贴边触发溢出重试。按保守值预留（extraTokens 语义即
    // "探针看不见的额外开销"）。
    if (compactionSummary != null && compactionSummary.isNotEmpty) {
      probeImageExtraTokens += 2500;
    }
    return (
      probeImageExtraTokens: probeImageExtraTokens,
      probe: probe,
    );
  }

  /// 上下文压缩决策与执行：超阈值则压缩并回填摘要/历史/重读块。
  /// 返回回填后的五值（历史与摘要为可变局部，由调用方接收；E5 追加
  /// compactionHookBlock 供轮首 hook 槽位注入）。
  Future<
      ({
        String? compactionSummary,
        List<ChatMessage> historyForPrompt,
        String? rereadActiveBlock,
        String? codeFoldMapBlock,
        String? compactionHookBlock,
      })>
  _maybeCompactContext(
    _TurnEnv env, {
    required ContextCompactor compactor,
    required List<Map<String, dynamic>> probe,
    required ChatSession session,
    required int probeImageExtraTokens,
    required String? compactionSummary,
    required List<ChatMessage> historyForPrompt,
  }) async {
    final runSessionId = env.sessionId;
    final sessionId = env.sessionId;
    final mode = env.mode;
    final userText = env.userText;
    final effectiveModel = env.model;
    final effectiveProvider = env.provider;
    final rootPath = env.rootPath;
      // C2：压缩前记录最近触碰文件（来源：会话历史末条 assistant 的 files
      // 字段，即 _prevTurnTouchedFiles），压缩成功注入摘要后据此重读，
      // 恢复被摘要掉的工作区感知。
      final touchedBeforeCompact = _prevTurnTouchedFiles(runSessionId);
      String? rereadActiveBlock;
      String? codeFoldMapBlock;
      // E5：compaction hook stdout 围栏块（压缩完成后触发，随轮首 hook
      // 槽位注入；未配置/失败为 null）。
      String? compactionHookBlock;
      // A2：双入口并发闸（与 compactNow 同闸）——本会话已在压缩（手动
      // compactNow 等待 LLM 摘要期间用户发消息触发轮首入口）即跳过本次
      // 自动压缩，沿用旧摘要边界继续本轮；否则两次 saveCompaction 的
      // untilMessageId 互相覆盖致摘要边界错乱，且摘要模型调用双倍。
      // A2 冷却：失败后 60s 窗内跳过轮首自动压缩（沿用旧摘要继续本轮）。
      final compactCooling =
          _compactFailAtBySession[runSessionId] != null &&
          DateTime.now().difference(_compactFailAtBySession[runSessionId]!) <
              AgentRunner.compactFailCooldown;
      if (!compactCooling &&
          _compactingBySession[runSessionId] != true &&
          compactor.shouldCompact(
        messages: probe,
        model: effectiveModel,
        calibration: usageCalibrationOf(runSessionId),
        extraTokens: probeImageExtraTokens,
        tools: _toolSchemas(
          mode,
          promptQuery: userText,
          sessionId: runSessionId,
        ),
      )) {
        // D1-M4：压缩态写本会话桶——并行会话各自置位/复位，不再互覆盖。
        _compactingBySession[runSessionId] = true;
        notifyListeners();
        try {
          final result = await compactor.compact(
            history: List<ChatMessage>.from(session.messages),
            provider: effectiveProvider,
            model: effectiveModel,
            previousSummary: compactionSummary,
            previousUntilMessageId: session.compactionUntilMessageId,
            // R1-2：摘要请求带本会话 id，abort 按会话感知，成功不误清并行会话标记。
            sessionId: runSessionId,
          );
          // 压缩等待期间用户点了取消：摘要作废，外层按中断收尾。
          // A10：改抛哨兵异常类型（定性不再依赖文本匹配）。
          if (isRunSessionCancelled(runSessionId)) {
            throw const RequestAbortedException('用户已中断');
          }
          // F2：压缩反涨终止——不改动会话压缩状态（旧摘要/边界/历史原样），
          // 留一条可观测告警说明原因，避免"压缩不生效"无从排查。
          if (result.reductionFailed) {
            _compactFailAtBySession[runSessionId] = DateTime.now();
            try {
              AppLogger.instance.warn(
                'compact',
                result.reductionError ?? '压缩后 token 未下降，已终止',
              );
            } catch (_) {}
          } else if (result.summary.isEmpty || result.droppedCount == 0) {
            // A1：no-op 分支（空摘要或 0 条压缩）也写冷却，防止每轮重复 condense。
            _compactFailAtBySession[runSessionId] = DateTime.now();
          }
          if (result.summary.isNotEmpty && !result.reductionFailed) {
            // G2-2（对齐 Cline Focus Chain）：摘要末尾附加当前待办状态，
            // 压缩后模型仍知道任务清单进度；读盘失败静默跳过不阻断压缩。
            var finalSummary = result.summary;
            try {
              final todosBlock = await buildTodosStatusBlock(rootPath, sessionId: sessionId);
              if (todosBlock != null && todosBlock.isNotEmpty) {
                finalSummary = '$finalSummary\n\n$todosBlock';
              }
            } catch (_) {}
            compactionSummary = finalSummary;
            historyForPrompt = result.keptMessages;
            // D1-M4：摘要数字同时写本会话桶与全局镜像——分桶真值供
            // 按会话 UI 读取，镜像保留"最近一次压缩"的旧全局口径。
            _lastCompactionSummaryBySession[runSessionId] = finalSummary;
            _lastTokensBeforeBySession[runSessionId] = result.tokensBefore;
            _lastTokensAfterBySession[runSessionId] = result.tokensAfter;
            _compactFailAtBySession.remove(runSessionId);
            _lastCompactionSummary = finalSummary;
            _lastTokensBefore = result.tokensBefore;
            _lastTokensAfter = result.tokensAfter;
            // E2：压缩事件落账（与手动入口 compactNow 同口径）+ 输出预留
            // 校验只告警不阻断——压缩后上下文 + 预留 > 窗口时后续响应仍
            // 可能因过长失败，留痕供排查（历史已压不动，强退会让自动
            // 路径失效）。
            final contextLimit = compactor.contextLimitOf(effectiveModel);
            final reserve = compactionOutputReserveTokens(contextLimit);
            _logCompactionEvent(
              level: 'info',
              message: '上下文压缩完成（轮首入口）：token ${result.tokensBefore}'
                  '→${result.tokensAfter}，压缩 ${result.droppedCount} 条，'
                  '窗口 $contextLimit，输出预留 $reserve',
            );
            if (contextLimit > 0 &&
                !compactionPostBudgetFitsForTest(
                  tokensAfter: result.tokensAfter,
                  contextLimit: contextLimit,
                )) {
              _logCompactionEvent(
                level: 'warn',
                message: '上下文压缩后仍超输出预留：token ${result.tokensAfter} + '
                    '预留 $reserve > 窗口 $contextLimit（压缩 ${result.droppedCount} 条）',
              );
            }
            await _chats.saveCompaction(
              sessionId: sessionId,
              summary: finalSummary,
              droppedCount: result.droppedCount,
              untilMessageId: result.untilMessageId,
              internal: true,
            );
            // C2：摘要注入后重读最近触碰的 ≤3 个文件（只读、截断 4KB），
            // 不存在/超限/失败静默跳过，不触发审批。
            // A15：rereadActiveFilesBlock/codeFoldMapBlock 改异步。
            rereadActiveBlock = await AgentRunner.rereadActiveFilesBlock(
              touchedBeforeCompact,
              rootPath,
            );
            // F1：代码折叠地图——为被摘要的最近访问文件生成签名/类型大纲，
            // 与重读块并排注入，压缩后模型仍知道关键函数签名（不全文重读）。
            codeFoldMapBlock = await AgentRunner.codeFoldMapBlock(
              touchedBeforeCompact,
              rootPath,
            );
            // E5 compaction 点位：上下文压缩完成后触发（负载=压缩前后
            // token 概数）。失败吞掉只记 warn，不阻断压缩主流程。
            compactionHookBlock = await _runCompactionHookPoint(
              rootPath: rootPath,
              sessionId: runSessionId,
              tokensBefore: result.tokensBefore,
              tokensAfter: result.tokensAfter,
            );
          }
        } catch (e) {
          // A10：压缩失败分级——压缩期间取消（上方抛的"用户已中断"）此前
          // 被无声吞掉，取消后轮继续跑摘要后的旧链路；压缩真失败也零日志。
          // 现中断上抛交整轮收尾（落"用户已中断"），其余 warn 留痕不阻断
          // （压缩失败保留旧摘要边界，不覆盖）。
          if (e is RequestAbortedException ||
              isRunSessionCancelled(runSessionId)) {
            rethrow;
          }
          // A2：失败置冷却——窗内不再每轮重复 condense（沿用旧摘要）。
          _compactFailAtBySession[runSessionId] = DateTime.now();
          try {
            AppLogger.instance.warn('compact', '上下文压缩失败：$e');
          } catch (_) {}
        } finally {
          // D1-M4：只复位本会话的压缩态，并行会话的压缩中状态不受影响。
          // A7-R2：改 remove 不留 `[sid]=false` 残键（缺键==false 同语义）。
          _compactingBySession.remove(runSessionId);
          notifyListeners();
        }
      }
    return (
      compactionSummary: compactionSummary,
      historyForPrompt: historyForPrompt,
      rereadActiveBlock: rereadActiveBlock,
      codeFoldMapBlock: codeFoldMapBlock,
      compactionHookBlock: compactionHookBlock,
    );
  }

  /// 真实请求消息组装：系统提示/摘要/记忆/待办/计划/重读块 + 历史与图片。
  Future<
      ({
        List<Map<String, dynamic>> messages,
        bool nonVisionImageDropped,
      })>
  _buildRequestMessages(
    _TurnEnv env, {
    required String? routedSkill,
    required String? routedSkillBody,
    required List<ChatMessage> historyForPrompt,
    required String? compactionSummary,
    required String? memoryBlock,
    required String? todosFocusBlock,
    required String? planSummaryBlock,
    required String? rereadActiveBlock,
    required String? codeFoldMapBlock,
    required String promptUserText,
    required List<String> imageDataUrls,
    // H6：轮首生命周期 hook stdout 围栏块（null/空=未注入）。
    String? hookContextBlock,
  }) async {
    final mode = env.mode;
    final rootPath = env.rootPath;
    final userText = env.userText;
    final effectiveModel = env.model;
    final projectRules = env.projectRules;
    final patchResidueNotice = env.patchResidueNotice;
    final postEditNotice = env.postEditNotice;
    // B16：历史图片轮首一次性解析为 dataUrl 缓存——此前每步请求都按消息
    // 逐个 resolveChatImages 读盘，45 步会话同一张图被重复读 45 次（大图
    // 会话每步都是几十次 IO）。现在整轮只读一次，步间复用；缺失/超限的图
    // 在缓存里就是空列表，行为与原来逐条解析一致。
    // C-CTX-5：历史工具调用按原生 tool_calls/tool 消息回放——先取当前轮
    // 真实可用的工具名集合（历史里已移除的工具名会降级成文本轨迹）。
    final liveToolNames = <String>{
      for (final s in (_toolSchemas(
            mode,
            promptQuery: userText,
            sessionId: env.sessionId,
          ) ??
          const <Map<String, dynamic>>[]))
        if (s['function'] is Map)
          if ('${(s['function'] as Map)['name'] ?? ''}'.isNotEmpty)
            '${(s['function'] as Map)['name'] ?? ''}',
    };
    final imageUrlCache = <String, List<String>>{};
    if (effectiveModel.supportsVision) {
      for (final m in historyForPrompt) {
        if (m.role != 'user' || m.images.isEmpty) continue;
        imageUrlCache[m.id] = await _chats.resolveChatImages(m.images);
      }
    }
      final messages = <Map<String, dynamic>>[
        // 前置 system 块唯一组装入口（与探针同源，见 _headerSystemBlocks）。
        ..._headerSystemBlocks(
          mode: mode,
          rootPath: rootPath,
          projectRules: projectRules,
          patchResidueNotice: patchResidueNotice,
          postEditNotice: postEditNotice,
          routedSkill: routedSkill,
          routedSkillBody: routedSkillBody,
          compactionSummary: compactionSummary,
          memoryBlock: memoryBlock,
          todosFocusBlock: todosFocusBlock,
          planSummaryBlock: planSummaryBlock,
          hookContextBlock: hookContextBlock,
          rereadActiveBlock: rereadActiveBlock,
          codeFoldMapBlock: codeFoldMapBlock,
        ),
        for (final m in historyForPrompt)
          if (m.role == 'user')
            {
              'role': 'user',
              // 历史图片按引用解析：`asset:` 读磁盘转 dataUrl 后再送模型，
              // 缺失/超限直接丢弃该图，文本保留不中断整轮。
              // 非视觉模型直接用纯文本：历史资产不再读盘送图，避免浪费/400。
              // 单轮图片上限 4 张：多图会话逐轮全量重发，超限即 400 永超。
              'content': m.images.isNotEmpty && effectiveModel.supportsVision
                  ? <Map<String, dynamic>>[
                      {'type': 'text', 'text': m.text},
                      for (final url in (imageUrlCache[m.id] ??
                          const <String>[]).take(4))
                        {
                          'type': 'image_url',
                          'image_url': {'url': url},
                        },
                    ]
                  : m.text,
            }
          else if (m.role == 'assistant')
            ...AgentRunnerCommandTrace.historyAssistantEntriesForTest(
              m,
              liveToolNames,
            ),
      ];
      // 当前用户消息若带图：替换最后一条 user 为 OpenAI image_url 多模态格式。
      // 非视觉模型不再静默丢图：提示用户切换视觉模型，避免图片被忽略。
      // 历史资产同样跳过解析：非视觉模型送图只会浪费 token/触发 400，
      // 历史消息在此处已按引用构建，vision 关闭时直接降级为纯文本。
      var nonVisionImageDropped = false;
      if (imageDataUrls.isNotEmpty) {
        if (!effectiveModel.supportsVision) {
          nonVisionImageDropped = true;
          // 排队追问的「已随本轮图片续传」标记在非视觉模型下不成立：图压根
          // 不会发出，正文却宣称带了 6 张图 = 幻影图片。改写为忽略告知，
          // 与实际请求内容一致（收尾的助手提示仍说明已丢弃）。
          final replaced = promptUserText.replaceAllMapped(
            RegExp(r'（排队追问附 \d+ 张图片[^）]*）'),
            (m) =>
                '（排队追问附 ${imageDataUrls.length} 张图片，'
                '当前模型未开启图片理解，已忽略）',
          );
          if (replaced != promptUserText) {
            for (var i = messages.length - 1; i >= 0; i--) {
              if (messages[i]['role'] == 'user') {
                messages[i] = {'role': 'user', 'content': replaced};
                break;
              }
            }
          }
        } else {
          for (var i = messages.length - 1; i >= 0; i--) {
            if (messages[i]['role'] == 'user') {
              final parts = <Map<String, dynamic>>[
                {'type': 'text', 'text': promptUserText},
                for (final url in imageDataUrls)
                  {
                    'type': 'image_url',
                    'image_url': {'url': url},
                  },
              ];
              messages[i] = {'role': 'user', 'content': parts};
              break;
            }
          }
        }
      } else if (promptUserText != userText) {
        // @引用展开且无图：同样替换最后一条 user 文本，保持落盘原文不变。
        for (var i = messages.length - 1; i >= 0; i--) {
          if (messages[i]['role'] == 'user') {
            messages[i] = {'role': 'user', 'content': promptUserText};
            break;
          }
        }
      }
    return (messages: messages, nonVisionImageDropped: nonVisionImageDropped);
  }

  /// 收尾：助手消息落盘（含子 Agent/命令/文件/版本/token）+ 清断点日志。
  /// 返回最终文件清单（供遥测/用量记账计数）。
  Future<List<String>> _persistAssistantMessage(
    _TurnEnv env, {
    required String reply,
    required String thinking,
    required List<CommandRecord> commandRecords,
    required List<ChatMessagePart> parts,
    required List<String> uniqueTouched,
    required String? afterId,
    required int turnPromptTokensTotal,
    required int? turnPromptTokens,
    required int calibratedUsed,
    required int contextLimit,
    required int completionTokens,
    required DateTime turnStartedAt,
    required String stopReason,
    required String? previousResponseId,
    required bool nonVisionImageDropped,
    required List<String> imageDataUrls,
  }) async {
    final runSessionId = env.sessionId;
    final sessionId = env.sessionId;
    final mode = env.mode;
    final effectiveProvider = env.provider;
      var displayReply = reply.isEmpty
          ? (commandRecords.isNotEmpty
                ? '（本轮执行了命令，详情见下方命令记录）'
                : '（模型无文本回复，请查看工具执行结果）')
          : _stripCodeBlocksForStorage(reply);
      // R1-1：报告判定按 (sessionId,gen) 复合键——世代取本会话分桶值，
      // 并行会话同代/跨代互不误判。
      final sessionGen = _subagentGenOf(sessionId);
      final subAgentRecords = _subagentReports
          .where((r) => r.gen == sessionGen && r.sessionId == sessionId)
          .map(
            (r) => SubAgentRecord(
              task: r.task,
              output: r.output,
              status: r.status,
              steps: r.steps,
              durationMs: r.ms,
            ),
          )
          .toList();
      _subagentReports.removeWhere(
        (r) => r.gen == sessionGen && r.sessionId == sessionId,
      );
      if (nonVisionImageDropped) {
        displayReply =
            '$displayReply\n\n⚠️ 当前模型未开启图片理解，已忽略本轮 ${imageDataUrls.length} 张图片。'
            '请在设置里为该模型勾选图片能力后重发。';
      }
      if (uniqueTouched.isEmpty &&
          mode == AgentMode.agent &&
          RegExp(r'```').hasMatch(reply)) {
        displayReply =
            '$displayReply\n\n⚠️ 本轮未通过工具写入文件，因此没有可回退的文件差异。'
            '若要真正改文件，请再发一次并让我调用 write_file/edit_file。';
      }
      var fileList = uniqueTouched;
      if (fileList.isEmpty && afterId != null) {
        try {
          final changes = await _checkpoints.changesOf(afterId);
          fileList = changes
              .map((c) => c.path)
              .where((p) => !p.endsWith('.DS_Store'))
              .toList();
        } catch (_) {}
      }
      await _chats.addMessageTo(
        sessionId: runSessionId,
        msg: ChatMessage(
          role: 'assistant',
          text: displayReply,
          thinking: thinking.isEmpty ? null : thinking,
          subAgents: subAgentRecords,
          commands: List.unmodifiable(commandRecords),
          // C-CTX-4：全工具轨迹随消息落盘（历史重建真源，UI 不渲染）。
          toolTrace: List.unmodifiable(toolTraceOf(sessionId)),
          parts: List.unmodifiable(parts),
          files: fileList,
          afterVersionId: afterId,
          // T1：工具活动计数随消息落盘（Trae 摘要行数据源），历史回看可用。
          toolCounts: Map.of(toolActivityOf(sessionId)),
          readFiles: List.unmodifiable(readFilesOf(sessionId)),
          searchQueries: List.unmodifiable(searchQueriesOf(sessionId)),
          // C-CTX-1：落盘保留未剥离代码块的原始正文，跨轮历史重建用。
          rawText: reply.isEmpty ? null : reply,
          // D1-M5：prompt 计费取按 provider 口径累计后的真值（Responses
          // 全轮最大 / 自包含协议按步累加），无 usage 时回落本地校准估算。
          promptTokens: turnPromptTokensTotal > 0
              ? turnPromptTokensTotal
              : (turnPromptTokens ?? calibratedUsed),
          completionTokens: completionTokens,
          contextUsed: calibratedUsed,
          contextLimit: contextLimit,
          durationMs: DateTime.now().difference(turnStartedAt).inMilliseconds,
          stopReason: stopReason,
          responsesResponseId: effectiveProvider.isResponses
              ? previousResponseId
              : null,
          // R-RETRY-HEAD：失败重试的接续产出——不另起「Agent」归属头，
          // 正文直接接在上一条失败气泡下方（读作同一轮的两段）。
          retryContinuation: isRetryingSession(runSessionId),
        ),
      );
      // R2-05：经核查恢复侧已有全文幂等（ChatStore.loadForProject
      // R3-J1/R5：journal文本是某条assistant正文子串即只删不补），
      // save→clear窗口崩溃不再双assistant。此处保持先落消息后清不断点。
      // 本轮已完整落盘，清掉崩溃断点日志。
      // A8：clearTurnJournal 与 writeTurnJournal 同写队列（30s 超时抛
      // StateError）——裸调用会把成功轮折叠为失败。与整轮 catch 的清
      // journal 同口径 try/catch，清失败留痕不阻断成功收尾。
      try {
        await _chats.clearTurnJournal(runSessionId);
      } catch (e) {
        debugPrint('[journal] 成功轮清断点失败：$e');
      }
    return fileList;
  }
}

typedef _TurnEnv = ({
  String sessionId,
  AgentMode mode,
  String? rootPath,
  String userText,
  AiModelOption model,
  AiProviderConfig provider,
  String projectRules,
  String patchResidueNotice,
  String postEditNotice,
});
