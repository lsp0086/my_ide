import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/loopback_channel.dart';
import 'package:my_ide/ai/remote_channel.dart';
import 'package:my_ide/ai/webhook_intake.dart';

/// 规则2 #2：loopback 回环渠道生产接线（WebhookIntake 已测未接线的
/// 缺口收尾）。链路：WebhookIntake（127.0.0.1 + 常量时间 Bearer）收包
/// → LoopbackChannel 造 RemoteInbound → 宿主既有 steward 链路。
void main() {
  test('generateLoopbackToken：64 位十六进制（256bit 随机，仅内存）', () {
    final token = generateLoopbackToken();
    expect(token.length, 64);
    expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(token), isTrue);
    expect(generateLoopbackToken() != generateLoopbackToken(), isTrue);
  });

  test('toInbound：hook 事件 → RemoteInbound（thread/sender/平台归一）', () {
    var received = 0;
    final channel = LoopbackChannel(
      token: 't',
      port: 1,
      onMessage: (_) => received++,
    );
    final msg = channel.toInbound(
      WebhookEvent(
        name: 'ci',
        payload: {'task': '修复失败构建'},
        receivedAt: DateTime.now(),
      ),
    );
    expect(msg.platform, RemotePlatform.loopback);
    expect(msg.threadId, kLoopbackThreadId);
    expect(msg.senderId, kLoopbackSenderId);
    expect(msg.text, '修复失败构建');
    expect(msg.messageId.startsWith('hook:ci:'), isTrue);
    expect(received, 0, reason: 'toInbound 是纯转换，不应触发入站回调');

    // 空文本事件在 handleEvent 出口丢弃（不入站）。
    channel.handleEvent(
      WebhookEvent(
        name: 'empty',
        payload: <String, dynamic>{},
        receivedAt: DateTime.now(),
      ),
    );
    expect(received, 0);
  });

  test('启动后 127.0.0.1 收包（Bearer 鉴权）→ onMessage 收到归一入站', () async {
    final got = <RemoteInbound>[];
    final channel = LoopbackChannel(
      token: 'tok-abc',
      port: 0, // 系统分配端口
      onMessage: got.add,
    );
    await channel.connect(() {});
    final port = channel.boundPort;
    expect(port, greaterThan(0), reason: '0=系统分配，启动后须返回真实端口');
    expect(channel.running, isTrue);

    final client = HttpClient();
    final req = await client.openUrl(
      'POST',
      Uri.parse('http://127.0.0.1:$port/hook/ci'),
    );
    req.headers.set('authorization', 'Bearer tok-abc');
    req.headers.contentType = ContentType('application', 'json');
    req.add(utf8.encode(jsonEncode({'task': '修这个 bug'})));
    final res = await req.close();
    await res.drain();
    client.close();
    expect(res.statusCode, 200);

    // onEvent 同步派发；给事件循环一个微任务/IO 窗口。
    for (var i = 0; i < 20 && got.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(got.length, 1);
    expect(got.single.text, '修这个 bug');
    expect(got.single.platform, RemotePlatform.loopback);

    await channel.close();
    expect(channel.running, isFalse);
    expect(channel.boundPort, 0, reason: '停止后端口释放（不泄漏）');
  });

  test('错误 Bearer 被 403 拒绝且不入站', () async {
    final got = <RemoteInbound>[];
    final channel = LoopbackChannel(
      token: 'right-token',
      port: 0,
      onMessage: got.add,
    );
    await channel.connect(() {});
    final port = channel.boundPort;
    final client = HttpClient();
    final req = await client.openUrl(
      'POST',
      Uri.parse('http://127.0.0.1:$port/hook/ci'),
    );
    req.headers.set('authorization', 'Bearer wrong');
    req.headers.contentType = ContentType('application', 'json');
    req.write(jsonEncode({'task': 'x'}));
    final res = await req.close();
    await res.drain();
    client.close();
    expect(res.statusCode, 403);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(got, isEmpty);
    await channel.close();
  });

  test('send 回传仅做有界记录（环形保留 maxOutboundKeep）', () async {
    final channel = LoopbackChannel(
      token: 't',
      port: 1,
      onMessage: (_) {},
      maxOutboundKeep: 2,
    );
    for (var i = 0; i < 5; i++) {
      await channel.send(RemoteOutbound(threadId: 'x', text: 't$i'));
    }
    expect(channel.outbound.length, 2);
    expect(channel.outbound.last.text, 't4');
    expect(channel.outbound.first.text, 't3');
  });
}