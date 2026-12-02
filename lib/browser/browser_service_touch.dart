part of 'browser_service.dart';

/// 20h：触屏事件注入（Input.dispatchTouchEvent）——tap 与滑动序列。
/// 坐标为页面 CSS 像素（与 browser_click 的 quad 坐标同空间），不归一化。
/// 派发前确保触控模拟开启（幂等，重复开启无害）；滑动按 [steps] 插值
/// touchMove（puppeteer touchscreen swiping 口径），步数下限 2 防零步序列。
extension BrowserServiceTouch on BrowserService {
  Future<void> _ensureTouchEmulation() async {
    if (_touchEnabled) return;
    await setTouchEmulationEnabled(true, maxTouchPoints: 5);
    _touchEnabled = true;
  }

  /// 触摸点 tap：touchStart(单点) → touchEnd。
  Future<void> touchTap(double x, double y) async {
    _ensureAlive();
    if (x < 0 || y < 0) throw StateError('触点坐标越界：($x, $y)');
    await _ensureCdp();
    await _ensureTouchEmulation();
    final cdp = _cdp!;
    await cdp.send('Input.dispatchTouchEvent', {
      'type': 'touchStart',
      'touchPoints': [
        {'x': x, 'y': y},
      ],
    });
    await cdp.send('Input.dispatchTouchEvent', {
      'type': 'touchEnd',
      'touchPoints': const [],
    });
  }

  /// 触摸滑动：touchStart(起点) → steps 次 touchMove 插值 → touchEnd。
  Future<void> touchSwipe({
    required double fromX,
    required double fromY,
    required double toX,
    required double toY,
    int steps = 8,
  }) async {
    _ensureAlive();
    if (fromX < 0 || fromY < 0 || toX < 0 || toY < 0) {
      throw StateError(
          '触点坐标越界：($fromX, $fromY) → ($toX, $toY)');
    }
    final n = steps < 2 ? 2 : steps;
    await _ensureCdp();
    await _ensureTouchEmulation();
    final cdp = _cdp!;
    await cdp.send('Input.dispatchTouchEvent', {
      'type': 'touchStart',
      'touchPoints': [
        {'x': fromX, 'y': fromY},
      ],
    });
    for (var i = 1; i <= n; i++) {
      final t = i / n;
      await cdp.send('Input.dispatchTouchEvent', {
        'type': 'touchMove',
        'touchPoints': [
          {
            'x': fromX + (toX - fromX) * t,
            'y': fromY + (toY - fromY) * t,
          },
        ],
      });
    }
    await cdp.send('Input.dispatchTouchEvent', {
      'type': 'touchEnd',
      'touchPoints': const [],
    });
  }
}
