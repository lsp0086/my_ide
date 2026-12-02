part of 'chrome_cdp.dart';

/// 20j Browser 域窗口控制（Browser.setWindowBounds / Browser.getWindowForTarget，
/// https://chromedevtools.github.io/devtools-protocol/tot/Browser/#method-setWindowBounds）：
/// browser_window 工具的 CDP 接线层，参数校验在工具层（windowState 白名单、
/// 尺寸>0），本层透传。windowId 由 Browser.getWindowForTarget（按 targetId
/// 定位当前页所属窗口）取得，set 前由 service 层先查后设。
extension CdpClientBrowser on CdpClient {
  /// 查询 target 所属浏览器窗口 id 与当前 bounds（left/top/width/height/
  /// windowState）。targetId 省略时 CDP 取会话所属 target，此处显式透传防漂移。
  Future<Map<String, dynamic>> getWindowForTarget(String targetId) async {
    final r = await send('Browser.getWindowForTarget', {'targetId': targetId});
    final bounds = r['bounds'];
    return {
      'windowId': (r['windowId'] as num?)?.toInt(),
      'bounds': bounds is Map ? Map<String, dynamic>.from(bounds) : const {},
    };
  }

  /// 设置窗口 bounds（x/y/width/height 键可任意组合；windowState=
  /// normal|minimized|maximized|fullscreen 单独下发）。返回 CDP result
  /// （成功为空表）。
  Future<Map<String, dynamic>> setWindowBounds(
    int windowId,
    Map<String, dynamic> bounds,
  ) async {
    return send('Browser.setWindowBounds', {
      'windowId': windowId,
      'bounds': bounds,
    });
  }
}
