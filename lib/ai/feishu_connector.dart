import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import 'remote_channel.dart';
import 'feishu_ws_client.dart';

import 'remote_seen_log.dart';
import '../diagnostics/app_logger.dart';

/// 第6轮-T7：chat 键归一化——WS 卡片回调的 threadId 取
/// context.open_chat_id、消息取 message.chat_id、轮询/UI 配置取用户填入
/// 的 chatId，三处理论上同源但任一侧可能带 scheme 前缀（p2p:/chat:/
/// group:/user:）或首尾空白。过滤器字面比对时会出现"一侧过滤一侧放行"
/// 的重复派发窗口（双通道同启用时同一条消息被两侧分别判定）。比对前
/// 统一剥前缀 + trim，保证同键才放行。
String normalizeFeishuChatKeyForTest(String raw) {
  var k = raw.trim();
  for (final prefix in const ['p2p:', 'chat:', 'group:', 'user:']) {
    if (k.startsWith(prefix)) {
      k = k.substring(prefix.length);
      break;
    }
  }
  return k.trim();
}

/// F2 飞书连接器（CodingTo feishu.go 的 Dart 对标，
/// 来源 https://github.com/ShimmerTo/CodingTo ）：
/// AppID/Secret → tenant_access_token → HTTP 发消息（create/reply）。
/// 收事件两条路：①长连接实时（feishu_ws_client.dart，Dart 无官方 SDK，
/// 协议按官方 Go SDK 自实现；需在开放平台把订阅方式切到「长连接」）；
/// ②会话历史轮询（list 接口，秒级延迟兜底）。
/// 接口来源：
/// https://open.feishu.cn/document/server-docs/im-v1/message/create?lang=zh-CN
/// https://open.feishu.cn/document/server-docs/im-v1/message/reply?lang=zh-CN
class FeishuConnector implements RemoteConnector, CardActionConnector {
  FeishuConnector({
    required this.appId,
    required this.appSecret,
    required this.onMessage,
    http.Client? httpClient,
    this.host = 'https://open.feishu.cn',
    // A4-7：轮询水位持久化回调（可选，默认 null 不破坏现有构造）——
    // _lastPollCreateTime 此前仅内存态，重启丢失后首轮把上一进程已
    // 执行消息重新派发。面板经 SharedPreferences 注入 load/persist。
    this.loadWatermark,
    this.persistWatermark,
    // 规则1 #14：去重落盘层（两层去重的第二层）——内存 _seen 逐出后，
    // 极端延迟的旧 msgId 重投经落盘日志仍可识别；null=仅内存（默认，
    // 行为与历史一致）。面板按项目根注入 <root>/.my_ide/remote-seen.jsonl。
    this.seenLog,
    // D5：IM 发送者白名单（Cline 式 allowlist）。null=连接器层未显式接线
    // （直构/凭证验证/旧调用，边缘不拦截，由 RemoteSteward fail-closed 兜底）；
    // 面板连接时按「允许的发送者」解析结果显式下发（空集=未配置名单）。
    Iterable<String>? allowedUserIds,
  }) : allowedUserIds = allowedUserIds == null
           ? null
           : Set<String>.unmodifiable(
               allowedUserIds
                   .map((e) => e.trim())
                   .where((e) => e.isNotEmpty),
             ),
       _http = httpClient ?? http.Client(),
       // A19：自建 client 记归属，close 时关闭防反复重连 IOClient 连接池累积。
       _ownsHttp = httpClient == null;

  final String appId;
  final String appSecret;
  final void Function(RemoteInbound) onMessage;
  final http.Client _http;
  final bool _ownsHttp;
  final String host;

  /// A4-7：恢复上次持久化的轮询水位（毫秒；≤0/异常表示无有效水位）。
  final Future<int> Function()? loadWatermark;

  /// A4-7：水位推进后异步保存（实现方自行落盘；失败仅记日志）。
  final Future<void> Function(int watermarkMs)? persistWatermark;

  /// 规则1 #14：去重落盘层（可选；null=仅内存 _seen 单层）。
  final RemoteSeenLog? seenLog;

  /// D5：IM 发送者白名单（open_id 集合）。null=连接器层未接线（直构/凭证
  /// 验证/旧调用，边缘不拦截，由 RemoteSteward.allowedSenderIds fail-closed
  /// 兜底）；非 null 时在入站边缘强制，空集=未配置名单（见
  /// [_allowInboundSender] 的留痕/放行口径）。
  final Set<String>? allowedUserIds;

  /// A4-7：水位只在本进程加载一次（首轮 pollOnce 前恢复）。
  bool _watermarkLoaded = false;

  String? _tenantToken;
  DateTime? _tenantExpire;
  // C2：token 刷新单飞——并发取 token 合并为同一次 HTTP，防同时多请求
  // 打限流；刷新完成即清标记，失败也不缓存（下次重取）。
  Future<String>? _tenantRefreshing;
  // C8：轮询水位——上轮拉到的最大 create_time（毫秒），下轮作 start_time。
  int? _lastPollCreateTime;
  // 第6轮-T6：连续 capHit 计数——服务端异常/被劫持恒回 has_more=true
  // 时，每轮 50 页全部被 _seen 挡住但 HTTP 拉取空转（CPU/带宽）。连续
  // 命中 2 轮即把下轮 pageSize 降到 5（减小空转面），正常轮复位。
  int _consecutivePollCapHits = 0;
  bool _ready = false;
  bool _closed = false;
  // A4-7：实时事件代际——stopRealtime/close 推进，已在飞闭包凭代际丢弃。
  int _realtimeGen = 0;
  final int _channelId = 1;

  // 已见消息去重（CodingTo MessageID durable 去重对标的内存版）。
  final Set<String> _seen = {};

  // 长连接实时模式传输层（feishu_ws_client.dart）。
  FeishuWsClient? _ws;

  // B4：卡片交互回调（card.action.trigger）——审批按钮化的入站面。
  void Function(RemoteCardAction action)? _onCardAction;

  // D6-M4：卡片回调有界去重——服务端重投/网络重发同一回调帧时，按
  // token（每次回调唯一）+ messageId 去重，重投帧不二次执行非幂等
  // 决议（resolveApproval/重复回灌）。有界 512，FIFO 逐出最旧。
  final Set<String> _seenCardActions = {};
  static const _maxSeenCardActions = 512;

  /// D6-M4：回调去重键——优先 token（每帧唯一），缺省退 messageId；
  /// 两者都空无法去重（放行，由 steward 侧幂等兜底）。
  String? _cardActionDedupKey(RemoteCardAction action) {
    if (action.token.isNotEmpty) return 'tok:${action.token}';
    if (action.messageId.isNotEmpty) return 'mid:${action.messageId}';
    return null;
  }

  @override
  void onCardAction(void Function(RemoteCardAction action) handler) {
    _onCardAction = handler;
  }

  /// B4 卡片回调解析（纯函数，测试可见）：v2 card.action.trigger 的
  /// {schema, header, event} → RemoteCardAction。event 结构：
  /// {operator:{open_id}, token, action:{value:{...}}, context:{open_message_id}}。
  /// 非卡片回调/无 action 返回 null。
  @visibleForTesting
  static RemoteCardAction? parseCardActionForTest(
    Map<String, dynamic> payload,
  ) {
    final header = payload['header'] is Map
        ? Map<String, dynamic>.from(payload['header'] as Map)
        : const <String, dynamic>{};
    final eventType = '${header['event_type'] ?? ''}';
    if (eventType != 'card.action.trigger' &&
        eventType != 'card.action.trigger_v1') {
      return null;
    }
    final event = payload['event'] is Map
        ? Map<String, dynamic>.from(payload['event'] as Map)
        : const <String, dynamic>{};
    final action = event['action'] is Map
        ? Map<String, dynamic>.from(event['action'] as Map)
        : const <String, dynamic>{};
    final rawValue = action['value'];
    final value = rawValue is Map
        ? Map<String, dynamic>.from(rawValue)
        : <String, dynamic>{'text': '$rawValue'};
    final operator = event['operator'] is Map
        ? Map<String, dynamic>.from(event['operator'] as Map)
        : const <String, dynamic>{};
    final context = event['context'] is Map
        ? Map<String, dynamic>.from(event['context'] as Map)
        : const <String, dynamic>{};
    return RemoteCardAction(
      platform: RemotePlatform.feishu,
      threadId: '${context['open_chat_id'] ?? ''}',
      operatorId: '${operator['open_id'] ?? ''}',
      value: value,
      token: '${event['token'] ?? ''}',
      messageId: '${context['open_message_id'] ?? ''}',
    );
  }

  /// B4 回调回执：3 秒内 toast/更新卡片二选一（官方长连接回调口径，
  /// https://open.feishu.cn/document/uAjLw4CM/ukzMukzMukzM/feishu-cards/handle-card-callbacks ）。
  /// 失败不抛（回执超时=飞书侧重试，不影响本地决议已完成）。
  @override
  Future<void> respondCardAction(
    RemoteCardAction action, {
    required String toastType,
    required String content,
  }) async {
    if (action.token.isEmpty) return;
    try {
      final token = await _tenantAccessToken();
      final uri = Uri.parse(
        '$host/open-apis/interactive/v1/card/action/response',
      );
      final res = await _http
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json; charset=utf-8',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode({
              'token': action.token,
              'toast': {'type': toastType, 'content': content},
            }),
          )
          .timeout(const Duration(seconds: 15));
      // D6-L19：回检响应——此前发了不看结果，toast 实际失败（token
      // 失效/重复回调）无从感知。凭证类 code 清缓存 token 下次重取；
      // 其余失败仅 warn（回执超时=飞书侧重试，不影响本地决议已完成）。
      try {
        final body = _decode(res);
        if (body['code'] != 0) {
          _maybeInvalidateTenantToken(body['code']);
          AppLogger.instance.warn(
            'feishu',
            '卡片回调回执未生效：code=${body['code']} msg=${body['msg']}',
          );
        }
      } on StateError catch (e) {
        AppLogger.instance.warn('feishu', '卡片回调回执返回异常：$e');
      }
    } on TimeoutException {
      AppLogger.instance.warn('feishu', '卡片回调回执超时（15s）');
    } catch (e) {
      AppLogger.instance.warn('feishu', '卡片回调回执失败：$e');
    }
  }

  /// 凭证校验（F2 联调第一步）：换 token 即验 AppID/Secret 是否有效。
  /// 返回 null=通过，返回字符串=失败原因（直接展示给用户）。
  Future<String?> verify() async {
    try {
      await _tenantAccessToken(force: true);
      return null;
    } catch (e) {
      return '$e';
    }
  }

  Future<String> _tenantAccessToken({bool force = false}) async {
    // 第6轮-T8：force 不搭车在途 future 盲等——先等在途刷新结算：刚落地
    // 的 token 即最新（刚拉取到手），直接取用，不重发 HTTP（否则并发双
    // verify 各发一次，破 C2 单飞契约）；在途失败（旧请求作废）才继续走
    // 下方缓存检查/真实刷新，保证 verify 精确命中。
    final inFlight = _tenantRefreshing;
    if (force && inFlight != null) {
      try {
        return await inFlight;
      } catch (_) {}
    }
    if (!force &&
        _tenantToken != null &&
        _tenantExpire != null &&
        DateTime.now().isBefore(_tenantExpire!)) {
      return _tenantToken!;
    }
    if (appId.trim().isEmpty || appSecret.trim().isEmpty) {
      throw StateError('飞书渠道缺少 AppID / AppSecret，请先在远程面板填写');
    }
    // C2：单飞——在途刷新直接搭车同一 future，不再并发重发 HTTP。
    return _tenantRefreshing ??= _doFetchTenantToken().whenComplete(
      () => _tenantRefreshing = null,
    );
  }

  /// C2：真实换 token 请求（由 _tenantAccessToken 单飞托管）。
  Future<String> _doFetchTenantToken() async {
    final uri = Uri.parse(
      '$host/open-apis/auth/v3/tenant_access_token/internal',
    );
    http.Response res;
    final respFuture = _http.post(
      uri,
      headers: {'Content-Type': 'application/json; charset=utf-8'},
      body: jsonEncode({
        'app_id': appId.trim(),
        'app_secret': appSecret.trim(),
      }),
    );
    try {
      res = await respFuture.timeout(const Duration(seconds: 15));
    } on TimeoutException {
      // A4-10：E4 排空口径——超时只放弃 await 不取消底层请求；挂一个
      // 后续消费把迟到响应体读完再丢弃，keep-alive 连接不悬挂泄漏
      //（与钉钉连接器 _drainLateResponse 同款，异常全吞）。
      unawaited(() async {
        try {
          await respFuture.timeout(const Duration(seconds: 5));
        } catch (_) {}
      }());
      throw StateError('换 tenant_access_token 超时（15s），请检查网络');
    } catch (e) {
      throw StateError('换 tenant_access_token 失败：$e');
    }
    Map<String, dynamic>? body;
    try {
      body = Map<String, dynamic>.from(jsonDecode(res.body) as Map);
    } catch (_) {
      throw StateError('换 token 返回非 JSON（HTTP ${res.statusCode}）');
    }
    if (body['code'] != 0) {
      throw StateError(
        '换 token 失败：code=${body['code']} msg=${body['msg']}（请检查 AppID/Secret 与应用是否发布）',
      );
    }
    final token = '${body['tenant_access_token'] ?? ''}';
    if (token.isEmpty) throw StateError('换 token 成功但无 token 字段');
    final expireRaw = body['expire'];
    final expire = expireRaw is num && expireRaw.isFinite ? expireRaw.toInt() : 7200;
    _tenantToken = token;
    // 提前 5 分钟过期，避免边界 401。
    _tenantExpire = DateTime.now().add(
      Duration(seconds: expire > 300 ? expire - 300 : expire),
    );
    return token;
  }

  Map<String, String> _auth(String token) => {
    'Authorization': 'Bearer $token',
    'Content-Type': 'application/json; charset=utf-8',
  };

  /// S3-5 校验钩子：当前缓存 tenant token（凭证失效清空口径单测用）。
  @visibleForTesting
  String? get tenantTokenForTest => _tenantToken;

  /// E3 校验钩子：直喂 WS 实时事件（绕过 FeishuWsClient 拨号），
  /// 供「实时派发失败摘除 _seen 允许重投」单测编排。
  @visibleForTesting
  Future<void> handleWsEventForTest(Map<String, dynamic> payload) =>
      _handleWsEventInner(payload, chatId: '');

  /// S3-5：凭证类 code（99991663=token 无效 / 99991661=token 失效）→
  /// 置空缓存触发下次强制重取（_tenantAccessToken 见空即重新拉取），
  /// 再抛原错误由调用方感知。expire 一并清空防「token 空、expire 未到」错配。
  void _maybeInvalidateTenantToken(Object? code) {
    final c = code is num ? code.toInt() : int.tryParse('$code');
    if (c == 99991663 || c == 99991661) {
      _tenantToken = null;
      _tenantExpire = null;
    }
  }

  @override
  Future<void> connect(void Function() ready) async {
    // 发送面先就绪（换 token 即验活）；接收面走轮询（见 pollOnce），
    // 与 CodingTo 长连接 ready 语义一致：ready 后 send 安全。
    AppLogger.instance.info('feishu', 'connect 开始：换 tenant_access_token');
    // D5：启动强警告——未配置发送者白名单时显式 warn（空名单 fail-closed）。
    _warnAllowlistOnConnect();
    // 规则1 #14：先加载去重落盘日志（重启后旧 msgId 重投可识别）——
    // 失败仅记日志，按空集处理回退内存-only 语义。
    try {
      await seenLog?.load();
    } catch (_) {}
    await _tenantAccessToken(force: true);
    if (_closed) throw StateError('连接器已关闭');
    _ready = true;
    AppLogger.instance.info('feishu', 'connect 成功：发送面就绪，等待轮询拉取');
    ready();
  }

  /// 发送（CodingTo feishu.Send 对标）：
  /// 有 replyToMessageId 走 reply 接口，否则按 receiveIdType 走 create。
  /// Markdown 走 interactive 卡片（纯文本发会露源码，与 feishu.go 同）。
  ///
  /// S3-5：出站先经 RemoteCommands.splitOutbound 分片（与钉钉同口径，
  /// 2000 rune 上限）——此前全文直发，超长文本整条失败。首片保留卡片
  /// 语义，后续片纯文本（卡片重复发会重复渲染标题）。
  @override
  Future<void> send(RemoteOutbound msg) async {
    if (!_ready) throw StateError('飞书：客户端未就绪，请先点连接验证');
    // B7（2026-12-22 轮）：isCard 补 cardButtons——此前仅 confirm/title
    // 判卡片，只给 cardButtons（无 confirm 且 title 空）的按钮卡按
    // msg_type:text 发出，cardButtons 参数被静默丢弃，按钮（审批
    // 确认/拒绝、接管三态）不渲染且无告警；文本侧 :379-380 已认该
    // 形态，卡片侧与文本侧口径分裂。
    final isCard =
        msg.confirm || msg.title.trim().isNotEmpty || msg.cardButtons != null;
    // MCMD：带多态按钮的卡片（接管三态）不附加 confirm/reject 文本指引
    // ——按钮即操作，正文已含 steward 写好的回复词表兜底说明。
    final text = msg.cardButtons != null
        ? (msg.title.trim().isEmpty ? msg.text : '${msg.title}\n${msg.text}')
        : msg.confirm
        ? '${msg.title}\n${msg.text}\n\n回复「确认」允许，或「拒绝」取消。'
        : msg.title.trim().isEmpty
        ? msg.text
        : '${msg.title}\n${msg.text}';
    final parts = RemoteCommands.splitOutbound(text);
    for (var i = 0; i < parts.length; i++) {
      final part = parts[i];
      final partCard = isCard && i == 0;
      // R-FEISHU-TOKEN：每片发送前重取 token（单飞缓存，代价为零）——
      // 此前整循环复用首片 token，token 临期时后续分片必然失败，
      // 长消息半送达且重发整条造成重复。
      final token = await _tenantAccessToken();
      if (msg.replyToMessageId.trim().isNotEmpty) {
        await _replyWithRetryOnAuth(
          token,
          msg.replyToMessageId.trim(),
          part,
          card: partCard,
          cardButtons: i == 0 ? msg.cardButtons : null,
        );
        continue;
      }
      if (msg.threadId.trim().isEmpty) {
        throw StateError('飞书发送失败：未配置有效的接收 ID，请先在飞书给机器人发一条消息');
      }
      final type = _receiveIdType(msg);
      await _createWithRetryOnAuth(
        token,
        type,
        msg.threadId.trim(),
        part,
        card: partCard,
        cardButtons: i == 0 ? msg.cardButtons : null,
      );
    }
  }

  /// R-FEISHU-TOKEN：凭证类错误对当前片重试一次——token 恰在片边界过期时
  /// _maybeInvalidateTenantToken 已清缓存，重取即可恢复，不整批抛错。
  Future<void> _createWithRetryOnAuth(
    String token,
    String receiveIdType,
    String receiveId,
    String text, {
    required bool card,
    List<String>? cardButtons,
  }) async {
    try {
      await _create(
        token,
        receiveIdType,
        receiveId,
        text,
        card: card,
        cardButtons: cardButtons,
      );
    } on StateError catch (e) {
      if (!_isAuthErrorText('$e')) rethrow;
      await _create(
        await _tenantAccessToken(),
        receiveIdType,
        receiveId,
        text,
        card: card,
        cardButtons: cardButtons,
      );
    }
  }

  Future<void> _replyWithRetryOnAuth(
    String token,
    String messageId,
    String text, {
    required bool card,
    List<String>? cardButtons,
  }) async {
    try {
      await _reply(
        token,
        messageId,
        text,
        card: card,
        cardButtons: cardButtons,
      );
    } on StateError catch (e) {
      if (!_isAuthErrorText('$e')) rethrow;
      await _reply(
        await _tenantAccessToken(),
        messageId,
        text,
        card: card,
        cardButtons: cardButtons,
      );
    }
  }

  static bool _isAuthErrorText(String e) =>
      e.contains('99991661') || e.contains('99991663');

  String _receiveIdType(RemoteOutbound msg) {
    if (msg.receiveIdType.trim().isNotEmpty) return msg.receiveIdType.trim();
    // CodingTo feishuReceiveIDType 前缀兜底对标：ou_ 开头按 open_id。
    if (msg.threadId.startsWith('ou_')) return 'open_id';
    return 'chat_id';
  }

  /// MCMD：交互卡片内容构造——markdown 正文 +（可选）多态按钮行。
  /// 按钮格式按飞书卡片规范（https://open.feishu.cn/document/uAjLw4CM/ukzMukzMukzM/feishu-cards/card-components/action-elements ）：
  /// `{"tag":"action","actions":[{"tag":"button","text":{"tag":"plain_text",
  /// "content":"按钮文案"},"type":"primary/default","value":{"report":"按钮文案"}}]}`。
  /// value 负载经 card.action.trigger 回传 parseCardActionForTest →
  /// steward `_handleCardAction` 按 report 三态决议 resolveQuestion。
  /// 首个按钮 primary（主操作），其余 default；连接器不感知业务语义。
  Map<String, dynamic> _cardContent(String text, List<String>? buttons) {
    final elements = <Map<String, dynamic>>[
      {'tag': 'markdown', 'content': text},
    ];
    if (buttons != null && buttons.isNotEmpty) {
      elements.add({
        'tag': 'action',
        'actions': [
          for (var i = 0; i < buttons.length; i++)
            {
              'tag': 'button',
              'text': {'tag': 'plain_text', 'content': buttons[i]},
              'type': i == 0 ? 'primary' : 'default',
              'value': _buttonValue(buttons[i]),
            },
        ],
      });
    }
    return {
      'config': {'wide_screen_mode': true},
      'elements': elements,
    };
  }

  /// 按钮负载分流：审批卡「确认/拒绝」回传 decision 动作
  /// （{'action':'confirm'|'reject'}，经 RemoteCardAction.decision →
  /// steward resolveApproval）；其余为接管三态 report 负载
  /// （{'report': 标签} → resolveQuestion）。中文标签即两平台既有词表
  /// 契约（钉钉纯文本忽略按钮、靠回复词兜底）。
  Map<String, dynamic> _buttonValue(String label) {
    if (label == '确认') return const {'action': 'confirm'};
    if (label == '拒绝') return const {'action': 'reject'};
    return {'report': label};
  }

  Future<void> _create(
    String token,
    String receiveIdType,
    String receiveId,
    String text, {
    required bool card,
    List<String>? cardButtons,
  }) async {
    final uri = Uri.parse(
      '$host/open-apis/im/v1/messages?receive_id_type=$receiveIdType',
    );
    final Map<String, dynamic> payload;
    if (card) {
      payload = {
        'receive_id': receiveId,
        'msg_type': 'interactive',
        'content': jsonEncode(_cardContent(text, cardButtons)),
      };
    } else {
      payload = {
        'receive_id': receiveId,
        'msg_type': 'text',
        'content': jsonEncode({'text': text}),
      };
    }
    // D6-L19：超时统一转 StateError——与 _doFetchTenantToken 同口径，
    // 此前裸 TimeoutException 逃出发送面（重试/调用方只兜 StateError）。
    final http.Response res;
    // D59：持 future——timeout 后底层 POST 无人消费会半途占住
    // keep-alive 连接（E4 排干口径），排干后再转 StateError。
    final postFuture = _http.post(
      uri,
      headers: _auth(token),
      body: jsonEncode(payload),
    );
    try {
      res = await postFuture.timeout(const Duration(seconds: 15));
    } on TimeoutException {
      unawaited(_drainLateFeishuResponse(postFuture));
      throw StateError('飞书发送超时（15s），请检查网络');
    }
    final body = _decode(res);
    if (body['code'] != 0) {
      // S3-5：凭证类 code 先清缓存 token（下次强制重取），再抛原错误。
      _maybeInvalidateTenantToken(body['code']);
      throw StateError('飞书发送失败：code=${body['code']} msg=${body['msg']}');
    }
  }

  Future<void> _reply(
    String token,
    String messageId,
    String text, {
    required bool card,
    List<String>? cardButtons,
  }) async {
    final uri = Uri.parse('$host/open-apis/im/v1/messages/$messageId/reply');
    final payload = {
      'msg_type': card ? 'interactive' : 'text',
      'content': card
          ? jsonEncode(_cardContent(text, cardButtons))
          : jsonEncode({'text': text}),
    };
    // D6-L19：超时统一转 StateError（与 _create 同口径）。
    final http.Response res;
    // D59：同 _create——持 future 排干迟到响应。
    final postFuture = _http.post(
      uri,
      headers: _auth(token),
      body: jsonEncode(payload),
    );
    try {
      res = await postFuture.timeout(const Duration(seconds: 15));
    } on TimeoutException {
      unawaited(_drainLateFeishuResponse(postFuture));
      throw StateError('飞书回复超时（15s），请检查网络');
    }
    final body = _decode(res);
    if (body['code'] != 0) {
      // S3-5：凭证类 code 先清缓存 token（下次强制重取），再抛原错误。
      _maybeInvalidateTenantToken(body['code']);
      throw StateError('飞书回复失败：code=${body['code']} msg=${body['msg']}');
    }
  }

  Map<String, dynamic> _decode(http.Response res) {
    try {
      return Map<String, dynamic>.from(jsonDecode(res.body) as Map);
    } catch (_) {
      throw StateError('飞书接口返回非 JSON（HTTP ${res.statusCode}）');
    }
  }

  /// 轮询收事件（长连接的 Dart 可编译替代）：
  /// 调会话历史 list 接口取增量 text 消息，转 RemoteInbound。
  /// 调用方每 N 秒调一次；3 秒内处理完（官方长连接超时口径）。
  /// 来源 https://open.feishu.cn/document/uAjLw4CM/ukTMukTMukTM/reference/im-v1/message/list
  ///
  /// C8：增量轮询——记录本轮最大 create_time 作下次 start_time 水位，
  /// 只拉新消息；按 has_more/page_token 翻页拉全（单页 20 条截断会丢）；
  /// _seen 去重保持兜底。首轮无水位仍拉最近一页，由 _seen 防重放。
  Future<List<RemoteInbound>> pollOnce({
    required String chatId,
    int pageSize = 20,
  }) async {
    if (!_ready || _closed) {
      AppLogger.instance.warn(
        'feishu',
        'pollOnce 跳过：未就绪 ready=$_ready closed=$_closed',
      );
      return const [];
    }
    AppLogger.instance.info('feishu', 'pollOnce 拉取 chat=$chatId');
    // A4-7：首轮先恢复持久化水位（重启后 _lastPollCreateTime 内存态丢失，
    // 不恢复则 start_time 缺省、上一进程已执行消息被重新派发）。只加载
    // 一次；失败按无水位处理（回退旧首轮语义，由 _seen 防重放兜底）。
    if (!_watermarkLoaded) {
      _watermarkLoaded = true;
      if (loadWatermark != null) {
        try {
          final saved = await loadWatermark!();
          if (saved > 0 &&
              (_lastPollCreateTime == null || saved > _lastPollCreateTime!)) {
            _lastPollCreateTime = saved;
            AppLogger.instance.info('feishu', '已恢复持久化轮询水位：$saved');
          }
        } catch (e) {
          AppLogger.instance.warn('feishu', '恢复轮询水位失败：$e');
        }
      }
    }
    final out = <RemoteInbound>[];
    // D6-M3：与 out 逐条对齐的 create_time（毫秒）——水位按条推进所需；
    // RemoteInbound 不带时间字段，此处并行记录（0=该条无时间）。
    final outTimes = <int>[];
    var pageToken = '';
    // D6-M2：翻页中途 token 失效的重试标记——首枚 token 翻到第二页时
    // 过期是常见现象（服务端按 expire 轮转），此时清缓存重取后重试该页，
    // 不整轮丢弃；首页即失败（pages==0）才上抛，由调用方下轮自动恢复。
    var authRetried = false;
    // C8：跨轮水位——上轮已拉到的最大 create_time（毫秒），本轮起作
    // start_time（官方口径 (start_time, end_time] 左开右闭），客户端再按
    // create_time <= 水位过滤一遍，防边界消息依赖 API 区间语义重放。
    final watermark = _lastPollCreateTime;
    var newest = watermark;
    var pages = 0;
    // F1：命中单轮页数上限标记——收尾处据此跳过 newest 整体覆盖，
    // 水位只保留按已派发消息逐条推进的结果，下轮从冻结点续拉剩余积压。
    var capHit = false;
    // 第6轮-T6：本轮生效页尺寸——连续 capHit 时下方收窄到 5，正常轮
    // 复位；跨轮状态在 _consecutivePollCapHits（实例字段）。
    // 连续命中页数上限的收敛在本轮请求前生效（只收窄不放宽：pageSize
    // 本就不大于 5 时维持原值，不得把小页放大成 5）。
    var effectivePageSize =
        _consecutivePollCapHits >= 2 && pageSize > 5 ? 5 : pageSize;
    // F5：同批最小已知 create_time（毫秒）——收尾处为缺时间戳的已派发
    // 消息兜底推进水位时借用（见 capHit 分支）。
    int? batchMinKnownCt;
    // F4：多页收集后再统一排序——官方 list 缺省 sort_type=ByCreateTimeAsc
    // （第 1 页最旧，open.feishu.cn 文档口径），请求侧已显式钉死升序（见
    // 下）防缺省行为变化；收集后统一按 create_time 升序派发，跨页时序
    // 与水位推进语义一致。
    final collected = <Map>[];
    // D6-M4：翻页中途传输/解析异常（timeout/socket/_decode 抛错）时，收集
    // 阶段已把 msgId 登记进 _seen——若不摘除，异常冲出本函数后已收集消息
    // 未派发、水位未推进，下轮重拉却被去重挡在门外，消息永久丢失（与
    // 下方派发失败摘除 D6-M3 同口径：异常路径对 out 全量回滚 _seen）。
    try {
      while (true) {
        // D6-M2：每页重取 token（_tenantAccessToken 单飞缓存，命中零成本）
        // ——此前整轮分页复用首枚 token，翻页跨越 token 过期边界后后续页
        // 全部认证失败、整轮消息丢弃。
        final token = await _tenantAccessToken();
        final uri = Uri.parse(
          '$host/open-apis/im/v1/messages'
          '?container_id_type=chat&container_id=$chatId&page_size=$effectivePageSize'
          // F1：显式钉死升序（官方缺省即 ByCreateTimeAsc）——50 页上限
          // 截断的是窗口内"更新"的一侧，未拉取积压的 create_time 必然
          // 大于已推进水位，下轮 (start_time, end_time] 窗口必然重拉，
          // 不依赖服务端缺省排序行为。
          '&sort_type=ByCreateTimeAsc'
          '${watermark != null ? '&start_time=$watermark' : ''}'
          '${pageToken.isEmpty ? '' : '&page_token=$pageToken'}',
        );
        // D59/E4：持 future——timeout 后底层 GET 无人消费会半途占住
        // keep-alive 连接（连接池悬挂泄漏），排干迟到响应再上抛（与
        // _create/_reply 同款，统一走文件尾 _drainLateFeishuResponse）。
        final getFuture = _http.get(uri, headers: _auth(token));
        final http.Response res;
        try {
          res = await getFuture.timeout(const Duration(seconds: 15));
        } on TimeoutException {
          unawaited(_drainLateFeishuResponse(getFuture));
          rethrow;
        }
        final body = _decode(res);
        if (body['code'] != 0) {
          // D6-M2：凭证类 code 先清缓存 token（下次强制重取），再按场景
          // 处理——不清缓存则同一失效 token 在后续轮询反复打转，密钥轮转后
          // 无从恢复（下轮 start_time 未推进，重取即可）。
          _maybeInvalidateTenantToken(body['code']);
          if (pages > 0 && !authRetried) {
            // 翻页中途失效：已取到过页，清缓存后重试该页（下轮循环顶部
            // 的 _tenantAccessToken 见空即重新拉取），不丢整轮消息。
            authRetried = true;
            AppLogger.instance.warn('feishu', '翻页中途 token 失效，已清缓存，重取后重试该页');
            continue;
          }
          AppLogger.instance.error(
            'feishu',
            '拉历史失败：code=${body['code']} msg=${body['msg']}',
          );
          throw StateError('拉历史失败：code=${body['code']} msg=${body['msg']}');
        }
        final data = body['data'];
        final dataMap = data is Map ? Map<String, dynamic>.from(data) : null;
        final items = (dataMap?['items'] as List?) ?? const [];
        pages++;
        collected.addAll(items.whereType<Map>());
        AppLogger.instance.info(
          'feishu',
          'pollOnce 第 $pages 页拉到 ${items.length} 条（含已见/机器人）',
        );
        // C8：翻页拉全——服务端还有更多且给了 page_token 才继续。
        // R-POLL-CAP：页数上限 50——服务端异常/被劫持恒回 has_more=true 时
        // 死循环（每轮 15s 超时 + HTTP 调用），轮询从此永久卡死。
        final hasMore = dataMap?['has_more'] == true;
        final next = '${dataMap?['page_token'] ?? ''}'.trim();
        if (!hasMore || next.isEmpty || pages >= 50) {
          if (pages >= 50) {
            capHit = true;
            AppLogger.instance.warn('feishu', 'pollOnce 达到单轮 50 页上限，强制收尾');
          }
          break;
        }
        pageToken = next;
      }
      // F4：全部页拉完后统一按 create_time 升序再过滤/入账——跨页时序
      // 与水位推进语义一致（升序分页下收集顺序本就升序，排序为双保险）。
      final ordered = collected.toList()
        ..sort(
          (a, b) => (int.tryParse('${a['create_time'] ?? ''}') ?? 0).compareTo(
            int.tryParse('${b['create_time'] ?? ''}') ?? 0,
          ),
        );
      for (final raw in ordered) {
        final m = Map<String, dynamic>.from(raw);
        // C8：记录本批最大 create_time 作下轮水位（对过滤掉的消息同样记，
        // 保证水位单调推进不回退）。
        final ct = int.tryParse('${m['create_time'] ?? ''}');
        if (ct != null) {
          if (newest == null || ct > newest) newest = ct;
          if (batchMinKnownCt == null || ct < batchMinKnownCt) {
            batchMinKnownCt = ct;
          }
        }
        if (watermark != null && ct != null && ct <= watermark) continue;
        // 只收 text（CodingTo feishu.go 同口径），过滤机器人自己。
        if ('${m['msg_type'] ?? ''}' != 'text') continue;
        final sender = m['sender'] is Map
            ? Map<String, dynamic>.from(m['sender'] as Map)
            : const <String, dynamic>{};
        if ('${sender['sender_type'] ?? ''}' == 'app') continue;
        var text = '';
        try {
          final content = jsonDecode('${m['body']?['content'] ?? '{}'}') as Map;
          text = '${content['text'] ?? ''}';
        } catch (_) {}
        final msg = _acceptInbound(
          msgId: '${m['message_id'] ?? ''}',
          senderId: '${sender['id'] ?? ''}',
          chatId: chatId,
          rawText: text,
        );
        if (msg == null) continue;
        out.add(msg);
        outTimes.add(ct ?? 0);
      }
    } catch (_) {
      for (final msg in out) {
        _seen.remove(msg.messageId);
      }
      rethrow;
    }
    for (var i = 0; i < out.length; i++) {
      final msg = out[i];
      // R4-5：日志不落消息全文（可能含密钥片段），120 字符截断。
      // C10：改按 rune 截断，中文/emoji 不再切出乱码。
      final brief = msg.text.runes.length > 120
          ? '${clipRunes(msg.text, 120)}…'
          : msg.text;
      AppLogger.instance.info(
        'feishu',
        '收到新消息 msgId=${msg.messageId} text=$brief',
      );
      try {
        onMessage(msg);
      } catch (_) {
        // 异步接线说明：生产 onMessage 是面板 onInbound 的 unawaited
        // fire-and-forget（ide_shell_panels_remote_body_connection.dart），
        // Agent 回合异步失败不会同步抛进本 catch——由 _processInbound 顶层
        // catch 回滚落盘 seenLog 去重并回 IM 错误包（at-most-once + 人工
        // 重发；回合含非幂等副作用，不自动整轮重试）。本 catch 的摘键/水位
        // 停住/rethrow 仅覆盖同步 handoff 抛错（及测试同步缝）。
        // D6-M3：派发失败即从 _seen 摘除该 msgId——_acceptInbound 接受时
        // 已登记去重，不摘则下轮重取仍被去重挡住，消息永久丢失。水位不
        // 越过该消息（见下方按条推进），异常上抛由调用方感知本轮未派完。
        // 该条之后尚未派发的条目同样摘除：收集阶段已统一登记 _seen，
        // 水位停在本条后下轮会重拉它们，不摘会被去重挡在门外。
        // 规则1 #14：落盘层只在派发成功后追加（见下方），失败路径无
        // 落盘记录可撤——同 msgId 重启后重拉仍可再次派发，不丢消息。
        _seen.remove(msg.messageId);
        for (var j = i + 1; j < out.length; j++) {
          _seen.remove(out[j].messageId);
        }
        rethrow;
      }
      // 规则1 #14：派发成功才登记落盘去重（内存 _seen 逐出后的第二层）。
      seenLog?.add(msg.messageId);
      // D6-M3：逐条派发成功才推进水位（对齐该条 create_time）——此前
      // 水位先于派发整体前移，派发中途抛错/崩溃即越过未派消息，下轮
      // start_time 不再拉回，消息永久丢失。
      final ct = outTimes[i];
      if (ct > 0 &&
          (_lastPollCreateTime == null || ct > _lastPollCreateTime!)) {
        _lastPollCreateTime = ct;
      }
    }
    // 收尾水位推进（本轮已派发完毕或全部被过滤；派发中途失败已在上面的
    // 循环内 rethrow，走不到这里）：
    // - 未命中页数上限：水位对齐本轮最大 create_time（含被过滤消息的，
    //   保持 C8"对过滤掉的消息同样记、水位单调推进不回退"旧语义）。
    // - 命中 50 页上限（F1）：跳过 newest 整体覆盖——newest 含未派发
    //   消息的 create_time，整体推进会让下轮窗口越过尚未拉取的积压；
    //   水位保持上面按已派发消息逐条推进的结果，下轮从冻结点续拉。
    if (!capHit && newest != null && newest != watermark) {
      _lastPollCreateTime = newest;
    }
    // 第6轮-T6：连续 capHit 收敛——正常轮复位；连续 2 轮命中即降
    // 下轮 pageSize 到 5 并告警（水位兜底仍在推进，不丢消息，只是
    // 不再每轮 50 页空转）。
    if (capHit) {
      _consecutivePollCapHits++;
      if (_consecutivePollCapHits >= 2 && pageSize > 5) {
        AppLogger.instance.warn(
          'feishu',
          'pollOnce 连续 $_consecutivePollCapHits 轮命中 50 页上限，'
              '下轮 pageSize $pageSize→5（疑似服务端恒回 has_more，空转收敛）',
        );
        // 页尺寸在下轮请求前由 effectivePageSize 初值按本计数收敛，
        // 此处不再回写（局部变量本轮已收集完毕，回写即死赋值）。
      }
    } else {
      _consecutivePollCapHits = 0;
    }
    // F5：create_time 缺失（ct=0）的已派发消息不能冻结水位（否则每轮
    // 重拉同一窗口空转）——按已派发事实借同批最小已知 ct 兜底推进。
    // 借最小值保证不越过本批任何已知 ct 的消息（它们均已派发/过滤完毕，
    // 推进安全）；已有按条推进值更大时守卫自然挡下。
    if (capHit &&
        batchMinKnownCt != null &&
        (_lastPollCreateTime == null ||
            batchMinKnownCt > _lastPollCreateTime!)) {
      _lastPollCreateTime = batchMinKnownCt;
    }
    // A4-7：水位推进后异步持久化（重启恢复用；失败仅记日志不影响轮询）。
    // 按条推进与收尾推进统一在此落盘（水位无变化时不重复写）。
    if (_lastPollCreateTime != null && _lastPollCreateTime != watermark) {
      _persistWatermarkSafe();
    }
    AppLogger.instance.info('feishu', 'pollOnce 本轮新增 ${out.length} 条');
    return out;
  }

  /// A4-7：水位异步持久化（fire-and-forget；异常全吞只记日志）。
  void _persistWatermarkSafe() {
    final persist = persistWatermark;
    final value = _lastPollCreateTime;
    if (persist == null || value == null) return;
    unawaited(() async {
      try {
        await persist(value);
      } catch (e) {
        AppLogger.instance.warn('feishu', '轮询水位持久化失败：$e');
      }
    }());
  }

  /// D5：启动强警告——轮询/实时共用 [connect]，启动时若面板显式下发了
  /// 空白名单（allowedUserIds 为空集），打一条 warn 级安全警告（落
  /// app.log + stdout），提示空名单 fail-closed、非白名单消息被拒并留痕。
  /// null（直构/凭证验证/单测，连接器层未接线）不警告：该路径不承载真实
  /// 入站，生产入站的 fail-closed 由 RemoteSteward 空集口径兜底。
  void _warnAllowlistOnConnect() {
    final list = allowedUserIds;
    if (list == null || list.isNotEmpty) return;
    AppLogger.instance.warn(
      'feishu',
      '⚠️ 安全警告：未配置 IM 发送者白名单 allowedUserIds（远程面板'
      '「允许的发送者」为空）。空名单 fail-closed：非白名单消息会被拒绝'
      '并记录日志（留痕），群内任何成员都无法驱动远控或审批。请在远程'
      '面板填入你的 open_id（多个用逗号分隔）后重新连接。',
    );
  }

  /// D5：入站发送者白名单边缘闸（Cline 式 allowlist）。返回 true=放行进入
  /// 去重/onMessage；false=非白名单且名单已显式配置，调用方按丢弃处理。
  ///
  /// - [allowedUserIds] 为 null（连接器层未接线：直构/凭证验证/旧调用）：
  ///   边缘不拦截，由 RemoteSteward.allowedSenderIds fail-closed 兜底；
  /// - 名单非空且 senderId 不在其中：warn 留痕后边缘拒绝（不登记去重、
  ///   不触发 onMessage）；
  /// - 名单为空（未配置）：warn 留痕但放行给管家——管家 fail-closed 拒绝
  ///   并回包发送者 open_id，保留「被拒→回包 open_id→填入面板」的自助
  ///   加入链路；边缘直接丢弃会让该回包永不发出。
  bool _allowInboundSender(String senderId, {required String msgId}) {
    final list = allowedUserIds;
    if (list == null) return true;
    final id = senderId.trim();
    if (list.contains(id)) return true;
    final who = id.isEmpty ? '<空>' : id;
    final mid = msgId.isEmpty ? '<空>' : msgId;
    if (list.isEmpty) {
      AppLogger.instance.warn(
        'feishu',
        'D5 留痕：发送者 $who msgId=$mid 入站，但 allowedUserIds 为空'
        '（未配置白名单）；消息交管家 fail-closed 拒绝并回包 open_id。'
        '请在远程面板「允许的发送者」配置后重启连接。',
      );
      return true;
    }
    AppLogger.instance.warn(
      'feishu',
      'D5 拒绝非白名单入站：sender=$who msgId=$mid 不在 allowedUserIds'
      '（${list.length} 人），连接器边缘已丢弃，不派发 onMessage。',
    );
    return false;
  }

  /// 去重 + 构造入站（轮询/长连接共用口径）；无效或重复返回 null。
  /// 规则1 #14：两层去重——内存 _seen（500 条 FIFO，进程内快路）+
  /// 落盘 seenLog（有界 5000 条，跨重启兜底）：旧 msgId 被内存逐出后
  /// 重投，命中落盘层同样丢弃，不重复派发。
  RemoteInbound? _acceptInbound({
    required String msgId,
    required String senderId,
    required String chatId,
    required String rawText,
  }) {
    var text = rawText.trim();
    // @机器人占位（群聊 @_user_N）剥掉，保证 /help 命令可匹配。
    text = text.replaceAll(RegExp(r'@_user_\d+'), '').trim();
    if (text.isEmpty) return null;
    // D5：发送者白名单边缘闸（非白名单拒绝+留痕；空名单留痕后交管家）。
    if (!_allowInboundSender(senderId, msgId: msgId)) return null;
    if (msgId.isEmpty || _seen.contains(msgId)) return null;
    if (seenLog?.contains(msgId) ?? false) {
      AppLogger.instance.info('feishu', '落盘去重命中（旧 msgId 重投已丢弃）：$msgId');
      return null;
    }
    _seen.add(msgId);
    if (_seen.length > 500) {
      _seen.remove(_seen.first);
    }
    return RemoteInbound(
      channelId: _channelId,
      platform: RemotePlatform.feishu,
      senderId: senderId,
      threadId: chatId,
      text: text,
      messageId: msgId,
      receiveIdType: 'chat_id',
    );
  }

  /// 长连接实时模式（Dart 无官方 SDK，协议按官方 Go SDK 自实现，
  /// 见 feishu_ws_client.dart）：事件推送到即回调 onMessage。
  /// [chatId] 非空只收该会话；留空收机器人所在全部会话（含单聊）。
  Future<void> startRealtime({
    String? chatId,
    void Function(FeishuWsState state, String detail)? onState,
  }) async {
    if (_closed || !_ready) {
      throw StateError('飞书：请先连接验证（换 tenant_access_token）');
    }
    // S3-8：弃用旧实例走 dispose——stop 已不再关自建 client，终局释放
    // （含 A19 关闭语义）收敛到 dispose。
    await _ws?.dispose();
    // A4-7：代际推进——stop 后已在飞的 _handleWsEvent 闭包凭代际丢弃，
    // 不再派发 onMessage/登记 _seen（此前 _ws=null 后旧闭包继续派发）。
    final gen = ++_realtimeGen;
    _ws = FeishuWsClient(
      appId: appId,
      appSecret: appSecret,
      host: host,
      onEvent: (payload) =>
          unawaited(_handleWsEvent(payload, chatId: chatId ?? '', gen: gen)),
      onState: onState,
    );
    await _ws!.start();
  }

  Future<void> stopRealtime() async {
    final ws = _ws;
    _ws = null;
    // A4-7：代际推进——在飞事件闭包失效。
    _realtimeGen++;
    // S3-8：终局释放走 dispose（含自建 client 关闭）。
    await ws?.dispose();
  }

  Future<void> _handleWsEvent(
    Map<String, dynamic> payload, {
    required String chatId,
    required int gen,
  }) async {
    // A4-7：stopRealtime/close 后已在飞的闭包不再派发（代际不匹配丢弃）。
    if (gen != _realtimeGen) return;
    // R-WS-GUARD：unawaited 调用体内无 try/catch——onMessage 同步抛错
    // 会成为未处理异步异常（ws 层只包了回调注册），整体兜底记日志。
    try {
      await _handleWsEventInner(payload, chatId: chatId);
    } catch (e) {
      AppLogger.instance.warn('feishu', '实时事件处理失败：$e');
    }
  }

  Future<void> _handleWsEventInner(
    Map<String, dynamic> payload, {
    required String chatId,
  }) async {
    final header = payload['header'] is Map
        ? Map<String, dynamic>.from(payload['header'] as Map)
        : const <String, dynamic>{};
    final eventType = '${header['event_type'] ?? ''}';
    // B4：卡片交互回调（card.action.trigger）——按钮点击不入消息流，
    // 直接派发回调面（steward 决议人审/斜杠命令）。
    if (eventType == 'card.action.trigger' ||
        eventType == 'card.action.trigger_v1') {
      final action = parseCardActionForTest(payload);
      if (action != null) {
        if (chatId.isNotEmpty &&
            normalizeFeishuChatKeyForTest(action.threadId) !=
                normalizeFeishuChatKeyForTest(chatId)) {
          AppLogger.instance.info(
            'feishu',
            '卡片回调非监听会话 chat=${action.threadId}，跳过',
          );
          return;
        }
        // D6-M4：重投帧去重——命中已见键即忽略（不二次决议/回灌）。
        // 规则1 #14：两层去重同消息路径——内存 _seenCardActions（512
        // FIFO）+ 落盘 seenLog（有界 5000，跨重启）；极端延迟的旧回调
        // 帧被内存逐出后，命中落盘层同样丢弃（重复决议审批不可接受）。
        final dedupKey = _cardActionDedupKey(action);
        if (dedupKey != null) {
          if (_seenCardActions.contains(dedupKey) ||
              (seenLog?.contains(dedupKey) ?? false)) {
            AppLogger.instance.info('feishu', '卡片回调重复帧已忽略：$dedupKey');
            return;
          }
          _seenCardActions.add(dedupKey);
          while (_seenCardActions.length > _maxSeenCardActions) {
            _seenCardActions.remove(_seenCardActions.first);
          }
        }
        AppLogger.instance.info(
          'feishu',
          '卡片回调 action=${action.value} op=${action.operatorId}',
        );
        // A4-5：派发失败回滚去重键——登记先于派发，handler 抛错不回滚则
        // 钉钉/飞书重投帧被去重挡住、审批决议丢失（消息路径 D6-M3 同口径）。
        try {
          _onCardAction?.call(action);
        } catch (_) {
          _seenCardActions.remove(dedupKey);
          rethrow;
        }
        // 规则1 #14：回调决议成功才登记落盘（失败路径不写，重投可再决议）。
        if (dedupKey != null) seenLog?.add(dedupKey);
      }
      return;
    }
    if (eventType != 'im.message.receive_v1') {
      AppLogger.instance.warn(
        'feishu',
        '忽略非 im.message.receive_v1 事件：${header['event_type']}',
      );
      return;
    }
    final event = payload['event'] is Map
        ? Map<String, dynamic>.from(payload['event'] as Map)
        : const <String, dynamic>{};
    final msg = _inboundFromWsEvent(event);
    if (msg == null) {
      AppLogger.instance.warn(
        'feishu',
        '实时事件解析为空（sender_type/msg_type 过滤或 @占位后为空）',
      );
      return;
    }
    if (chatId.isNotEmpty &&
        normalizeFeishuChatKeyForTest(msg.threadId) !=
            normalizeFeishuChatKeyForTest(chatId)) {
      AppLogger.instance.info('feishu', '实时消息非监听会话 chat=${msg.threadId}，跳过');
      return;
    }
    // R4-5：日志不落消息全文，120 字符截断（与轮询路径同口径）。
    // C10：改按 rune 截断，中文/emoji 不再切出乱码。
    final brief = msg.text.runes.length > 120
        ? '${clipRunes(msg.text, 120)}…'
        : msg.text;
    AppLogger.instance.info(
      'feishu',
      '实时收到 msgId=${msg.messageId} chat=${msg.threadId} '
          'text=$brief',
    );
    try {
      onMessage(msg);
    } catch (_) {
      // E3/F7：实时路径“同步 handoff 抛错”时摘除 _seen 去重键（与轮询
      // 路径 D6-M3 同口径）。异步边界：生产 onMessage 是面板 onInbound 的
      // unawaited fire-and-forget（ide_shell_panels_remote_body_connection
      // .dart），Agent 回合异步失败不会同步抛进本 catch——由 _processInbound
      // 顶层 catch 回滚落盘 seenLog + 回 IM 错误包 + 人工重发（at-most-once，
      // 回合含非幂等副作用，不自动整轮重试），连接器内存 _seen 不摘、也不
      // 做进程内 poll 自动补投。仅同步 handoff（及测试同步缝）抛错才走到
      // 下面摘键/rethrow：WS 层派发前已 ack（feishu_ws_client _handleData），
      // 服务端不重投同 msgId；摘键后若轮询渠道同开且水位未推进，下轮
      // pollOnce 重拉该消息可再次入账（纯 WS、轮询未启用时同步失败消息无法
      // 自动恢复）。异常继续上抛，由 _handleWsEvent 兜底记日志。
      _seen.remove(msg.messageId);
      rethrow;
    }
    // 规则1 #14：派发成功才登记落盘去重（与轮询路径同口径）。
    seenLog?.add(msg.messageId);
  }

  /// im.message.receive_v1 的 event 段 → 入站消息（与轮询同口径：
  /// 只收 text、过滤机器人自己、去重、剥 @ 占位）。
  RemoteInbound? _inboundFromWsEvent(Map<String, dynamic> event) {
    final sender = event['sender'] is Map
        ? Map<String, dynamic>.from(event['sender'] as Map)
        : const <String, dynamic>{};
    if ('${sender['sender_type'] ?? ''}' == 'app') return null;
    final message = event['message'] is Map
        ? Map<String, dynamic>.from(event['message'] as Map)
        : const <String, dynamic>{};
    // v2 事件对象字段是 message_type；REST/v1 是 msg_type，两者都收。
    final msgType = '${message['message_type'] ?? message['msg_type'] ?? ''}';
    if (msgType != 'text') return null;
    var text = '';
    try {
      final content = jsonDecode('${message['content'] ?? '{}'}') as Map;
      text = '${content['text'] ?? ''}';
    } catch (_) {}
    final senderInfo = sender['sender_id'] is Map
        ? Map<String, dynamic>.from(sender['sender_id'] as Map)
        : const <String, dynamic>{};
    return _acceptInbound(
      msgId: '${message['message_id'] ?? ''}',
      senderId: '${senderInfo['open_id'] ?? ''}',
      chatId: '${message['chat_id'] ?? ''}',
      rawText: text,
    );
  }

  @override
  Future<void> close() async {
    _closed = true;
    _ready = false;
    // A4-7：代际推进——在飞事件闭包失效。
    _realtimeGen++;
    try {
      // S3-8：终局释放走 dispose（含自建 client 关闭）。
      await _ws?.dispose();
    } catch (_) {}
    _ws = null;
    // A19：仅关闭自建 client（注入的不归本类管）。
    if (_ownsHttp) {
      try {
        _http.close();
      } catch (_) {}
    }
  }
}

/// D59：排干迟到的飞书发送/回复响应——http 包 post 整体缓冲响应体，
/// await 到完成即归还 keep-alive 连接；迟到/错误均吞掉（调用方已按
/// 超时转 StateError 结算）。
Future<void> _drainLateFeishuResponse(Future<http.Response> fut) async {
  try {
    await fut.timeout(const Duration(seconds: 30));
  } catch (_) {}
}
