import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/mcp_settings_panel.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeStdin implements IOSink {
  _FakeStdin(this.onLine);

  final void Function(String line) onLine;

  @override
  void writeln([Object? obj = '']) => onLine('$obj');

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
  void writeCharCode(int charCode) => writeln(String.fromCharCode(charCode));
  @override
  void add(List<int> data) => writeln(utf8.decode(data));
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

class _BadgeProcess implements Process {
  final _output = StreamController<List<int>>();
  final _error = StreamController<List<int>>();
  final _exit = Completer<int>();

  @override
  late final IOSink stdin = _FakeStdin(_onLine);
  @override
  Stream<List<int>> get stdout => _output.stream;
  @override
  Stream<List<int>> get stderr => _error.stream;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  int get pid => 993311;

  void _onLine(String line) {
    if (line.trim().isEmpty) return;
    final msg = jsonDecode(line) as Map<String, dynamic>;
    if (!msg.containsKey('id')) return;
    final method = msg['method'];
    final result = method == 'initialize'
        ? {'protocolVersion': '2026-07-28', 'capabilities': <String, dynamic>{}}
        : method == 'tools/list'
        ? {
            'tools': [
              {
                'name': 'read_item',
                'inputSchema': {'type': 'object'},
                'annotations': {'readOnlyHint': true},
              },
              {
                'name': 'write_item',
                'inputSchema': {'type': 'object'},
              },
            ],
          }
        : <String, dynamic>{};
    _output.add(
      utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': msg['id'], 'result': result})}\n',
      ),
    );
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exit.isCompleted) _exit.complete(0);
    return true;
  }

  Future<void> close() async {
    await _output.close();
    await _error.close();
  }
}

void main() {
  testWidgets('MCP 设置页展示 readOnlyHint 徽标且窄宽不溢出', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final manager = McpManager.instance;
    await manager.ensureLoaded();
    final config = McpServerConfig(
      id: 'readonly-badge-server',
      name: 'readonly-badge-server',
      command: 'node',
    );
    await manager.upsert(config);
    final fake = _BadgeProcess();
    McpSession.processFactoryForTest = (_, _) async => fake;
    await manager.connect(config.id);
    final ws = WorkspaceController();
    addTearDown(() async {
      ws.dispose();
      await tester.runAsync(() async {
        fake.kill();
        await fake.close();
      });
      McpSession.processFactoryForTest = null;
    });

    expect(manager.sessionOf(config.id)?.tools.first.readOnlyHint, isTrue);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: ThemeScope(
          controller: ThemeController(),
          child: WorkspaceScope(
            controller: ws,
            child: const Scaffold(
              body: SizedBox(
                width: 300,
                child: SingleChildScrollView(child: McpSettingsPanel()),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(tester.takeException(), isNull);
    expect(find.text('只读'), findsOneWidget);
    expect(find.text('read_item'), findsOneWidget);
    expect(find.text('write_item'), findsOneWidget);
    expect(find.text('执行'), findsNWidgets(2));
    expect(find.byTooltip('服务端声明只读（readOnlyHint）；审批策略不变'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
