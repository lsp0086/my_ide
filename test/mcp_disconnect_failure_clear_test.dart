// E6 回归：disconnect 后 _lastFailure[id] 残留且已持久化——此前仅 remove
// 路径清理该键，用户断开后重装同 id 前 UI 一直显示历史失败（两条路径口径
// 不一）。修复：disconnect 成功路径同步 remove + _persistRuntimeState。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart' show McpServerConfig;
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 假 stdio MCP server：可编排"启动即退出"（退出码 + stdout EOF），
/// 连接在 initialize 阶段即快速失败，从而写入失败摘要。
class _FakeStdioProcess implements Process {
  _FakeStdioProcess() {
    // 构造即"已崩溃"：退出码已就绪，session.disconnect 的退出等待不空转。
    _exitCode.complete(3);
  }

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
  int get pid => 4243;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;

  /// 所有请求一律回 JSON-RPC error：连接在 initialize 阶段即快速失败
  /// （无需等待 RPC 超时），管理器按三轮退避记失败摘要。
  void _onRequest(String line) {
    Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(jsonDecode(line) as Map);
    } catch (_) {
      return;
    }
    if (!msg.containsKey('id')) return;
    stdoutCtrl.add(
      utf8.encode(
        '${jsonEncode({
          'jsonrpc': '2.0',
          'id': msg['id'],
          'error': {'code': -32000, 'message': 'boom'},
        })}\n',
      ),
    );
  }
}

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
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  tearDown(() {
    McpSession.processFactoryForTest = null;
  });

  test('E6 断开后历史失败摘要清空（内存 + 盘上 mcpRuntimeState）', () async {
    final manager = McpManager.instance;
    for (final s in List<McpServerConfig>.from(manager.servers)) {
      await manager.remove(s.id);
    }
    // server 一律回 error → 三轮退避后 connect 失败，失败摘要入内存并落盘。
    McpSession.processFactoryForTest = (command, args) async => _FakeStdioProcess();
    await manager.upsert(McpServerConfig(
      id: 'e6-srv',
      name: 'e6-srv',
      enabled: true,
      command: 'node',
      timeoutSeconds: 5,
    ));
    await manager.connect('e6-srv').timeout(const Duration(seconds: 40));
    expect(manager.statusOf('e6-srv'), contains('error'),
        reason: '前置条件：连接失败必须记录失败摘要');
    expect(manager.lastFailureOf('e6-srv'), isNotNull,
        reason: '前置条件：失败摘要已写入内存');

    // 盘上持久化的失败键（修复前断连后仍带该键）。
    final before = SettingsStore.instance.getString('mcpRuntimeState');
    expect(before, isNotNull);
    expect(jsonDecode(before!)['failures'], containsPair('e6-srv', anything));

    await manager.disconnect('e6-srv').timeout(const Duration(seconds: 10));
    expect(manager.statusOf('e6-srv'), 'idle');
    expect(manager.lastFailureOf('e6-srv'), isNull,
        reason: 'E6：disconnect 后历史失败摘要必须清空');
    expect(manager.sessionOf('e6-srv'), isNull);
    // 盘上同步清理（此前残留已持久化的失败键 → 重启后 UI 仍显示旧失败）。
    final after = SettingsStore.instance.getString('mcpRuntimeState');
    expect(after, isNotNull);
    expect(jsonDecode(after!)['failures'], isNot(contains('e6-srv')));

    for (final s in List<McpServerConfig>.from(manager.servers)) {
      await manager.remove(s.id);
    }
  }, timeout: const Timeout(Duration(seconds: 60)));
}