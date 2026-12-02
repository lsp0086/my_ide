// R1 集成模块修复回归（轮次 R1-Ex）：本文件承载不在既有模块测试文件
// 范围内的修复项。当前覆盖：
// - R1-Ex E6：LSP hover 吞异常口径（与其他查询方法同口径）+ lsp_hover
//   编辑器通道接线（ide_shell_chat readHover → DefinitionService → LspClient）。
// - R1-Ex E8~E14：MCP HTTP 上限插值误用 / WS 心跳活性摘除 / 配对码
//   恒时比较 / 限流按 token 分桶 / _signalAll 异步化 / 前台快照 3s 兜底 /
//   MCP 外层超时取消 inner pending。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:my_ide/ai/command_process_manager.dart';
import 'package:my_ide/ai/mobile_bridge/mobile_bridge_api.dart';
import 'package:my_ide/ai/mobile_bridge/mobile_bridge_auth.dart';
import 'package:my_ide/ai/mobile_bridge/mobile_bridge_server.dart';
import 'package:my_ide/lsp/lsp_client.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:path/path.dart' as p;

/// flutter test 下 resolvedExecutable 是 flutter_tester，跑不了 dart 脚本：
/// 优先取 FLUTTER_ROOT 内置 dart-sdk，再从 flutter_tester 路径上溯定位
/// bin/cache/dart-sdk/bin/dart（与 lsp_client_regression_test 同口径）。
String _dartExecutable() {
  final exe = Platform.isWindows ? 'dart.exe' : 'dart';
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root != null && root.isNotEmpty) {
    final candidate = File(p.join(root, 'bin', 'cache', 'dart-sdk', 'bin', exe));
    if (candidate.existsSync()) return candidate.path;
  }
  final resolved = Platform.resolvedExecutable;
  final name = p.basename(resolved);
  if (name == 'dart' || name == 'dart.exe') return resolved;
  var dir = p.dirname(resolved);
  for (var i = 0; i < 8; i++) {
    final candidate = File(p.join(dir, 'bin', 'cache', 'dart-sdk', 'bin', exe));
    if (candidate.existsSync()) return candidate.path;
    if (dir == p.dirname(dir)) break;
    dir = p.dirname(dir);
  }
  return 'dart';
}

// —— R1-Ex E8~E14 共用辅助 ————————————————————————————————————————

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（整库断言口径，
/// 参考 mcp_client_regression_test / file_safety_test 同名模式）。
String readLibSource(String relPath) {
  var out = File('lib/$relPath').readAsStringSync();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = File('lib/$relPath')
      .parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += f.readAsStringSync();
  }
  return out;
}

/// 轮询等待条件成立（真 socket/异步回调用，避免固定 sleep 的脆断言）。
Future<void> pumpUntil(
  bool Function() cond, {
  Duration timeout = const Duration(seconds: 5),
  Duration step = const Duration(milliseconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('pumpUntil 条件在 $timeout 内未成立');
    }
    await Future<void>.delayed(step);
  }
}

// —— bridge 测试桩（只实现契约必需面） ——————————————————————————
class _BridgeRead implements MobileReadSource {
  @override
  Future<Map<String, dynamic>> bootstrap(String sessionToken) async =>
      {'projects': <Map<String, dynamic>>[], 'models': <Map<String, dynamic>>[]};

  @override
  Future<Map<String, dynamic>?> session(String id) async => null;

  @override
  Future<Map<String, dynamic>> models() async => {'models': <dynamic>[]};
}

class _BridgeWrite implements MobileWriteSink {
  @override
  Future<void> send(
    String sessionId,
    String text, {
    List<Map<String, dynamic>> attachments = const [],
  }) async {}

  @override
  Future<String> newChat(String projectRoot, {String? model, String? text}) =>
      Future.value('s');

  @override
  Future<void> resolveApproval(String approvalId, bool approve) async {}

  @override
  Future<void> stop(String sessionId) async {}
}

MobileSessionToken _token(String value) {
  final now = DateTime(2026, 1, 1);
  return MobileSessionToken(
    value: value,
    createdAt: now,
    expiresAt: now.add(const Duration(days: 1)),
  );
}

void main() {
  group('R1-Ex E6 LSP hover 异常口径与 lsp_hover 接线', () {
    late Directory tmp;
    final clients = <LspClient>[];

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('r1e6-lsp-');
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

    test('hover：server 回 JSON-RPC error 时吞异常返回 null（不冒泡）', () async {
      // 真实 stdio 管道 + fake server hover-error 场景：修复前 hover 是
      // 唯一不吞异常的 LSP 查询，服务端错误/10s 超时直接冒泡调用方。
      final script =
          File(p.join(Directory.current.path, 'test', 'fake_lsp_server.dart'));
      expect(script.existsSync(), isTrue, reason: '缺少 test/fake_lsp_server.dart');
      final client = LspClient(
        command: _dartExecutable(),
        args: [script.path, 'hover-error'],
      );
      clients.add(client);
      await client.start(rootPath: tmp.path);
      // hover-error 场景对 textDocument/hover 回 JSON-RPC error：
      // 修复前此处直接抛 StateError，修复后与其他查询方法同口径返 null。
      final text = await client.hover(
        filePath: p.join(tmp.path, 'main.dart'),
        line: 0,
        character: 0,
      );
      expect(text, isNull, reason: '服务端错误必须吞掉返回 null（不得冒泡）');
    });

    test('hover 吞异常（源码口径）：lsp_client_methods hover 带 try/catch', () {
      final src = File('lib/lsp/lsp_client_methods.dart').readAsStringSync();
      final i = src.indexOf('Future<String?> hover(');
      expect(i, greaterThanOrEqualTo(0));
      final body = src.substring(i, src.indexOf('/// references', i));
      expect(body.contains('try {'), isTrue);
      expect(body.contains('} catch (_) {'), isTrue,
          reason: 'hover 必须与其他 LSP 查询方法同口径吞异常');
    });

    test('lsp_hover 接线（源码口径）：ide_shell_chat 注入 readHover 走 LspClient',
        () {
      final src = File('lib/ui/ide_shell_chat.dart').readAsStringSync();
      expect(src.contains('readHover:'), isTrue,
          reason: 'readHover 必须在 UI 注入点接线（否则 lsp_hover 恒回桩文案）');
      expect(src.contains('DefinitionService.instance.clientFor'), isTrue,
          reason: 'readHover 必须经 DefinitionService 取 LspClient');
      expect(src.contains('client.hover('), isTrue,
          reason: 'readHover 必须调 LspClient.hover');
    });

    test('A21 并发 start 单飞：只起一个 server 进程', () async {
      // 复现：并发 start 双双越过 running 检查各起一个 server 进程，
      // 先到者被覆盖 _process 即成孤儿（永不 kill）。修复后共享同一在途
      // 启动；进程数经 fake server 的 spawn-log 落盘行数断言。
      final script =
          File(p.join(Directory.current.path, 'test', 'fake_lsp_server.dart'));
      final log = File(p.join(tmp.path, 'spawn.log'));
      final client = LspClient(
        command: _dartExecutable(),
        args: [script.path, 'spawn-log', log.path],
      );
      clients.add(client);
      await Future.wait([
        client.start(rootPath: tmp.path),
        client.start(rootPath: tmp.path),
        client.start(rootPath: tmp.path),
      ]);
      expect(client.running, isTrue);
      for (var i = 0; i < 100 && !log.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(log.existsSync(), isTrue, reason: 'fake server 已启动落盘');
      final spawns =
          log.readAsLinesSync().where((l) => l == 'started').length;
      expect(spawns, 1, reason: '并发 start 只允许起一个 server 进程（无孤儿）');
    });
  });

  // —— R1-Ex E8 ————————————————————————————————————————————————
  group('R1-Ex E8 MCP HTTP 响应上限错误信息', () {
    test('超大响应（>2MiB）错误信息含真实数字上限 2097152，而非 Type 对象串',
        () async {
      McpSession.httpClientForTest = MockClient((req) async {
        // 统一 utf8 字节响应：默认 latin1 编码遇到中文（工具描述）会抛
        // "Contains invalid characters"。
        if (req.method == 'GET') {
          return http.Response.bytes(utf8.encode('sse down'), 500);
        }
        final msg = jsonDecode(req.body) as Map;
        final method = '${msg['method']}';
        final id = msg['id'];
        Object? result;
        if (method == 'initialize') {
          result = {
            'protocolVersion': '2024-11-05',
            'capabilities': <String, dynamic>{},
            'serverInfo': {'name': 'fake', 'version': '0'},
          };
        } else if (method == 'tools/list') {
          result = {
            'tools': [
              {
                'name': 'echo',
                'description': '回声',
                'inputSchema': {'type': 'object'},
              },
            ],
          };
        } else {
          // tools/call：返回超过 _maxHttpBody（2*1024*1024=2097152）字节响应体。
          return http.Response.bytes(
            utf8.encode('x' * (2 * 1024 * 1024 + 16)),
            200,
          );
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result})),
          200,
        );
      });
      addTearDown(() => McpSession.httpClientForTest = null);
      final session = McpSession(
        McpServerConfig(
          id: 'e8-srv',
          name: 'e8-srv',
          transport: McpTransportType.http,
          url: 'http://127.0.0.1:9915/mcp',
        ),
      );
      addTearDown(session.disconnect);
      await session.connect().timeout(const Duration(seconds: 10));
      final r = await session.callTool('echo', {});
      expect(r.ok, isFalse);
      // 修复前：`$McpSession._maxHttpBody` 插出 Type 对象串"McpSession"；
      // 修复后：`${McpSession._maxHttpBody}` 插出真实数值 2097152。
      expect(r.output, contains('2097152 字节'), reason: r.output);
      expect(r.output, isNot(contains('McpSession')), reason: r.output);
    });
  });

  // —— R1-Ex E9 ————————————————————————————————————————————————
  group('R1-Ex E9 WS 心跳活性摘除', () {
    test('超活性时长无入站帧的静默客户端被心跳主动 close，活跃客户端保留',
        () async {
      // 可覆写常量缩短：心跳 50ms / 活性 400ms（生产默认 30s / 60s）。
      MobileBridge.wsHeartbeatPeriodForTest = const Duration(milliseconds: 50);
      MobileBridge.wsLivenessTimeoutForTest = const Duration(milliseconds: 400);
      addTearDown(() {
        MobileBridge.wsHeartbeatPeriodForTest = const Duration(seconds: 30);
        MobileBridge.wsLivenessTimeoutForTest = const Duration(seconds: 60);
      });
      final bridge = MobileBridge(read: _BridgeRead(), write: _BridgeWrite());
      final started = await bridge.start(0);
      addTearDown(bridge.stop);
      final token = bridge.auth.exchange(bridge.pairingCode!.code)!;
      final headers = {'authorization': 'Bearer ${token.value}'};
      final base = 'ws://127.0.0.1:${started.port}/ws';

      // 静默客户端：连上后不发任何帧（模拟半开死链——TCP 存活但对端已死）。
      final silent = await WebSocket.connect(base, headers: headers);
      final silentClosed = Completer<int?>();
      silent.listen(
        (_) {},
        onDone: () {
          if (!silentClosed.isCompleted) {
            silentClosed.complete(silent.closeCode);
          }
        },
        onError: (_) {},
      );

      // 活跃客户端：每 50ms 回一帧 pong（健康客户端行为，与 PWA 同）。
      final active = await WebSocket.connect(base, headers: headers);
      final frames = <String>[];
      final activeClosed = Completer<void>();
      active.listen((d) => frames.add(d as String), onDone: () {
        if (!activeClosed.isCompleted) activeClosed.complete();
      }, onError: (_) {});
      final keepAlive = Timer.periodic(const Duration(milliseconds: 50), (_) {
        try {
          active.add('{"type":"pong"}');
        } catch (_) {}
      });
      addTearDown(keepAlive.cancel);

      // 400ms 无帧 → 心跳主动 close(1001, 'liveness timeout') 摘除。
      final code =
          await silentClosed.future.timeout(const Duration(seconds: 5));
      expect(code, 1001, reason: '静默客户端应被服务端活性摘除（close 1001）');
      expect(activeClosed.isCompleted, isFalse, reason: '活跃客户端不应被误摘');

      // 活跃客户端仍被服务端视为在册：事件扇出可达。
      bridge.events.emitStatus('s1', 'running');
      await pumpUntil(() => frames.any((f) => f.contains('"status"')));
      expect(activeClosed.isCompleted, isFalse);
      await active.close();
    });
  });

  // —— R1-Ex E10 ———————————————————————————————————————————————
  group('R1-Ex E10 配对码恒时比较', () {
    test('错码拒绝计失败；对码 trim 后恒时命中换 token；鉴权放行', () {
      final src = readLibSource('ai/mobile_bridge/mobile_bridge_auth.dart');
      expect(
        src.contains('WebhookIntake.constantTimeEquals(p.code, code.trim())'),
        isTrue,
        reason: 'exchange 必须复用 constantTimeEquals 统一口径',
      );

      final auth = MobileBridgeAuth(random: Random(7));
      final code = auth.issuePairing();
      // 错误码（6 位，长度相同走恒时比较全程）：不命中且计失败。
      final wrong = code.code == '000000' ? '000001' : '000000';
      expect(auth.exchange(wrong), isNull);
      // 正确码带首尾空白：trim 后恒时命中，成功换会话 token。
      final token = auth.exchange(' ${code.code} ');
      expect(token, isNotNull);
      expect(token!.value, hasLength(64));
      // 会话 Bearer 鉴权同口径放行。
      final resolved = auth.resolve('Bearer ${token.value}');
      expect(resolved.token, isNotNull);
    });
  });

  // —— R1-Ex E11 ———————————————————————————————————————————————
  group('R1-Ex E11 限流按 token 分桶', () {
    test('token A 刷满 60/min 配额后 token B 仍可用（不受牵连 429）', () async {
      var now = DateTime(2026, 1, 1, 12);
      final api = MobileBridgeApi(
        read: _BridgeRead(),
        write: _BridgeWrite(),
        now: () => now,
      );
      final tokenA = _token('a' * 64);
      final tokenB = _token('b' * 64);
      // A 独立刷满 60 次配额。
      for (var i = 0; i < MobileBridgeApi.rateLimitPerMinute; i++) {
        final res = await api.handle('GET', '/api/models', {}, null, tokenA);
        expect(res.status, 200, reason: 'A 第 $i 次应放行');
      }
      expect(
        (await api.handle('GET', '/api/models', {}, null, tokenA)).status,
        429,
      );
      // B 首个请求即放行：分桶后 A 的配额不影响 B（修复前全局共享即 429）。
      final b1 = await api.handle('GET', '/api/models', {}, null, tokenB);
      expect(b1.status, 200, reason: 'token B 必须有独立 60/min 窗口');
      // B 同样受自身配额约束（口径不放宽）。
      for (var i = 1; i < MobileBridgeApi.rateLimitPerMinute; i++) {
        await api.handle('GET', '/api/models', {}, null, tokenB);
      }
      expect(
        (await api.handle('GET', '/api/models', {}, null, tokenB)).status,
        429,
      );
      // 61s 后窗口滑动，各自恢复。
      now = now.add(const Duration(seconds: 61));
      expect(
        (await api.handle('GET', '/api/models', {}, null, tokenA)).status,
        200,
      );
    });
  });

  // —— R1-Ex E12 ———————————————————————————————————————————————
  group('R1-Ex E12 _signalAll 存活集预取异步化', () {
    late Directory workspace;
    late CommandProcessManager manager;

    setUp(() async {
      workspace = await Directory.systemTemp.createTemp('r1ex-e12-');
      manager = CommandProcessManager();
    });

    tearDown(() async {
      await manager.dispose();
      if (await workspace.exists()) await workspace.delete(recursive: true);
    });

    test('terminate 全异步验活路径收尾干净（进程被信号终止、注册表清空）',
        () async {
      if (Platform.isWindows) return;
      final proc = await manager.start(
        '/bin/sh',
        ['-c', 'sleep 30'],
        workingDirectory: workspace.path,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(manager.activeCount, 1);
      await manager.terminate(proc);
      expect(manager.activeCount, 0);
      // 信号已送达：非 0 退出（SIGTERM/SIGKILL）。
      final code = await proc.exitCode.timeout(const Duration(seconds: 5));
      expect(code, isNot(0));
    });

    test('源码口径：不再有 Process.runSync 同步起子进程，ps 预取改 await run',
        () {
      final src = readLibSource('ai/command_process_manager.dart');
      // 剔除整行注释后断言：历史注释（S2-12/E12 修复说明）会引用旧调用形态。
      final code = src
          .split('\n')
          .where((l) => !l.trimLeft().startsWith('//'))
          .join('\n');
      expect(code.contains('Process.runSync'), isFalse,
          reason: '同步起子进程会阻塞 UI isolate（E12 修复点）');
      expect(src.contains('Future<void> _signalAll'), isTrue);
      expect(src.contains("await Process.run('ps', ['-e', '-o', 'pid='])"),
          isTrue);
    });
  });

  // —— R1-Ex E13 ———————————————————————————————————————————————
  group('R1-Ex E13 前台命令超时/异常路径快照兜底', () {
    test('源码口径：超时/异常 catch 路径的 _diffSnapshot 均带 3s timeout',
        () {
      final src = readLibSource('ai/agent_tools.dart');
      // agent_tools_terminal.dart（part）中 _diffSnapshot(before) 共 4 处：
      // 正常路径 + TimeoutException catch + 通用 catch + F1 Landlock 档。
      // R20-A7：正常路径同加 3s 兜底（快照悬挂此前直接挂死整步收尾），
      // 四处全带兜底。
      final timed =
          RegExp(r'_diffSnapshot\(before\)\.timeout\(').allMatches(src).length;
      expect(timed, 4, reason: '正常/超时/异常/Landlock 四条路径均须 .timeout(3s) 兜底');
      expect(src.contains('const Duration(seconds: 3)'), isTrue);
    });
  });

  // —— R1-Ex E14 ———————————————————————————————————————————————
  group('R1-Ex E14 外层超时取消 inner 在途请求', () {
    test('cancel 句柄摘 _pending 槽：maxConcurrent=1 下后续调用不再熔断',
        () async {
      final fake = _HoldFirstToolCallProcess();
      McpSession.processFactoryForTest = (command, args) async => fake;
      addTearDown(() => McpSession.processFactoryForTest = null);
      final session = McpSession(
        McpServerConfig(
          id: 'e14-srv',
          name: 'e14-srv',
          command: 'fake-mcp',
          // 内层超时调大（模拟可配上限 300s 场景）：修复前孤儿 pending
          // 会占槽至内层超时；修复后 cancel 即释放。
          timeoutSeconds: 300,
          // 熔断阈值 1：槽位未释放则第二个请求必被"在途请求过多"拒绝。
          maxConcurrent: 1,
        ),
      );
      addTearDown(session.disconnect);
      await session.connect().timeout(const Duration(seconds: 10));
      expect(session.connected, isTrue);

      // 第一个 tools/call：server 挂起不回包（模拟慢 server）。
      final cancel = McpRpcCancel();
      final first = session.callTool('echo', {}, cancelToken: cancel);
      await pumpUntil(() => fake.toolCallCount >= 1);
      expect(cancel.isArmed, isTrue, reason: '注册后句柄应已挂载');
      // 模拟外层 callQualifiedTool 60s 超时：主动取消 inner。
      cancel.cancel();
      expect(cancel.isArmed, isFalse);
      final r1 = await first.timeout(const Duration(seconds: 5));
      expect(r1.ok, isFalse);
      expect(r1.output, contains('MCP 请求已取消'), reason: r1.output);

      // 关键回归点：槽位已被取消即释放，第二个请求不再触发"在途请求过多"。
      final cancel2 = McpRpcCancel();
      final r2 = await session
          .callTool('echo', {}, cancelToken: cancel2)
          .timeout(const Duration(seconds: 5));
      expect(r2.ok, isTrue, reason: r2.output);
      expect(r2.output, contains('pong'));
      // 请求正常终结后句柄自动卸载：此后 cancel 为 no-op。
      expect(cancel2.isArmed, isFalse);
      cancel2.cancel(); // 不应抛错/误伤
    });

    test('源码口径：callQualifiedTool 持取消句柄并在 TimeoutException 时取消',
        () {
      final src = readLibSource('mcp/mcp_manager.dart');
      expect(src.contains('McpRpcCancel()'), isTrue);
      expect(src.contains('cancelToken: cancel'), isTrue);
      expect(src.contains('cancel.cancel()'), isTrue);
    });
  });
}

/// R1-Ex E14 假进程：stdio 假 MCP server——initialize/tools/list 正常回包；
/// 第一个 tools/call 挂起不回包（模拟慢 server），后续正常回 'pong'。
class _HoldFirstToolCallProcess implements Process {
  final _stdout = StreamController<List<int>>();
  final _stderr = StreamController<List<int>>();
  final _exit = Completer<int>();
  int toolCallCount = 0;

  @override
  late final IOSink stdin = _CapturingSink(_onLine);

  void _onLine(String line) {
    Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(jsonDecode(line) as Map);
    } catch (_) {
      return;
    }
    if (!msg.containsKey('id')) return; // notification：不回包
    final method = '${msg['method']}';
    if (method == 'tools/call') {
      toolCallCount++;
      if (toolCallCount == 1) return; // 挂起第一个 tools/call
      _respond(msg['id'], {
        'content': [
          {'type': 'text', 'text': 'pong'},
        ],
      });
      return;
    }
    if (method == 'initialize') {
      _respond(msg['id'], {
        'protocolVersion': '2024-11-05',
        'capabilities': <String, dynamic>{},
        'serverInfo': {'name': 'fake', 'version': '0.0.1'},
      });
      return;
    }
    if (method == 'tools/list') {
      _respond(msg['id'], {
        'tools': [
          {
            'name': 'echo',
            'description': '回声',
            'inputSchema': {'type': 'object'},
          },
        ],
      });
      return;
    }
    _respond(msg['id'], <String, dynamic>{});
  }

  void _respond(Object? id, Object? result) {
    // stdio 协议为换行分隔 JSON：回包必须带 \n（与既有 FakeMcpProcess
    // 同口径），否则客户端帧解析永远等不到完整行。
    _stdout.add(
      utf8.encode(
        '${jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'result': result,
            })}\n',
      ),
    );
  }

  @override
  Stream<List<int>> get stdout => _stdout.stream;
  @override
  Stream<List<int>> get stderr => _stderr.stream;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  int get pid => 424250;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exit.isCompleted) _exit.complete(0);
    return true;
  }
}

/// R1-Ex E14 假 stdin：捕获请求行、flush 立即完成（不悬挂发送路径）。
class _CapturingSink implements IOSink {
  _CapturingSink(this.onLine);
  final void Function(String line) onLine;

  @override
  void writeln([Object? obj = '']) {
    final s = '$obj';
    final line = s.endsWith('\n') ? s.substring(0, s.length - 1) : s;
    if (line.isNotEmpty) onLine(line);
  }

  @override
  Future<void> flush() =>
      // 与 FakeStdinSink 同口径：flush 返回真异步 future——立即完成的
      // Future.value() 会让 stdout 回包事件在 _rpc 续跑前无法送达。
      Future<void>.delayed(const Duration(milliseconds: 5));

  @override
  Encoding get encoding => utf8;
  @override
  set encoding(Encoding value) {}
  @override
  void write(Object? obj) => writeln(obj);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      writeln(objects.join(separator));
  @override
  void writeCharCode(int charCode) => writeln(String.fromCharCode(charCode));
  @override
  void add(List<int> data) => writeln(utf8.decode(data, allowMalformed: true));
  @override
  void addError(Object error, [StackTrace? stackTrace = StackTrace.empty]) {}
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> close() async {}
  @override
  Future<void> get done => Future<void>.value();
}
