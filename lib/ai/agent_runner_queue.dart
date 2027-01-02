part of 'agent_runner.dart';
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
// 拆分说明：AgentRunner 原为单一 ChangeNotifier 子类，类内调用 notifyListeners()
// 合法；按功能拆为同库 part（扩展成员与类成员同库），调用点行为不变，
// 此处忽略"扩展内不得调用 protected 成员"的静态告警。

/// 追问队列与跟进轮
extension AgentRunnerQueue on AgentRunner {
  /// 该条排队文本是否由系统注入（lint 回注等），测试/观测用。
  /// 字段 [_systemInjectedQueueTexts] 在 AgentRunner 主类（extension 不能
  /// 声明实例字段）。
  @visibleForTesting
  bool isSystemInjectedQueueText(String text) =>
      _systemInjectedQueueTexts.contains(text);

  /// R-QUEUE-OBS：生产轮末 drain 直读桶，此 getter 供测试/观测用。
  @visibleForTesting
  bool get hasQueued =>
      pendingQueue.isNotEmpty ||
      _pendingQueuesBySession.values.any((q) => q.isNotEmpty);

  /// 指定会话的排队追问快照（只读）；空 sessionId 即默认桶。
  /// R-QUEUE-OBS：测试/观测用。
  @visibleForTesting
  List<String> pendingQueueOf(String sessionId) => sessionId.isEmpty
      ? List.unmodifiable(pendingQueue)
      : List.unmodifiable(
          _pendingQueuesBySession[sessionId] ?? const <String>[],
        );

  /// T-QUEUE：公开版排队快照（UI 排队条展示；与 pendingQueueOf 同数据）。
  List<String> queuedMessagesOf(String sessionId) => pendingQueueOf(sessionId);

  /// T-ROUND-CFG：排队条目的轮配置快照（与文本队列同下标；缺配条目为空）。
  /// 排队条据此标注"该条将用哪个模型/模式跑"，用户切换后所见即所得。
  List<QueuedTurnConfig> queuedConfigsOf(String sessionId) =>
      List<QueuedTurnConfig>.unmodifiable(
        _queuedTurnConfigsBySession[sessionId] ?? const <QueuedTurnConfig>[],
      );

  /// T-QUEUE：移除排队队列中的一条（用户在排队条上取消单条）。
  /// 返回是否移除成功（越界/空队 false）。随附图片按与 _trimQueue 同款
  /// 标记解析从图片桶头部同步裁掉，防文本走了图滞留错绑后续消息。
  bool dequeueMessage(String sessionId, int index) {
    final queue = sessionId.isEmpty
        ? pendingQueue
        : _pendingQueuesBySession[sessionId];
    if (queue == null || index < 0 || index >= queue.length) return false;
    final removed = queue.removeAt(index);
    // T-ROUND-CFG：配置快照与文本同行列——删条同步删对应位置，否则后续
    // 条目错位领取别人的模型/模式。
    final cfgs = _queuedTurnConfigsBySession[sessionId];
    if (cfgs != null && index < cfgs.length) cfgs.removeAt(index);
    final m = RegExp(r'（排队追问附 (\d+) 张图片').firstMatch(removed);
    final drop = int.tryParse(m?.group(1) ?? '') ?? 0;
    if (drop > 0 && sessionId.isNotEmpty) {
      _dropPendingImages(sessionId, drop);
    }
    // R3-A1 同口径：全局桶只清空不删键，分桶空即删键。
    if (queue.isEmpty && sessionId.isNotEmpty) {
      _pendingQueuesBySession.remove(sessionId);
      _queuedTurnConfigsBySession.remove(sessionId);
    }
    notifyListeners();
    return true;
  }

  /// T-QUEUE：按内容移除排队消息（排队条单条取消）。
  /// UI 持有的列表是上一帧快照：其间若轮末 drain 先取走了队首，
  /// 按下标删会误删另一条（用户点的是 A，消失的是 B）。按文本身份定位
  /// 即不受快照过期影响；同文本重复条目删首个，语义等价。
  bool dequeueMessageByText(String sessionId, String message) {
    final queue = sessionId.isEmpty
        ? pendingQueue
        : _pendingQueuesBySession[sessionId];
    if (queue == null) return false;
    final index = queue.indexOf(message);
    if (index < 0) return false;
    return dequeueMessage(sessionId, index);
  }

  /// T-QUEUE：清空指定会话排队队列（排队条「清空」入口）；返回清空条数。
  /// 连图片桶一并清空——滞留图片会在下次送消息时错绑（R20-A8 同源问题）。
  int clearQueue(String sessionId) {
    final queue = sessionId.isEmpty
        ? pendingQueue
        : _pendingQueuesBySession[sessionId];
    _queuedTurnConfigsBySession.remove(sessionId);
    if (queue == null || queue.isEmpty) return 0;
    final n = queue.length;
    queue.clear();
    if (sessionId.isNotEmpty) {
      _pendingQueuesBySession.remove(sessionId);
      _pendingImagesBySession.remove(sessionId);
      _pendingImageRefsBySession.remove(sessionId);
    }
    notifyListeners();
    return n;
  }

  /// 从会话图片/引用桶头部裁掉 [count] 张（与 _trimQueue 裁剪同口径）。
  void _dropPendingImages(String sessionId, int count) {
    final urls = _pendingImagesBySession[sessionId];
    if (urls != null && urls.isNotEmpty) {
      final next = urls.sublist(count.clamp(0, urls.length));
      if (next.isEmpty) {
        _pendingImagesBySession.remove(sessionId);
      } else {
        _pendingImagesBySession[sessionId] = next;
      }
    }
    final refs = _pendingImageRefsBySession[sessionId];
    if (refs != null && refs.isNotEmpty) {
      final next = refs.sublist(count.clamp(0, refs.length));
      if (next.isEmpty) {
        _pendingImageRefsBySession.remove(sessionId);
      } else {
        _pendingImageRefsBySession[sessionId] = next;
      }
    }
  }

  /// A4：指定会话的排队图片桶快照（只读）。测试/观测用——验证轮末
  /// drain 取尽文本后搁浅图片是否被清桶。
  @visibleForTesting
  List<String> pendingImagesOf(String sessionId) =>
      List.unmodifiable(_pendingImagesBySession[sessionId] ?? const <String>[]);

  /// 队列有界50：满后丢最旧保最新追问可用。
  /// B21：挤出未消费的最旧追问时留痕——静默丢弃用户完全不知道追问
  /// 被吞（尤其高频入队场景），至少日志可查。
  void _trimQueue(List<String> pendingQueue, {String sessionId = ''}) {    var trimmed = 0;
    // R20-A8：被挤出的排队文本按标记解析随附图片数，同步从头裁剪图片/引用
    // 桶——此前两桶独立截尾，文本条目被挤出后其图片滞留，轮末 drain 把
    // 旧图错绑到不相关消息（桶按 append 有序，前端即最旧）。
    var dropImgs = 0;
    while (pendingQueue.length > 50) {
      final dropped = pendingQueue.removeAt(0);
      // T-ROUND-CFG：挤出文本时同步挤出其配置快照，保持下标对齐。
      final cfgs = _queuedTurnConfigsBySession[sessionId];
      if (cfgs != null && cfgs.isNotEmpty) cfgs.removeAt(0);
      trimmed++;
      final m = RegExp(r'（排队追问附 (\d+) 张图片').firstMatch(dropped);
      if (m != null) dropImgs += int.tryParse(m.group(1)!) ?? 0;
    }
    if (dropImgs > 0 && sessionId.isNotEmpty) {
      final urls = _pendingImagesBySession[sessionId];
      if (urls != null && urls.isNotEmpty) {
        _pendingImagesBySession[sessionId] = urls.sublist(
          dropImgs.clamp(0, urls.length),
        );
        if (_pendingImagesBySession[sessionId]!.isEmpty) {
          _pendingImagesBySession.remove(sessionId);
        }
      }
      final refs = _pendingImageRefsBySession[sessionId];
      if (refs != null && refs.isNotEmpty) {
        _pendingImageRefsBySession[sessionId] = refs.sublist(
          dropImgs.clamp(0, refs.length),
        );
        if (_pendingImageRefsBySession[sessionId]!.isEmpty) {
          _pendingImageRefsBySession.remove(sessionId);
        }
      }
    }
    if (trimmed > 0) {
      AppLogger.instance.warn(
        'agent',
        '追问队列溢出：挤出 $trimmed 条未消费提问'
            '（会话 ${sessionId.isEmpty ? '默认桶' : sessionId}，上限 50，'
            '随挤图片 $dropImgs 张）',
      );
    }
  }

  /// 运行中追问入队：返回该会话队列长度。空文本直接忽略返回当前长度。
  /// R15R4：队列有界50——此前无限入队，幻觉循环高频 queue 即内存膨胀。
  /// T-ROUND-CFG：[config] 是该条追问的轮配置快照（用户按发送那一刻的
  /// 模型/模式），轮末 drain 时按它起跑下一轮；缺省条目沿用该 run 当前绑定。
  int queueMessage(
    String text, {
    String sessionId = '',
    QueuedTurnConfig config = QueuedTurnConfig.none,
    // SYS-NUDGE：Runner 自己生成的追问（写后自动校验回注等）置 true，
    // 轮末 drain 据此把该轮标为“系统续跑”，完成证据闸门不把其文本当
    // 用户要求（见 _systemInjectedQueueTexts 注释）。
    bool systemInjected = false,
  }) {
    final t = text.trim();
    // B18：store 已载入会话列表时才校验存在性——store 为空（项目未加载/
    // 测试直构造 Runner）时不拦，避免误丢合法入队；已载入而 id 不在表中
    // （已删除会话）即丢弃，防 dropSessionState 清理后桶被重建泄漏。
    if (sessionId.isNotEmpty) {
      final hasSessions = _chats.sessions.isNotEmpty;
      if (hasSessions && _chats.sessionById(sessionId) == null) {
        return 0;
      }
    }
    // 空 sessionId 入默认桶 pendingQueue；其余按会话分桶，取消互不牵连。
    final queue = sessionId.isEmpty
        ? pendingQueue
        : _pendingQueuesBySession.putIfAbsent(sessionId, () => <String>[]);
    if (t.isEmpty) return queue.length;
    // 重入去重按时间窗判，不按"队列里有没有同文本"判：同一发送动作若因
    // 快捷键双绑/回调重入被调两次，两次几乎同时到达，只留一条；而用户在
    // 上一轮跑的时候连点两次"继续"间隔远超 400ms，两条都要留——此前按
    // 队列包含文本去重，于是排队条看起来"只能排一条"。
    final nowMicros = DateTime.now().microsecondsSinceEpoch;
    final lastAt = _recentTextEnqueueAt[t];
    if (lastAt != null &&
        nowMicros - lastAt < AgentRunner._enqueueReentryWindowMicros) {
      return queue.length;
    }
    _recentTextEnqueueAt[t] = nowMicros;
    if (_recentTextEnqueueAt.length > 16) {
      // 有界：只留最近的几条时刻（不按时间清理，容量到了丢最旧即可）。
      final oldest = _recentTextEnqueueAt.entries.reduce(
        (a, b) => a.value <= b.value ? a : b,
      );
      _recentTextEnqueueAt.remove(oldest.key);
    }
    queue.add(text);
    if (systemInjected) {
      // 有界：队列本身 50 条上限，被挤出/消费的文本不必逐个清理（按文本
      // 身份判定，残留条目不会误命中），这里只防极端长跑无界增长。
      if (_systemInjectedQueueTexts.length > 200) {
        _systemInjectedQueueTexts.clear();
      }
      _systemInjectedQueueTexts.add(text);
    }
    // T-ROUND-CFG：配置快照与文本同下标（未带配置的条目补空位），
    // drain/dequeue/挤出都按同一位置对应删除。
    _queuedTurnConfigsBySession
        .putIfAbsent(sessionId, () => <QueuedTurnConfig>[])
        .add(config);
    _trimQueue(queue, sessionId: sessionId);
    notifyListeners();
    return queue.length;
  }

  /// 轮末消费本会话排队追问：取出最多 [AgentRunner._queuedFollowUpsPerTurn] 条按序
  /// 拼接为一条新用户消息，由调用方继续下一轮；队列为空返回 null。
  /// R3-A1：空会话同样消费全局桶——此前只读分桶，全局桶只写不消费，
  /// hasQueued两桶都算致UI显示有排队但永远不跑。
  /// T-ROUND-CFG：同时带出这批条目的轮配置快照（取批首那条）——排队轮按
  /// 用户按发送时选的模型/模式起跑，而不是沿用上一轮的绑定。
  /// SYS-NUDGE：[systemInjected] 为 true 表示本批全部条目都是 Runner 自己
  /// 注入的续跑文本（如 lint 回注），该轮不得按“用户要求”判定完成证据；
  /// 混入任一条用户输入即按用户轮（保守口径，避免漏判真实要求）。
  ({String text, QueuedTurnConfig config, bool systemInjected})?
  _drainQueuedFollowUps(
    String sessionId, {
    bool singleEntry = false,
  }) {
    final queue = sessionId.isEmpty
        ? pendingQueue
        : _pendingQueuesBySession[sessionId];
    if (queue == null || queue.isEmpty) return null;
    // A12-补：singleEntry 供轮末硬路由逐条消费队首硬命令——多条合并批
    // 会使硬路由整体失配（'/compact\n\n/compact' 被当普通文本直送模型）。
    final take = singleEntry
        ? 1
        : (queue.length > AgentRunner._queuedFollowUpsPerTurn
              ? AgentRunner._queuedFollowUpsPerTurn
              : queue.length);
    final batch = queue.sublist(0, take);
    // T-QUEUE-BOUNDARY：多条追问合并成一条 user 消息时保留条目边界。
    // 此前直接 `join('\n\n')`：模型看到的是一大段没有分界的文本，实际
    // 上这是用户在上一轮跑的时候分几次补发的不同要求——实测容易只回应
    // 最后一段（"没听懂我前面说的"）。编号后每条独立可指，且与用户自己
    // 在气泡里看到的内容一致。
    var merged = take <= 1
        ? (batch.isEmpty ? '' : batch.first)
        : [
            for (var i = 0; i < batch.length; i++) '（${i + 1}）${batch[i]}',
          ].join('\n\n');
    // SYS-NUDGE：判定这批是否全系统注入（必须先于 removeRange 取值）。
    final batchSystem = queue
        .sublist(0, take)
        .every(_systemInjectedQueueTexts.contains);
    queue.removeRange(0, take);
    // T-ROUND-CFG：按同一范围取走配置快照，批首即本轮的生效配置。
    final cfgs = _queuedTurnConfigsBySession[sessionId];
    var batchConfig = QueuedTurnConfig.none;
    if (cfgs != null && cfgs.isNotEmpty) {
      final end = take.clamp(0, cfgs.length);
      if (end > 0) batchConfig = cfgs.first;
      cfgs.removeRange(0, end);
    }
    // R3-A2：图片标记与实际桶对齐——入队时文本写的是当次张数，
    // 但两桶截尾保最新20，旧图被丢后文本仍宣称 N 张。轮末按本会话
    // 实际留存张数重写标记，文本与续传数量一致不再对不上。
    final pendingImgs = _pendingImagesBySession[sessionId];
    if (pendingImgs != null && pendingImgs.isNotEmpty) {
      final actual = pendingImgs.length;
      // A9：正则放宽为 `（排队追问附 \d+ 张图片[^）]*）`——入队/续传路径
      // 把标记改写成"…将在本轮结束后随下一条消息续传）"变体（与
      // 精确文案"已随本轮图片续传"不一致），此前精确正则匹配不上即无法
      // 剥离/重写，截尾后文不对图。
      merged = merged.replaceAllMapped(
        RegExp(r'（排队追问附 \d+ 张图片[^）]*）'),
        (m) => '（排队追问附 $actual 张图片，已随本轮图片续传）',
      );
    }
    // R3-A1续：全局桶是final列表只清空不删键，分桶空即删键。
    if (queue.isEmpty && sessionId.isNotEmpty) {
      _pendingQueuesBySession.remove(sessionId);
    }
    if (sessionId.isNotEmpty &&
        (_queuedTurnConfigsBySession[sessionId]?.isEmpty ?? false)) {
      _queuedTurnConfigsBySession.remove(sessionId);
    }
    notifyListeners();
    return (
      text: merged,
      config: batchConfig,
      systemInjected: batchSystem && take > 0,
    );
  }

  /// 排队追问统一在 run 循环轮末由 [_drainQueuedFollowUps] 消费，
  /// 不在工具边界中途注入当前回合（对齐 Trae / Codex 排队口径）。
}
