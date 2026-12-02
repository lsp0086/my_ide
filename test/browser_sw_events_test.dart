// G2 ServiceWorker 事件观测（browser 工具输出中可见 SW 归因）：注册/版本
// 状态/错误事件按事件自带 URL 归因进 console 证据流（browser_console 召回）。
// 行为走 serviceWorkerEventForTest 直灌（与事件分支同源），接线由
// browser_coverage_profiler_test 的源码口径断言覆盖。
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_service.dart';

void main() {
  group('G2 ServiceWorker 事件归因', () {
    test('workerRegistrationUpdated：注册进 console（log，scopeURL 归因）', () {
      final svc = BrowserService();
      svc.serviceWorkerEventForTest('ServiceWorker.workerRegistrationUpdated', {
        'registrations': [
          {'registrationId': 'r1', 'scopeURL': 'https://a.test/scope/'},
        ],
      });
      final e = svc.console.entries.single;
      expect(e.type, 'log');
      expect(e.message, contains('ServiceWorker 注册'));
      expect(e.message, contains('https://a.test/scope/'));
      expect(e.message, contains('r1'));
      // 归因：scopeURL 即真址。
      expect(e.url, 'https://a.test/scope/');
    });

    test('isDeleted=true 记注销且升 warn 档', () {
      final svc = BrowserService();
      svc.serviceWorkerEventForTest('ServiceWorker.workerRegistrationUpdated', {
        'registrations': [
          {
            'registrationId': 'r2',
            'scopeURL': 'https://a.test/scope/',
            'isDeleted': true,
          },
        ],
      });
      final e = svc.console.entries.single;
      expect(e.type, 'warn');
      expect(e.message, contains('注销'));
    });

    test('workerVersionUpdated：状态变化记条目，同状态重复事件去重不刷屏', () {
      final svc = BrowserService();
      final version = {
        'versionId': 'v1',
        'scriptURL': 'https://a.test/sw.js',
        'status': 'installing',
        'runningStatus': 'starting',
      };
      svc.serviceWorkerEventForTest('ServiceWorker.workerVersionUpdated', {
        'versions': [version],
      });
      // 同版本同状态重复推送：不记新条目。
      svc.serviceWorkerEventForTest('ServiceWorker.workerVersionUpdated', {
        'versions': [version],
      });
      expect(svc.console.entries.length, 1);
      final e = svc.console.entries.single;
      expect(e.message, contains('ServiceWorker 版本'));
      expect(e.message, contains('https://a.test/sw.js'));
      expect(e.message, contains('状态=installing'));
      expect(e.message, contains('运行=starting'));
      expect(e.url, 'https://a.test/sw.js');
      // 状态推进（激活）→ 新条目；去重表只此一个 versionId。
      svc.serviceWorkerEventForTest('ServiceWorker.workerVersionUpdated', {
        'versions': [
          {...version, 'status': 'activated', 'runningStatus': 'running'},
        ],
      });
      expect(svc.console.entries.length, 2);
      expect(svc.console.entries.last.message, contains('状态=activated'));
      expect(svc.swVersionStatusCountForTest, 1);
    });

    test('workerErrorReported：pageError 记条目，source:line:col 归因（1-based）', () {
      final svc = BrowserService();
      svc.serviceWorkerEventForTest('ServiceWorker.workerErrorReported', {
        'error': {
          'errorMessage': {
            'message': 'boom in worker',
            'source': 'https://a.test/sw.js',
            'lineNumber': 2,
            'columnNumber': 6,
          },
        },
      });
      final e = svc.console.entries.single;
      expect(e.type, 'pageError');
      expect(e.message, contains('ServiceWorker 错误：boom in worker'));
      // 0-based → 1-based 展示。
      expect(e.message, contains('（https://a.test/sw.js:3:7）'));
      expect(e.url, 'https://a.test/sw.js');
    });

    test('事件缺 URL 不伪造归因（置 null 回退展示层），畸形参数不抛', () {
      final svc = BrowserService();
      // 注册事件 scopeURL 缺失：归因置 null，正文带 registrationId。
      svc.serviceWorkerEventForTest('ServiceWorker.workerRegistrationUpdated', {
        'registrations': [
          {'registrationId': 'r9'},
        ],
      });
      final e = svc.console.entries.single;
      expect(e.url, isNull);
      expect(e.message, contains('r9'));
      // 畸形参数（registrations 非数组/error 非 Map）不抛错不记条目。
      svc.serviceWorkerEventForTest('ServiceWorker.workerRegistrationUpdated', {
        'registrations': 'bad',
      });
      svc.serviceWorkerEventForTest('ServiceWorker.workerErrorReported', {
        'error': 'bad',
      });
      expect(svc.console.entries.length, 1);
    });
  });
}
