part of 'agent_tools.dart';

/// 同文件写串行队列
extension AgentToolsWriteChains on AgentTools {
  /// B3：restore 在途等待的公开关口——编辑器保存/自动保存直调
  /// AgentTools.serializeFileWrites 无法携带实例探针，UI 落盘前调本关口
  /// 与 Agent 写盘（_serializeFileWrite.gated）同口径排队等在途 restore，
  /// 保存 rename 不再落在恢复中点覆盖恢复结果 / 打失 Redo 基线。
  /// busy 探针未注入（无 CheckpointScope 的旧测试/独立预览页）直接放行；
  /// 超时抛 StateError，由调用方按"保存推迟失败"处理，不静默落盘。
  static Future<void> waitForNoRestoreGate({
    required bool Function()? restoreBusy,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final busy = restoreBusy;
    if (busy == null || !busy()) return;
    final deadline = DateTime.now().add(timeout);
    DateTime? quietSince;
    while (true) {
      if (!DateTime.now().isBefore(deadline)) {
        throw StateError('版本恢复进行中，写盘已推迟避免丢写：请稍后重试');
      }
      if (busy()) {
        quietSince = null;
      } else {
        quietSince ??= DateTime.now();
        if (DateTime.now().difference(quietSince) >=
            const Duration(milliseconds: 200)) {
          return;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// 实例便捷封装：按 rootPath+rel 算规范化绝对路径后串行。
  /// 锁键用 realpath 消别名：词法不同的 symlink/大小写别名指向同一文件时
  /// 必须同键，否则并行双写绕过串行直接互盖。
  Future<T> _serializeFileWrite<T>(List<String> rels, Future<T> Function() fn) {
    // R5-07：键单源——直出canonical键，不再此地双算realpath+归一，
    // 此前与serializeFileWrites内canonical双算口径分裂即互盖。
    // R1-F1：写盘统一关口等restore——直调execute()不再绕过互斥。
    // 超时按失败结果返回（不抛错）：调用方按Result口径处理，与
    // ToolRegistry层"版本恢复进行中"失败返回同口径。
    // B3：等待逻辑收口到公开关口 waitForNoRestoreGate（编辑器保存复用
    // 同一口径），探针齐备且在途时排队，超时抛错语义不变。
    Future<T> gated() async {
      final busy = restoreBusyCheck;
      final gen = restoreGenCheck;
      if (busy != null && gen != null) {
        await AgentToolsWriteChains.waitForNoRestoreGate(restoreBusy: busy);
      }
      return fn();
    }

    final keys = rels
        .map((r) {
          try {
            final abs = p.normalize(p.isAbsolute(r) ? r : p.join(rootPath, r));
            return AgentTools.canonicalFileKey(abs);
          } catch (_) {
            return '';
          }
        })
        .where((e) => e.isNotEmpty)
        .toList();
    if (keys.isEmpty) return gated();
    return AgentTools.serializeFileWrites(keys, gated);
  }
  /// [storeKey] 为待办桶键（会话桶 `s:<sid>` / 根桶 `r:<root>`，见
  /// agent_tools_todos._todoStoreKey）——按桶串行：同会话写互斥，
  /// 不同会话写不同文件互不等待（此前全按 root 串行，多对话并行
  /// 维护各自清单时无辜互等）。
  Future<T> _serializeTodoWrite<T>(String storeKey, Future<T> Function() fn) {
    // R11R4：与 AgentTools.serializeFileWrites 同口径自动清链——此前只增不删，
    // 进程常驻下 AgentTools._todoWriteChains 按 key 无界膨胀；完成后无后排即删 key。
    // R1-T5：链必须含fn体——此前prev.then((_) {})只排哨兵不排fn，
    // Future.wait双写并发同时进fn致load→merge→save互盖丢b。
    // 现tail为本次fn完成 future，后排await prev即等本次fn落盘。
    // R2-2：超时fail-closed与文件链同口径——此前超时打日志后放行进fn，
    // 网络盘卡住时连续两次todo_write可与前排load→merge→save并发互盖丢todo。
    // 现30s只告警仍串行等队头，后排阻塞不互盖。
    final key = storeKey;
    final prev = AgentTools._todoWriteChains[key] ?? Future<void>.value();
    final completer = Completer<T>();
    // 与文件链同口径：链尾独立 settle 信号（见 agent_tools.dart A3），
    // 硬超时只向调用方报错，链尾等本项 fn 真实 settle 后才完成。
    final settled = Completer<void>();
    final tail = settled.future;
    AgentTools._todoWriteChains[key] = tail;
    // R-CHAIN-TIMER：同上，改可取消 Timer。
    final warnTimer = Timer(const Duration(seconds: 30), () {
      if (!completer.isCompleted) {
        AppLogger.instance.error(
          'todochain',
          'todo链前排等待超时(30s)，仍串行等待避免互盖',
          null,
        );
      }
    });
    // A11：队头硬上限（与文件链共用 writeChainHeadCapForTest，默认 120s）
    // ——只裁队头等待，不裁自身 fn。队头永不完成时排队写报错兜底而非
    // 永久阻塞；超时一并摘除死队头登记（其自身 finally 的 identical 守卫
    // 不会误删新登记）。
    final headGate = Completer<void>();
    final hardTimer = Timer(AgentTools.writeChainHeadCapForTest, () {
      if (headGate.isCompleted) return;
      warnTimer.cancel();
      final cur = AgentTools._todoWriteChains[key];
      if (identical(cur, tail) || identical(cur, prev)) {
        AgentTools._todoWriteChains.remove(key);
      }
      AppLogger.instance.error(
        'todochain',
        'todo链队头等待超硬上限，排队写报错兜底',
        null,
      );
      headGate.completeError(
        StateError(
          'todo写链队头等待超硬上限'
          '(${AgentTools.writeChainHeadCapForTest.inSeconds}s)，已中止排队写避免永久阻塞',
        ),
      );
    });
    unawaited(headGate.future.catchError((_) {}));
    prev.then((_) {
      if (!headGate.isCompleted) headGate.complete();
    });
    unawaited(headGate.future.then((_) async {
      try {
        completer.complete(await fn());
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        if (!settled.isCompleted) settled.complete();
        warnTimer.cancel();
        hardTimer.cancel();
        final cur = AgentTools._todoWriteChains[key];
        if (identical(cur, tail)) AgentTools._todoWriteChains.remove(key);
      }
    }, onError: (Object e, StackTrace st) {
      warnTimer.cancel();
      hardTimer.cancel();
      if (!settled.isCompleted) settled.complete();
      completer.completeError(e, st);
    }));
    return completer.future;
  }
}
