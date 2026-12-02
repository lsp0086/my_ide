import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_console.dart';

/// C5 回归：console/网络记录帧归因——双 iframe 同 URL 各报错时凭
/// @frame 标区分来源帧；请求表支持按帧过滤。

void main() {
  test('console 条目帧归因：同 URL 双帧各抛错可区分', () {
    final store = BrowserConsoleStore();
    store.pushText(
      'error',
      ' boom A',
      url: 'https://a.test/app.js',
      frameId: 'F-IFRAME-1',
    );
    store.pushText(
      'error',
      ' boom B',
      url: 'https://a.test/app.js',
      frameId: 'F-IFRAME-2',
    );
    // 主帧条目不注帧（URL 归因已足够）。
    store.pushText('log', ' main ok', url: 'https://a.test/');
    final all = store.entriesWhere(types: {'error'});
    expect(all, hasLength(2));
    expect(all[0].frameId, 'F-IFRAME-1');
    expect(all[1].frameId, 'F-IFRAME-2');
    // format 渲染 @frame 标；主帧条目无帧标。
    expect(store.entries[0].format(), contains('@frame:F-IFRAME-1'));
    expect(store.entries[2].format(), isNot(contains('@frame:')));
  });

  test('请求表帧归因：add 入库 + frameContains 过滤 + format 渲染', () {
    final store = BrowserRequestStore();
    store.add('r1', 'https://a.test/data', frameId: 'F-1');
    store.add('r2', 'https://a.test/data', frameId: 'F-2');
    store.add('r3', 'https://a.test/data');
    // 双 iframe 同 URL 按帧分片。
    expect(store.itemsWhere(frameContains: 'F-1').single.requestId, 'r1');
    expect(store.itemsWhere(frameContains: 'F-2').single.requestId, 'r2');
    expect(store.itemsWhere(frameContains: 'F-'), hasLength(2));
    // markResponse/markFailed 保留帧归因。
    store.markResponse('r1', statusCode: 200);
    store.markFailed('r2', 'net::ERR_FAILED');
    expect(store.itemsWhere(frameContains: 'F-1').single.statusCode, 200);
    expect(store.itemsWhere(frameContains: 'F-2').single.errorText,
        contains('ERR_FAILED'));
    expect(store.itemsWhere().first.format(), contains('@frame:F-'));
    // 无帧记录 format 不含帧标。
    expect(store.itemsWhere().last.format(), isNot(contains('@frame:')));
  });

  // Round：push 的有界重建分支（正文 >4000 / url >512 触发）此前只搬
  // type/message/url/line/time，丢掉 frameId——长堆栈/长 data: URL 的
  // iframe 错误条目归因失效。以下两例覆盖两条触发路径。
  test('push 有界重建保留 frameId：超长正文（>4000）', () {
    final store = BrowserConsoleStore();
    store.push(BrowserConsoleEntry(
      type: 'exception',
      message: 'x' * 5000,
      url: 'https://a.test/app.js',
      frameId: 'F-IFRAME-1',
    ));
    final e = store.entries.single;
    expect(e.message.length, lessThanOrEqualTo(4000 + 64),
        reason: '正文被截断（走 bounded 重建分支）');
    expect(e.frameId, 'F-IFRAME-1',
        reason: '重建不得丢来源帧归因');
    expect(e.format(), contains('@frame:F-IFRAME-1'));
    // 截断条目仍可被 types 过滤召回（错误保底不被逐出）。
    expect(store.entriesWhere(types: {'exception'}), hasLength(1));
  });

  test('push 有界重建保留 frameId：超长 URL（>512）', () {
    final store = BrowserConsoleStore();
    store.push(BrowserConsoleEntry(
      type: 'error',
      message: ' boom in iframe',
      url: 'data:text/plain;base64,${'A' * 600}',
      frameId: 'F-IFRAME-2',
    ));
    final e = store.entries.single;
    expect(e.url, isNotNull);
    expect(e.url!.length, lessThanOrEqualTo(512 + 64),
        reason: 'URL 被截断（走 bounded 重建分支）');
    expect(e.frameId, 'F-IFRAME-2',
        reason: 'URL 截断重建不得丢来源帧归因');
    expect(e.format(), contains('@frame:F-IFRAME-2'));
  });
}
