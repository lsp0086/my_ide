// 浏览器 CDP 可靠性回归：残留 userDir janitor 并发登记串行写链不丢条目；本地复用
// 重连 targetUrl 提示、printToPdf 换连复检与唯一名、子会话上下文归因表容量兜底、
// 网络在途响应表 FIFO 钳制。行为可测项走真实断言，接线/私有路径按仓库口径做源码
// 结构断言。按功能域从自检回归集归位；janitor 基础登记/去重/启动清理已在
// browser_cdp_session_lifecycle_test.dart C19 覆盖，本文件保留其独有并发写链项。
// 不与既有 browser_cdp_hardening_test.dart（截图钳制/写通道主题）重复。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

String src(String path) => File(path).readAsStringSync();

void main() {
  group('janitor 残留目录清单并发写链（行为）', () {
    test('20 路并发 register 不丢条目、不重复', () async {
      final support = await Directory.systemTemp.createTemp('janitor-');
      StaleUserDirJanitor.supportDirForTest = support;
      addTearDown(() async {
        StaleUserDirJanitor.supportDirForTest = null;
        try {
          await support.delete(recursive: true);
        } catch (_) {}
      });
      // 修复前“读→加→整体重写”无锁，后写覆盖先写丢条目（janitor 兜底自身不可靠）。
      // 串行写链后全部保留。
      await Future.wait([
        for (var i = 0; i < 20; i++)
          StaleUserDirJanitor.register('/tmp/fake-cdp-dir-$i'),
      ]);
      await StaleUserDirJanitor.flush();
      final f = File('${support.path}/${StaleUserDirJanitor.fileName}');
      final lines = (await f.readAsLines())
          .where((l) => l.trim().isNotEmpty)
          .toList();
      expect(lines.length, 20, reason: '并发登记不得丢条目');
      expect(lines.toSet().length, 20, reason: '不得重复');
    });
  });

  group('CDP 重连/打印/归因/在途（源码锁定）', () {
    test('本地复用重连传 targetUrl 提示（外部+本地两分支）', () {
      final s = src('lib/browser/browser_service_cdp.dart');
      expect(s.contains('targetUrl: hintUrl'), isTrue,
          reason: '本地路径须与外部端点同口径');
      expect(
          'targetUrl: hintUrl'.allMatches(s).length, greaterThanOrEqualTo(2),
          reason: '外部 + 本地两分支均传提示');
    });

    test('printToPdf 换连复检：连接复位抛可重试错误', () {
      final s = src('lib/browser/browser_service_eval_media.dart');
      expect(s.contains('if (streamCdp == null)'), isTrue);
      expect(s.contains("throw StateError('浏览器连接已复位，请重试');"), isTrue);
    });

    test('printToPDF 文件名微秒时间戳+计数后缀', () {
      final s = src('lib/browser/browser_service_eval_media.dart');
      expect(s.contains(r'pdf-$stamp-$rand.pdf'), isTrue);
      expect(s.contains('microsecondsSinceEpoch'), isTrue);
      expect(src('lib/browser/browser_service.dart').contains('_pdfCounter'),
          isTrue);
    });

    test('子会话上下文归因表统一容量兜底（插入序+最旧逐出）', () {
      final svc = src('lib/browser/browser_service.dart');
      expect(svc.contains('_ctxIdsInOrder'), isTrue,
          reason: '插入序登记表须存在');
      final handler = src('lib/browser/browser_service_cdp_handler.dart');
      expect(handler.contains('_evictOldestContextIfFull'), isTrue);
      expect(handler.contains('_ctxIdsInOrder'), isTrue);
    });

    test('网络等待器在途响应表 FIFO 钳制（>=2000 逐出）', () {
      final s = src('lib/browser/chrome_cdp_network_waiter.dart');
      expect(s.contains('_pendingResponseReqIds.length >= 2000'), isTrue);
    });
  });
}
