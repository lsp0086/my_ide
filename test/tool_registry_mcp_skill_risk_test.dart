// A1：MCP 通道缺 skill 风险提级回归——_isSkillRiskTool 已含 mcp__ 前缀，
// 但 _execMcpTool 构造 mcpPolicy 时不过 _elevateIfSkillRisk（exec_write/
// command/terminal/web 四通道均有），skill 约束含写/命令/网络类 MCP 工具
// 时可被 approveMcp auto 档静默绕过。本文件锁定"skill 约束含风险工具 +
// 显式 auto 规则（单独暴露 skill 提级链）时，
// mcp__* 调用必须弹审批（policy=ask）"；无风险 skill 约束/无约束时保持
// 直达执行（不弱化）。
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
      id: 'a1',
      name: 'a1',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'm');

/// 最小假 MCP 进程：initialize/tools-list/tools-call 恒应答 pong
/// （模式复制自 tool_registry_mcp_read_quota_test）。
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
            'description': '假工具',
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
  group('A1 MCP 通道 skill 风险提级', () {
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
        id: 'a1-srv',
        name: 'writesrv',
        enabled: true,
        command: 'node',
        toolLevel: McpToolLevel.write,
      ));
      await manager.connect('a1-srv');
      gate = ApprovalGate();
      registry = ToolRegistry(gate: gate)
        // 显式 auto 规则：单独暴露 skill 风险提级链的贡献。
        ..autoApprovalRules = [
          AutoApprovalRule(
            tool: 'mcp__writesrv__echo',
            pattern: '',
            action: ApprovalAction.auto,
          ),
        ];
      root = await Directory.systemTemp.createTemp('a1-mcp-skill-');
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

    Future<AgentToolResult?> call(String session) =>
        registry.executeWithGuards(
          // qualifiedName 按 server 名（而非 id）限定：'mcp__writesrv__echo'。
          toolName: 'mcp__writesrv__echo',
          args: const {},
          mode: AgentMode.agent,
          provider: _provider(),
          model: _model(),
          rootPath: root.path,
          sessionId: session,
        );

    test('skill 约束含风险工具时 mcp__* 调用被抬 ask（不 auto 直行）', () async {
      const session = 's-a1-risk';
      // skill 约束白名单含 terminal_write（_skillRiskTools 成员）——即
      // "skill 约束含写/命令/网络工具"，mcp__ 前缀工具按 _isSkillRiskTool
      // 口径属风险工具，必须逐次审批。白名单须包含被调工具本身
      // （allowed-tools 门禁在前，先过白名单才进策略求值）。
      registry.setSkillAllowed(
        session,
        <String>{'terminal_write', 'mcp__writesrv__echo'},
      );
      final fut = call(session);
      for (var i = 0; i < 200 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull,
          reason: 'A1 修复前 skill 约束被 auto 档静默绕过（无审批直达）');
      expect(gate.pendingApproval?.title, contains('MCP 工具'));
      gate.resolveApproval(true);
      final r = await fut;
      expect(r?.ok, isTrue, reason: r?.output);
      expect(r?.output, contains('pong'), reason: '放行后照常执行');
    });

    test('skill 白名单无风险工具时 mcp__ 调用仍被抬 ask（前缀即风险）', () async {
      const session = 's-a1-prefix';
      // _isSkillRiskTool 含 mcp__ 前缀：白名单放了 mcp__ 工具本身即视为
      // 有风险面——这是"约束含外部工具"的固有语义，不是误抬。
      registry.setSkillAllowed(session, <String>{'mcp__writesrv__echo'});
      final fut = call(session);
      for (var i = 0; i < 200 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull);
      gate.resolveApproval(false);
      await fut;
    });

    test('无 skill 约束时保持 auto 直达（不弱化）', () async {
      const session = 's-a1-none';
      final r = await call(session);
      expect(gate.pendingApproval, isNull, reason: '无约束时口径不变');
      expect(r?.ok, isTrue, reason: r?.output);
      expect(r?.output, contains('pong'));
    });
  });
}