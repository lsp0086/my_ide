import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/safe_delete.dart';

/// 全测试流的进程内隔离层。
///
/// Flutter 会在每个测试文件执行前加载本文件；不同测试文件本身已是独立
/// tester 进程，这里主要收口同一文件内多个用例共享的插件全局状态：
/// * path_provider 指向每个用例独立的临时目录，避免 SecretVault、日志、
///   全局 skills 等写到真实 Application Support，或前一个用例的文件污染后一个；
/// * SharedPreferences 每个用例清空当前单例缓存与内存存储，避免跨用例泄漏。
///   不能每用例替换 platform 并 resetStatic：setUpAll 中初始化的
///   SettingsStore 会继续持有旧 SharedPreferences 实例，测试通过新实例写入
///   的开关对 runner 持有的旧缓存不可见。
///
/// 这里不能调用 `TestWidgetsFlutterBinding.ensureInitialized()`：全局配置会
/// 作用于纯 Dart `test()`，而 WidgetTester binding 会把所有真实 HttpClient
/// 请求改成 400，导致本地 HttpServer / Webhook / CDP 假端点测试全部误红。
/// 因此直接替换 path_provider 平台接口，不初始化 Widget binding。
///
/// 文件系统临时目录统一经 [safeDeleteDir] 清理，兼容 Windows 句柄延迟释放。
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  final configRoot = await Directory.systemTemp.createTemp(
    'my_ide_test_config_',
  );
  Directory? caseSupportDir;

  // 只建立一次默认内存存储；用例间通过 clear() 清空，保留 SharedPreferences
  // 单例对象身份，兼容 setUpAll 中已经持有该实例的长生命周期 Store。
  SharedPreferences.setMockInitialValues(<String, Object>{});

  setUp(() async {
    final dir = await configRoot.createTemp('case_');
    caseSupportDir = dir;
    PathProviderPlatform.instance = _IsolatedPathProviderPlatform(dir);

    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();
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

class _IsolatedPathProviderPlatform extends PathProviderPlatform {
  _IsolatedPathProviderPlatform(this.root);

  final Directory root;

  Future<String> _path(String name) async {
    final dir = Directory(p.join(root.path, name));
    await dir.create(recursive: true);
    return dir.path;
  }

  @override
  Future<String?> getTemporaryPath() => _path('temp');

  @override
  Future<String?> getApplicationSupportPath() =>
      _path('application_support');

  @override
  Future<String?> getApplicationDocumentsPath() => _path('documents');

  @override
  Future<String?> getApplicationCachePath() => _path('cache');

  @override
  Future<String?> getLibraryPath() => _path('library');

  @override
  Future<String?> getDownloadsPath() => _path('downloads');

  @override
  Future<String?> getExternalStoragePath() => _path('external_storage');

  @override
  Future<List<String>?> getExternalCachePaths() async =>
      <String>[await _path('external_cache')];

  @override
  Future<List<String>?> getExternalStoragePaths({
    StorageDirectory? type,
  }) async => <String>[
    await _path('external_storage_${type?.name ?? 'default'}'),
  ];
}
