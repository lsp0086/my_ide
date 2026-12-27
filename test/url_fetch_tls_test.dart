// fetch_url / @url 走「门禁连接工厂」时的传输层回归：
// 1. https 首字节必须是 TLS 记录头 0x16，而不是明文 HTTP 请求行——SDK 的
//    `_ConnectionTarget.connect` 只要 connectionFactory 非空就跳过
//    `SecureSocket.startConnect`，工厂返回裸 socket 等于把明文打到 443，
//    线上表现为 `Connection closed before full header was received`；
// 2. http（明文）行为不变，仍是 `GET ... HTTP/1.1`；
// 3. 解析出的地址全被门禁拒掉时不建连、按原因失败。
//
// 注意：本文件不得初始化 TestWidgetsFlutterBinding——它会安装 HttpOverrides，
// 把 HttpClient 换成一律返回 400 的假实现，connectionFactory 根本不会执行。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/guarded_http_client.dart';

/// 起一个本地裸 TCP 服务器，把首个连接收到的第一段字节交给 [onFirst]。
Future<(ServerSocket, Completer<List<int>>, Completer<int>)> _listen() async {
  final first = Completer<List<int>>();
  final accepted = Completer<int>();
  var count = 0;
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((sock) {
    count++;
    if (!accepted.isCompleted) accepted.complete(count);
    sock.listen(
      (data) {
        if (!first.isCompleted) first.complete(data);
      },
      onError: (_) {},
      onDone: () {
        try {
          sock.destroy();
        } catch (_) {}
      },
      cancelOnError: false,
    );
  });
  return (server, first, accepted);
}

void main() {
  test('https 首字节是 TLS 记录头 0x16，不是明文 HTTP', () async {
    final (server, first, _) = await _listen();
    addTearDown(() => server.close());
    final port = server.port;

    final client = HttpClient();
    client.connectionFactory = guardedConnectionFactory(
      resolveHost: (host) async => [InternetAddress.loopbackIPv4],
      rejectResolved: (url) async => null,
      // 对端不发 ServerHello，握手必然超时：只要首个字节对即可。
      handshakeTimeout: const Duration(milliseconds: 300),
    );
    addTearDown(() => client.close(force: true));

    try {
      final req = await client.getUrl(
        Uri.parse('https://tls-probe.example:$port/hello'),
      );
      await req.close();
    } catch (_) {
      // 握手失败属预期：本用例只断言发出去的字节。
    }

    final bytes = await first.future.timeout(const Duration(seconds: 5));
    expect(bytes, isNotEmpty);
    expect(
      bytes.first,
      0x16,
      reason: 'https 必须以 TLS handshake 记录开头，否则就是把明文打到 443',
    );
    // 双重保险：不能出现明文请求行。
    final head = ascii.decode(
      bytes.take(4).toList(),
      allowInvalid: true,
    );
    expect(head.startsWith('GET'), isFalse, reason: '不允许明文 GET 上 443');
  });

  test('http 仍走明文，请求行与响应都可读', () async {
    final first = Completer<List<int>>();
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close());
    final port = server.port;
    server.listen((sock) {
      var got = <int>[];
      sock.listen((data) {
        got = [...got, ...data];
        if (!first.isCompleted) first.complete(got);
        // 简单应答，让 client 侧 close() 正常收尾。
        try {
          sock.write(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: 2\r\n'
            'Connection: close\r\n'
            '\r\n'
            'ok',
          );
        } catch (_) {}
      }, onError: (_) {}, cancelOnError: false);
    });

    final client = HttpClient();
    client.connectionFactory = guardedConnectionFactory(
      resolveHost: (host) async => [InternetAddress.loopbackIPv4],
      rejectResolved: (url) async => null,
    );
    addTearDown(() => client.close(force: true));

    final req = await client.getUrl(Uri.parse('http://plain.example:$port/hello'));
    final resp = await req.close();
    final body = await resp.transform(utf8.decoder).join();
    expect(body, 'ok');

    final bytes = await first.future.timeout(const Duration(seconds: 5));
    final head = ascii.decode(bytes.take(4).toList(), allowInvalid: true);
    expect(head, 'GET ');
    expect(bytes.first, isNot(0x16), reason: 'http 不该被 TLS 升级');
  });

  test('解析地址全被拒时不建连并按原因失败', () async {
    var accepted = 0;
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close());
    server.listen((sock) {
      accepted++;
      sock.destroy();
    });
    final port = server.port;

    final client = HttpClient();
    client.connectionFactory = guardedConnectionFactory(
      // 解析结果为空（如全被私网规则剔除）。
      resolveHost: (host) async => const <InternetAddress>[],
      rejectResolved: (url) async => '解析地址均属私网，已拒绝',
    );
    addTearDown(() => client.close(force: true));

    Object? error;
    try {
      final req = await client.getUrl(
        Uri.parse('https://blocked.example:$port/x'),
      );
      await req.close();
    } catch (e) {
      error = e;
    }
    expect(error, isNotNull, reason: '门禁拒绝必须让请求失败');
    expect('$error', contains('私网'));
    // 给事件循环一点时间，确认确实没建立连接。
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(accepted, 0, reason: '被拒的地址不允许建连');
  });
}
