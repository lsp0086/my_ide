// 手机端远控——WS 事件总线（B4）。
//
// 广播总线：现有 runner 流式回调外挂 emit 一次；WS 客户端按 sessionId
// 订阅过滤。六类事件（契约 v1，见 4.5）：
// - delta：增量文本
// - step：工具摘要（tool + 关键参数 + 状态 + 耗时）；reasoning 不透传
// - status：running / finished / failed
// - approval：待审批确认卡（approve/reject 两个动作）
// - sync：桌面状态（活动会话 / 当前模型）——双向同步，不受会话订阅过滤
// - bye：服务端关闭通知
// 30s 心跳由 server 侧按空闲发送，本模块只负责事件转发。
import 'dart:async';

/// 一条手机端事件的载荷（JSON 序列化后经 WS 下发）。
class MobileEvent {
  MobileEvent({
    required this.type,
    required this.sessionId,
    this.payload = const {},
  });

  /// delta | step | status | approval | bye
  final String type;
  final String sessionId;
  final Map<String, dynamic> payload;

  Map<String, dynamic> toJson() => {
        'type': type,
        'sessionId': sessionId,
        'ts': DateTime.now().millisecondsSinceEpoch,
        ...payload,
      };
}

/// 广播总线（ChangeNotifier + broadcast StreamController）。
/// 桌面进程内单例由 MobileBridge 持有；runner 侧接线点只调 emit*。
class MobileBridgeEventBus {
  final _controller = StreamController<MobileEvent>.broadcast();

  /// 事件流（WS 客户端订阅；server 为唯一 consumer）。
  Stream<MobileEvent> get events => _controller.stream;

  void _emit(MobileEvent e) {
    if (!_controller.isClosed) _controller.add(e);
  }

  /// 直接投递一条事件（sync 等由 server 侧按状态快照构造的事件复用）。
  void emitEvent(MobileEvent e) => _emit(e);

  /// 桌面状态同步：活动会话 + 当前选中模型/provider（双向同步载体）。
  /// 与其它事件不同，本事件不受 WS 订阅过滤——它是全局状态而非某会话增量。
  /// [sessionId] 即桌面当前活动会话（可为空串：无活动会话）。
  static MobileEvent sync(
    String sessionId, {
    required String model,
    required String providerId,
  }) =>
      MobileEvent(
        type: 'sync',
        sessionId: sessionId,
        payload: {'model': model, 'providerId': providerId},
      );

  void emitDelta(String sessionId, String text) =>
      _emit(MobileEvent(type: 'delta', sessionId: sessionId, payload: {'text': text}));

  /// 思考步骤只透出"工具摘要"：工具名 + 关键参数摘要 + 状态 + 耗时。
  /// reasoning 正文不进 API/WS（需求 4.6.4：详细思考内容不用管）。
  void emitStep(
    String sessionId, {
    required String tool,
    required String args,
    required String status,
    required int ms,
  }) =>
      _emit(MobileEvent(
        type: 'step',
        sessionId: sessionId,
        payload: {'tool': tool, 'args': args, 'status': status, 'ms': ms},
      ));

  /// running | finished | failed（failed 带 reason）。
  void emitStatus(String sessionId, String status, {String? reason}) {
    final payload = <String, dynamic>{'status': status};
    if (reason != null) payload['reason'] = reason;
    _emit(MobileEvent(type: 'status', sessionId: sessionId, payload: payload));
  }

  /// 待审批卡：手机确认/拒绝（approvalId 与 gate 同键）。
  void emitApproval(
    String sessionId, {
    required String approvalId,
    required String tool,
    required String args,
    required String risk,
  }) =>
      _emit(MobileEvent(
        type: 'approval',
        sessionId: sessionId,
        payload: {
          'approvalId': approvalId,
          'tool': tool,
          'args': args,
          'risk': risk,
        },
      ));

  Future<void> dispose() async {
    await _controller.close();
  }
}
