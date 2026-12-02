// E1 回归：MCP 托管策略复查（D56）在工作区无 .my_ide/mcp-managed.json
// （最常见场景）时，loadFor 返回 null，原实现 policy!.rejectionFor 在存在
// 活跃 session 时抛 TypeError——D56 复查中断、notifyListeners 不执行、
// setter 异常冒泡成 unhandled error。修复后 null=未托管=全部放行。
// 同时校验 deny 命中活跃 session 的断开语义未被 null 放行削弱。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart' show McpServerConfig;
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 假 stdio MCP server：initialize/tools/list 正常应答，连接即可建立
/// 活跃 session（供 D56 复查路径触发）。
class _FakeStdioProcess implements Process {
  final stdoutCtrl = StreamController<List<int>>();
  final stderrCtrl = StreamController<List<int>>();
  final _exitCode = Completer<int>();

  @override
  late final _CapturingStdin stdin = _CapturingStdin(_onRequest);

  @override
  Stream<List<int>> get stdout => stdoutCtrl.stream;
  @override
  Stream<List<int>> get stderr => stderrCtrl.stream;
  @override
  Future<int> get exitCode => _exitCode.future;
  @override
  int get pid => 4242;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exitCode.isCompleted) _exitCode.complete(0);
    return true;
  }

  void _onRequest(String line) {
    Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(jsonDecode(line) as Map);
    } catch (_) {
      return;
    }
    if (!msg.containsKey('id')) return;
    final method = '${msg['method']}';
    final result = method == 'initialize'
        ? {
            'protocolVersion': '2026-07-28',
            'capabilities': <String, dynamic>{},
            'serverInfo': {'name': 'fake', 'version': '0.0.1'},
          }
        : (method == 'tools/list'
            ? {
                'tools': [
                  {
                    'name': 't',
                    'description': 'd',
                    'inputSchema': {'type': 'object', 'properties': {}},
                  },
                ],
              }
            : <String, dynamic>{});
    stdoutCtrl.add(utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': msg['id'], 'result': result})}\n'));
  }
}

/// 捕获 client 写入 JSON-RPC 行的最小 stdin。
class _CapturingStdin implements IOSink {
  _CapturingStdin(this.onLine);

  final void Function(String line) onLine;

  @override
  void writeln([Object? obj = '']) {
    final s = '$obj';
    final line = s.endsWith('\n') ? s.substring(0, s.length - 1) : s;
    if (line.isNotEmpty) onLine(line);
  }

  @override
  Future<void> flush() => Future<void>.value();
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
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));
  @override
  void add(List<int> data) => write(utf8.decode(data, allowMalformed: true));
  @override
  void addError(Object error, [StackTrace? stackTrace]) {}
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> close() => Future<void>.value();
  @override
  Future<void> get done => Future<void>.value();
}

void main() {
  final roots = <Directory>[];

  Future<Directory> makeRoot({String? managedJson}) async {
    final dir = await Directory.systemTemp.createTemp('e1-mcp-policy-');
    roots.add(dir);
    if (managedJson != null) {
      await Directory(p.join(dir.path, '.my_ide')).create(recursive: true);
      await File(p.join(dir.path, '.my_ide', 'mcp-managed.json'))
          .writeAsString(managedJson, flush: true);
    }
    return dir;
  }

  Future<void> clearServers(McpManager manager) async {
    for (final s in List<McpServerConfig>.from(manager.servers)) {
      await manager.remove(s.id);
    }
  }

  tearDown(() async {
    McpSession.processFactoryForTest = null;
    for (final dir in roots) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
    roots.clear();
  });

  test('E1 无托管策略文件 + 活跃 session：策略复查不抛错、连接保持', () async {
    SharedPreferences.setMockInitialValues({});
    final manager = McpManager.instance;
    await clearServers(manager);
    final fake = _FakeStdioProcess();
    McpSession.processFactoryForTest = (command, args) async => fake;
    await manager.upsert(McpServerConfig(
      id: 'e1-open-srv',
      name: 'e1-open-srv',
      enabled: true,
      command: 'node',
    ));
    await manager.connect('e1-open-srv').timeout(const Duration(seconds: 15));
    expect(manager.statusOf('e1-open-srv'), 'connected',
        reason: '前置条件：活跃 session 必须已建立');

    // 无 .my_ide/mcp-managed.json（最常见场景）：loadFor 返回 null。
    final root = await makeRoot();
    manager.managedWorkspaceRoot = root.path;
    // 修复前：await 此处抛 TypeError（policy! 空值），异常冒泡到调用方。
    await manager.managedPolicyLoadedForTest();
    expect(manager.managedPolicyForTest, isNull);
    expect(manager.managedRejectionFor('e1-open-srv'), isNull,
        reason: '未托管即无拒绝');
    // D56 复查不得误杀活跃 session，且 session/连接状态不受影响。
    expect(manager.sessionOf('e1-open-srv'), isNotNull);
    expect(manager.statusOf('e1-open-srv'), 'connected');
    expect(manager.lastFailureOf('e1-open-srv'), isNull);

    manager.managedWorkspaceRoot = null;
    await manager.managedPolicyLoadedForTest();
    await manager.disconnect('e1-open-srv');
    await clearServers(manager);
  });

  test('E1 deny 命中活跃 session：仍断开并置 error（null 放行未削弱 D56）',
      () async {
    SharedPreferences.setMockInitialValues({});
    final manager = McpManager.instance;
    await clearServers(manager);
    final fake = _FakeStdioProcess();
    McpSession.processFactoryForTest = (command, args) async => fake;
    await manager.upsert(McpServerConfig(
      id: 'e1-denied-srv',
      name: 'e1-denied-srv',
      enabled: true,
      command: 'node',
    ));
    await manager.connect('e1-denied-srv').timeout(const Duration(seconds: 15));
    expect(manager.sessionOf('e1-denied-srv'), isNotNull);

    final root = await makeRoot(
      managedJson: '{"deniedMcpServers":["e1-denied-srv"]}',
    );
    manager.managedWorkspaceRoot = root.path;
    await manager.managedPolicyLoadedForTest();
    expect(manager.managedPolicyForTest, isNotNull,
        reason: '前置条件：deny 策略应已加载');
    expect(manager.managedRejectionFor('e1-denied-srv'), isNotNull,
        reason: '前置条件：denied 清单命中');
    final deadline = DateTime.now().add(const Duration(seconds: 12));
    while (manager.lastFailureOf('e1-denied-srv') == null &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(manager.sessionOf('e1-denied-srv'), isNull,
        reason: 'D56：denied 命中的在途连接必须断开');
    expect(manager.statusOf('e1-denied-srv'), contains('error'));
    expect(manager.lastFailureOf('e1-denied-srv'), contains('托管策略'));

    manager.managedWorkspaceRoot = null;
    await manager.managedPolicyLoadedForTest();
    await clearServers(manager);
  });
}