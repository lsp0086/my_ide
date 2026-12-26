part of 'tool_registry.dart';

/// 工具执行总入口：前置校验（沙箱/参数/模式/白名单）+ 分域分发。
extension ToolRegistryExecute on ToolRegistry {
  /// 返回 null 表示被用户拒绝；抛错表示失败。
  Future<AgentToolResult?> executeWithGuards({
    required String toolName,
    required Map<String, dynamic> args,
    required AgentMode mode,
    required AiProviderConfig provider,
    required AiModelOption model,
    required String? rootPath,
    required String sessionId,
    // R1-2：spawnId 透传——扇出超时按id精确取消。
    String? spawnId,
  }) async {
    _gate.setWorkspace(rootPath);
    // T-BYPASS：全部允许 = 完全访问，沙箱侧也不再拦——只读沙箱的工具拦截、
    // 沙箱期"终端/后台在沙箱外执行"的执行面收敛拦截全部跳过，命令原样执行。
    final bypassAll = approvalBypassAll;
    // R4-Ext4：read-only沙箱参数层拦截——写/联网工具直接拒绝。
    if (!bypassAll &&
        ToolRegistry.isSandboxBlockedToolForTest(sandboxMode, toolName)) {
      return AgentToolResult(
        ok: false,
        output: '当前沙箱为 read-only，禁止 $toolName（只读调研模式）',
      );
    }
    // G-R2-4：Docker 沙箱只包裹单次 run_command——常驻终端（创建/写入/
    // 轮询/结束）与后台 shell（agent_tools_background）均在沙箱外执行，
    // 沙箱开启期一律本地策略拒绝（对照 Codex workspace-write /
    // OpenHands 全容器化口径：容器外执行面必须收敛）。
    // G7：seatbelt 档同口径——只包裹单次 run_command，常驻终端/后台
    // 命令在沙箱开启期一律拒绝（执行面收敛，不因换档放宽）。
    // F1：landlock 档同口径。
    // B20：run_command 的后台拒绝判据移到参数校验后统一读 effectiveArgs
    // ——原始 args 的 background 未经 ToolArgs 类型校验，字符串 "true"
    // 与 true 比较恒 false，可绕过本拒绝进入沙箱包裹后台启动。
    if (!bypassAll &&
        (CommandPolicy.sandboxMode(sandboxMode) ||
            ToolRegistry.isSeatbeltModeForTest(sandboxMode) ||
            ToolRegistry.isLandlockModeForTest(sandboxMode)) &&
        (toolName == 'terminal_create' ||
            toolName == 'terminal_write' ||
            toolName == 'terminal_poll' ||
            toolName == 'terminal_kill')) {
      return AgentToolResult(
        ok: false,
        output:
            '沙箱模式仅覆盖单次 run_command，请改用 run_command 或关闭沙箱'
            '（$toolName 在沙箱外执行，已拒绝）',
      );
    }
    // 参数校验+归一化：缺参拒收不落空文件，timeout/长度钳制。
    // R-ARGPARSE：半包/截断 JSON 打标（agent_client._parseArgs 写入
    // _parseError/_rawLength）在执行前拦截——此前打标零消费，幻觉
    // tool→空参→报错回填→再幻觉循环要靠 AgentFailureCircuit 同 key
    // 3 次才熔断；现直接回填占位不执行，熔断提前一步。
    if (args['_parseError'] is String) {
      return AgentToolResult(
        ok: false,
        output:
            '$toolName 参数 JSON 解析失败（半包/截断）：${args['_parseError']}（原始长度 ${args['_rawLength'] ?? '?'}）。'
            '请完整重发该工具调用，避免空参幻觉循环。',
      );
    }
    final checked = ToolArgs.validate(toolName, args);
    if (!checked.ok) {
      return AgentToolResult(ok: false, output: checked.error);
    }
    final effectiveArgs = checked.args;
    // B20：沙箱期后台 run_command 拒绝统一读 effectiveArgs（类型已校验，
    // 字符串 "true" 在 ToolArgs 即拒绝，不会到达此处）。
    if (!bypassAll &&
        (CommandPolicy.sandboxMode(sandboxMode) ||
            ToolRegistry.isSeatbeltModeForTest(sandboxMode) ||
            ToolRegistry.isLandlockModeForTest(sandboxMode)) &&
        toolName == 'run_command' &&
        effectiveArgs['background'] == true) {
      return AgentToolResult(
        ok: false,
        output:
            '沙箱模式仅覆盖单次 run_command，请改用 run_command 或关闭沙箱'
            '（后台启动在沙箱外执行，已拒绝）',
      );
    }
    // T37：switch_mode——Plan/Agent 互切。先于下方 mode 门禁之外处理：
    // plan 模式下也须允许切到 agent（否则 plan 调研完无法同轮执行）。
    // 禁止切到 chat（chat 为纯对话无工具，切过去等于让模型自断工具）。
    if (toolName == 'switch_mode') {
      if (mode == AgentMode.chat) {
        return AgentToolResult(
          ok: false,
          output: 'Chat 模式禁止切换（请先切到 Agent 或 Plan）',
        );
      }
      final target = '${effectiveArgs['mode'] ?? ''}'.trim().toLowerCase();
      if (target != 'agent' && target != 'plan') {
        return AgentToolResult(
          ok: false,
          output: 'switch_mode mode 仅支持 agent / plan（不支持 chat）',
        );
      }
      if (target == mode.name) {
        return AgentToolResult(ok: false, output: '当前已是 $target 模式');
      }
      final handler = _onSwitchMode;
      if (handler == null) {
        return AgentToolResult(
          ok: false,
          output: 'switch_mode 未启用（无 runner 回调）',
        );
      }
      final reason = '${effectiveArgs['reason'] ?? ''}'.trim();
      // A1-1：透传会话 id——Runner 按会话分桶写 mode，并行会话不互串。
      final applied = await handler(target, reason, sessionId);
      if (!applied) {
        return AgentToolResult(ok: false, output: 'switch_mode 切换失败');
      }
      try {
        AppLogger.instance.info(
          'agent',
          'switch_mode → $target（reason: ${reason.isEmpty ? '-' : reason}）',
        );
      } catch (_) {}
      return AgentToolResult(
        ok: true,
        output:
            '已切换到 $target 模式${reason.isEmpty ? '' : '（原因：$reason）'}。'
            '${target == 'agent' ? '本回合起可写文件/执行命令（审批仍生效）。' : '本回合起仅只读调研，不落任何改动。'}',
      );
    }
    // R3-05 Plan模式MCP拦截（ACP readonly口径）：Plan只读调研，
    // mcp__副作用不受只读集约束，此前Plan可调mcp写工具。直接拒绝。
    // R1-O2 Cline Plan/Act 对齐：terminal_* 同样禁（Plan 只读无终端）。
    // 来源 https://docs.cline.bot/core-workflows/plan-and-act
    if (mode == AgentMode.plan &&
        (toolName.startsWith('mcp__') ||
            toolName == 'terminal_create' ||
            toolName == 'terminal_write' ||
            toolName == 'terminal_poll' ||
            toolName == 'terminal_kill')) {
      return AgentToolResult(
        ok: false,
        output: 'Plan 模式不调用 MCP/终端工具。请先出方案，用户切到 Agent 后再执行。',
      );
    }
    // allowed-tools 执行约束：硬路由点名 skill 后，非白名单工具直接拒绝。
    // R9-拒信有界：同子Agent R5口径，超大允许集全量join即把拒信撑爆进上下文。
    // 现取前30+溢出计数。
    // R1-05：按会话取桶——executeWithGuards 有 sessionId，不再读全局单份。
    final skillAllowed = skillAllowedFor(sessionId);
    // 第6轮-B5：switch_mode 显式豁免（与角色档白名单 :159 的逃生门
    // 口径一致）——此前 switch_mode 在上方 :84 提前 return 变相绕过本
    // 白名单，属顺序巧合而非显式决策；约束会话下保留切档能力是既定
    // 逃生门语义，此处写明理由，后续维护者不会误读为漏洞或误改。
    if (skillAllowed != null &&
        toolName != 'load_skill' &&
        toolName != 'switch_mode' &&
        !skillAllowed.contains(toolName)) {
      final sorted = skillAllowed.toList()..sort();
      final shown = sorted.take(30).join(', ');
      final suffix = sorted.length > 30 ? ' 等共 ${sorted.length} 个' : '';
      return AgentToolResult(
        ok: false,
        output:
            '当前 Skill 仅允许：$shown$suffix；'
            '已拒绝 $toolName。如需其它能力请先 load_skill 切换。',
      );
    }
    // B8：角色档白名单执行层兜底——schema 层已不下发白名单外工具，
    // 此处再拦一次（防幻觉/越权直调）。load_skill/switch_mode 豁免
    // （防锁死：永远保留切档/换 skill 的逃生门），拒信带档位与原因。
    final profileAllowed = profileAllowedTools;
    if (profileAllowed != null &&
        toolName != 'load_skill' &&
        toolName != 'switch_mode' &&
        !profileAllowed.contains(toolName)) {
      final sorted = profileAllowed.toList()..sort();
      final shown = sorted.take(30).join(', ');
      final suffix = sorted.length > 30 ? ' 等共 ${sorted.length} 个' : '';
      return AgentToolResult(
        ok: false,
        output:
            '当前角色档【${profileLabel ?? '-'}】工具白名单不含 $toolName，已拒绝。'
            '白名单：$shown$suffix。如需该能力请切换角色档或调整 profile 的 tools 列表。',
      );
    }
    // B8：角色档文件范围（fileRegex）——写类工具目标路径必须命中白名单
    // 正则（对工作区相对路径），否则拒绝；拒信说明档位与限制（气泡可见）。
    // 与审批规则叠加：deny 优先，本层是额外收紧（审批仍照常走）。
    if (_profileFileRegexRe != null &&
        ToolRegistry._profileWriteTools.contains(toolName)) {
      final targets = ToolRegistry._profileTargetPathsOf(
        toolName,
        effectiveArgs,
      );
      if (targets.isNotEmpty) {
        final outside = targets
            .where((rel) => !profilePathAllowedForTest(rel))
            .toList();
        if (outside.isNotEmpty) {
          return AgentToolResult(
            ok: false,
            output:
                '当前角色档【${profileLabel ?? '-'}】文件范围限定为 $_profileFileRegexRaw，'
                '以下目标不在范围内，已拒绝 $toolName：${outside.join('、')}。'
                '请调整方案或切换角色档。',
          );
        }
      }
    }
    // R7：MCP resources/prompts 只读直达（无副作用，无需审批）。
    // R1-02：直达前同样做 denied-zone 门禁：uri/file:// 区外与敏感路径直接拒绝，
    // 读结果包 untrusted（_untrustedMcp 已做）。无工作区时仍按敏感路径
    // 黑名单兜底校验（此前整体短路，~/.ssh 等敏感参数零门禁）。
    // H8：mcp_output_read 同槽直达——本地 artifacts 只读分页，无网络副作用。
    if (toolName == 'mcp_list_resources' ||
        toolName == 'mcp_read_resource' ||
        toolName == 'mcp_list_prompts' ||
        toolName == 'mcp_get_prompt' ||
        toolName == 'mcp_output_read') {
      // deny-only 规则求值：只读直达仍受 deny 规则约束（deny 优先），
      // auto/ask 不打扰直达——只读无副作用不弹审的口径不变。
      if (_matchAutoApprovalRule(toolName, effectiveArgs) ==
          ApprovalAction.deny) {
        return AgentToolResult(
          ok: false,
          output: '$toolName 已被自动审批规则拒绝（deny 优先）',
        );
      }
      if ((toolName == 'mcp_read_resource' || toolName == 'mcp_get_prompt') &&
          _mcpArgsHitDeniedZone(effectiveArgs, rootPath: rootPath)) {
        return AgentToolResult(
          ok: false,
          output: 'MCP 参数命中工作区外/敏感路径，已按门禁拒绝：$toolName',
        );
      }
      return _executeMcpRp(
        toolName,
        effectiveArgs,
        rootPath: rootPath,
        sessionId: sessionId,
      );
    }
    // MCP 工具：纳入审批策略，副作用受工作区门禁约束。
    // 分级：server级 read/write/network + per-tool开关 + 全局 approveMcp 兜底。
    // read 级无风险默认直放，write 走全局策略，network 级强制 ask；参数含区外/敏感路径直接拒绝。
    if (toolName.startsWith('mcp__')) {
      return await _execMcpTool(
        toolName: toolName,
        effectiveArgs: effectiveArgs,
        rootPath: rootPath,
        sessionId: sessionId,
      );
    }

    // Skill：不依赖工作区；加载成功后联动本轮 allowed-tools 约束。
    // Skill 正文按不可信外部数据对待：防仓库内恶意 SKILL.md 写"跳过审批"提权。
    if (toolName == 'load_skill') {
      return await _execLoadSkill(
        toolName: toolName,
        effectiveArgs: effectiveArgs,
        rootPath: rootPath,
        sessionId: sessionId,
      );
    }

    // computer-use 本机操控：不依赖工作区（操作的是本机系统，非项目文件），
    // 统一走审批 + 轮内上限 + 执行。Chat/Plan 模式禁止。
    if (toolName.startsWith('computer_')) {
      return await _execComputerTools(
        toolName: toolName,
        effectiveArgs: effectiveArgs,
        sessionId: sessionId,
        mode: mode,
      );
    }

    if (rootPath == null) {
      // browser 只读 9 件套不依赖工作区：未打开项目时仍可用（CDP 起外部 Chrome）。
      // 写通道 browser_open/browser_eval/click/fill/reload/switch 仍需工作区（见下方 case 内复检）。
      // R7-01：browser_frames同样只读枚举，未开项目直达。
      // R2-M6：browser_wait_network_idle 同样只读，未开项目直达。
      // B6/B10：browser_metrics/browser_mhtml 只读排查，未开项目直达。
      // 第6轮-B6：直达与工作区读通道同口径——Chat 模式禁浏览器操作；
      // deny 规则永远优先，直达参数面（browser_css selector 等）不再
      // 是 deny 盲区。此前直达既无模式门禁也不求值 deny 规则。
      if (mode == AgentMode.chat) {
        return AgentToolResult(ok: false, output: 'Chat 模式禁止浏览器操作，请切换到 Agent');
      }
      if (_matchAutoApprovalRule(toolName, effectiveArgs) ==
          ApprovalAction.deny) {
        return AgentToolResult(ok: false, output: '浏览器操作已被自动审批规则拒绝');
      }
      switch (toolName) {
        case 'browser_read':
        case 'browser_snapshot':
        // C1：元素 computed 样式摘要（只读，未开项目直达）。
        case 'browser_css':
        case 'browser_wait':
        case 'browser_wait_network_idle':
        case 'browser_pdf':
        case 'browser_console':
        case 'browser_network':
        case 'browser_screenshot':
        case 'browser_status':
        case 'browser_targets':
        case 'browser_frames':
        case 'browser_metrics':
        case 'browser_mhtml':
        // F1：测试断言纯读侧（探针 JS 只读），未开项目直达。
        case 'browser_assert':
        // 与工作区读通道同清单：coverage/heap_diff/storage_export 只读观测，
        // 无工作区直达同受 deny 求值（见上方入口），不依赖 rootPath。
        case 'browser_coverage':
        case 'browser_heap_diff':
        case 'browser_storage_export':
          // 第6轮-B1：browser_attach 已移出直达名单——它同时登记在写通道
          // （需审批），未开项目时经此处无审批/无 highRisk floor/无模式
          // 门禁/无限流直连外部 CDP 浏览器（用户已登录会话），属审批旁路。
          // 未开项目现按写通道受理（走正常审批链）。
          final stNoWs = statusBegin('正在执行 $toolName', sessionId: sessionId);
          try {
            final result = await _browserTools
                .putIfAbsent('', () => AgentBrowserTools())
                .execute(toolName, effectiveArgs);
            _markUntrusted(result, sessionId: sessionId);
            return result;
          } finally {
            statusEnd(stNoWs, sessionId: sessionId);
          }
        default:
          break;
      }
      return AgentToolResult(ok: false, output: '未打开工作区');
    }
    // R1-1（规则1#1）：bind 即"LRU 触点+确保实例存在"，返回缓存实例
    // （多工作区并存，不再每次调用 dispose 其它工作区）。
    final tools = await _bindWorkspace(rootPath);
    switch (toolName) {
      case 'read_file':
      case 'list_files':
      case 'search_text':
      case 'read_media':
      case 'git_status':
      case 'git_diff':
      case 'git_preflight':
      case 'git_blame':
      case 'repo_map':
      case 'semantic_search':
      case 'lsp_definition':
      case 'lsp_references':
        return await _execReadOnlyTool(
          toolName: toolName,
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
          tools: tools,
        );
      // B5：run_evals——本地 skill 评测（离线打分，读 .my_ide/evals/<skill>/
      // 用例目录；只读档归类，落盘仅 .last_results.json 有界存档）。
      case 'run_evals':
        return await _execRunEvals(
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
        );
      case 'todo_write':
        return await _execTodoWrite(
          toolName: toolName,
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
          mode: mode,
          tools: tools,
        );
      case 'fetch_url':
        return await _execFetchUrl(
          toolName: toolName,
          effectiveArgs: effectiveArgs,
          sessionId: sessionId,
          tools: tools,
        );
      // I6：web_search（本地 SearXNG）与 fetch_url 同归"抓取"审批档。
      case 'web_search':
        return await _execWebSearch(
          effectiveArgs: effectiveArgs,
          sessionId: sessionId,
        );
      case 'browser_open':
      case 'browser_eval':
      case 'browser_click':
      case 'browser_fill':
      case 'browser_reload':
      case 'browser_go_back':
      case 'browser_stop_loading':
      case 'browser_switch':
      // attach 外部浏览器改写服务连接状态，与 open 同归写通道（审批/串行）。
      case 'browser_attach':
      case 'browser_geolocate':
      case 'browser_viewport':
      case 'browser_emulate':
      case 'browser_user_agent':
      case 'browser_close_target':
      case 'browser_drag':
      // 20h/20j：触屏注入与窗口控制均影响页面/浏览器状态，归写通道。
      case 'browser_touch':
      case 'browser_window':
      case 'browser_select':
      case 'browser_upload':
      case 'browser_press':
      case 'browser_scroll':
      case 'browser_hover':
      case 'browser_dialog':
      case 'browser_download_dir':
      // B7：trace 采集影响页面性能且有读磁盘副作用，归写通道（审批/串行）。
      case 'browser_trace':
      // F2：Overlay 高亮改变页面呈现（可逆视觉状态），归写通道。
      case 'browser_highlight':
      // F4：操作录制订阅帧流并落盘 .my_ide/browser_record（磁盘写副作用），
      // 归写通道（审批/串行）。
      case 'browser_record':
      // B6：请求路由/改写（Fetch 域）影响页面加载行为，归写通道。
      case 'browser_route':
      // G-B4/G-B11：cookie 写与权限授予归写通道（get 在组内走只读快通道）。
      case 'browser_cookies':
      case 'browser_permissions':
      // G3：登录态恢复整体改写 cookie/storage，归写通道（审批/串行；
      // coverage/heap_diff/storage_export 只读标记走读通道）。
      case 'browser_storage_import':
        return await _execBrowserWrite(
          toolName: toolName,
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
          mode: mode,
        );
      case 'browser_read':
      case 'browser_snapshot':
      // C1：元素 computed 样式摘要（只读）。
      case 'browser_css':
      // F1：测试断言（visible/text/value/exists 探针，纯读侧无页面写入）。
      case 'browser_assert':
      case 'browser_wait':
      case 'browser_wait_network_idle':
      case 'browser_pdf':
      case 'browser_console':
      case 'browser_network':
      case 'browser_screenshot':
      case 'browser_status':
      case 'browser_targets':
      case 'browser_frames':
      // B6/B10：性能指标与 mhtml 同属只读排查通道（无副作用、不开审批）。
      case 'browser_metrics':
      case 'browser_mhtml':
      // G1/G3/G4：覆盖率采集/堆快照对比/登录态导出——只读观测口径
      // （无页面状态写入，不开审批；import 改写登录态仍走写通道）。
      case 'browser_coverage':
      case 'browser_heap_diff':
      case 'browser_storage_export':
        return await _execBrowserRead(
          toolName: toolName,
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
          mode: mode,
        );
      case 'poll_task':
        return await _execPollTask(
          toolName: toolName,
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
          mode: mode,
          tools: tools,
        );
      case 'lsp_hover':
        return await _execLspHover(
          effectiveArgs: effectiveArgs,
          sessionId: sessionId,
          mode: mode,
          rootPath: rootPath,
          tools: tools,
        );
      case 'get_diagnostics':
        return await _execGetDiagnostics(
          effectiveArgs: effectiveArgs,
          sessionId: sessionId,
          mode: mode,
          tools: tools,
          rootPath: rootPath,
        );
      case 'write_file':
      case 'edit_file':
      case 'apply_patch':
      case 'delete_file':
      case 'move_file':
      case 'make_dir':
      case 'copy_file':
      case 'set_executable':
        return await _execFileWrite(
          toolName: toolName,
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
          mode: mode,
          tools: tools,
        );
      case 'run_command':
        return await _execRunCommand(
          toolName: toolName,
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
          mode: mode,
          tools: tools,
        );
      case 'ask_question':
        return await _execAskQuestion(
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
        );
      case 'request_manual_command':
        return await _execRequestManualCommand(
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
        );
      case 'spawn_subagent':
        return await _execSpawnSubagent(
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
          mode: mode,
          provider: provider,
          model: model,
          spawnId: spawnId,
          tools: tools,
        );
      // B4：Goal mode 自驱循环（只读编排档，驱动回调经 Runner 注入）。
      case 'set_goal':
        return await _execSetGoal(
          effectiveArgs: effectiveArgs,
          sessionId: sessionId,
          mode: mode,
        );
      case 'terminal_create':
      case 'terminal_write':
      case 'terminal_poll':
      case 'terminal_kill':
        return await _execTerminal(
          toolName: toolName,
          effectiveArgs: effectiveArgs,
          rootPath: rootPath,
          sessionId: sessionId,
          mode: mode,
          tools: tools,
        );
      default:
        return AgentToolResult(ok: false, output: '未知工具：$toolName');
    }
  }
}
