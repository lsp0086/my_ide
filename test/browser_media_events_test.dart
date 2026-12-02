import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_service.dart';

/// C8 回归：Media 域最小实现——播放器事件/错误进 console 证据流
/// （视频/音频播放错误此前完全不可观测）。

void main() {
  test('Media.playerError 记 pageError 且含 player/code 归因', () {
    final svc = BrowserService();
    addTearDown(svc.dispose);
    svc.mediaEventForTest('Media.playerError', {
      'playerId': 'p1',
      'error': {'code': 'DECODE_ERROR', 'errorMessage': '无法解码视频流'},
    }, pageUrl: 'https://a.test/video');
    final entries = svc.console.entriesWhere(types: {'pageError'});
    expect(entries, hasLength(1));
    expect(entries.single.format(), contains('Media 播放错误'));
    expect(entries.single.format(), contains('player=p1'));
    expect(entries.single.format(), contains('DECODE_ERROR'));
    expect(entries.single.url, 'https://a.test/video');
  });

  test('Media.playerEventsAdded 仅记关键档，error 档记 pageError', () {
    final svc = BrowserService();
    addTearDown(svc.dispose);
    svc.mediaEventForTest('Media.playerEventsAdded', {
      'playerId': 'p1',
      'events': [
        {'value': 'kPlay'},
        {'value': 'kTimeupdate'},
        {'value': 'kError'},
      ],
    }, pageUrl: 'https://a.test/video');
    final errors = svc.console.entriesWhere(types: {'pageError'});
    expect(errors, hasLength(1));
    expect(errors.single.format(), contains('kError'));
    // 全量条目：kPlay 记 log，kTimeupdate 不记（降噪）。
    final all = svc.console.entries;
    expect(all, hasLength(2), reason: '仅 play/error 关键档入库');
  });

  test('无错误信息且无 code 的 playerError 不入条（防噪音）', () {
    final svc = BrowserService();
    addTearDown(svc.dispose);
    svc.mediaEventForTest('Media.playerError', {
      'playerId': 'p1',
      'error': <String, dynamic>{},
    }, pageUrl: 'https://a.test/video');
    expect(svc.console.entries, isEmpty);
  });
}
