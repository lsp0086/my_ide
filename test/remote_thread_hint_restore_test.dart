import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/dingtalk_connector.dart';
import 'package:my_ide/ai/remote_seen_log.dart';

/// 读取 lib 源码：主文件 + 同名 `_` 前缀 part 拼接（库拆分后按整库断言）。
Future<String> readLibSource(String relPath) async {
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('C2 remote_seen_log 失败回滚', () {
    test('remove 后 contains 为 false 且重启 load 不复发', () async {
      final dir = await Directory.systemTemp.createTemp('seen-rollback');
      try {
        final file = File('${dir.path}/seen.jsonl');
        final log = RemoteSeenLog(file, maxEntries: 100);
        await log.load();
        log.add('msg-1');
        expect(log.contains('msg-1'), isTrue);
        // 派发/处理失败撤销登记。
        log.remove('msg-1');
        expect(log.contains('msg-1'), isFalse);
        // 等串行写链落地（remove 触发 compact 整文件重写）——用 flush 而非
        // 固定延迟：慢平台（Windows）上 append→compact 两步未必在 50ms 内
        // 完成，重开实例 load 会把未收敛的旧键读回。
        await log.flush();
        // 重启模拟：新实例 load 不得再拿回已撤销键（水位已推进+落盘，
        // 若不撤销则该消息被两层去重永久挡在门外）。
        final reopened = RemoteSeenLog(file, maxEntries: 100);
        await reopened.load();
        expect(reopened.contains('msg-1'), isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('remove 未登记键是空转（不触发重写也不抛错）', () async {
      final dir = await Directory.systemTemp.createTemp('seen-noop');
      try {
        final file = File('${dir.path}/seen.jsonl');
        final log = RemoteSeenLog(file, maxEntries: 100);
        await log.load();
        log.add('keep');
        log.remove('never-registered');
        expect(log.contains('keep'), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final reopened = RemoteSeenLog(file, maxEntries: 100);
        await reopened.load();
        expect(reopened.contains('keep'), isTrue);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('C3 钉钉 seenLog 接线', () {
    test('连接器持有落盘去重层并在 connect 时加载', () async {
      final dir = await Directory.systemTemp.createTemp('ding-seen');
      try {
        final file = File('${dir.path}/remote-seen.jsonl');
        final log = RemoteSeenLog(file, maxEntries: 100);
        log.add('mid:old-callback');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        DingTalkConnector(
          clientId: 'id',
          clientSecret: 'secret',
          onMessage: (_) {},
          seenLog: log,
        );
        // 源码口径：判重/登记点均过 seenLog（此前钉钉无此形参，两层去重
        // 在钉钉侧从未投产）。
        final src = await readLibSource('ai/dingtalk_connector.dart');
        expect(src.contains('seenLog?.contains(msgId) ?? false'), isTrue);
        expect(src.contains('seenLog?.add(msgId)'), isTrue);
        expect(src.contains('seenLog?.contains(cardKey) ?? false'), isTrue);
        expect(src.contains('await seenLog?.load()'), isTrue);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('C5 容量逐出单聊类型 hint 兜底', () {
    test('_boundThreadState 逐出前把 type==1 降级为 hint 且 REST 路由先读 struct 再读 hint',
        () async {
      final src = await readLibSource('ai/dingtalk_connector.dart');
      // hint 结构与逐出前降级。
      expect(src.contains('final Map<String, String> _threadTypeHints = {};'), isTrue);
      expect(src.contains("if (evicted != null && evicted.type == '1') {"), isTrue);
      expect(src.contains("_threadTypeHints[evictedKey] = '1';"), isTrue);
      // REST 兜底路由读 hint（此前逐出即丢类型，单聊按群聊发 staffId 必失败）。
      // 第6轮-T5：读取即 LRU 续期——hint 值先 remove 到局部 hintType，
      // 再重插队尾；struct 优先、hint 兜底的归一口径不变。
      expect(
        src.contains(
          "(_threadState[threadId]?.type ?? hintType) == '1'",
        ),
        isTrue,
      );
      expect(
        RegExp(r'_threadTypeHints\.remove\(threadId\)').hasMatch(src),
        isTrue,
        reason: 'T5：读 hint 即 LRU 续期（remove+重插到队尾）',
      );
      expect(
        RegExp(r'_threadTypeHints\[threadId\] = hintType').hasMatch(src),
        isTrue,
      );
    });

    test('hint 有界（FIFO，不超过 _threadStateMaxEntries）', () async {
      final src = await readLibSource('ai/dingtalk_connector.dart');
      expect(
        src.contains('while (_threadTypeHints.length > _threadStateMaxEntries)'),
        isTrue,
      );
    });
  });

  group('C6 启停互斥门禁', () {
    test('三条启动链入口置 _switching、出口 finally 清位', () async {
      final conn = await readLibSource(
        'ui/ide_shell_panels_remote_body_connection.dart',
      );
      // 三条链均为「入口判 _switching → 壳方法 try/finally → Guarded 实体」。
      expect(conn.contains('if (_switching) return;'), isTrue);
      expect(conn.contains('_switching = true;'), isTrue);
      expect(conn.contains('finally {\n      _switching = false;\n    }'), isTrue);
      expect(conn.contains('Future<void> _startLoopbackGuarded('), isTrue);
      expect(conn.contains('Future<void> _startPollingGuarded('), isTrue);
      expect(conn.contains('Future<void> _startRealtimeGuarded('), isTrue);
    });
  });

  group('C7 /send 稳定键一致性', () {
    test('反查走 taskBySession 且新建与主链同键登记', () async {
      final src = await readLibSource('ai/remote_steward.dart');
      expect(src.contains('taskBySession(sessionId) ?? _newSendTask'), isTrue);
      expect(src.contains('return _registerTask(msg, body, stableKey, sessionId);'), isTrue);
    });
  });

  group('C4 入站日志 tag 按平台', () {
    test('回包/失败/错误回包三处改用 msg.platform.name', () async {
      final conn = await readLibSource(
        'ui/ide_shell_panels_remote_body_connection.dart',
      );
      // 三处原硬编码 'feishu' 的动态 tag 口径（钉钉入站日志不再全打
      // feishu，排障渠道归因正确；与 :365 路由入站同口径）。
      expect(conn.contains("'已回包 msgId=\${msg.messageId}'"), isTrue);
      expect(conn.contains("'入站处理失败 msgId=\${msg.messageId}'"), isTrue);
      expect(conn.contains("'错误回包失败 msgId=\${msg.messageId}'"), isTrue);
      // 三处 tag 参数均为平台动态值（源码中各出现一次 msg.platform.name）。
      expect(RegExp(r'msg\.platform\.name').allMatches(conn).length, greaterThanOrEqualTo(3));
      // 入站处理段内不再残留硬编码 'feishu' tag（轮询段落的 feishu tag
      // 属轮询链路固有口径，不在本次替换范围）。
      final inbound = conn.substring(
        conn.indexOf('已回包 msgId=') - 200,
        conn.indexOf('错误回包失败'),
      );
      expect(inbound.contains("AppLogger.instance.info('feishu'"), isFalse);
      expect(inbound.contains("AppLogger.instance.error('feishu'"), isFalse);
    });
  });
}