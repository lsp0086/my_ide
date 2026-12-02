part of 'agent_runner.dart';

/// 定时任务调度
extension AgentRunnerCron on AgentRunner {
  // A4：lastOrNull 读取入口已删——fire 一律按 job.sessionId 走
  // _resolveCronContext，多会话并行不再错跑最后开轮的会话。
  // S1-11：setter 收敛为非空——全库唯一赋值点（run 入口）恒传非空
  // _CronContext，null 清空分支是死代码，删除。
  set _cronContext(_CronContext v) {
    _cronContexts[v.sessionId] = v;
  }
  /// A4：按 job 归属解析 cron 上下文——绑定 sessionId 直接查桶；
  /// 未绑定（旧数据/未归属）仅在唯一桶时无歧义取用，多桶不猜 lastOrNull。
  _CronContext? _resolveCronContext(CronJob job) {
    final bound = job.sessionId.trim();
    if (bound.isNotEmpty) return _cronContexts[bound];
    return _cronContexts.length == 1 ? _cronContexts.values.first : null;
  }
  Future<void> _runCronJob(
    CronJob job,
    _CronContext context,
    SettingsStore settings,
  ) async {
    // A7：入口持局部引用——shutdown 在途时把 _cronScheduler 置 null，
    // 收尾 `_cronScheduler!.jobs` 对已置 null 的字段断言即 NPE（dispose
    // 后在途轮仍会走到收尾）。全程改用局部 final 引用，dispose 竞态
    // 不再抛空指针（jobs 读的是已 dispose 前捕获的调度器快照）。
    final sched = _cronScheduler;
    if (sched == null) return;
    await run(
      sessionId: context.sessionId,
      userText: job.prompt,
      provider: context.provider,
      model: context.model,
      rootPath: context.rootPath,
    );
    // I4：cron 后台任务完成发本地桌面通知（无窗口前台判定，完成即提示；
    // 开关 notifyDesktopEnabled 默认关，LocalNotifier 内部短路不触通道）。
    unawaited(
      LocalNotifier.instance.notifyCronJobDone(
        jobId: job.id,
        promptSnippet: _cronPromptSnippet(job.prompt),
      ),
    );
    // A4-3：收尾回灌判代——dispose 置 null 后，在途轮收尾此前仍以入口
    // 捕获的 sched.jobs 写盘，用户 dispose 前经 saveCronJob/removeCronJob
    // 的删除/修改被 dispose 前内存态覆写丢失（双 null 检查成 no-op）。
    // 仅当调度器仍为本轮入口捕获的同一实例时才回灌。
    if (identical(_cronScheduler, sched)) {
      await settings.setString(
        'agentCronJobs',
        CronJob.encodeList(sched.jobs),
      );
    }
    // 轮空后按序补跑排队任务：仍在途则留队等下一轮 finally 触发。
    if (_running || _drainingCron || _cronPending.isEmpty) return;
    _drainingCron = true;
    try {
      while (_cronPending.isNotEmpty && !_running) {
        final next = _cronPending.removeAt(0);
        // A4：入队时无上下文的 job 轮空时重解析（绑定查桶/唯一桶取用），
        // 仍无则丢弃（可观测），不再取 lastOrNull 错跑。
        final ctx = next.context ?? _resolveCronContext(next.job);
        if (ctx == null) {
          AppLogger.instance.warn(
            'agent',
            '定时任务无可用会话上下文，丢弃：${next.job.id}',
          );
          continue;
        }
        await run(
          sessionId: ctx.sessionId,
          userText: next.job.prompt,
          provider: ctx.provider,
          model: ctx.model,
          rootPath: ctx.rootPath,
        );
        // I4：排队补跑的 cron 任务完成同样通知（与直发路径同口径）。
        unawaited(
          LocalNotifier.instance.notifyCronJobDone(
            jobId: next.job.id,
            promptSnippet: _cronPromptSnippet(next.job.prompt),
          ),
        );
        // A4-3：同口径判代回灌。
        if (identical(_cronScheduler, sched)) {
          await settings.setString(
            'agentCronJobs',
            CronJob.encodeList(sched.jobs),
          );
        }
      }
    } finally {
      _drainingCron = false;
    }
  }
  List<CronJob> get cronJobs => _cronScheduler?.jobs ?? const [];

  /// I4：cron 完成通知正文——prompt 换行折叠为空格并按 rune 截到 80
  ///（substring 按 UTF-16 切会劈裂 emoji/代理对，与全库 clipRunes 同口径）。
  String _cronPromptSnippet(String prompt) {
    final flat = prompt.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.runes.length <= 80) return flat.isEmpty ? '（空指令）' : flat;
    final buf = StringBuffer();
    var n = 0;
    for (final r in flat.runes) {
      if (n >= 80) break;
      buf.writeCharCode(r);
      n++;
    }
    return '$buf…';
  }

  /// R1-5（测试可见）：cron 调度器句柄，供 debugFireScheduled 驱动排队回归。
  @visibleForTesting
  CronScheduler? get cronSchedulerForTest => _cronScheduler;
  Future<void> saveCronJob(CronJob job) async {
    _cronScheduler?.addOrUpdate(job);
    final settings = _settings;
    if (settings != null && _cronScheduler != null) {
      await settings.setString(
        'agentCronJobs',
        CronJob.encodeList(_cronScheduler!.jobs),
      );
    }
  }
  Future<void> removeCronJob(String id) async {
    _cronScheduler?.remove(id);
    final settings = _settings;
    if (settings != null && _cronScheduler != null) {
      await settings.setString(
        'agentCronJobs',
        CronJob.encodeList(_cronScheduler!.jobs),
      );
    }
  }
  Future<void> setCronJobEnabled(String id, bool enabled) async {
    _cronScheduler?.setEnabled(id, enabled);
    final settings = _settings;
    if (settings != null && _cronScheduler != null) {
      await settings.setString(
        'agentCronJobs',
        CronJob.encodeList(_cronScheduler!.jobs),
      );
    }
  }
}
