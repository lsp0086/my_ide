// E2 回归：WebDAV download 错误响应体未脱敏——网关错误页会回显请求头，
// Basic Authorization 明文经异常串上屏（webdav_panel 直接 _snack('恢复失败：
// $e')）并持久化到 webdav.lastAutoBackupError。修复：与 upload D12 口径一致，
// 1KB 截断后过 AppLogger.redactSensitiveText 再拼异常。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/webdav_backup.dart';

void main() {
  test('E2 下载错误体含 Authorization 时脱敏后再上屏', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() async => server.close(force: true));
    server.listen((req) async {
      if (req.method == 'HEAD') {
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }
      req.response.statusCode = 500;
      req.response.write('Internal gateway error\r\n');
      req.response.write('Echo headers:\r\n');
      // 网关错误页原样回显 Authorization 头（Basic 凭据）。
      req.response
          .write('Authorization: Basic dXNlcjpwYXNzd29yZA==\r\n');
      await req.response.close();
    });

    String? message;
    try {
      await WebDavBackup.download(WebDavConfig(
        url: 'http://127.0.0.1:${server.port}',
        username: 'u',
        password: 'p',
        allowInsecureHttp: true,
      ));
      fail('download 必须以 Exception 失败');
    } catch (e) {
      message = '$e';
    }

    expect(message, contains('WebDAV 下载失败 HTTP 500'));
    expect(message, contains('Internal gateway error'),
        reason: '错误信息本身仍可读');
    expect(message, contains('<redacted>'), reason: '凭据被打码');
    expect(message, isNot(contains('dXNlcjpwYXNzd29yZA==')),
        reason: 'Basic 令牌不得明文上屏');
  });

  test('E2 错误体截断在多字节字符中段也不抛 FormatException', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() async => server.close(force: true));
    server.listen((req) async {
      if (req.method == 'HEAD') {
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }
      req.response.statusCode = 502;
      // 1KB 上限截断后尾部落在多字节字符中段（3 字节 UTF-8 的中间）——
      // 无 allowMalformed 时 utf8.decode 抛 FormatException 掩盖真实错误。
      final huge = <int>[for (var i = 0; i < 1022; i++) 0x61, 0xE4, 0xB8];
      req.response.headers.set('content-type', 'text/plain');
      req.response.add(huge);
      await req.response.close();
    });

    expect(
      () => WebDavBackup.download(WebDavConfig(
        url: 'http://127.0.0.1:${server.port}',
        username: 'u',
        password: 'p',
        allowInsecureHttp: true,
      )),
      throwsA(isA<Exception>().having((e) => '$e', 'message',
          contains('WebDAV 下载失败 HTTP 502'))),
    );
  });
}