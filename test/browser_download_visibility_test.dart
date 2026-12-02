import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// C4 回归：下载默认可见性——建连即 Browser.enable（downloadWillBegin/
/// progress 事件此前仅 setDownloadDir 后可达，未接管目录的下载完全无感）；
/// 未接管时 begin 提示先 browser_download_dir。

void main() {
  test('C4 源码口径：enableLogAndNetwork 含 Browser.enable；begin 未接管提示', () {
    final cdp = File('lib/browser/chrome_cdp.dart').readAsStringSync();
    final enable = cdp.substring(
      cdp.indexOf('Future<bool> enableLogAndNetwork()'),
      cdp.indexOf('isWaitUntilForTest'),
    );
    expect(enable.contains("send('Browser.enable')"), isTrue,
        reason: '建连即订阅 Browser 域下载事件');
    final events =
        File('lib/browser/browser_service_cdp_events.dart').readAsStringSync();
    expect(events.contains('未接管：先 browser_download_dir'), isTrue,
        reason: '未接管目录的下载开始即提示，不再无感失败');
  });
}
