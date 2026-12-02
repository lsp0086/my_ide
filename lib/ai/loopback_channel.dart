/// 规则2 #2：本机回环渠道（loopback）——WebhookIntake 既有实现的生产接线。
///
/// 链路：WebhookIntake（loopback IPv4 + 常量时间 Bearer，见 webhook_intake.dart）
/// 收包 → WebhookEvent → RemoteInbound（本文件的转换层）→ 宿主的
/// steward.route→dispatch→send 回传链。本类只做"入站对象构造 + 回传记录"，
/// 不复制任何路由/回合逻辑（入口收敛，与飞书/钉钉连接器同格）。
///
/// 安全口径（与 WebhookIntake 一致，不自开旁路）：
/// - 只绑 127.0.0.1（外网不可达；要公网暴露请走用户自己的反向代理）；
/// - Bearer 令牌 256bit 随机、仅内存保存、不落盘不进日志；
/// - 发送者鉴权在 steward 侧白名单 fail-closed（宿主启动时把
///   [kLoopbackSenderId] 并集进允许名单，停止即摘除）。
library;

import 'dart:math';

import 'remote_channel.dart';
import 'webhook_intake.dart';

/// 回环入站统一 thread（单回环通道；同 thread 恒定复用同一管家任务）。
const String kLoopbackThreadId = 'loopback';

/// 回环入站统一 sender（Bearer 鉴权已过，白名单由宿主并集下发）。
const String kLoopbackSenderId = 'loopback';

/// 默认监听端口（面板端口设置的初始值/非法输入回落）。
const int kDefaultLoopbackPort = 8787;

/// 生成回环 Bearer 令牌：256bit 随机 hex（64 字符）。
/// 仅调用方内存持有——不落盘、不进日志（安全红线同 mobile_bridge）。
String generateLoopbackToken() {
  final random = Random.secure();
  return List.generate(
    32,
    (_) => random.nextInt(256),
  ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// 回环渠道连接器：WebhookIntake 的 RemoteConnector 适配层。
class LoopbackChannel implements RemoteConnector {
  LoopbackChannel({
    required this.token,
    required this.onMessage,
    this.port = kDefaultLoopbackPort,
    this.threadId = kLoopbackThreadId,
    this.senderId = kLoopbackSenderId,
    this.channelId = 0,
    this.maxOutboundKeep = 100,
  }) {
    // onEvent 是 final 字段只接受构造注入；this 方法引用在初始化列表
    // 不可用，故在构造函数体赋值（_intake 为 late final）。
    _intake = WebhookIntake(token: token, onEvent: handleEvent);
  }

  /// 鉴权令牌（[generateLoopbackToken] 生成；仅内存）。
  final String token;

  /// 入站出口：宿主喂给 RemoteSteward（与飞书/钉钉 onMessage 同格）。
  final void Function(RemoteInbound msg) onMessage;

  /// 期望监听端口（0=系统分配；实际端口见 [boundPort]）。
  final int port;

  /// 入站归一 thread / sender（见常量注释）。
  final String threadId;
  final String senderId;
  final int channelId;

  /// 回传轨迹保留条数（回环无对端聊天窗口，send 只做有界记录）。
  final int maxOutboundKeep;

  // WebhookIntake 实例（构造函数体赋值；onEvent 只接受构造注入）。
  late final WebhookIntake _intake;
  final List<RemoteOutbound> _outbound = [];
  int _boundPort = 0;
  bool _connected = false;

  /// 实际监听端口（未启动为 0）。
  int get boundPort => _boundPort;

  bool get running => _connected && _intake.running;

  /// 最近回传轨迹（只读快照；有界环形，最新在尾）。
  List<RemoteOutbound> get outbound => List.unmodifiable(_outbound);

  @override
  Future<void> connect(void Function() ready) async {
    _boundPort = await _intake.start(port: port);
    _connected = true;
    ready();
  }

  /// 回传：loopback 入站的 HTTP 响应已由 WebhookIntake 直接回 200，
  /// 管家产出走既有 steward.route 的 outs → 本方法记录（宿主 UI/诊断可
  /// 查看），不再另开对端通道。
  @override
  Future<void> send(RemoteOutbound msg) async {
    _outbound.add(msg);
    while (_outbound.length > maxOutboundKeep) {
      _outbound.removeAt(0);
    }
  }

  @override
  Future<void> close() async {
    _connected = false;
    _boundPort = 0;
    await _intake.stop();
  }

  /// WebhookEvent → RemoteInbound（转换层，单测直覆）：
  /// taskText() 为空（无 task/prompt/message/title/text/raw 字段）不入站。
  RemoteInbound toInbound(WebhookEvent event) {
    return RemoteInbound(
      channelId: channelId,
      platform: RemotePlatform.loopback,
      senderId: senderId,
      threadId: threadId,
      text: event.taskText(),
      messageId: 'hook:${event.name}:${event.receivedAt.microsecondsSinceEpoch}',
      receiveIdType: 'chat_id',
    );
  }

  /// 入站事件出口（挂在 WebhookIntake.onEvent 上）。
  void handleEvent(WebhookEvent event) {
    final msg = toInbound(event);
    if (msg.text.trim().isEmpty) return;
    onMessage(msg);
  }
}