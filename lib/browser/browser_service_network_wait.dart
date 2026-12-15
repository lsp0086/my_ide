part of 'browser_service.dart';

/// 20b：网络事件等待（browser_wait waitMode 事件驱动档的 service 侧）。
/// 事件驱动非轮询：'request'=Network.requestWillBeSent、
/// 'response'=Network.responseReceived、'networkIdleEvent'=Page.lifecycle
/// name=networkIdle。URL 匹配复用 BrowserRouteRule 的 glob/正则/子串三态
/// 口径（pattern 空=任意 URL 即命中）。loadingFailed 先于响应到达时等待器
/// 即失败结算（chrome_cdp_network_waiter.dart 口径），不悬挂到超时。
extension BrowserServiceNetworkWait on BrowserService {
  /// 等待下一个命中 [pattern] 的网络事件。返回
  /// `{mode, url?, requestId?, status?}`（networkIdleEvent 档仅 mode）。
  Future<Map<String, dynamic>> waitForNetworkEvent({
    required String mode,
    String pattern = '',
    Duration timeout = const Duration(seconds: 10),
  }) async {
    _ensureAlive();
    const allowed = {'request', 'response', 'networkIdleEvent'};
    if (!allowed.contains(mode)) {
      throw StateError('waitMode 非法：$mode（request/response/networkIdleEvent）');
    }
    // C1（本轮）：先订阅后健康探测——_ensureCdp 节流窗（10s）过期时会先跑
    // evaluate('1') 探测（忙页可吃满 5s 超时），探测期间页面自发触发的
    // 匹配 request/response 全部漏收（订阅滞后 → waitMode=request 假超时）。
    // 已有 CDP 会话先建等待器完成订阅，探测后若实例已重连再迁移重等。
    NetworkEventWaiter buildWaiter(CdpClient cdp) {
      // C52：networkIdleEvent 档 lifecycle 降级（与 R20-C5 同口径）——
      // Page.setLifecycleEventsEnabled 失败（lifecycleOk=false）时无
      // lifecycle 事件源，按 name=networkIdle 等待恒等满超时报"未观测到
      // 命中事件"，误导排查。现订阅失败即显式降级为 response 档。
      var effectiveMode = mode;
      if (mode == 'networkIdleEvent' && !cdp.lifecycleOk) {
        effectiveMode = 'response';
        // 改档显式落日志：此前静默降级，调用方无从得知实际等待语义已变。
        console.pushText(
          'nav',
          'lifecycle 事件不可用，networkIdleEvent 档降级为 response 档',
        );
      }
      final rule = BrowserRouteRule(
        id: 'network-wait',
        pattern: pattern.trim(),
      );
      return NetworkEventWaiter(
        cdp,
        timeout: timeout,
        mode: effectiveMode,
        matches: (url) => rule.matches(url),
      );
    }

    final preCdp = _cdp;
    var waiter = preCdp == null ? null : buildWaiter(preCdp);
    // C2：建 waiter 即挂错误消费——ensure 失败或连接在 ensure 期间断开时，
    // waiter 订阅的 onDone 会先于调用方 await 结算 completeError，无监听
    // 的 future 即成 unhandled error（仅靠 catch 里 dispose 的消费兜底
    // 赶不上 onDone 的先行结算）。与 NetworkEventWaiter.dispose 同口径：
    // 多挂一个吞错消费不影响调用方 await 同一 future 的结果/错误。
    if (waiter != null) {
      unawaited(waiter.future.then((_) {}, onError: (_) {}));
    }
    // C2：ensure 抛错（建连超时/启动失败）时必须先释放已建 waiter——
    // 旧口径 ensure 的异常直接穿出，finally 覆盖不到此处，waiter 的
    // 订阅与超时 Timer 悬挂到满超时才 _finishFailed completeError，
    // 此时调用方早因 ensure 异常离开，该错误 future 无监听者即成
    // unhandled error。命中即 dispose（订阅+future 一并释放）再上抛。
    try {
      await _ensureCdp();
    } catch (_) {
      waiter?.dispose();
      rethrow;
    }
    final cdp = _cdp!;
    if (waiter == null || !identical(preCdp, cdp)) {
      // 探测期重连换了实例：旧实例事件流已终结（onDone 失败结算），
      // 迁移到新实例重等（损失仅限断连窗口，不可避免）。
      waiter?.dispose();
      waiter = buildWaiter(cdp);
    }
    try {
      return await waiter.future;
    } finally {
      waiter.dispose();
    }
  }
}
