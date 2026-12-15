// C5/E5 回归（browser_service_nav_events.dart）：
// C5——about:blank 主帧导航豁免不同步真址：修前 raw=='about:blank' 直接
//     return，_currentUrl 滞留上一公网业务页，openLocalHtml/页面自导航到
//     about:blank 后 read/wait/screenshot 全把空白页内容套旧公网 URL 归因
//     错页。修后保留豁免语义（不清缓冲、不置 blocked、不记 pageError），但
//     主帧空白导航仍同步 _currentUrl='about:blank'（与 openLocalHtml 既有
//     归因口径对齐）。
// E5——bfcache 失效归因：CDP Page.backForwardCacheNotUsed（实验性）此前无
//     监听，回退不满足 bfcache 条件时表现为"页面像重新加载了"却查不到原因。
//     修后同文件订阅该事件并按 url/reason 留一行中文归因记录；老内核无此
//     事件/无参数字段即静默无操作，不抛错。
// 手法：纯导航事件注入（handleMainNavEventForTest / bfcacheNotUsedForTest），
// 不起真实 Chrome（照 browser_blank_nav_gate_exempt_test 同模式）。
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

Future<void> _pump([int ms = 20]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  group('C5 about:blank 主帧导航真址同步', () {
    test('主帧导航 about:blank 后归因 URL 为 about:blank（豁免语义不变）', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://a.test/'},
        });
        await _pump();
        expect(svc.currentUrl, 'https://a.test/');
        // 留一条旧页证据：豁免分支不得清缓冲。
        svc.console.pushText('pageError', 'old-evidence');
        // 主帧空白导航。
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'about:blank'},
        });
        await _pump();
        expect(
          svc.currentUrl,
          'about:blank',
          reason: 'C5：空白导航须同步真址（与 openLocalHtml 归因口径对齐）',
        );
        // 豁免语义保留：不置 blocked、不误记 pageError、不清缓冲。
        expect(svc.urlBlocked, isFalse, reason: '不置 blocked');
        expect(
          svc.console.entries.any((e) => e.message.contains('被门禁拒绝')),
          isFalse,
          reason: '不误记 pageError',
        );
        expect(
          svc.console.entries.map((e) => e.message),
          contains('old-evidence'),
          reason: '豁免不清当页缓冲（保留旧页证据）',
        );
      } finally {
        await svc.dispose();
      }
    });

    test('空白导航重复到达幂等（同址不重复刷 console）', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'about:blank'},
        });
        await _pump();
        // 空白豁免不加 console 条目（保持豁免语义：只同步真址）。
        expect(
          svc.console.entries.where((e) => e.message.contains('about:blank')),
          isEmpty,
          reason: 'C5：空白导航只同步真址，不新增 console 条目',
        );
        // 再次同址空白导航：真址不变，无副作用。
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

    test('从空白页再导航到业务 URL：真址照常跟随（豁免不锁死归因）', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'about:blank'},
        });
        await _pump();
        expect(svc.currentUrl, 'about:blank');
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://b.test/'},
        });
        await _pump();
        expect(svc.currentUrl, 'https://b.test/');
        expect(svc.urlBlocked, isFalse);
      } finally {
        await svc.dispose();
      }
    });

    test('源码口径：about:blank 分支同步 _currentUrl 且仍提前 return', () async {
      final src = await File(
        'lib/browser/browser_service_nav_events.dart',
      ).readAsString();
      final branch = src.indexOf("if (raw == 'about:blank') {");
      expect(branch, greaterThanOrEqualTo(0));
      final body = src.substring(branch, branch + 900);
      expect(body.contains('_currentUrl = raw;'), isTrue,
          reason: 'C5：空白导航须同步真址');
      // 豁免语义保留：分支内仍提前 return（不过门禁、不清缓冲）。
      final retIdx = body.indexOf('return;', body.indexOf('_currentUrl = raw;'));
      expect(retIdx, greaterThanOrEqualTo(0),
          reason: 'C5：同步真址后仍提前 return，豁免语义不变');
    });
  });

  group('E5 bfcache 失效归因', () {
    test('Page.backForwardCacheNotUsed 到达留中文归因行（url/reason）', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://a.test/'},
        });
        await _pump();
        // 注入实验性事件：老内核无此事件/无参数字段即静默（不抛）。
        svc.bfcacheNotUsedForTest({
          'url': 'https://a.test/',
          'reason': 'Crash',
          'explanation': 'The page was crashed before.',
        });
        await _pump();
        final msgs = svc.console.entries.map((e) => e.message).join('\n');
        expect(msgs, contains('bfcache 未生效'));
        expect(msgs, contains('本次回退按重新加载处理'));
        // reason/explanation 透出（排查"为什么没走 bfcache"）。
        expect(msgs, contains('reason=Crash'));
        expect(msgs, contains('explanation=The page was crashed before.'));
        // 归因 URL 用事件自带 url。
        final entry = svc.console.entries.firstWhere(
          (e) => e.message.contains('bfcache 未生效'),
        );
        expect(entry.url, 'https://a.test/');
      } finally {
        await svc.dispose();
      }
    });

    test('空事件体静默无操作（老内核降级不刷屏、不抛）', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://a.test/'},
        });
        await _pump();
        final before = svc.console.entries.length;
        // 无 url/reason/explanation：不留空条目。
        svc.bfcacheNotUsedForTest(const {});
        await _pump();
        expect(
          svc.console.entries.where((e) => e.message.contains('bfcache')),
          isEmpty,
          reason: '空事件体不得留空条目',
        );
        expect(svc.console.entries.length, before);
      } finally {
        await svc.dispose();
      }
    });

    test('字段缺失时归因回退当前页（不伪造 URL）', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://a.test/'},
        });
        await _pump();
        // 仅 reason（无 url）：归因回退当前页。
        svc.bfcacheNotUsedForTest({'reason': 'OptOut'});
        await _pump();
        final entry = svc.console.entries.firstWhere(
          (e) => e.message.contains('bfcache 未生效'),
        );
        expect(entry.url, 'https://a.test/');
        expect(entry.message, contains('reason=OptOut'));
      } finally {
        await svc.dispose();
      }
    });

    test('bfcache 失效不污染 loaded/URL 归因（只记一条 nav 痕迹）', () async {
      final svc = BrowserService(policy: _AllowAllPolicy());
      try {
        svc.handleMainNavEventForTest('Page.frameNavigated', {
          'frame': {'id': 'main', 'url': 'https://a.test/'},
        });
        await _pump();
        svc.bfcacheNotUsedForTest({
          'url': 'https://a.test/',
          'reason': 'ScriptBlocker',
        });
        await _pump();
        // 真址不被改写、blocked 不置位（失效只是解释性归因）。
        expect(svc.currentUrl, 'https://a.test/');
        expect(svc.urlBlocked, isFalse);
      } finally {
        await svc.dispose();
      }
    });

    test('源码口径：事件分支走 try/catch 静默，异常不阻断事件流', () async {
      final src = await File(
        'lib/browser/browser_service_nav_events.dart',
      ).readAsString();
      final fn = src.indexOf('void _onBfcacheNotUsed(');
      expect(fn, greaterThanOrEqualTo(0), reason: 'E5：处理器须存在');
      final body = src.substring(fn);
      expect(body.contains('Page.backForwardCacheNotUsed'), isTrue,
          reason: 'E5：注释须标明 CDP 事件来源');
      // 静默降级：try + catch(_)（老内核无此事件不抛）。
      expect(body.contains('try {'), isTrue);
      expect(body.contains('} catch (_) {'), isTrue);
      // 空载荷早退（防刷屏）。
      expect(body.contains('if (url.isEmpty && reason.isEmpty && explanation.isEmpty) return;'),
          isTrue);
      // 测试钩子与生产同源（同文件订阅 + 直灌入口）。
      expect(body.contains('void bfcacheNotUsedForTest('), isTrue);
    });
  });
}