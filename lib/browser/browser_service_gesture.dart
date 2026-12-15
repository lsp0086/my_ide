part of 'browser_service.dart';

/// H3：Input 手势滚动（browser_service_input.dart 近千行，按 <1000 行规则
/// 拆出同库 part 文件）。
extension BrowserServiceGesture on BrowserService {
  /// H3 手势滚动（Input.synthesizeScrollGesture，
  /// https://chromedevtools.github.io/devtools-protocol/tot/Input/#method-synthesizeScrollGesture）：
  /// 以元素中心相对视口中心的偏移合成真实滚动手势——偏移 dx/dy 为元素
  /// 相对视口中心的位置（正=右/下），传 CDP 前取反（A3-2：
  /// synthesizeScrollGesture 位移语义正值=向左/上滚，与 wheel 的
  /// deltaX/deltaY 正值=向右/下相反），手势起点钳制在视口内（CDP 要求起点位于
  /// 视口），speed 有界（1~10000 px/s，默认 800），gestureSourceType 限
  /// 'mouse'|'touch'。旧内核无该命令（CDP 错误 -32601）时优雅降级
  /// Input.dispatchMouseEvent wheel 路径（同位移注入 mouseWheel 事件）并在
  /// 返回文案注明。selector 定位与 scrollTo 同口径（ref 优先、≤500、预等待）。
  Future<String> scrollGestureTo(
    String selector, {
    String? ref,
    String gestureSourceType = 'mouse',
    int? speed,
  }) async {
    _ensureAlive();
    if (ref != null && ref.trim().isNotEmpty) {
      selector = (await _resolveElementRef(ref)).trim();
    }
    final sel = selector.trim();
    if (sel.isEmpty) throw StateError('selector 不能为空');
    if (sel.length > 500) throw StateError('selector 过长（>500）');
    await _ensureCdp();
    _ensureAlive();
    final ok = await _cdp!.waitForSelector(sel);
    _ensureAlive();
    if (!ok) throw StateError('元素未出现：$sel');
    final nodeId = await _cdp!.querySelectorNodeId(sel);
    if (nodeId == null) throw StateError('元素未出现：$sel');
    final center = quadCenterForTest(await _cdp!.nodeContentQuad(nodeId));
    if (center == null) {
      throw StateError('元素位置数据非法（quad 非 8 数四角）：$sel');
    }
    // 视口尺寸探测（getLayoutMetrics，失败回落名义 800x600，钳制仍可用）。
    Map<String, dynamic> metrics = const {};
    try {
      metrics = await _cdp!.send('Page.getLayoutMetrics');
    } catch (_) {}
    final vp = scrollGestureViewportForTest(metrics);
    // 方向=未钳制元素中心相对视口中心的偏移；起点钳制在视口内。
    final dx = center.x - vp.width / 2;
    final dy = center.y - vp.height / 2;
    final double originX = center.x
        .clamp(1.0, (vp.width - 1).toDouble())
        .toDouble();
    final double originY = center.y
        .clamp(1.0, (vp.height - 1).toDouble())
        .toDouble();
    final spd = (speed ?? 800).clamp(1, 10000);
    final source = gestureSourceType == 'touch' ? 'touch' : 'mouse';
    try {
      // A3-2：CDP synthesizeScrollGesture 位移语义为正值=向左/上滚——
      // 元素在下半屏（dy>0）需向下滚入视口，此前直传正 dy 反而滚出视口。
      // 取反传 CDP（与 wheel 回退路径 deltaX/deltaY 同口径）；返回文案
      // 仍显逻辑偏移 dx/dy（元素相对视口中心位置）。
      await _cdp!.send('Input.synthesizeScrollGesture', {
        'x': originX,
        'y': originY,
        'xDistance': -dx,
        'yDistance': -dy,
        'speed': spd,
        'gestureSourceType': source,
      });
      return 'gestured scroll to $sel（dx=${dx.toStringAsFixed(1)}，'
          'dy=${dy.toStringAsFixed(1)}，speed=$spd，source=$source）';
    } catch (e) {
      // -32601（方法不存在）：回退滚轮路径；其余错误走传输错 reset 口径。
      if (!'$e'.contains('-32601')) {
        if (_isTransportError(e)) await _resetCdp();
        rethrow;
      }
      try {
        await _cdp!.send('Input.dispatchMouseEvent', {
          'type': 'mouseWheel',
          'x': originX,
          'y': originY,
          'deltaX': dx,
          'deltaY': dy,
        });
        return 'scrolled to $sel（手势滚动不支持，已回退滚轮；'
            'dx=${dx.toStringAsFixed(1)}，dy=${dy.toStringAsFixed(1)}）';
      } catch (e2) {
        if (_isTransportError(e2)) await _resetCdp();
        rethrow;
      }
    }
  }
}

/// H3（测试可见）：Page.getLayoutMetrics → 视口 (宽, 高)。依次查
/// cssVisualViewport/visualViewport/cssLayoutViewport/layoutViewport 的
/// clientWidth/clientHeight（≥2 才采信）；全缺失/畸形回落名义 800x600。
({int width, int height}) scrollGestureViewportForTest(
  Map<String, dynamic>? metrics,
) {
  for (final key in const [
    'cssVisualViewport',
    'visualViewport',
    'cssLayoutViewport',
    'layoutViewport',
  ]) {
    final m = metrics?[key];
    if (m is! Map) continue;
    final w = (m['clientWidth'] as num?)?.toInt() ?? 0;
    final h = (m['clientHeight'] as num?)?.toInt() ?? 0;
    if (w >= 2 && h >= 2) return (width: w, height: h);
  }
  return (width: 800, height: 600);
}
