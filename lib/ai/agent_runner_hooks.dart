part of 'agent_runner.dart';

/// hook 启动器解析（Windows .sh 走 bash，见 process_launch.dart
/// 的 resolveScriptLauncher）。
(String, List<String>) _hookLauncher(String scriptPath) =>
    resolveScriptLauncher(scriptPath);

/// H6 生命周期 Hooks（来源：Codex Hooks GA
/// https://developers.openai.com/codex/changelog 、Cline 4.1.20
/// https://github.com/cline/cline/blob/main/CHANGELOG.md）：
/// 轮首（turnStart）、工具调用前（preToolUse）两个 hook 点；E5 扩展
/// afterToolUse（工具执行完成后，负载=工具名+结果摘要截 2KB）与
/// compaction（上下文压缩完成后，负载=压缩前后 token 概数）两点。
/// 配置在 .my_ide/hooks.json 的 lifecycle 段（与既有 onTurnStart/onFileWrite
/// 同文件、同安全设施：审批 + sha256 钉死 + TOCTOU 复检 + 审计行）：
/// ```json
/// {"lifecycle": {"turnStart": {"command": "scripts/ts.sh",
///   "timeoutSeconds": 10, "enabled": true, "abortOnFail": false}}}
/// ```
/// stdout 经 UNTRUSTED 围栏注入上下文（wrapUntrustedToolOutput，与
/// AGENTS.md/工具输出注入围栏同写法）；非零退出/超时且 abortOnFail=true
/// 时取消本轮（turnStart）/该工具调用（preToolUse），默认 false 只记录。
/// E5 两点不携带 abort 语义：执行失败吞掉只记 AppLogger.warn，不阻断主流程。
/// 禁用（未配置/enabled=false）零开销：不读盘执行、不 spawn、不审批。

/// hook 执行报告（非空=进程已实际拉起执行；null=未执行：无配置/无工作区/
/// 区外路径/审批未过/哈希失配/取消）。
class _HookExecReport {
  const _HookExecReport({
    required this.exitCode,
    required this.stdout,
    required this.timedOut,
  });

  final int exitCode;
  final String stdout;
  final bool timedOut;

  bool get failed => timedOut || exitCode != 0;
}

/// 生命周期 hook 单点执行结果：aborted=按 abortOnFail 取消本轮/该工具；
/// contextBlock=已围栏化的 stdout 注入块（空输出为 null）。
class _LifecycleHookOutcome {
  const _LifecycleHookOutcome({required this.aborted, this.contextBlock});

  final bool aborted;
  final String? contextBlock;
}

/// 生命周期 hook 单点配置：command=工作区内脚本路径（sha256 钉死口径与
/// 既有 hook 设施一致）；timeoutSeconds 默认 10s（钳 1~120）；enabled
/// 默认 true（显式配置即启用）；abortOnFail 默认 false（只记录不取消）。
class _LifecycleHookSpec {
  const _LifecycleHookSpec({
    required this.command,
    this.timeoutSeconds = 10,
    this.enabled = true,
    this.abortOnFail = false,
  });

  final String command;
  final int timeoutSeconds;
  final bool enabled;
  final bool abortOnFail;

  Duration get effectiveTimeout =>
      Duration(seconds: timeoutSeconds.clamp(1, 120));

  static _LifecycleHookSpec? fromJson(Object? raw) {
    if (raw is String) {
      // 简写形态：字符串即脚本路径，其余默认。
      final cmd = raw.trim();
      return cmd.isEmpty ? null : _LifecycleHookSpec(command: cmd);
    }
    if (raw is! Map) return null;
    final cmd = '${raw['command'] ?? ''}'.trim();
    if (cmd.isEmpty) return null;
    return _LifecycleHookSpec(
      command: cmd,
      timeoutSeconds: switch (raw['timeoutSeconds']) {
        int v => v,
        num v => v.toInt(),
        String v => int.tryParse(v.trim()) ?? 10,
        _ => 10,
      },
      enabled: raw['enabled'] is bool ? raw['enabled'] as bool : true,
      abortOnFail: raw['abortOnFail'] is bool ? raw['abortOnFail'] as bool : false,
    );
  }
}

/// 生命周期 hooks 配置（lifecycle 段；E5 扩展 afterToolUse/compaction；
/// 四点均未配置即 isEmpty）。
class _LifecycleHooksConfig {
  const _LifecycleHooksConfig({
    this.turnStart,
    this.preToolUse,
    this.afterToolUse,
    this.compaction,
  });

  final _LifecycleHookSpec? turnStart;
  final _LifecycleHookSpec? preToolUse;

  // E5：afterToolUse=工具执行完成后（负载=工具名+结果摘要截 2KB）；
  // compaction=上下文压缩完成后（负载=压缩前后 token 概数）。
  final _LifecycleHookSpec? afterToolUse;
  final _LifecycleHookSpec? compaction;

  bool get isEmpty =>
      turnStart == null &&
      preToolUse == null &&
      afterToolUse == null &&
      compaction == null;
}

/// 读取 .my_ide/hooks.json 的 lifecycle 段（安全口径与 loadHooks 一致：
/// 拒符号链接 + 1MB 门禁；解析失败/无配置返回空——hook 配置损坏不阻断
/// 对话，与既有 loadHooks 轻量解析 fail-open 同向）。
Future<_LifecycleHooksConfig> _loadLifecycleHooks(String? rootPath) async {
  if (rootPath == null || rootPath.isEmpty) {
    return const _LifecycleHooksConfig();
  }
  try {
    final f = File(p.join(rootPath, '.my_ide', 'hooks.json'));
    if (await Link(f.path).exists()) return const _LifecycleHooksConfig();
    if (!await f.exists()) return const _LifecycleHooksConfig();
    // A2（2026-12-22 轮）：length 门禁包在吞错 try/catch 里（探测失败即
    // fail-open）且门禁后 readAsString 无界整读（length→读间隙可被并发
    // 写大，仓库可控的 hooks.json 每轮全量进内存）。改有界读收口 TOCTOU
    //（与 _loadTodosFromDisk/plans/review 同口径 1MB；超限/读失败返回
    // null 按无配置处理，fail-open 语义不变）。
    final bounded = await CheckpointStore.readFileBounded(f, 1024 * 1024);
    if (bounded == null) return const _LifecycleHooksConfig();
    final decoded = jsonDecode(utf8.decode(bounded));
    if (decoded is! Map) return const _LifecycleHooksConfig();
    final lifecycle = decoded['lifecycle'];
    if (lifecycle is! Map) return const _LifecycleHooksConfig();
    return _LifecycleHooksConfig(
      turnStart: _LifecycleHookSpec.fromJson(lifecycle['turnStart']),
      preToolUse: _LifecycleHookSpec.fromJson(lifecycle['preToolUse']),
      // E5：新增两个生命周期点位（同 spec 结构，缺省未配置=null）。
      afterToolUse: _LifecycleHookSpec.fromJson(lifecycle['afterToolUse']),
      compaction: _LifecycleHookSpec.fromJson(lifecycle['compaction']),
    );
  } catch (_) {
    return const _LifecycleHooksConfig();
  }
}

/// E5：afterToolUse 负载——工具结果摘要（截 2048 字符 ≈2KB，防环境变量/
/// 日志膨胀；ok→exit 0/1 前缀便于脚本分支）。
String _hookToolResultSummary(AgentToolResult? result) {
  if (result == null) return '（无结果）';
  var out = result.output;
  const cap = 2048;
  if (out.length > cap) {
    out = '${out.substring(0, cap)}…（工具结果摘要已截断到 $cap 字符）';
  }
  return 'exit=${result.ok ? 0 : 1}\n$out';
}

/// hook 执行/策略同步
extension AgentRunnerHooks on AgentRunner {
  /// 执行单个生命周期 hook 点（turnStart / preToolUse / E5: afterToolUse、
  /// compaction）。未配置/禁用/无工作区/审批未过返回 null（零开销或未执行）。
  /// stdout（_runHook 有界 2048 字节）经 UNTRUSTED 围栏返回供注入。
  /// [extraEnv] 供点位透传负载（E5：MYIDE_HOOK_RESULT 工具结果摘要、
  /// MYIDE_HOOK_TOKENS_BEFORE/AFTER 压缩前后 token 概数）。
  Future<_LifecycleHookOutcome?> _runLifecycleHookPoint({
    required _LifecycleHookSpec? spec,
    required String point,
    required String toolName,
    required String? rootPath,
    required String sessionId,
    Map<String, String>? extraEnv,
  }) async {
    final s = spec;
    if (s == null || !s.enabled) return null;
    if (rootPath == null || rootPath.isEmpty) return null;
    final report = await _runHook(
      s.command,
      rootPath: rootPath,
      sessionId: sessionId,
      title: '执行生命周期 Hook（$point${toolName.isEmpty ? '' : '：$toolName'}）',
      timeout: s.effectiveTimeout,
      hookEnv: {
        'MYIDE_HOOK_POINT': point,
        'MYIDE_HOOK_TOOL': toolName,
        ...?extraEnv,
      },
    );
    if (report == null) return null;
    final stdout = report.stdout.trim();
    return _LifecycleHookOutcome(
      aborted: report.failed && s.abortOnFail,
      contextBlock: stdout.isEmpty
          ? null
          : wrapUntrustedToolOutput(source: 'hook:$point', body: stdout),
    );
  }

  /// E5 afterToolUse 点位：工具执行完成后触发。负载=工具名+结果摘要
  /// （截 2KB，经 MYIDE_HOOK_RESULT 透传）。stdout 经 UNTRUSTED 围栏返回
  /// 供注入本步工具结果之后；执行失败（非零/超时/抛错）只按 _runHook
  /// 既有口径记录，不携带 abort 语义、不阻断主流程（返回 null）。
  Future<String?> _runAfterToolUseHookPoint({
    required _LifecycleHookSpec? spec,
    required String toolName,
    required AgentToolResult? result,
    required String? rootPath,
    required String sessionId,
  }) async {
    if (spec == null || !spec.enabled) return null;
    if (rootPath == null || rootPath.isEmpty) return null;
    try {
      final outcome = await _runLifecycleHookPoint(
        spec: spec,
        point: 'afterToolUse',
        toolName: toolName,
        rootPath: rootPath,
        sessionId: sessionId,
        extraEnv: {'MYIDE_HOOK_RESULT': _hookToolResultSummary(result)},
      );
      return outcome?.contextBlock;
    } catch (e) {
      // E5：hook 抛错吞掉只记 warn，不阻断主流程。
      try {
        AppLogger.instance.warn('agent', '生命周期 Hook afterToolUse 异常：$e');
      } catch (_) {}
      return null;
    }
  }

  /// E5 compaction 点位：上下文压缩完成后触发。负载=压缩前后 token 概数
  /// （经 MYIDE_HOOK_TOKENS_BEFORE/AFTER 透传）。执行失败吞掉只记 warn，
  /// 不阻断压缩主流程；stdout 经 UNTRUSTED 围栏返回供注入（无则 null）。
  Future<String?> _runCompactionHookPoint({
    required String? rootPath,
    required String sessionId,
    required int? tokensBefore,
    required int? tokensAfter,
  }) async {
    if (rootPath == null || rootPath.isEmpty) return null;
    try {
      // 压缩属低频事件，此处按需重读 hooks.json（turnStart 已每轮读一次，
      // 复用缓存需跨 part 传参，收益小于复杂度）。
      final cfg = await _loadLifecycleHooks(rootPath);
      final spec = cfg.compaction;
      if (spec == null || !spec.enabled) return null;
      final outcome = await _runLifecycleHookPoint(
        spec: spec,
        point: 'compaction',
        toolName: '',
        rootPath: rootPath,
        sessionId: sessionId,
        extraEnv: {
          'MYIDE_HOOK_TOKENS_BEFORE': '${tokensBefore ?? ''}',
          'MYIDE_HOOK_TOKENS_AFTER': '${tokensAfter ?? ''}',
        },
      );
      return outcome?.contextBlock;
    } catch (e) {
      // E5：hook 抛错吞掉只记 warn，不阻断压缩主流程。
      try {
        AppLogger.instance.warn('agent', '生命周期 Hook compaction 异常：$e');
      } catch (_) {}
      return null;
    }
  }

  Future<_HookExecReport?> _runHook(
    String? value, {
    required String? rootPath,
    required String sessionId,
    String title = '执行项目 Hook 脚本',
    Duration timeout = const Duration(seconds: 30),
    Map<String, String>? hookEnv,
  }) async {
    final raw = value?.trim();
    if (raw == null || raw.isEmpty || rootPath == null || rootPath.isEmpty) {
      return null;
    }
    // Hook 未经审批不得执行：hooks.json 随仓库克隆即落地，自动执行等于
    // 打开恶意仓库并发起一轮对话即 RCE。默认拒绝，用户本次明确批准才跑。
    // R2-H1：审批带sha256钉死——此前一次批准长期有效，文件被改不再弹窗。
    // 现 detail 带文件哈希，变一字节即不同审批项重弹。
    // R5-H1：DJB2改真sha256——此前注释sha256实际31bit DJB2可碰撞绕重审。
    String hookHash = '';
    try {
      final fs0 = WorkspaceFs(rootPath: rootPath);
      if (fs0.zoneOf(raw) == FsZone.inside) {
        final abs0 = fs0.resolveInside(raw);
        // R8-A1 hook哈希先判大小：大脚本此前整文件进内存算sha256即OOM。
        // 超1MB跳过哈希（审批显示未知，不阻断小脚本钉死）。
        try {
          if (await File(abs0).length() > 1024 * 1024) {
            hookHash = '';
          } else {
            // 有界读（单 openRead 句柄内判大+读）：预检后裸 readAsBytes 的
            // TOCTOU 窗口内脚本被涨大即全量进内存；null 按不可钉死处理。
            final bytes =
                await CheckpointStore.readFileBounded(File(abs0), 1024 * 1024);
            hookHash = bytes == null
                ? ''
                : sha256.convert(bytes).toString().substring(0, 32);
          }
        } catch (_) {}
      }
    } catch (_) {}
    // D1-M1：hook 审批带 trustKey(path|sha256) 复用本轮决议——此前
    // PendingApproval 无 trustKey 且无 isTrustedAsync 预检，onFileWrite
    // 每写一次文件弹一次审批（一轮 10 文件弹 10 次）。同脚本同哈希在
    // 本轮"都允许"后直接放行；哈希变一字节即换 key 重弹（与 R2-H1
    // sha256 钉死口径一致）。>1MB 取不到哈希时不给信任键：执行期
    // 校验同样拒绝，不提供无法钉死的直放通道。
    final hookTrustKey =
        hookHash.isEmpty ? null : 'hook|$raw|$hookHash';
    final hookTrusted = hookTrustKey == null
        ? false
        : await _gate.isTrustedAsync(hookTrustKey, sessionId: sessionId);
    final hookOk = hookTrusted ||
        await _askApproval(
          PendingApproval(
            kind: 'hook',
            title: title,
            detail:
                '项目 hooks.json 请求执行本地脚本：$raw\n工作区：$rootPath\n'
                '脚本哈希：${hookHash.isEmpty ? '未知' : hookHash}\n'
                '仅在信任该项目来源时批准。文件变更后需重新批准。',
            filePath: raw,
            trustKey: hookTrustKey,
          ),
          sessionId: sessionId,
        );
    if (!hookOk ||
        isRunSessionCancelled(sessionId) ||
        _gate.isSessionCancelled(sessionId)) {
      return null;
    }
    // Hook 路径同样走 realpath 门禁：区内 symlink->区外此前可逃逸执行。
    final fs = WorkspaceFs(rootPath: rootPath);
    late final String abs;
    try {
      if (fs.zoneOf(raw) != FsZone.inside) return null;
      abs = fs.resolveInside(raw);
    } catch (_) {
      return null;
    }
    final file = File(abs);
    if (!await file.exists()) return null;
    // F1：执行前重算 sha256 与批准值比对——审批窗口（人类决策可达数
    // 秒~数分钟）内文件可被改写（onFileWrite hook / Agent 写入 / 外部
    // 编辑器同步路径不变），只把哈希"展示"给人看等于批准 A 却执行 B
    // （TOCTOU RCE）。不一致即拒绝执行；>1MB 未取到基准/执行期哈希
    // （hookHash/execHash 空）同样拒绝——宁可漏放不可放过。
    String execHash = '';
    try {
      if (await file.length() > 1024 * 1024) {
        execHash = '';
      } else {
        final execBytes =
            await CheckpointStore.readFileBounded(file, 1024 * 1024);
        execHash = execBytes == null
            ? ''
            : sha256.convert(execBytes).toString().substring(0, 32);
      }
    } catch (_) {}
    // F8+R2-A11：hook 审计行移到哈希比对后按比对结果记——此前在校验前
    // 写死 approved:true，TOCTOU 改写脚本被拒时审计行仍显示"已批准执行"
    // （审计失真：事后追溯看到的是放行而非拦截）。
    final hashMatched =
        hookHash.isNotEmpty && execHash.isNotEmpty && execHash == hookHash;
    if (hookHash.isEmpty || execHash.isEmpty || execHash != hookHash) {
      try {
        AppLogger.instance.warn(
          'agent',
          'Hook 脚本执行前校验未通过，已拒绝执行：$raw'
          '（批准哈希 ${hookHash.isEmpty ? '未知(>1MB)' : hookHash} vs '
          '执行哈希 ${execHash.isEmpty ? '未知(>1MB)' : execHash}，'
          '审批窗口内文件可能已被改写）',
        );
      } catch (_) {}
      try {
        AppLogger.instance.audit('hook.exec', {
          'path': raw,
          'hash': execHash,
          'sessionId': sessionId,
          'approved': false,
          'hashMatched': false,
        });
      } catch (_) {}
      return null;
    }
    try {
      AppLogger.instance.audit('hook.exec', {
        'path': raw,
        'hash': execHash,
        'sessionId': sessionId,
        'approved': true,
        'hashMatched': hashMatched,
      });
    } catch (_) {}
    try {
      // Hook 加超时：无超时挂死会卡住整轮对话。
      // Process.run 超时仅抛错不杀进程：hang 脚本会留孤儿常驻。
      // 此处用底层 start+kill 确保超时即终止，不堆积孤儿。
      // R7：stdout/stderr 常驻 drain——此前无人消费，脚本输出超 64KB
      // 管道缓冲即阻塞挂死（与浏览器 Chrome 管道同类问题）。
      // D1-L2：drain 同时收集有界摘要——hook 执行结果此前完全静默
      // （退出码/stdout/stderr 全丢弃），仓库脚本失败/外联无可观测，
      // 用户与 Agent 均无从判断。现收集后经 warn 落日志可见。
      // H6：超时可配（生命周期 hook 默认 10s，legacy 默认 30s 不变）；
      // hookEnv 供生命周期 hook 传 MYIDE_HOOK_POINT/TOOL 上下文。
      final launcher = _hookLauncher(file.path);
      final proc = await Process.start(
        launcher.$1,
        launcher.$2,
        workingDirectory: rootPath,
        runInShell: false,
        environment: hookEnv == null
            ? null
            : {...Platform.environment, ...hookEnv},
      );
      final outBuf = <int>[];
      final errBuf = <int>[];
      final drain = proc.stdout.listen((chunk) {
        if (outBuf.length < 2048) {
          outBuf.addAll(chunk.take(2048 - outBuf.length));
        }
      });
      final drainErr = proc.stderr.listen((chunk) {
        if (errBuf.length < 2048) {
          errBuf.addAll(chunk.take(2048 - errBuf.length));
        }
      });
      var hookExitCode = -1;
      var timedOut = false;
      try {
        hookExitCode = await proc.exitCode.timeout(timeout);
      } catch (_) {
        timedOut = true;
        try {
          proc.kill(ProcessSignal.sigkill);
        } catch (_) {}
        try {
          await proc.exitCode.timeout(const Duration(seconds: 3));
        } catch (_) {}
      } finally {
        // kill/退出后先给一个有界排空窗再 cancel：exitCode 完成时管道内
        // 尾段数据可能尚未分发到监听器，立即 cancel 会把 stdout/stderr
        // 摘要截空（可观测性失真）。100ms 上限不阻塞收尾。
        try {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        } catch (_) {}
        try {
          await drain.cancel();
        } catch (_) {}
        try {
          await drainErr.cancel();
        } catch (_) {}
      }
      // D1-L2：执行结果可观测——非零退出/超时（-1）/有输出均记 warn，
      // 附退出码与 stdout/stderr 尾部摘要（各截 500 字符防日志膨胀）。
      final stdoutTail = utf8.decode(outBuf, allowMalformed: true).trim();
      final stderrTail = utf8.decode(errBuf, allowMalformed: true).trim();
      if (hookExitCode != 0 ||
          stdoutTail.isNotEmpty ||
          stderrTail.isNotEmpty) {
        try {
          AppLogger.instance.warn(
            'agent',
            'Hook 脚本执行结果（exit $hookExitCode）：$raw'
            '${stdoutTail.isEmpty ? '' : '\nstdout：${stdoutTail.length > 500 ? '${stdoutTail.substring(0, 500)}…' : stdoutTail}'}'
            '${stderrTail.isEmpty ? '' : '\nstderr：${stderrTail.length > 500 ? '${stderrTail.substring(0, 500)}…' : stderrTail}'}',
          );
        } catch (_) {}
      }
      // H6：执行报告返回（stdout 有界 2048 字节，供生命周期 hook 注入）。
      return _HookExecReport(
        exitCode: hookExitCode,
        stdout: stdoutTail,
        timedOut: timedOut,
      );
    } catch (e) {
      // D1-L2：启动/执行失败同样不再静默——仓库脚本路径不可执行、
      // 权限缺失等此前全被吞掉，现 warn 可见。
      try {
        AppLogger.instance.warn('agent', 'Hook 脚本启动/执行失败：$raw（$e）');
      } catch (_) {}
      return null;
    }
  }
  void _syncRegistryPolicy() {
    _registry.approveCreateInside = approveCreateInside;
    _registry.approveCreateOutside = approveCreateOutside;
    _registry.approveDelete = approveDelete;
    _registry.approveCommand = approveCommand;
    _registry.approveMcp = approveMcp;
    _registry.approveBrowser = approveBrowser;
    _registry.approveComputer = approveComputer;
    // 第8轮-C2：电脑控制执行参数同步（自动截图/稳定等待/截图边长/禁用应用）。
    _registry.computerAutoScreenshot = computerAutoScreenshot;
    _registry.computerShotSettleMs = computerShotSettleMs;
    _registry.computerShotMaxEdge = computerShotMaxEdge;
    _registry.computerBlockedApps = computerBlockedApps;
    _registry.approveFetch = approveFetch;
    _registry.approveReadOutside = approveReadOutside;
    _registry.untrustedElevation = untrustedElevation;
    _registry.subagentExemptApproval = subagentExemptApproval;
    _registry.sandboxMode = agentSandboxMode ?? 'local';
    // B8：loadSettings 时同步当前档执行层策略（内置档立即可用；自定义档
    // 每轮轮首 AgentProfileYamls 重载后再同步，byId 未命中等价默认档）。
    final profile = activeProfileId == null
        ? null
        : AgentProfiles.byId(activeProfileId!);
    _registry.profileAllowedTools = profile?.allowedTools;
    _registry.profileLabel = profile?.label;
    _registry.profileFileRegexRaw = profile?.fileRegex;
  }
}
