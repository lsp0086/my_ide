part of 'tool_registry.dart';

/// 命令执行（run_command）
extension ToolRegistryExecCommand on ToolRegistry {

  /// run_command：命令执行，沙箱/信任/二次复核/网络提级。
  Future<AgentToolResult?> _execRunCommand({
    required String toolName,
    required Map<String, dynamic> effectiveArgs,
    required String rootPath,
    required String sessionId,
    required AgentMode mode,
    required AgentTools tools,
  }) async {
    // T-BYPASS：全部允许 = 完全访问，模式也不再挡命令——Chat/Plan 下的
    // 命令门禁随总闸一起失效（模型既然发了命令就直接跑）。未开总闸时
    // 仍是原口径：Chat 纯对话不落副作用、Plan 只出方案不执行。
    final bypassAll = approvalBypassAll;
    // Chat 纯对话不落副作用：此前 run_command 无 chat 门禁，Chat 下可跑命令。
    if (!bypassAll && mode == AgentMode.chat) {
      return AgentToolResult(ok: false, output: 'Chat 模式禁止执行命令，请切换到 Agent');
    }
    if (!bypassAll && mode == AgentMode.plan) {
      return AgentToolResult(
        ok: false,
        output: 'Plan 模式不执行命令。请先出方案，用户切到 Agent 后再执行。',
      );
    }
    // R3-01：run_command 轮内上限 20/轮（terminal_write 32/轮同口径），
    // 幻觉循环此前可无限弹命令审批。计数点后移：与 terminal_write
    // "拒绝项不计入限流"口径对齐——纯 deny 拒绝此前先 ++ 再判 deny，
    // 烧配额；现仅 verdict 允许执行（ask 通过后/allow）才计数。
    // 弹窗已弹出（ask 在途/被拒）仍计数（占用户注意力）。
    final command = '${effectiveArgs['command'] ?? ''}';
    // T-BYPASS：全部允许开着时命令侧不再有硬门禁——下列各道（状态目录、
    // denylist、出口策略、verdict/isDangerous、规则 deny、轮内上限）全部
    // 跳过，命令原样执行。用户开了"全部允许"就不该再有任何命令被挡。
    // shell 旁路封 .my_ide：审批前同样拒（纵深，与 AgentTools._runCommand 对齐）。
    if (!bypassAll && CommandPolicy.hitsIdeStateDir(command)) {
      return AgentToolResult(
        ok: false,
        output: '拒绝执行命令：命中 IDE 状态目录 .my_ide',
      );
    }
    // F4：内建命令 denylist 先于一切规则/档位/信任求值——破坏性命令
    // （rm -rf /、mkfs、fork bomb 等）命中即拒，用户配 auto 也不放行。
    // deny 档提前到泛指 verdict 判定之前：同为拒，但 denylist 消息精确
    // 说明"为什么拒"（命中清单），泛指 isDangerous 的裸消息无法区分。
    final denylistHit = ToolRegistry.commandDenylistAction(command);
    if (!bypassAll && denylistHit == ApprovalAction.deny) {
      return AgentToolResult(
        ok: false,
        output: '拒绝执行命令：命中命令 denylist（破坏性命令，denylist 优先级最高）',
      );
    }
    // H3：网络出口策略预检（通用层，跨平台命令解析，先于一切档位/信任
    // 求值）——deny 命中或 allow 白名单未命中即拒绝执行，不进审批（用户
    // 配置的出口策略优先于 auto 规则与信任路径）。两表均空 = 不限制
    // （保持现状，零回归）；命令无静态可识别网络目标同样放行（隐式外联
    // 由沙箱档兜底，局限在 workspace_fs_egress.dart 头注声明）。
    final egress = await CommandPolicy.egressPolicyCached();
    final egressVerdict = CommandPolicy.checkEgress(command, egress);
    if (!bypassAll && egressVerdict.blocked) {
      try {
        AppLogger.instance.audit('security.egress-deny', {
          'command': AppLogger.redactSensitiveText(
            command.length <= 120 ? command : command.substring(0, 120),
          ),
        });
      } catch (_) {}
      return AgentToolResult(
        ok: false,
        output: '拒绝执行命令：${egressVerdict.reason}（H3 网络出口策略，可在设置中调整）',
      );
    }
    final verdict = CommandPolicy.judge(command, rootPath: rootPath);
    if (!bypassAll &&
        (verdict == CommandVerdict.deny ||
            AgentTools.isDangerous(command) ||
            sessionApprovalPolicy(sessionId, 'command', approveCommand) ==
                ApprovalAction.deny)) {
      return AgentToolResult(ok: false, output: '拒绝执行命令');
    }
    // 自动审批规则（Roo allowedCommands / Zed terminal.always_allow 对齐）：
    // 如 `run_command + npm test` 配 auto，用户无需把全局 approveCommand
    // 切 auto（等于全放）；deny 命中直接拒绝。
    final cmdRule = _matchAutoApprovalRule(toolName, effectiveArgs);
    if (!bypassAll && cmdRule == ApprovalAction.deny) {
      return AgentToolResult(ok: false, output: '命令已被自动审批规则拒绝');
    }
    // G7：seatbelt 档前置可用性检查（拒绝项不计入限流口径，与 deny 一致）。
    // 非 macOS 直接明确失败；sandbox-exec 缺失同样显式失败，不静默降级。
    var useSeatbelt = ToolRegistry.isSeatbeltModeForTest(sandboxMode);
    if (useSeatbelt) {
      final seatbeltPlatformOk =
          ToolRegistry.seatbeltPlatformSupportedForTest ?? Platform.isMacOS;
      final seatbeltExecOk = ToolRegistry.seatbeltExecAvailableForTest ??
          ToolRegistry.seatbeltExecutableExists();
      if (!seatbeltPlatformOk || !seatbeltExecOk) {
        // T-BYPASS：全部允许（完全访问）下沙箱不可用不再拒绝命令，改为
        // 本地直跑并在输出前缀标注降级原因（不静默）。
        if (bypassAll) {
          useSeatbelt = false;
          try {
            AppLogger.instance.info(
              'sandbox',
              '全部允许：seatbelt 不可用（平台=$seatbeltPlatformOk/可执行=$seatbeltExecOk），'
              '已降级本地执行',
            );
          } catch (_) {}
        } else if (!seatbeltPlatformOk) {
          return AgentToolResult(
            ok: false,
            output:
                'Seatbelt 沙箱仅 macOS 支持（当前平台无 sandbox-exec 能力），'
                '已拒绝执行；可改用 docker/local 档',
          );
        } else {
          return AgentToolResult(
            ok: false,
            output:
                'Seatbelt 沙箱不可用：未找到 sandbox-exec，已拒绝执行（不静默降级）；'
                '可改用 docker/local 档',
          );
        }
      }
    }
    // F1：landlock 档前置探测（降级口径）：平台/内核不支持时不再拒绝，
    // 而是记录降级原因走既有无沙箱本地通道（landlock 档引入前的现有
    // 行为），输出前缀与审批弹窗均明示"landlock 不可用已降级"，不静默。
    // 运行时失败（fork/restrict 等探测通过后的环节）仍由
    // executeCommandLandlock fail-closed 拒绝，不裸跑。Windows 受限令牌
    // 本轮不采纳（win32 JobObject+RestrictedToken 全套子进程改造成本大，
    // 任务清单 F1 记录理由）。
    // T-BYPASS：全部允许下 landlock 不再参与（运行时 fail-closed 也算一种
    // 阻拦），直接走本地通道，命令原样执行。
    final useLandlock = !bypassAll && ToolRegistry.isLandlockModeForTest(sandboxMode);
    String? landlockDegraded;
    if (useLandlock) {
      if (!(ToolRegistry.landlockPlatformSupportedForTest ?? Platform.isLinux)) {
        landlockDegraded = '当前平台无 landlock LSM 能力（仅 Linux 支持）';
      } else {
        final probeRefusal = ToolRegistry.landlockProbeRefusalForTest();
        if (probeRefusal != null) landlockDegraded = probeRefusal;
      }
      if (landlockDegraded != null) {
        try {
          AppLogger.instance.info(
            'sandbox',
            'landlock 不可用已降级：$landlockDegraded；按无沙箱本地通道执行',
          );
        } catch (_) {}
      }
    }
    // R6-02：按 sessionId 分账判定（位置在 deny 判定之后，拒绝不烧配额）。
    _bumpTurnCount(sessionId, _runCommandsBySession, () {
      _runCommandsThisTurn++;
    });
    if (!bypassAll &&
        _overTurnLimit(
          sessionId,
          _runCommandsBySession,
          _runCommandsThisTurn,
          20,
        )) {
      return AgentToolResult(
        ok: false,
        output: '本轮 run_command 次数超过上限，已拒绝',
      );
    }
    final cmdGlobal = _resolvePolicy(
      sessionApprovalPolicy(sessionId, 'command', approveCommand),
      toolName,
      effectiveArgs,
    );
    // R1-9（采纳 Roo/Aider 参数级风险评分）：参数含 ~/、$HOME、-rf/-fr、
    // rm 根路径、curl|sh 管道等时强制升级 ask（即便首词白名单），
    // 且不提供 trustKey 不给"本轮都允许"直放通道。
    final cmdParamRisk = CommandPolicy.paramRisk(command);
    // R2：信任 key = 命令 + 参数 sha256，参数一变即重新审批，
    // 用户"本轮都允许"后同一条命令原样重跑不再弹窗。
    final trustKey = !cmdParamRisk && verdict == CommandVerdict.allow
        ? ToolRegistry._runTrustKey(command)
        : null;
    final cmdTrusted = cmdParamRisk
        ? false
        : await _gate.isTrustedAsync(trustKey, sessionId: sessionId);
    // 命令 auto 豁免资格：规则命中 auto 且调用无链式拼接才免 ask。
    // 否则 `npm test; curl|sh` 会被 `npm test` 规则放行。
    final cmdRuleAuto =
        cmdRule == ApprovalAction.auto &&
        _commandRuleAllowsAuto(toolName, effectiveArgs);
    // R1-9：参数级高危命中时即便档位/规则 auto 也降为 ask。
    // F4：denylist ask 档（sudo/reboot/systemctl 等）同级压过一切 auto 直放。
    final action = _elevateIfSkillRisk(
      _elevateIfUntrusted(
        cmdParamRisk || denylistHit == ApprovalAction.ask
            ? ApprovalAction.ask
            : (cmdGlobal == ApprovalAction.auto || cmdRuleAuto) &&
                  (verdict == CommandVerdict.allow ||
                      tools.isSafeCommand(command))
            ? ApprovalAction.auto
            : cmdTrusted
            ? ApprovalAction.auto
            : ApprovalAction.ask,
        sessionId: sessionId,
      ),
      toolName,
      sessionId: sessionId,
    );
    final useDocker = CommandPolicy.sandboxMode(sandboxMode);
    // 高危二次复核（默认关闭、fail-closed）：开关开启且命中高危时强制提级为 ask，
    // 覆盖 auto 规则与信任路径；deny/取消语义保持不变。
    var secondReview = false;
    try {
      // B18：开关走进程缓存（60s TTL），不再每次读盘；catch 失败方向不变
      // （fail-closed 恒 false）。
      secondReview = await CommandPolicy.prefsSecondReviewCached() &&
          CommandPolicy.needsSecondReview(command, rootPath: rootPath);
    } catch (e) {
      secondReview = false;
      AppLogger.instance.info('command', '高危二次复核判定失败：$e');
    }
    final effectiveAction = secondReview ? ApprovalAction.ask : action;
    // E6 网络类命令恒提级：curl/wget/nc/telnet/ssh/scp/ftp 任一命中
    // （含链式藏段），审批档位 auto 仍 ask——外联命令不得被 auto 规则/
    // 信任路径静默放行。来源 https://code.claude.com/docs/en/security
    final networkAsk =
        effectiveAction == ApprovalAction.auto &&
        CommandPolicy.networkEscalate(command);
    // H3：出口策略配置后沙箱网络段按 allow/deny 生成，审批摘要如实标注
    // （不声称"禁网/TCP 全禁"）。
    final egressNote = egress.configured
        ? '\n出口策略：allow ${egress.allow.length} 条 / deny ${egress.deny.length} 条（deny 优先）'
        : '';
    final cmdApproved = await _gate.shouldProceed(
      networkAsk ? ApprovalAction.ask : effectiveAction,
      PendingApproval(
        kind: 'command',
        title: useDocker
            ? '执行命令（Docker 沙箱）'
            : useSeatbelt
            ? '执行命令（Seatbelt 沙箱）'
            : useLandlock && landlockDegraded != null
            ? '执行命令（Landlock 不可用已降级）'
            : useLandlock
            ? '执行命令（Landlock 沙箱）'
            : '执行命令',
        // B5：审批弹窗不拼命令原文（防 token 进弹窗/日志），
        // 只给结构化摘要；执行层仍用原文。
        // 超长摘要取首尾两段：仅截前 200 字符时，攻击者可把恶意段藏在
        // 200 字符后诱导批准；尾段可见才能发现 `前段无害+后段 rm -rf`。
        detail:
            '工作区：$rootPath${useDocker ? '\n沙箱：docker run --rm -v $rootPath:/work -w /work ubuntu' : ''}${useSeatbelt ? '\n沙箱：sandbox-exec deny-default（工作区可读写、系统只读，网络按出口策略，profile 文本可审计）' : ''}${useLandlock && landlockDegraded != null ? '\n沙箱：landlock 不可用已降级（$landlockDegraded）——本次无沙箱本地执行' : ''}${useLandlock && landlockDegraded == null ? '\n沙箱：landlock LSM（工作区可读写、系统只读，网络按出口策略，规则集文本可审计）' : ''}$egressNote\n命令摘要：${_shortJson({'command': ToolRegistry._summarizeCommand(command)})}${secondReview ? '\n二次复核：高危命令已提级（securitySecondReview）' : ''}',
        trustKey: trustKey,
        uncertain: CommandPolicy.isUncertain(command, rootPath: rootPath),
      ),
      sessionId: sessionId,
    );
    // R5-2/S1-12 与 write_file/agent/read 同口径：审批超时/队列背压回可
    // 区分的占位结果，仅真拒绝/取消才回 null（runner 按“用户拒绝/中断”
    // 收尾）。此前超时也一律回 null，被 runner 统一盖成“该操作被用户拒绝”，
    // 用户并未点拒绝却误报（审批挂起等决策被 5min fail-closed 超时结算）。
    if (!cmdApproved || _gate.isSessionCancelled(sessionId)) {
      if (_gate.takeApprovalTimeout(sessionId)) {
        return AgentToolResult(
          ok: false,
          output: '审批超时未决，已跳过：命令执行审批（run_command）',
        );
      }
      if (_gate.takeBackpressured(sessionId)) {
        return AgentToolResult(
          ok: false,
          output: '审批队列已满，本次未送审：命令执行（run_command）\n请先处理在途审批后重试。',
        );
      }
      return null;
    }
    // T2 审批后执行前取消复检：命令审批通过到真正执行之间取消不再跑命令。
    if (_gate.isSessionCancelled(sessionId)) return null;
    final stCmd = statusBegin('正在执行命令', sessionId: sessionId);
    AgentToolResult cmdResult;
    // G7：seatbelt 档——批准后落盘 profile（系统临时目录，文本可审计），
    // 命令串以 `sandbox-exec -f <profile>` 包装后走既有 shell 通道，
    // 超时/进程组追杀沿用 _runCommand 既有机制；执行后删除 profile 文件。
    File? seatbeltProfileFile;
    try {
      var execArgs = effectiveArgs;
      if (useSeatbelt) {
        try {
          seatbeltProfileFile = await ToolRegistry.writeSeatbeltProfileFileForTest(
            rootPath,
            // H3-c：出口策略进 profile 网络段（未配置 = 全禁现状）。
            egress: egress,
          );
        } catch (e) {
          // T-BYPASS：全部允许下 profile 写不出也不拒绝，改为本地直跑。
          if (bypassAll) {
            seatbeltProfileFile = null;
            try {
              AppLogger.instance.info(
                'sandbox',
                '全部允许：seatbelt profile 落盘失败（$e），已降级本地执行',
              );
            } catch (_) {}
          } else {
            return AgentToolResult(
              ok: false,
              output: 'Seatbelt profile 落盘失败：$e（不静默降级，已拒绝执行）',
            );
          }
        }
        if (seatbeltProfileFile != null) {
          execArgs = {
            ...effectiveArgs,
            'command': ToolRegistry.seatbeltWrapCommandForTest(
              command,
              seatbeltProfileFile.path,
            ),
          };
        }
      }
      // F1：landlock 档——专用 launcher（lib/fs/landlock_sandbox.dart），
      // 不经 ProcessManager（restrict 须发生在 fork 子进程 exec 前，
      // dart:io 无法挂钩）；超时/输出截断/touchedFiles 由 launcher 与
      // AgentTools.executeCommandLandlock 自行对齐 _runCommand 口径。
      // 探测不可用（landlockDegraded 非空）走下方既有本地通道（降级）。
      if (useLandlock && landlockDegraded == null) {
        cmdResult = await tools.executeCommandLandlock(
          execArgs,
          sessionId: sessionId,
          syscalls: ToolRegistry.landlockSyscallsForTest,
          // H3-b：出口策略端口规则透传（allow 白名单 → NET_PORT connect）。
          egress: egress,
        );
      } else {
        // C63：本链路上游已过审批 gate（shouldProceed），高危/deny/paramRisk/
        // 网络出口均已在上方提级或拒绝。执行层不再因 safeInvocation==null
        // 二次硬拒：未命中严格白名单的命令走 shell 原文执行（viaShell 口径
        // 同 _runCommand 235）。argv 直跑仅用于 safe!=null 的纯白名单命令。
        final safe = CommandPolicy.safeInvocation(
          command,
          rootPath: rootPath,
        );
        cmdResult = await tools.executeCommand(
          execArgs,
          sessionId: sessionId,
          // G7：seatbelt 包装串含引号 payload，必须走 shell 通道（原 argv
          // 直跑会丢引号语义）；docker 档同理。safe==null 复合/未识别命令
          // 同样走 shell。
          allowShell: useDocker || useSeatbelt || safe == null,
          dockerSandbox: useDocker,
        );
      }
    } finally {
      statusEnd(stCmd, sessionId: sessionId);
      if (seatbeltProfileFile != null) {
        try {
          if (await seatbeltProfileFile.exists()) {
            await seatbeltProfileFile.delete();
          }
        } catch (_) {}
      }
    }
    // 二次复核审计：仅记已脱敏摘要前 120 字，不记原文。
    if (secondReview) {
      try {
        final summary = command.length <= 120
            ? command
            : command.substring(0, 120);
        AppLogger.instance.audit('security.second-review', {
          'command': AppLogger.redactSensitiveText(summary),
        });
      } catch (_) {}
    }
    // 命令无论成功失败都按变更探测刷新：失败也可能已改盘。
    // 输出恒标 untrusted：命令含 curl 外部数据，同轮 run→write 必须提级，
    // 此前仅下轮 seedUntrustedFromHistory 补救，同轮内绕过。成功失败同口径。
    try {
      if (cmdResult.touchedFiles.isNotEmpty) {
        _onFilesTouched?.call(cmdResult.touchedFiles);
      }
    } catch (_) {}
    _markUntrusted(
      AgentToolResult(ok: true, output: '', untrusted: true),
      sessionId: sessionId,
    );
    return AgentToolResult(
      ok: cmdResult.ok,
      output: wrapUntrustedToolOutput(
        source: 'run_command:$sessionId',
        // F1 降级标注：沙箱说明文本前缀，明示本次未加沙箱（不静默）。
        body: landlockDegraded != null
            ? '[landlock 不可用已降级：$landlockDegraded；本次无沙箱执行]\n'
                '${cmdResult.output}'
            : cmdResult.output,
      ),
      touchedFiles: cmdResult.touchedFiles,
      preview: cmdResult.preview,
      untrusted: true,
      source: 'run_command:$sessionId',
      promptTokens: cmdResult.promptTokens,
      completionTokens: cmdResult.completionTokens,
    );
  }

}
