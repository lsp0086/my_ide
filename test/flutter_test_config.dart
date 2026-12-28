import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/safe_delete.dart';

/// 全测试流的进程内隔离层。
///
/// Flutter 会在每个测试文件执行前加载本文件；不同测试文件本身已是独立
/// tester 进程，这里主要收口同一文件内多个用例共享的插件全局状态：
/// * path_provider 指向每个用例独立的临时目录，避免 SecretVault、日志、
///   全局 skills 等写到真实 Application Support，或前一个用例的文件污染后一个；
/// * SharedPreferences 每个用例重置为空，避免单例缓存/模拟通道跨用例泄漏。
///
/// 文件系统临时目录统一经 [safeDeleteDir] 清理，兼容 Windows 句柄延迟释放。
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  final configRoot = await Directory.systemTemp.createTemp(
    'my_ide_test_config_',
  );
  Directory? caseSupportDir;

  Future<String> supportSubDir(String name) async {
    final base = caseSupportDir ?? configRoot;
    final dir = Directory(p.join(base.path, name));
    await dir.create(recursive: true);
    return dir.path;
  }

  const pathProviderChannel = MethodChannel(
    'plugins.flutter.io/path_provider',
  );
  binding.defaultBinaryMessenger.setMockMethodCallHandler(
    pathProviderChannel,
    (call) async {
      switch (call.method) {
        case 'getTemporaryDirectory':
          return supportSubDir('temp');
        case 'getApplicationSupportDirectory':
          return supportSubDir('application_support');
        case 'getApplicationDocumentsDirectory':
          return supportSubDir('documents');
        case 'getApplicationCacheDirectory':
          return supportSubDir('cache');
        case 'getLibraryDirectory':
          return supportSubDir('library');
        case 'getDownloadsDirectory':
          return supportSubDir('downloads');
        case 'getStorageDirectory':
          return supportSubDir('storage');
        default:
          return null;
      }
    },
  );

  setUp(() async {
    caseSupportDir = await configRoot.createTemp('case_');
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() async {
    final dir = caseSupportDir;
    caseSupportDir = null;
    if (dir != null) {
      await safeDeleteDir(dir);
    }
  });

  tearDownAll(() async {
    await safeDeleteDir(configRoot);
  });

  await testMain();
}
