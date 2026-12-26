part of 'chrome_cdp.dart';

/// 20b 网络事件等待器（事件驱动，非轮询）：订阅 [LoadEventSource.events]，
/// 按 [mode] 在首个命中事件收敛——'request'=Network.requestWillBeSent、
/// 'response'=Network.responseReceived、'networkIdleEvent'=Page.lifecycleEvent
/// name=networkIdle（首个事件即收敛，与 LoadWaiter waitNetworkIdle 的 500ms
/// 静默窗档并存：静默窗档保留兼容，本档供"下一个 idle 事件"类语义）。
/// URL 匹配由调用方注入 [matches]（browser_service 侧复用 BrowserRouteRule
/// 的 glob/正则/子串口径；chrome_cdp 库不反向依赖 browser_service 库）。
/// loadingFailed 处理：'response' 档已登记命中的在途请求若先收到失败事件，
/// 立即以错误结算等待者（不悬挂到超时）——puppeteer #15644"失败先于拦截/
/// 响应事件到达"同向口径；'request' 档 requestWillBeSent 已即收敛，无需处理。
/// requestWillBeSentExtraInfo 无 URL（仅 extra 头/blockedReason），对本等待器
/// 为噪声事件，显式忽略（登记口径以 requestWillBeSent 为准）。
/// 可取消：[dispose] 释放订阅与定时器（与 LoadWaiter.cancel 同口径，超时/
/// 断开/命中后调用方 finally 释放，不悬挂到 GC）。
class NetworkEventWaiter {
  NetworkEventWaiter(
    LoadEventSource client, {
    required this.timeout,
    required this.mode,
    required bool Function(String url) matches,
  }) : _matches = matches {
    _sub = client.events.listen(
      _onEvent,
      // 连接关闭/错误即失败结算（LoadWaiter onDone/onError 同口径）。
      onDone: () => _finishFailed(StateError('CDP 已关闭，网络等待中止')),
      onError: (Object e) => _finishFailed(StateError('CDP 事件流错误：$e')),
      cancelOnError: false,
    );
    _timer = Timer(timeout, () {
      _finishFailed(StateError('网络事件等待超时（${timeout.inSeconds}s）：未观测到命中事件'));
    });
    if (mode == 'networkIdleEvent') _armIdleWindow();
  }

  /// 'request' | 'response' | 'networkIdleEvent'（service 层已校验白名单）。
  final String mode;
  final Duration timeout;
  final bool Function(String url) _matches;

  final Completer<Map<String, dynamic>> _completer =
      Completer<Map<String, dynamic>>();
  StreamSubscription<Map<String, dynamic>>? _sub;
  Timer? _timer;
  bool _done = false;

  /// 'response' 档已命中请求 URL 的在途 requestId——loadingFailed 命中即失败
  /// 结算（等待响应的请求先失败，不应悬挂到超时）。
  final Map<String, String> _pendingResponseReqIds = {};

  /// networkIdleEvent 档静默窗：订阅即武装（已静止页无 busy→idle 沿，
  /// 此前纯等事件恒假超时）；窗内新请求推迟重武装，到期即收敛。
  Timer? _idleArmTimer;
  static const Duration _idleArmWindow = Duration(milliseconds: 500);

  Future<Map<String, dynamic>> get future => _completer.future;
  bool get isDone => _done || _completer.isCompleted;

  void _onEvent(Map<String, dynamic> e) {
    if (_done) return;
    // E7：主连接档过滤子会话事件——flatten 子会话（OOPIF/worker）事件
    // 带信封 sessionId 汇入同一 broadcast 流，此前不过滤即可命中等待并
    // 错归因主帧。本等待器仅挂主连接（service 侧 buildWaiter 传主
    // CdpClient），sessionId 非空即子会话事件，一律忽略。
    if ('${e['sessionId'] ?? ''}'.isNotEmpty) return;
    final m = '${e['method'] ?? ''}';
    final params = (e['params'] as Map?) ?? const {};
    // idle 静默窗推迟：窗内新请求发出即重武装，保证收敛点网络确已静默。
    if (mode == 'networkIdleEvent' && m == 'Network.requestWillBeSent') {
      _armIdleWindow();
      return;
    }
    switch (mode) {
      case 'request':
        if (m != 'Network.requestWillBeSent') return;
        final url = '${(params['request'] as Map?)?['url'] ?? ''}';
        final rid = '${params['requestId'] ?? ''}';
        if (url.isEmpty || !_matches(url)) return;
        _finish({'mode': mode, 'url': url, 'requestId': rid});
      case 'response':
        if (m == 'Network.requestWillBeSent') {
          // 命中请求登记：后续 loadingFailed 可归因失败（不悬挂到超时）。
          final url = '${(params['request'] as Map?)?['url'] ?? ''}';
          final rid = '${params['requestId'] ?? ''}';
          if (url.isNotEmpty && rid.isNotEmpty && _matches(url)) {
            // 重定向换段：同 requestId 二次 willBeSent（带 redirectResponse）
            // 时覆盖登记为新一跳（旧跳已终态）。
            // B3（2026-12-22）：FIFO 钳制——本表此前为全库唯一无上限在途表
            //（同类 _requestUrls 2000/_extraInfoByReq 500/_sessionUrls 128
            // 均有界）：高频请求页且终态事件迟到/缺失时无界增长。
            if (_pendingResponseReqIds.length >= 2000) {
              _pendingResponseReqIds.remove(
                _pendingResponseReqIds.keys.first,
              );
            }
            _pendingResponseReqIds[rid] = url;
          }
          return;
        }
        if (m == 'Network.loadingFailed') {
          final rid = '${params['requestId'] ?? ''}';
          final url = _pendingResponseReqIds.remove(rid);
          if (url != null) {
            _finishFailed(
              StateError(
                '等待中的请求已失败：$url（${params['errorText'] ?? 'load failed'}）',
              ),
            );
          }
          return;
        }
        if (m == 'Network.loadingFinished') {
          _pendingResponseReqIds.remove('${params['requestId'] ?? ''}');
          return;
        }
        if (m != 'Network.responseReceived') return;
        final resp = params['response'];
        final url = resp is Map ? '${resp['url'] ?? ''}' : '';
        final rid = '${params['requestId'] ?? ''}';
        if (url.isEmpty || !_matches(url)) return;
        _finish({
          'mode': mode,
          'url': url,
          'requestId': rid,
          if (resp is Map) 'status': (resp['status'] as num?)?.toInt(),
        });
      case 'networkIdleEvent':
        if (m != 'Page.lifecycleEvent') return;
        if ('${params['name'] ?? ''}' != 'networkIdle') return;
        _finish({'mode': mode});
      default:
        // service 层白名单已挡，防御分支直接失败结算。
        _finishFailed(StateError('网络等待档位非法：$mode'));
    }
  }

  void _finish(Map<String, dynamic> payload) {
    if (_done || _completer.isCompleted) return;
    _done = true;
    _release();
    _completer.complete(payload);
  }

  void _finishFailed(Object error) {
    if (_done || _completer.isCompleted) return;
    _done = true;
    _release();
    _completer.completeError(error);
  }

  void _armIdleWindow() {
    _idleArmTimer?.cancel();
    _idleArmTimer = Timer(_idleArmWindow, () {
      if (!_done) _finish({'mode': mode});
    });
  }

  void _release() {
    try {
      _idleArmTimer?.cancel();
      _idleArmTimer = null;
    } catch (_) {}
    try {
      _timer?.cancel();
      _timer = null;
    } catch (_) {}
    try {
      _sub?.cancel().catchError((_) {});
      _sub = null;
    } catch (_) {}
  }

  /// 超时/命中/断开后由调用方 finally 释放（幂等）。
  void dispose() {
    // C8：取消路径补消费 completer future——dispose 以错误结算时调用方
    // （finally 释放）通常不再 await，未监听的错误 future 即 unhandled
    // async exception。对齐 LoadWaiter.cancel「消费掉 future」口径：
    // 挂一个吞错消费（先于 completeError 登记，正常路径重复消费无害）。
    unawaited(_completer.future.then((_) {}, onError: (_) {}));
    if (_done) {
      _release();
      return;
    }
    _finishFailed(StateError('网络事件等待已取消'));
  }
}
