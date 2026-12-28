import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/remote_seen_log.dart';
import 'support/safe_delete.dart';

/// 规则1 #14：远程入站两层去重的落盘层。飞书/钉钉连接器的 _seen 内存
/// Set 有界（500 条 FIFO 逐出），极端延迟的旧 msgId 重投在逐出后会被
/// 再次派发。落盘层把已派发 id 记进 jsonl，启动加载、环形有界。
void main() {
  late Directory dir;
  late File log;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('remote_seen_log');
    log = File('${dir.path}/remote-seen.jsonl');
  });

  tearDown(() {
    safeDeleteDirSync(dir);
  });

  test('add 内存即时生效；新实例 load 后仍识别（重启不重投）', () async {
    final a = RemoteSeenLog(log);
    a.add('msg-1');
    a.add('msg-2');
    expect(a.contains('msg-1'), isTrue);
    expect(a.length, 2);
    await a.flush();

    final b = RemoteSeenLog(log);
    await b.load();
    expect(b.contains('msg-1'), isTrue, reason: '重启后内存已逐出的 id 仍不得重投');
    expect(b.contains('msg-2'), isTrue);
  });

  test('空键不登记；加载跳过超长/损坏行', () async {
    final a = RemoteSeenLog(log);
    a.add('');
    expect(a.contains(''), isFalse);
    await a.flush();

    // 直接构造一个含超长行的日志文件模拟损坏残留。
    log.writeAsStringSync(
      'good-key\n${'x' * 600}\n',
      flush: true,
    );
    final b = RemoteSeenLog(log);
    await b.load();
    expect(b.contains('good-key'), isTrue);
    expect(b.length, 1, reason: '超长行（>512）按损坏跳过，不进集合');
  });

  test('超过 maxEntries 环形逐出最旧；load 只保留最近 maxEntries 条', () async {
    final small = 3;
    final a = RemoteSeenLog(log, maxEntries: small);
    for (var i = 0; i < 10; i++) {
      a.add('k$i');
      await a.flush();
    }
    expect(a.length, small, reason: '内存集合环形有界');
    expect(a.contains('k9'), isTrue);
    expect(a.contains('k0'), isFalse, reason: '最旧条目被逐出');

    final b = RemoteSeenLog(log, maxEntries: small);
    await b.load();
    expect(b.length, small, reason: '加载只保留文件尾部 maxEntries 条');
    expect(b.contains('k9'), isTrue);
  });

  test('加载失败按空集处理（回退内存-only 语义，不抛）', () async {
    // 把日志路径换成目录：readAsLines 必然失败 → 空集 + 不抛。
    final asDir = Directory('${dir.path}/not-a-file');
    asDir.createSync();
    final broken = RemoteSeenLog(File(asDir.path));
    await broken.load();
    expect(broken.length, 0);
    expect(broken.contains('anything'), isFalse);
  });
}