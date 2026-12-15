part of 'browser_service.dart';

/// 20j：Browser 域窗口控制（browser_window 工具 service 侧）——
/// 查询走 Browser.getWindowForTarget（按当前页 targetId 定位窗口），
/// 设置先查 windowId 再 Browser.setWindowBounds（CDP 要求 windowId 寻址）。
/// windowState 白名单校验在 CDP 层参数构造处（非法值直接拒绝不透传）。
extension BrowserServiceWindow on BrowserService {
  /// 查询当前页所属窗口 id 与 bounds（left/top/width/height/windowState）。
  Future<Map<String, dynamic>> windowBounds() async {
    _ensureAlive();
    await _ensureCdp();
    final cdp = _cdp!;
    final tid = cdp.targetId;
    if (tid.isEmpty) throw StateError('无活动 target，无法定位窗口');
    return cdp.getWindowForTarget(tid);
  }

  /// 设置窗口 bounds：x/y/width/height 任意组合（>0 整数）或 windowState
  /// 单独下发（normal|minimized|maximized|fullscreen，CDP 口径 state 与
  /// 几何字段同请求时以 state 优先，这里拆两次调用保证语义清晰）。
  Future<void> setWindowBoundsEx({
    int? x,
    int? y,
    int? width,
    int? height,
    String? windowState,
  }) async {
    _ensureAlive();
    const states = {'normal', 'minimized', 'maximized', 'fullscreen'};
    if (windowState != null && !states.contains(windowState)) {
      throw StateError(
        'windowState 非法：$windowState（normal/minimized/maximized/fullscreen）',
      );
    }
    if (width != null && width <= 0) throw StateError('width 必须 > 0');
    if (height != null && height <= 0) throw StateError('height 必须 > 0');
    if (x == null &&
        y == null &&
        width == null &&
        height == null &&
        windowState == null) {
      throw StateError('未提供任何窗口设置项');
    }
    await _ensureCdp();
    final cdp = _cdp!;
    final tid = cdp.targetId;
    if (tid.isEmpty) throw StateError('无活动 target，无法定位窗口');
    final info = await cdp.getWindowForTarget(tid);
    final windowId = info['windowId'];
    if (windowId is! int) {
      throw StateError('Browser.getWindowForTarget 未返回 windowId');
    }
    if (windowState != null) {
      await cdp.setWindowBounds(windowId, {'windowState': windowState});
    }
    final geom = <String, dynamic>{
      'left': ?x,
      'top': ?y,
      'width': ?width,
      'height': ?height,
    };
    if (geom.isNotEmpty) {
      await cdp.setWindowBounds(windowId, geom);
    }
  }
}
