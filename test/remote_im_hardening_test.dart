// 远程 IM 连接器加固回归：飞书 WS 畸形分片 ack 停重投、isCard 纳入 cardButtons；
// 钉钉补投运行中标志单飞。均为源码结构断言锁定修复点防回退。按功能域从自检回归集归位。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String src(String path) => File(path).readAsStringSync();

void main() {
  group('飞书连接器（源码锁定）', () {
    test('WS 畸形分片 warn+ack+丢弃，停重投', () {
      final s = src('lib/ai/feishu_ws_client.dart');
      expect(s.contains('if (payload == null || seq < 0 || seq >= sum)'), isTrue,
          reason: '畸形分片须 warn+ack+丢弃');
    });

    test('isCard 判定纳入 cardButtons', () {
      final s = src('lib/ai/feishu_connector.dart');
      expect(s.contains('msg.cardButtons != null'), isTrue,
          reason: 'isCard 判定须纳入 cardButtons');
    });
  });

  group('钉钉连接器（源码锁定）', () {
    test('补投运行中标志单飞（入队即按标志去重）', () {
      final s = src('lib/ai/dingtalk_connector.dart');
      expect(s.contains('_dispatchRetryRunning'), isTrue);
      expect(s.contains('if (_dispatchRetryRunning) return;'), isTrue,
          reason: '入队须按运行中标志单飞');
    });
  });
}
