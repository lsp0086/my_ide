import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 锁定 test/flutter_test_config.dart 提供的全测试流隔离行为。
void main() {
  Directory? previousSupportDir;
  SharedPreferences? previousPrefs;

  test('path_provider 落在独立临时目录且 SharedPreferences 初始为空', () async {
    final support = await getApplicationSupportDirectory();
    final cache = await getApplicationCacheDirectory();

    expect(support.path, contains('my_ide_test_config_'));
    expect(support.existsSync(), isTrue);
    expect(cache.path, isNot(equals(support.path)));

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isEmpty);
    await prefs.setString('isolation.leak', 'must-not-cross-test');

    previousSupportDir = support;
    previousPrefs = prefs;
  });

  test('上一用例的偏好与应用目录都不泄漏到下一用例', () async {
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isEmpty);
    expect(prefs.getString('isolation.leak'), isNull);
    expect(previousPrefs, isNotNull);
    expect(identical(previousPrefs, prefs), isTrue);
    // 模拟 SettingsStore 在 setUpAll 长期持有同一个 SharedPreferences：
    // 清空必须同步作用于旧实例缓存，而不是只替换新单例的底层存储。
    expect(previousPrefs!.getKeys(), isEmpty);
    expect(previousPrefs!.getString('isolation.leak'), isNull);

    final support = await getApplicationSupportDirectory();
    expect(support.path, contains('my_ide_test_config_'));
    expect(support.path, isNot(equals(previousSupportDir?.path)));
    expect(support.existsSync(), isTrue);
    if (previousSupportDir != null) {
      expect(previousSupportDir!.existsSync(), isFalse);
    }
  });

  test('本地 HttpServer 不被全局测试配置拦截成 400', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      request.response.write('ok');
      request.response.close();
    });

    final client = HttpClient();
    addTearDown(client.close);

    final response = await client.getUrl(
      Uri.parse('http://127.0.0.1:${server.port}/'),
    ).then((request) => request.close());
    final body = await response.transform(utf8.decoder).join();

    expect(response.statusCode, HttpStatus.ok);
    expect(body, 'ok');
  });
}
