import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 锁定 test/flutter_test_config.dart 提供的全测试流隔离行为。
void main() {
  Directory? previousSupportDir;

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
  });

  test('上一用例的偏好与应用目录都不泄漏到下一用例', () async {
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isEmpty);
    expect(prefs.getString('isolation.leak'), isNull);

    final support = await getApplicationSupportDirectory();
    expect(support.path, contains('my_ide_test_config_'));
    expect(support.path, isNot(equals(previousSupportDir?.path)));
    expect(support.existsSync(), isTrue);
    if (previousSupportDir != null) {
      expect(previousSupportDir!.existsSync(), isFalse);
    }
  });
}
