// D 组 LSP 缺陷回归：D2 clientFor 并发首启合并、D5 超长包只丢边界、
// D9 LspClient 注册延迟到进程拉起成功之后。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/lsp/language_servers.dart';
import 'package:my_ide/lsp/lsp_client.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 读取 lib 单文件源码（源码口径断言用）。
Future<String> readLibSource(String relPath) =>
    File('lib/$relPath').readAsString();

/// flutter test 下 resolvedExecutable 是 flutter_tester：从 SDK 定位 dart。
/// （与 lsp_client_regression_test.dart 同口径。）
String _dartExecutable() {
  final exe = Platform.isWindows ? 'dart.exe' : 'dart';
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root != null && root.isNotEmpty) {
    final candidate = File(p.join(root, 'bin', 'cache', 'dart-sdk', 'bin', exe));
    if (candidate.existsSync()) return candidate.path;
  }
  final resolved = Platform.resolvedExecutable;
  if (p.basename(resolved) == exe) return resolved;
  var dir = p.dirname(resolved);
  for (var i = 0; i < 8; i++) {
    final candidate = File(p.join(dir, 'bin', 'cache', 'dart-sdk', 'bin', exe));
    if (candidate.existsSync()) return candidate.path;
    final parent = p.dirname(dir);
    if (parent == dir) break;
    dir = parent;
  }
  return 'dart';
}

/// 构造一条 publishDiagnostics 推送帧。
List<int> diagFrame(String message) {
  final body = jsonEncode({
    'jsonrpc': '2.0',
    'method': 'textDocument/publishDiagnostics',
    'params': {
      'uri': 'file:///a.dart',
      'diagnostics': [
        {
          'range': {
            'start': {'line': 1, 'character': 2},
            'end': {'line': 1, 'character': 5},
          },
          'severity': 1,
          'message': message,
        },
      ],
    },
  });
  final bodyBytes = utf8.encode(body);
  return [
    ...utf8.encode('Content-Length: ${bodyBytes.length}\r\n\r\n'),
    ...bodyBytes,
  ];
}

void main() {
  late Directory tmp;
  final clients = <LspClient>[];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('lsp-group-d-');
  });

  tearDown(() async {
    for (final c in clients) {
      try {
        await c.stop();
      } catch (_) {}
    }
    clients.clear();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('D2 clientFor 并发首启合并', () {
    test('源码口径：per-key in-flight 表 + 完成后清理', () async {
      final src = await readLibSource('lsp/language_servers.dart');
      expect(src.contains('Map<String, Future<LspClient?>>'), isTrue,
          reason: 'clientFor 必须 per-key 合并在途启动');
      expect(src.contains('_inFlightStarts[key] = op'), isTrue);
      expect(src.contains('_inFlightStarts.remove(key)'), isTrue,
          reason: '启动完成（含失败）后清理占位，下次可重试');
    });

    test('同 key 并发首启：两路返回同一实例（单进程，无双拉起）', () async {
      final script =
          File(p.join(Directory.current.path, 'test', 'fake_lsp_server.dart'));
      expect(script.existsSync(), isTrue);
      final svc = DefinitionService.instance;
      await svc.disposeAll();
      // clientFor 起步即 packConsent（读 SettingsStore.instance）——测试
      // isolate 未初始化设置仓会空指针；与全库测试同口径先落 mock prefs。
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      final spec = LanguageServerSpec(
        id: 'd2-concurrency-test',
        label: 'D2 回归',
        languageIds: const ['plaintext'],
        extensions: const ['.zzd2'],
        command: _dartExecutable(),
        args: [script.path, 'collision'],
        installHint: 'test-only',
      );
      // 第一路先推进到写 in-flight 表（launchCommandFor 的文件 IO 早于
      // 进程启动完成），第二路命中同一启动 Future。
      final f1 = svc.clientFor(rootPath: tmp.path, spec: spec);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final f2 = svc.clientFor(rootPath: tmp.path, spec: spec);
      final started = await Future.wait([f1, f2]);
      expect(started[0], isNotNull, reason: 'fake server 应能启动');
      expect(identical(started[0], started[1]), isTrue,
          reason: '并发首启必须共享同一启动，不得各起一个 LSP 进程');
      // in-flight 表已清理：后续调用命中已运行实例而非新建。
      final again =
          await svc.clientFor(rootPath: tmp.path, spec: spec);
      expect(identical(again, started[0]), isTrue);
      clients.add(started[0]!);
      await svc.disposeAll();
    });
  });

  group('D5 超长包只丢该包边界', () {
    test('源码口径：超长包分支不清全缓冲，与坏包头分支同口径丢边界', () async {
      final src = await readLibSource('lsp/lsp_client_methods.dart');
      final idx = src.indexOf('if (length > 16 * 1024 * 1024)');
      expect(idx, greaterThanOrEqualTo(0));
      final end =
          src.indexOf('if (_byteBuf.length < bodyStart + length)', idx);
      expect(end, greaterThan(idx));
      final body = src.substring(idx, end);
      expect(body.contains('_byteBuf.clear()'), isFalse,
          reason: '超长包不得清全缓冲（连坐丢弃粘连的后续合法包）');
      expect(body.contains('removeRange'), isTrue,
          reason: '消费 min(声明体长, 缓冲长) 字节后丢弃该包边界');
      expect(body.contains('continue'), isTrue,
          reason: '丢弃后继续解析后续包，而非放弃整批');
    });

    test('行为：超长包计数丢弃后，后续合法响应仍正常解析', () async {
      final client = LspClient(command: 'x', args: const []);
      try {
        final got = <String>[];
        client.ensureDiagnosticsHandler((_, diags) {
          for (final d in diags) {
            got.add(d.message);
          }
        });
        // 第一段：恶意超长包头 + 不含分隔符的体片段。
        client.debugFeedBytesForTest([
          ...utf8.encode('Content-Length: 999999999\r\n\r\n'),
          ...utf8.encode('x' * 64),
        ]);
        expect(client.oversizeDropped, 1, reason: '超长包显式计数丢弃');
        expect(got, isEmpty);
        // 第二段：合法诊断帧——丢弃分支后解析循环必须继续可用。
        client.debugFeedBytesForTest(diagFrame('boom'));
        expect(got, ['boom'],
            reason: '超长包丢弃后缓冲/水位复位，后续合法包不被连坐');
      } finally {
        client.disposeForTest();
      }
    });
  });

  group('D9 LspClient 注册延迟', () {
    test('源码口径：构造函数不注册，进程拉起成功后才进 _allClients', () async {
      final src = await readLibSource('lsp/lsp_client.dart');
      final ctorIdx = src.indexOf('LspClient({');
      final ctorEnd = src.indexOf('void disposeForTest()', ctorIdx);
      expect(ctorIdx, greaterThanOrEqualTo(0));
      expect(ctorEnd, greaterThan(ctorIdx));
      expect(src.substring(ctorIdx, ctorEnd).contains('_allClients.add'),
          isFalse,
          reason: '构造即注册会让 start 失败实例滞留静态表无法 GC');
      final startIdx = src.indexOf('Future<void> _startInner(');
      final procIdx = src.indexOf('await Process.start(', startIdx);
      final addIdx = src.indexOf('_allClients.add(this);', procIdx);
      expect(procIdx, greaterThan(startIdx));
      expect(addIdx, greaterThan(procIdx),
          reason: '注册必须发生在 Process.start 成功之后');
    });

    test('行为：命令不存在时 start 抛错，实例不假活（无进程残留）', () async {
      final client = LspClient(
        command: 'definitely-not-exist-cmd-d9-xyz',
        args: const [],
      );
      clients.add(client);
      Object? err;
      try {
        await client.start(rootPath: tmp.path);
      } catch (e) {
        err = e;
      }
      expect(err, isNotNull, reason: '命令不存在必须让 start 失败');
      expect(client.running, isFalse, reason: '失败实例不得假活');
      // D9：注册延迟到 Process.start 成功之后——start 抛错实例不得
      // 滞留 _allClients（否则静态表持引用无法 GC）。
      expect(LspClient.isRegisteredForTest(client), isFalse,
          reason: 'start 抛错实例不得滞留 _allClients');
    });
  });
}
