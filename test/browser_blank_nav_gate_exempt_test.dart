// A3-5 回归（C5 起真址同步）：about:blank 主帧导航误判门禁拒绝。页面执行
// location.href='about:blank' 后，主帧 frameNavigated 进 _handleMainNavUrl，
// gateUrl 拒绝非 http(s) 即判 blocked：_currentUrl 被改写、_urlBlocked 置位、
// 误记 pageError，后续 read/wait 全被拒。修后主帧 about:blank 与 open 的
// isBlank（navigation.dart:1034）同口径豁免——不过门禁、不置 blocked、不记
// pageError；C5 再把真址补齐（此前滞留上一公网页致 read/wait/screenshot
// 把空白页内容错挂旧 URL，openLocalHtml/switchTarget 均按 'about:blank'
// 归因）。纯导航事件注入（handleMainNavEventForTest），不启动真实 Chrome。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/url_fetch_policy.dart';
import 'package:my_ide/browser/browser_service.dart';

/// 门禁恒放行策略（不触真实 DNS）。
class _AllowAllPolicy extends UrlFetchPolicy {
  @override
  Future<String?> rejectResolved(Uri uri) async => null;

  @override
  Future<List<InternetAddress>?> lookupChecked(String host) async => null;
}

Future<void> _pump([int ms = 30]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  test('A3-5/C5：主帧 about:blank 豁免门禁——真址同步 blank、blocked 不置、无误报 pageError', () async {
    final svc = BrowserService(policy: _AllowAllPolicy());
    try {
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'https://a.test/'},
      });
      await _pump();
      expect(svc.currentUrl, 'https://a.test/');
      // 页面自导航到 about:blank（此前被 gateUrl 判非 http(s) → 拒绝改写）。
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'about:blank'},
      });
      await _pump();
      expect(
        svc.currentUrl,
        'about:blank',
        reason: 'C5：豁免但同步真址（空白页内容不再错挂旧公网 URL）',
      );
      expect(
        svc.urlBlocked,
        isFalse,
        reason: '不置 blocked（此前 read/wait 全被拒的根源）',
      );
      expect(
        svc.console.entries.any((e) => e.message.contains('被门禁拒绝')),
        isFalse,
        reason: '不误记 pageError',
      );
      // targetInfoChanged 兜底路径同口径：mainTargetInfoChangedUrl 返回
      // about:blank 亦豁免+同步真址（共用 _handleMainNavUrl）。
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'about:blank'},
      });
      await _pump();
      expect(svc.currentUrl, 'about:blank');
      expect(svc.urlBlocked, isFalse);
    } finally {
      await svc.dispose();
    }
  });

  test('A3-5 对照：真被拒 URL（无工作区 file://）门禁语义不回归', () async {
    final svc = BrowserService(policy: _AllowAllPolicy());
    try {
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'https://a.test/'},
      });
      await _pump();
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'file:///etc/passwd'},
      });
      await _pump();
      expect(
        svc.currentUrl,
        'file:///etc/passwd',
        reason: 'D1：拒绝即同步真址+blocked（门禁既有口径）',
      );
      expect(svc.urlBlocked, isTrue);
      expect(
        svc.console.entries.any((e) => e.message.contains('被门禁拒绝')),
        isTrue,
      );
    } finally {
      await svc.dispose();
    }
  });
}
