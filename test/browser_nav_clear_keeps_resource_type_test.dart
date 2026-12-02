// A3-7 回归：导航清缓冲保留条目丢 resourceType。_clearPageBuffersKeepFrom
// 回放 networkFailures.push(n.url, n.errorText) 此前未带 resourceType（对照
// _restorePageBuffers 回滚恢复带），门禁窗口内保留的网络失败条目经清缓冲
// 回放后 type 过滤（browser_network）不再命中。修后回放与回滚恢复同口径带
// resourceType。纯导航事件注入（handleMainNavEventForTest），不启动真实
// Chrome。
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
  test('A3-7：导航清缓冲保留条目回放带 resourceType（与回滚恢复同口径）', () async {
    final svc = BrowserService(policy: _AllowAllPolicy());
    try {
      // 基线页与导航前旧条（导航发起前 → 清掉）。
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'https://a.test/'},
      });
      await _pump();
      svc.networkFailures.push('https://a.test/old.js', 'HTTP 404',
          resourceType: 'Script');
      // 主帧导航 B：_handleMainNavUrl 快照 netKeepFrom 后异步过门禁，落盘
      // 时清旧留新。导航后同步落一条带 type 的失败（seq ≥ 水位 → 保留，
      // 经 clearPageBuffers 后按原记录回放）。
      svc.handleMainNavEventForTest('Page.frameNavigated', {
        'frame': {'id': 'main', 'url': 'https://b.test/'},
      });
      svc.networkFailures.push('https://b.test/api', 'HTTP 503',
          resourceType: 'XHR');
      await _pump();
      final urls = svc.networkFailures.items.map((e) => e.url).toList();
      expect(urls, isNot(contains('https://a.test/old.js')),
          reason: '导航前旧条清掉（保留水位语义不回归）');
      final kept = svc.networkFailures.items
          .where((e) => e.url == 'https://b.test/api')
          .toList();
      expect(kept, hasLength(1));
      expect(
        kept.single.resourceType,
        'XHR',
        reason: '修复点：回放须带 resourceType（此前丢失，type 过滤不命中）',
      );
    } finally {
      await svc.dispose();
    }
  });
}
