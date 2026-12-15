part of 'agent_runner.dart';
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
// 拆分说明：AgentRunner 原为单一 ChangeNotifier 子类，类内调用 notifyListeners()
// 合法；按功能拆为同库 part（扩展成员与类成员同库），调用点行为不变，
// 此处忽略"扩展内不得调用 protected 成员"的静态告警。

/// 追问队列与跟进轮
extension AgentRunnerQueue on AgentRunner {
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

  /// T-QUEUE：移除排队队列中的一条（用户在排队条上取消单条）。
  /// 返回是否移除成功（越界/空队 false）。随附图片按与 _trimQueue 同款
  /// 标记解析从图片桶头部同步裁掉，防文本走了图滞留错绑后续消息。
  bool dequeueMessage(String sessionId, int index) {
    final queue = sessionId.isEmpty
        ? pendingQueue
        : _pendingQueuesBySession[sessionId];
    if (queue == null || index < 0 || index >= queue.length) return false;
    final removed = queue.removeAt(index);
    final m = RegExp(r'（排队追问附 (\d+) 张图片').firstMatch(removed);
    final drop = int.tryParse(m?.group(1) ?? '') ?? 0;
    if (drop > 0 && sessionId.isNotEmpty) {
      _dropPendingImages(sessionId, drop);
    }
    // R3-A1 同口径：全局桶只清空不删键，分桶空即删键。
    if (queue.isEmpty && sessionId.isNotEmpty) {
      _pendingQueuesBySession.remove(sessionId);
    }
    notifyListeners();
    return true;
  }

  /// T-QUEUE：按内容移除排队消息（排队条单条取消）。
  /// UI 持有的列表是上一帧快照：其间若轮末 drain/steer 先取走了队首，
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

  /// A4：指定会话的排队图片桶快照（只读）。测试/观测用——验证 steer
  /// 取尽文本后搁浅图片是否被清桶。
  @visibleForTesting
  List<String> pendingImagesOf(String sessionId) =>
      List.unmodifiable(_pendingImagesBySession[sessionId] ?? const <String>[]);

  /// 队列有界50：满后丢最旧保最新追问可用。
  /// B21：挤出未消费的最旧追问时留痕——静默丢弃用户完全不知道追问
  /// 被吞（尤其 steer 高频注入场景），至少日志可查。
  void _trimQueue(List<String> pendingQueue, {String sessionId = ''}) {
    var trimmed = 0;
    // R20-A8：被挤出的排队文本按标记解析随附图片数，同步从头裁剪图片/引用
    // 桶——此前两桶独立截尾，文本条目被挤出后其图片滞留，轮末 drain 把
    // 旧图错绑到不相关消息（桶按 append 有序，前端即最旧）。
    var dropImgs = 0;
    while (pendingQueue.length > 50) {
      final dropped = pendingQueue.removeAt(0);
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
  int queueMessage(String text, {String sessionId = ''}) {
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
    queue.add(text);
    _trimQueue(queue, sessionId: sessionId);
    notifyListeners();
    return queue.length;
  }

  /// 轮末消费本会话排队追问：取出最多 [AgentRunner._queuedFollowUpsPerTurn] 条按序
  /// 拼接为一条新用户消息，由调用方继续下一轮；队列为空返回 null。
  /// R3-A1：空会话同样消费全局桶——此前只读分桶，全局桶只写不消费，
  /// hasQueued两桶都算致UI显示有排队但永远不跑。
  String? _drainQueuedFollowUps(String sessionId, {bool singleEntry = false}) {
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
    var merged = queue.sublist(0, take).join('\n\n');
    queue.removeRange(0, take);
    // R3-A2：图片标记与实际桶对齐——入队时文本写的是当次张数，
    // 但两桶截尾保最新20，旧图被丢后文本仍宣称 N 张。轮末按本会话
    // 实际留存张数重写标记，文本与续传数量一致不再对不上。
    final pendingImgs = _pendingImagesBySession[sessionId];
    if (pendingImgs != null && pendingImgs.isNotEmpty) {
      final actual = pendingImgs.length;
      // A9：正则放宽为 `（排队追问附 \d+ 张图片[^）]*）`——steer 未取图
      // 路径把标记改写成"…将在本轮结束后随下一条消息续传）"变体（与
      // 精确文案"已随本轮图片续传"不一致），此前精确正则匹配不上即无法
      // 剥离/重写，截尾后文不对图。与 _takeSteerInjection 的宽松正则同形态。
      merged = merged.replaceAllMapped(
        RegExp(r'（排队追问附 \d+ 张图片[^）]*）'),
        (m) => '（排队追问附 $actual 张图片，已随本轮图片续传）',
      );
    }
    // R3-A1续：全局桶是final列表只清空不删键，分桶空即删键。
    if (queue.isEmpty && sessionId.isNotEmpty) {
      _pendingQueuesBySession.remove(sessionId);
    }
    notifyListeners();
    return merged;
  }

  /// G3-R2 运行中转向：工具边界前取走本会话排队文本，合并为一条 steer
  /// 注入（条数上限与轮末 drain 同款 _queuedFollowUpsPerTurn）。不消耗
  /// 图片桶：图片仍随轮末 drain 同轮续传（R1-A5 口径不变），仅按实际
  /// 留存张数重写排队标记防文不对图。队列为空返回 null。
  /// 取消态不在此判定：调用点（工具步循环）已先查取消，且 requestCancel
  /// 本就按会话清队列，双保险不重复注入。
  /// G3-R2：工具边界前取本会话排队转向输入（合并上限与轮末 drain 同款）。
  /// 规则1自检修复：取尽本会话队列文本时同步消费图片桶——图片归属已消费
  /// 的排队消息，不消费则本轮 drain 返 null 即搁浅、滞留图片错绑后续无关
  /// 消息；队列仍有残留时不消费（图片留给其归属消息，原口径续传）。
  /// [includeImages] 仅视觉模型为 true：非视觉模型送图只会浪费/400，图片
  /// 留在桶内按轮末/后续 run 原口径处理。
  ({String text, List<String> images, List<String> imageRefs})?
  _takeSteerInjection(String sessionId, {bool includeImages = false}) {
    final queue = sessionId.isEmpty
        ? pendingQueue
        : _pendingQueuesBySession[sessionId];
    if (queue == null || queue.isEmpty) return null;
    final take = queue.length > AgentRunner._queuedFollowUpsPerTurn
        ? AgentRunner._queuedFollowUpsPerTurn
        : queue.length;
    var merged = queue.sublist(0, take).join('\n\n');
    queue.removeRange(0, take);
    final queueEmptied = queue.isEmpty;
    if (queueEmptied && sessionId.isNotEmpty) {
      _pendingQueuesBySession.remove(sessionId);
    }
    var images = const <String>[];
    var imageRefs = const <String>[];
    final willTakeImages =
        includeImages &&
        queueEmptied &&
        (_pendingImagesBySession[sessionId]?.isNotEmpty ?? false);
    if (willTakeImages) {
      images = List.unmodifiable(
        _pendingImagesBySession.remove(sessionId) ?? const [],
      );
      imageRefs = List.unmodifiable(
        _pendingImageRefsBySession.remove(sessionId) ?? const [],
      );
      merged = merged.replaceAllMapped(
        RegExp(r'（排队追问附 \d+ 张图片，[^）]+）'),
        (m) => '（排队追问附 ${images.length} 张图片，已随本轮转向图片续传）',
      );
    } else {
      // R3-A2 同口径：按本会话实际留存图片数重写标记（steer 注入时图片
      // 尚未进上下文，将在本轮结束后随下一条消息续传）。
      final pendingImgs = _pendingImagesBySession[sessionId];
      if (pendingImgs != null && pendingImgs.isNotEmpty) {
        final actual = pendingImgs.length;
        merged = merged.replaceAllMapped(
          RegExp(r'（排队追问附 \d+ 张图片，[^）]+）'),
          (m) => '（排队追问附 $actual 张图片，将在本轮结束后随下一条消息续传）',
        );
        // A4：队列已取尽（归属的排队消息已被本次 steer 消费）但图片未随
        // 本轮消费（非视觉模型 includeImages 恒 false）——轮末 drain 因
        // 队列空返 null，图片再无消费点，base64 滞留内存直至删会话；此处
        // 清桶丢弃（仅非视觉模型可达：视觉模型 queueEmptied 时必走取图分支）。
        if (queueEmptied) {
          _pendingImagesBySession.remove(sessionId);
          _pendingImageRefsBySession.remove(sessionId);
        }
      }
    }
    notifyListeners();
    final text = merged.trim();
    if (text.isEmpty) return null;
    return (text: '【运行中转向】$text', images: images, imageRefs: imageRefs);
  }
}
