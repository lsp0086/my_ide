// R1-2（规则1#2）MCP 只读工具轮内配额回归：mcp__ read 级工具经 approveMcp
// 档位直放、resources/prompts 聚合只读执行同样无审批直达，此前均无轮内
// 配额，幻觉循环可无限调用烧上下文。本文件锁定"轮内 20 次上限 + 熔断
// 拒绝 + 跨回合清零 + 按会话分账"口径：
// - resources/prompts 聚合只读执行（mcp_list_resources，无服务器即可验证）；
// - mcp__ read 级工具（假 MCP server，read 级 + 显式 auto 规则直放）；
// - 拒绝文案含上限提示；beginTurn 后额度恢复；A 会话耗尽不占 B 额度。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode, ApprovalAction;
import 'package:my_ide/ai/agent_tools.dart' show AgentToolResult;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/mcp/mcp_client.dart' show McpSession;
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'r1-2',
      name: 'r1-2',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'm');

/// 最小假 MCP 进程：initialize/tools-list/tools-call 恒应答 pong
/// （模式复制自 mcp_chat_store_hardening_test 的 _G1Proc）。
class _FakeMcpProcess implements Process {
  final stdoutCtrl = StreamController<List<int>>();
  final stderrCtrl = StreamController<List<int>>();
  final _exitCode = Completer<int>();

  @override
  IOSink get stdin => _FakeStdin(this);
  @override
  Stream<List<int>> get stdout => stdoutCtrl.stream;
  @override
  Stream<List<int>> get stderr => stderrCtrl.stream;
  @override
  Future<int> get exitCode => _exitCode.future;
  @override
  int get pid => 424242;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exitCode.isCompleted) _exitCode.complete(0);
    return true;
  }

  void onRequest(String line) {
    Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(jsonDecode(line) as Map);
    } catch (_) {
      return;
    }
    if (!msg.containsKey('id')) return;
    final method = '${msg['method']}';
    dynamic result;
    if (method == 'initialize') {
      result = {
        'protocolVersion': '2024-11-05',
        'capabilities': <String, dynamic>{},
        'serverInfo': {'name': 'fake', 'version': '0.0.1'},
      };
    } else if (method == 'tools/list') {
      result = {
        'tools': [
          {
            'name': 'echo',
            'description': '假只读工具',
            'inputSchema': {'type': 'object'},
          },
        ],
      };
    } else if (method == 'tools/call') {
      result = {
        'content': [
          {'type': 'text', 'text': 'pong'},
        ],
      };
    } else {
      result = <String, dynamic>{};
    }
    stdoutCtrl.add(
      utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': msg['id'], 'result': result})}\n',
      ),
    );
  }
}

class _FakeStdin implements IOSink {
  _FakeStdin(this._proc);
  final _FakeMcpProcess _proc;
  @override
  void writeln([Object? obj = '']) {
    final s = '$obj';
    if (s.isNotEmpty) _proc.onRequest(s);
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
  void writeCharCode(int charCode) => writeln(String.fromCharCode(charCode));
  @override
  void add(List<int> data) => writeln(utf8.decode(data, allowMalformed: true));
  @override
  void addError(Object error, [StackTrace? stackTrace]) {}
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

void main() {
  group('MCP resources/prompts 聚合只读执行轮内配额', () {
    late ApprovalGate gate;
    late ToolRegistry registry;

    setUp(() {
      gate = ApprovalGate();
      registry = ToolRegistry(gate: gate);
    });
    tearDown(() async {
      await registry.dispose();
      gate.dispose();
    });

    test('同一 session 连调超过 20 次被拒且文案含上限提示，跨回合清零', () async {
      const session = 's-mcp-rp';
      // 前 20 次照常执行（无 MCP 服务器时返回"无可用"占位，ok）。
      for (var i = 0; i < 20; i++) {
        final r = await registry.executeWithGuards(
          toolName: 'mcp_list_resources',
          args: const {},
          mode: AgentMode.agent,
          provider: _provider(),
          model: _model(),
          rootPath: null,
          sessionId: session,
        );
        expect(r?.ok, isTrue, reason: '第 ${i + 1} 次应放行：${r?.output}');
      }
      // 第 21 次熔断拒绝：文案含上限提示。
      final over = await registry.executeWithGuards(
        toolName: 'mcp_list_resources',
        args: const {},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: null,
        sessionId: session,
      );
      expect(over?.ok, isFalse, reason: '超过轮内上限必须拒绝');
      expect(over?.output, contains('上限'));
      expect(over?.output, contains('mcp_list_resources'));
      // 跨回合：beginTurn 后额度恢复，可再次调用。
      registry.beginTurn(sessionId: session);
      final afterTurn = await registry.executeWithGuards(
        toolName: 'mcp_list_resources',
        args: const {},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: null,
        sessionId: session,
      );
      expect(afterTurn?.ok, isTrue, reason: '新回合应重新计额');
    });

    test('按会话分账：A 会话耗尽不占 B 额度', () async {
      for (var i = 0; i < 21; i++) {
        await registry.executeWithGuards(
          toolName: 'mcp_list_resources',
          args: const {},
          mode: AgentMode.agent,
          provider: _provider(),
          model: _model(),
          rootPath: null,
          sessionId: 's-rp-a',
        );
      }
      final b = await registry.executeWithGuards(
        toolName: 'mcp_list_resources',
        args: const {},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: null,
        sessionId: 's-rp-b',
      );
      expect(b?.ok, isTrue, reason: 'B 会话应独立计额，不被 A 耗尽波及');
    });
  });

  group('mcp__ read 级工具轮内配额（假 server 直放路径）', () {
    late ApprovalGate gate;
    late ToolRegistry registry;
    late Directory root;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      final manager = McpManager.instance;
      for (final s in List<McpServerConfig>.from(manager.servers)) {
        await manager.remove(s.id);
      }
      addTearDown(() async {
        for (final s in List<McpServerConfig>.from(manager.servers)) {
          await manager.remove(s.id);
        }
      });
      McpSession.processFactoryForTest =
          (command, args) async => _FakeMcpProcess();
      await manager.upsert(McpServerConfig(
        id: 'rq-srv',
        name: 'readsrv',
        enabled: true,
        command: 'node',
        toolLevel: McpToolLevel.read,
      ));
      await manager.connect('rq-srv');
      gate = ApprovalGate();
      registry = ToolRegistry(gate: gate)
        // 显式 auto 规则：压掉 first-seen 提级，露出 read 级直放路径。
        ..autoApprovalRules = [
          AutoApprovalRule(
            tool: 'mcp__readsrv__echo',
            pattern: '',
            action: ApprovalAction.auto,
          ),
        ];
      root = await Directory.systemTemp.createTemp('r1-2-mcp-');
      addTearDown(() async {
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
    });

    tearDown(() async {
      await registry.dispose();
      gate.dispose();
      McpSession.processFactoryForTest = null;
    });

    Future<AgentToolResult?> callRead(String session) => registry.executeWithGuards(
      toolName: 'mcp__readsrv__echo',
      args: const {},
      mode: AgentMode.agent,
      provider: _provider(),
      model: _model(),
      rootPath: root.path,
      sessionId: session,
    );

    test('read 级直放工具同一 session 连调超过 20 次被拒且文案含上限提示', () async {
      const session = 's-mcp-read';
      // 前 20 次直放执行（显式 auto 规则压掉 first-seen，不弹审批）。
      for (var i = 0; i < 20; i++) {
        final r = await callRead(session);
        expect(r?.ok, isTrue, reason: '第 ${i + 1} 次应放行：${r?.output}');
        expect(r?.output, contains('pong'));
      }
      // 第 21 次熔断拒绝：文案含上限提示。
      final over = await callRead(session);
      expect(over?.ok, isFalse, reason: '超过轮内上限必须拒绝');
      expect(over?.output, contains('上限'));
      expect(over?.output, contains('mcp__readsrv__echo'));
      // 跨回合：beginTurn 后额度恢复，可再次调用。
      registry.beginTurn(sessionId: session);
      final afterTurn = await callRead(session);
      expect(afterTurn?.ok, isTrue, reason: '新回合应重新计额');
    });
  });
}