part of 'agent_tools.dart';

/// 后台命令任务
extension AgentToolsBackground on AgentTools {
  /// B6：命令输出 Artifact 化——环形缓冲只保留尾部 2000 行入上下文，
  /// 被裁掉的头部此前永久丢失（构建/测试长日志无法回看）。超阈值时把
  /// 全量缓冲落盘 `.my_ide/artifacts/时间戳-序号.log`（.my_ide 不进版本
  /// 快照与 touchedFiles），输出附路径供 read_file 按需检索。
  /// 落盘失败不阻断命令结果（吞错返回 null）。
  Future<String?> _maybeSaveOutputArtifact({
    required String command,
    required ForegroundOutputRing stdout,
    required ForegroundOutputRing stderr,
  }) async {
    try {
      final overflow = stdout.fullOverflow || stderr.fullOverflow;
      final totalBytes = stdout.fullLength + stderr.fullLength;
      // 环形截断（>2000 行）但全量缓冲没溢出也值得保存：头部行在上下文里已看不到。
      final worthSaving =
          overflow ||
          stdout.isTruncated ||
          stderr.isTruncated ||
          totalBytes > AgentTools._artifactMinBytes;
      if (!worthSaving) return null;
      final dir = Directory(p.join(rootPath, '.my_ide', 'artifacts'));
      await dir.create(recursive: true);
      final name =
          '${DateTime.now().millisecondsSinceEpoch}-${_artifactSeq++}.log';
      final f = File(p.join(dir.path, name));
      final buf = BytesBuilder(copy: false);
      buf.add(utf8.encode('\$ $command\n'));
      // B5：takeFull 前缓存长度——takeFull 清空全量缓冲，此前提示语
      // 读 fullLength 恒 0B，artifact 摘要失真误导排查。
      final stdoutLen = stdout.fullLength;
      final stderrLen = stderr.fullLength;
      buf.add(stdout.takeFull());
      buf.add(utf8.encode('\n[stderr]\n'));
      buf.add(stderr.takeFull());
      // A20：artifact 原子落盘（tmp+flush+rename）——此前 writeAsBytes 直接写，
      // 崩溃留半写日志，read_file 回读时误导排查。
      await _writeBytesAtomic(f, buf.takeBytes());
      final rel = '.my_ide/artifacts/$name';
      return '完整输出已落盘：$rel（stdout ${stdoutLen}B + stderr ${stderrLen}B'
          '${overflow ? '，超出 8MB 缓冲上限仅保留前 8MB' : ''}）。'
          '可用 read_file 读取该文件按需检索完整日志。';
    } catch (_) {
      return null;
    }
  }

  /// D2-8：在途（未结束）后台任务是否存在，供写前冲突检查做快速短路。
  /// 常驻终端同样计入：在途终端会话可能随时经 terminal_write 改盘，
  /// 此前只查 run_command 后台任务，终端写入后紧跟 edit 会静默覆盖。
  bool get hasRunningBackgroundTasks =>
      _bgTasks.values.any((t) => !t.finished) || terminals.sessions.isNotEmpty;

  /// 后台长任务：start 后立即返回 taskId，用 poll_task 轮询/kill。
  Future<AgentToolResult> _startBackgroundCommand(
    String command, {
    SafeCommandInvocation? safe,
    List<String>? dockerArgs,
    required Duration timeout,
    required String sessionId,
  }) async {
    final id = 'bg-${DateTime.now().millisecondsSinceEpoch}-${_bgSeq++}';
    final startedAt = DateTime.now();
    // A2：快照入降级 try——此前在 try 外，快照 IO 异常穿透整轮 catch，
    // 把一次工具失败折叠成整轮"请求失败"。失败按空基线降级（无基线时
    // touchedFiles 探测退化为保守冲突口径），命令仍照常执行。
    Map<String, String> before = const {};
    try {
      before = await _snapshotWorkspace();
    } catch (e) {
      // A2：降级留痕——空基线继续执行命令（无基线时 touchedFiles 探测退化
      // 为保守冲突口径），快照失败不再静默无观测。
      try {
        AppLogger.instance.warn('command', '工作区快照失败，后台命令按空基线降级：$e');
      } catch (_) {}
    }
    try {
      // A7：区内重定向命令必须经 shell 以原文执行（argv 直跑会丢重定向）。
      final wrapped = dockerArgs;
      final viaShell =
          wrapped == null && (safe == null || safe.redirectCommand != null);
      final proc = await _processManager.start(
        wrapped != null
            ? wrapped.first
            : (viaShell ? AgentTools._shellExecutable : safe!.executable),
        wrapped != null
            ? wrapped.sublist(1)
            : (viaShell
                  ? AgentTools._shellArguments(command)
                  : safe!.arguments),
        workingDirectory: rootPath,
        // 后台任务同样独立成组，超时/kill 时整组终止不留孤儿。
        startNewSession: true,
        // A2-2：补传 sessionId——此前漏传致管理器 _sessionOf 登记空串，
        // terminateSession(sessionId) 杀不到后台进程，只能等任务自身
        // 300s 超时或 terminateAll；与前台 _runCommand:4469 口径对齐。
        sessionId: sessionId,
      );
      final task = _BackgroundTask(
        id: id,
        command: command,
        process: proc,
        snapshotBefore: before,
        sessionId: sessionId,
        workspace: rootPath,
        startedAt: startedAt,
      );
      _bgTasks[id] = task;
      task.timeoutTimer = Timer(timeout, () async {
        if (task.finished) return;
        task.appendErr('命令执行超时（${timeout.inSeconds}s），已终止进程树');
        try {
          await _processManager
              .terminate(proc)
              .timeout(const Duration(seconds: 10));
        } catch (_) {}
        var code = task.exitCode;
        try {
          code = await proc.exitCode.timeout(const Duration(seconds: 3));
        } catch (_) {}
        await task.drainOutput();
        task.exitCode = code;
        _finishBackgroundTask(id);
      });
      // 输出流式追加到内存环（上限 2000 行），退出时算 touchedFiles。
      // 容错解码与前台命令/终端侧对齐：切包不再抛错丢输出。
      const bgDecoder = Utf8Decoder(allowMalformed: true);
      task.stdoutSub = proc.stdout
          .transform(bgDecoder)
          .listen(
            task.appendOut,
            onError: task.appendErr,
            onDone: () {
              if (!task.stdoutDone.isCompleted) task.stdoutDone.complete();
            },
          );
      task.stderrSub = proc.stderr
          .transform(bgDecoder)
          .listen(
            task.appendErr,
            onError: task.appendErr,
            onDone: () {
              if (!task.stderrDone.isCompleted) task.stderrDone.complete();
            },
          );
      proc.exitCode.then((code) async {
        // A2：先排空尾部输出再置 exitCode——若先置 exitCode，poll_task
        // 会在 drain 完成前看到"已退出"但 outputLines 尚空，尾部输出丢失。
        await task.drainOutput();
        task.exitCode = code;
        _finishBackgroundTask(id);
      });
      return AgentToolResult(
        ok: true,
        output:
            '已后台启动 $id：\$ $command\n'
            '用 poll_task 查输出（taskId=$id），kill=true 可结束。',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '后台启动失败：$e');
    }
  }

  void _finishBackgroundTask(String id) {
    final task = _bgTasks[id];
    if (task == null || task.finished) return;
    task.finished = true;
    task.timeoutTimer?.cancel();
    try {
      task.stdoutSub?.cancel();
    } catch (_) {}
    try {
      task.stderrSub?.cancel();
    } catch (_) {}
    task.stdoutSub = null;
    task.stderrSub = null;
    _evictOldFinishedTasks(id);
    _diffSnapshot(task.snapshotBefore)
        .then((touched) {
          task.touchedFiles = touched;
        })
        .catchError((_) {});
  }

  /// 已结束任务只保留最近 20 个：snapshotBefore+outputLines+Process 常驻
  /// 会无限增长。B3：kill 路径此前直接置 finished 绕过本淘汰（且
  /// _finishBackgroundTask 对 finished 早退），被杀任务永久滞留 _bgTasks。
  void _evictOldFinishedTasks(String justFinishedId) {
    if (_bgTasks.length <= 20) return;
    final finishedIds = _bgTasks.entries
        .where((e) => e.value.finished && e.key != justFinishedId)
        .map((e) => e.key)
        .toList();
    final overflow = _bgTasks.length - 20;
    for (var i = 0; i < overflow && i < finishedIds.length; i++) {
      _bgTasks.remove(finishedIds[i]);
    }
  }

  /// poll_task：查输出尾部 / kill 结束；kill 后返回改动文件。
  Future<AgentToolResult> pollTask(
    Map<String, dynamic> args, {
    String sessionId = '',
  }) async {
    final id = '${args['taskId'] ?? ''}'.trim();
    if (id.isEmpty) {
      return AgentToolResult(ok: false, output: 'taskId 不能为空');
    }
    final task = _bgTasks[id];
    // R6：同时校验 workspace——跨项目复用同 chat（同 sessionId）可 poll
    // 他区任务输出。此前只验 sessionId。
    if (task == null ||
        task.sessionId != sessionId ||
        task.workspace != rootPath) {
      return AgentToolResult(ok: false, output: '后台任务不存在：$id');
    }
    // B5：等待语义——wait=true 时阻塞至任务结束或 waitSeconds（默认 30，
    // 上限 120）超时；超时不终止进程（后台任务自身超时器兜底），落回
    // 常规输出读取，返回当前状态。
    if (args['wait'] == true && task.exitCode == null) {
      final waitSec = ((args['waitSeconds'] as num?)?.toInt() ?? 30).clamp(
        1,
        120,
      );
      try {
        final code = await task.process.exitCode.timeout(
          Duration(seconds: waitSec),
        );
        // A2：wait 路径先等流排空再置 exitCode——否则并发的 poll 会看到
        // "已退出"但此刻 outputLines 尚空，最后一块输出丢失。
        await task.drainOutput();
        task.exitCode = code;
        _finishBackgroundTask(id);
      } on TimeoutException {
        // 等待超时：不终止，返回已阶段输出（与 Claude Code 后台语义一致）。
      }
    }
    if (args['kill'] == true) {
      task.timeoutTimer?.cancel();
      try {
        await task.stdoutSub?.cancel();
      } catch (_) {}
      try {
        await task.stderrSub?.cancel();
      } catch (_) {}
      task.stdoutSub = null;
      task.stderrSub = null;
      // kill 加超时：进程无视 SIGTERM 时 exitCode 永久挂起，此前无兜底。
      try {
        await _processManager
            .terminate(task.process)
            .timeout(const Duration(seconds: 10));
      } catch (_) {}
      task.finished = true;
      try {
        task.exitCode ??= await task.process.exitCode.timeout(
          const Duration(seconds: 3),
        );
      } catch (_) {}
      // B3：kill 同样走收尾淘汰——否则被杀任务带快照/输出/Process
      // 句柄永久滞留 _bgTasks，长会话无界增长。
      _evictOldFinishedTasks(id);
      // R20-A6：kill 路径 _diffSnapshot 加 3s 兜底（与 dispose/终端 E13
      // 同口径）——快照扫描悬挂即 poll_task 永久挂死。
      final touched = await _diffSnapshot(
        task.snapshotBefore,
      ).timeout(const Duration(seconds: 3), onTimeout: () => const <String>[]);
      task.touchedFiles = touched;
      return AgentToolResult(
        ok: true,
        output:
            '已结束 $id（exit=${task.exitCode ?? '?'}），'
            '改动 ${touched.length} 个文件：${touched.take(10).join(', ')}',
        touchedFiles: touched,
      );
    }
    final tail = ((args['tail'] as num?)?.toInt() ?? 60).clamp(1, 200);
    // lines 为同步快照拷贝：同步段内无 await，不会被流回调交错。
    // tail 只限单次返回量，不当确认位：中间跳过的行不推进 deliveredLines，
    // 下次 poll 从跳过起点继续，不丢行（此前 sublist 取末尾 tail 行却
    // 把 deliveredLines 直接跳到 end，中间行永久丢失）。
    final lines = task.outputLines;
    final end = lines.length;
    final start = task.deliveredLines.clamp(0, end);
    final available = lines.sublist(start, end);
    final slice = available.length <= tail
        ? available
        : available.sublist(0, tail);
    task.deliveredLines = start + slice.length;
    final status = task.exitCode == null ? '运行中' : '已退出 exit=${task.exitCode}';
    final elapsed = DateTime.now().difference(task.startedAt).inSeconds;
    return AgentToolResult(
      ok: true,
      output:
          '$id $status（${elapsed}s，工作区 ${task.workspace}）：\$ ${task.command}\n'
          '${slice.isEmpty ? '（暂无新增输出）' : slice.join('\n')}',
      touchedFiles: task.touchedFiles,
    );
  }

  /// B5：后台任务完成通知（取即清，一次性）——已结束且未通知过的任务，
  /// 摘要+未送达输出尾部随通知送达（deliveredLines 同步推进，输出不丢不重：
  /// 通知已含的行 poll_task 不再重发，其余行仍可查）。运行中任务不打扰；
  /// 轮首由 Runner 注入（steer），用户/模型可继续指挥。
  String? takeBackgroundNotice({required String sessionId}) {
    final buf = StringBuffer();
    for (final task in _bgTasks.values) {
      if (task.sessionId != sessionId || task.workspace != rootPath) continue;
      if (!task.finished || task.noticeSent) continue;
      task.noticeSent = true;
      final lines = task.outputLines;
      final end = lines.length;
      final start = task.deliveredLines.clamp(0, end);
      final newLines = lines.sublist(start);
      // A1：只展示前 60 行时游标只能推进实际展示行数——此前直接推到 end，
      // 第 61 行起永久丢失；剩余行留给后续 poll_task。
      task.deliveredLines =
          start + (newLines.length < 60 ? newLines.length : 60);
      buf.writeln(
        '${task.id} 已完成（exit=${task.exitCode ?? '?'}）：\$ ${task.command}',
      );
      if (newLines.isNotEmpty) {
        buf.writeln(newLines.take(60).join('\n'));
        if (newLines.length > 60) {
          buf.writeln('…（其余 ${newLines.length - 60} 行用 poll_task 查看）');
        }
      }
    }
    final out = buf.toString().trimRight();
    return out.isEmpty ? null : out;
  }

  Future<void> disposeBackgroundTasks({
    String? sessionId,
    bool markSessionDisposed = false,
  }) async {
    // 按会话清理终端：sessionId 非空只杀本会话终端，他会话终端保留；
    // 空 sessionId=全局兜底（关窗/切项目），全清。
    // 此前无条件 disposeAll，并行下 A 取消把 B 的常驻终端一起杀掉。
    if (sessionId == null) {
      // A5：置位先行——dispose 与在途 execute 并发时，入口快速失败，
      // 不再有"清理进行中又被使用"的窗口。仅全局兜底路径置位：会话级
      // 清理若也置位，同工作区其他会话的 execute 会恒返"工具实例已释放"，
      // 单个会话取消误杀整个工具实例。
      _toolsDisposed = true;
      await terminals.disposeAll();
    } else {
      // A7：仅终止性释放（子 Agent 宽限回收/endSession）登记已释放；
      // 普通取消（cancelSessionCommands）不登记——同会话可再开轮。
      if (markSessionDisposed) _disposedSessions.add(sessionId);
      for (final id in terminals.sessions.keys.toList()) {
        final s = terminals.sessions[id];
        if (s != null && s.ownerSessionId == sessionId) {
          // A15：补传 rootPath 做工作区归属校验——AgentTools 实例本就绑定
          // rootPath，同 sessionId 跨项目复用时缺省校验会误杀他区同名会话终端
          // （与 pollTask R6 跨区修复合口径）。
          await terminals.kill(
            id,
            rootPath: rootPath,
            ownerSessionId: sessionId,
          );
        }
      }
    }
    // R20-A5：会话级清理补工作区归属校验——此前只比 task.sessionId，
    // 同会话跨项目复用误杀他区后台任务（与 pollTask R6、终端 A15 同口径）。
    final tasks = _bgTasks.values
        .where(
          (task) =>
              sessionId == null ||
              (task.sessionId == sessionId &&
                  (rootPath.isEmpty || task.workspace == rootPath)),
        )
        .toList();
    for (final task in tasks) {
      task.timeoutTimer?.cancel();
      try {
        await task.stdoutSub?.cancel();
      } catch (_) {}
      try {
        await task.stderrSub?.cancel();
      } catch (_) {}
      task.stdoutSub = null;
      task.stderrSub = null;
      if (!task.finished) {
        // 关窗/切项目不阻塞：terminate+exitCode 都加超时，顽固进程直接丢弃。
        try {
          await _processManager
              .terminate(task.process)
              .timeout(const Duration(seconds: 5));
        } catch (_) {}
        task.finished = true;
        try {
          task.exitCode ??= await task.process.exitCode.timeout(
            const Duration(seconds: 2),
          );
        } catch (_) {}
        try {
          task.touchedFiles = await _diffSnapshot(
            task.snapshotBefore,
          ).timeout(const Duration(seconds: 3));
        } catch (_) {}
      }
      _bgTasks.remove(task.id);
    }
  }
}
