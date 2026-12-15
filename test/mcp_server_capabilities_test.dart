import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// F6 集成测试：MCP server→client 能力（roots/list / sampling/createMessage /
/// elicitation/create）——假 stdio server 三分支编排。
/// 口径：roots 只读即答；sampling 三档（deny/structuredDeny/forward）；
/// elicitation 接审批队列，拒绝/超时回 cancel；未实现方法保持 -32601 兜底。

/// 假 stdin：捕获 client 写入的 JSON-RPC 行。
class _FakeStdin implements IOSink {
  _FakeStdin(this.onLine);

  final void Function(String line) onLine;
  final List<String> lines = [];

  @override
  void writeln([Object? obj = '']) {
    final s = '$obj';
    lines.add(s);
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

/// 假 stdio MCP server：initialize/tools/list 正常应答；
/// server→client 请求由测试经 [sendServerRequest] 下发，客户端应答落 [lines]。
class _F6Process implements Process {
  final stdoutCtrl = StreamController<List<int>>();
  final stderrCtrl = StreamController<List<int>>();
  final _exitCode = Completer<int>();
  final requests = <Map<String, dynamic>>[];

  @override
  late final _FakeStdin stdin = _FakeStdin(_onRequest);

  @override
  Stream<List<int>> get stdout => stdoutCtrl.stream;
  @override
  Stream<List<int>> get stderr => stderrCtrl.stream;
  @override
  Future<int> get exitCode => _exitCode.future;
  @override
  int get pid => 424244;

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
    requests.add(msg);
    if (!msg.containsKey('id')) return;
    final method = '${msg['method']}';
    final result = method == 'initialize'
        ? {
            'protocolVersion': '2026-07-28',
            'capabilities': <String, dynamic>{},
            'serverInfo': {'name': 'f6', 'version': '0.0.1'},
          }
        : (method == 'tools/list'
              ? {
                  'tools': [
                    {
                      'name': 't',
                      'description': 'd',
                      'inputSchema': {'type': 'object', 'properties': {}},
                      'annotations': {'readOnlyHint': true},
                    },
                    {
                      'name': 'write_t',
                      'description': 'w',
                      'inputSchema': {'type': 'object', 'properties': {}},
                    },
                  ],
                }
              : <String, dynamic>{});
    // stdio 协议换行分帧：回包必须带 \n。
    stdoutCtrl.add(
      utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': msg['id'], 'result': result})}\n',
      ),
    );
  }

  /// server 主动下发带 id 的 server→client 请求。
  void sendServerRequest(int id, String method, Map<String, dynamic> params) {
    stdoutCtrl.add(
      utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params})}\n',
      ),
    );
  }

  /// 客户端对 server→client 请求的应答（按 id 找）。
  Map<String, dynamic>? replyFor(Object id) {
    for (final line in stdin.lines) {
      try {
        final m = jsonDecode(line);
        if (m is Map && '${m['id']}' == '$id') {
          return Map<String, dynamic>.from(m);
        }
      } catch (_) {}
    }
    return null;
  }
}

Future<McpSession> _connect(_F6Process fake) async {
  McpSession.processFactoryForTest = (command, args) async => fake;
  final session = McpSession(
    McpServerConfig(id: 'f6-srv', name: 'f6-srv', command: 'node'),
  );
  await session.connect().timeout(const Duration(seconds: 10));
  return session;
}

Future<Map<String, dynamic>?> _pumpReply(_F6Process fake, Object id) async {
  for (var i = 0; i < 100; i++) {
    final reply = fake.replyFor(id);
    if (reply != null) return reply;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return fake.replyFor(id);
}

void main() {
  setUp(() {
    // F6 超时钩子收敛为短值（超时分支秒级验证）；tearDown 复位。
    mcpSamplingForwardTimeoutForTest = const Duration(milliseconds: 300);
    mcpElicitationTimeoutForTest = const Duration(milliseconds: 300);
  });

  tearDown(() {
    mcpSamplingForwardTimeoutForTest = const Duration(seconds: 120);
    mcpElicitationTimeoutForTest = const Duration(seconds: 60);
    McpSession.processFactoryForTest = null;
  });

  group('F6 roots/list', () {
    test('返回当前工作区根（file URI + 名称），只读无需审批', () async {
      final fake = _F6Process();
      final session = await _connect(fake);
      addTearDown(session.disconnect);
      // 用真实临时目录而非 /tmp/f6-ws：POSIX 之外平台该路径非绝对路径，
      // URI/名称推导按 Windows 分隔符切分会拿不到 basename（断言失真）。
      final wsRoot = await Directory.systemTemp.createTemp('f6-ws-');
      addTearDown(() async {
        try {
          await wsRoot.delete(recursive: true);
        } catch (_) {}
      });
      session.workspaceRoots = [wsRoot.path];
      fake.sendServerRequest(11, 'roots/list', {});
      final reply = await _pumpReply(fake, 11);
      expect(reply, isNotNull);
      expect(reply!['result'], isNotNull, reason: 'roots 只读直接应答');
      final roots = (reply['result'] as Map)['roots'] as List;
      expect(roots, hasLength(1));
      expect((roots.first as Map)['uri'], Uri.file(wsRoot.path).toString());
      expect((roots.first as Map)['name'], p.basename(wsRoot.path));
      // 无审批/无 sampling 触发：client 带方法请求只此 initialize +
      // tools/list 两条（通知无 id、roots 应答回显不计）。
      expect(
        fake.requests.where((r) => r['id'] != null && r['method'] != null),
        hasLength(2),
        reason: 'roots 只读直接应答，无任何反呼',
      );
    });

    test('未配置工作区根回空 roots 列表', () async {
      final fake = _F6Process();
      final session = await _connect(fake);
      addTearDown(session.disconnect);
      fake.sendServerRequest(12, 'roots/list', {});
      final reply = await _pumpReply(fake, 12);
      expect((reply!['result'] as Map)['roots'], isEmpty);
    });
  });

  group('MCP ToolAnnotations', () {
    test('tools/list 解析 readOnlyHint，缺省保持 false', () async {
      final fake = _F6Process();
      final session = await _connect(fake);
      addTearDown(session.disconnect);

      expect(session.tools, hasLength(2));
      expect(session.tools[0].name, 't');
      expect(session.tools[0].readOnlyHint, isTrue);
      expect(session.tools[1].name, 'write_t');
      expect(session.tools[1].readOnlyHint, isFalse);
    });
  });

  group('F6 sampling/createMessage 三档', () {
    test('forward 档：转发 handler 结果且 initialize 声明 sampling 能力', () async {
      final fake = _F6Process();
      // 装配须在 connect 前——capabilities 在 initialize 时按实际装配声明。
      McpSession.processFactoryForTest = (command, args) async => fake;
      final session = McpSession(
        McpServerConfig(id: 'f6-srv', name: 'f6-srv', command: 'node'),
      );
      session.samplingPolicy = McpSamplingPolicy.forward;
      session.samplingForwardHandler = (params) async {
        expect(params['messages'], isList, reason: '转发收到的 params 原样透传');
        return {
          'role': 'assistant',
          'content': {'type': 'text', 'text': 'fwd-reply'},
          'model': 'fake-model',
        };
      };
      await session.connect().timeout(const Duration(seconds: 10));
      addTearDown(session.disconnect);
      fake.sendServerRequest(21, 'sampling/createMessage', {
        'messages': [
          {
            'role': 'user',
            'content': {'type': 'text', 'text': 'hi'},
          },
        ],
      });
      final reply = await _pumpReply(fake, 21);
      expect(reply, isNotNull);
      expect((reply!['result'] as Map)['content']['text'], 'fwd-reply');
      // 能力声明：forward + handler 装配后如实声明。
      final initReq = fake.requests.firstWhere(
        (r) => r['method'] == 'initialize',
      );
      expect(
        (initReq['params']['capabilities'] as Map).containsKey('sampling'),
        isTrue,
      );
    });

    test('structuredDeny 档：-32002 + 明确 message，不声明能力', () async {
      final fake = _F6Process();
      final session = await _connect(fake);
      addTearDown(session.disconnect);
      session.samplingPolicy = McpSamplingPolicy.structuredDeny;
      fake.sendServerRequest(22, 'sampling/createMessage', {});
      final reply = await _pumpReply(fake, 22);
      expect(reply, isNotNull);
      expect(reply!['error'], isNotNull);
      expect((reply['error'] as Map)['code'], -32002);
      expect('${(reply['error'] as Map)['message']}', contains('策略拒绝'));
      final initReq = fake.requests.firstWhere(
        (r) => r['method'] == 'initialize',
      );
      expect(
        (initReq['params']['capabilities'] as Map).containsKey('sampling'),
        isFalse,
      );
    });

    test('deny 档（默认）：结构化 -32603"未启用"明确文案', () async {
      final fake = _F6Process();
      final session = await _connect(fake);
      addTearDown(session.disconnect);
      expect(
        session.samplingPolicy,
        McpSamplingPolicy.deny,
        reason: '默认安全：不自动烧 token',
      );
      fake.sendServerRequest(23, 'sampling/createMessage', {});
      final reply = await _pumpReply(fake, 23);
      expect(reply, isNotNull);
      expect(reply!['error'], isNotNull);
      // F6 任务口径：默认档结构化拒绝（-32603 + "未启用"明确文案），
      // 不再伪装 -32601"未实现"。
      expect((reply['error'] as Map)['code'], -32603);
      expect('${(reply['error'] as Map)['message']}', contains('未启用'));
    });

    test('forward 档未装配 handler：降级 structuredDeny（-32002）', () async {
      final fake = _F6Process();
      final session = await _connect(fake);
      addTearDown(session.disconnect);
      session.samplingPolicy = McpSamplingPolicy.forward;
      fake.sendServerRequest(24, 'sampling/createMessage', {});
      final reply = await _pumpReply(fake, 24);
      expect(reply, isNotNull);
      expect(reply!['error'], isNotNull);
      expect((reply['error'] as Map)['code'], -32002);
      expect('${(reply['error'] as Map)['message']}', contains('转发未装配'));
    });

    test('forward 档超时：回 -32002 超时错误（有界，不挂死 server）', () async {
      final fake = _F6Process();
      final session = await _connect(fake);
      addTearDown(session.disconnect);
      session.samplingPolicy = McpSamplingPolicy.forward;
      session.samplingForwardHandler = (params) =>
          Completer<Map<String, dynamic>>().future; // 永不完成 → 300ms 测试超时
      fake.sendServerRequest(25, 'sampling/createMessage', {});
      final reply = await _pumpReply(fake, 25);
      expect(reply, isNotNull);
      expect(reply!['error'], isNotNull);
      expect((reply['error'] as Map)['code'], -32002);
      expect('${(reply['error'] as Map)['message']}', contains('超时'));
    });
  });

  group('F6 elicitation/create', () {
    test('审批通过：accept + 按 schema 默认值构造内容（文本 4KB 有界）', () async {
      final fake = _F6Process();
      // 装配须在 connect 前——capabilities 在 initialize 时按实际装配声明。
      McpSession.processFactoryForTest = (command, args) async => fake;
      final session = McpSession(
        McpServerConfig(id: 'f6-srv', name: 'f6-srv', command: 'node'),
      );
      session.elicitationHandler = (request) async {
        expect(request.message, '请提供项目名');
        return McpElicitationResult.acceptWithDefaults(request.requestedSchema);
      };
      await session.connect().timeout(const Duration(seconds: 10));
      addTearDown(session.disconnect);
      final initReq = fake.requests.firstWhere(
        (r) => r['method'] == 'initialize',
      );
      expect(
        (initReq['params']['capabilities'] as Map).containsKey('elicitation'),
        isTrue,
      );
      fake.sendServerRequest(31, 'elicitation/create', {
        'message': '请提供项目名',
        'requestedSchema': {
          'type': 'object',
          'properties': {
            'name': {'type': 'string', 'default': 'a' * 10000},
            'opt': {'type': 'string'},
          },
          'required': ['name', 'opt'],
        },
      });
      final reply = await _pumpReply(fake, 31);
      expect(reply, isNotNull);
      final result = reply!['result'] as Map;
      expect(result['action'], 'accept');
      final content = result['content'] as Map;
      // default 字符串 4KB 有界（10000 字节默认值裁到 ≤4096 字节）。
      expect(utf8.encode('${content['name']}').length, lessThanOrEqualTo(4096));
      expect(utf8.encode('${content['name']}').length, greaterThan(0));
      // 无 default 的必填字符串填空串；未填的非字符串项不伪造。
      expect(content.containsKey('opt'), isTrue);
    });

    test('审批拒绝：cancel（无 content）', () async {
      final fake = _F6Process();
      final session = await _connect(fake);
      addTearDown(session.disconnect);
      session.elicitationHandler = (request) async =>
          McpElicitationResult.cancel;
      fake.sendServerRequest(32, 'elicitation/create', {
        'message': 'm',
        'requestedSchema': {
          'type': 'object',
          'properties': {
            'x': {'type': 'string'},
          },
        },
      });
      final reply = await _pumpReply(fake, 32);
      expect(reply, isNotNull);
      final result = reply!['result'] as Map;
      expect(result['action'], 'cancel');
      expect(
        result.containsKey('content'),
        isFalse,
        reason: 'cancel 不得携带 content',
      );
    });

    test('审批超时：cancel（有界，不挂死 server）', () async {
      final fake = _F6Process();
      final session = await _connect(fake);
      addTearDown(session.disconnect);
      session.elicitationHandler = (request) =>
          Completer<McpElicitationResult>().future; // 永不完成
      fake.sendServerRequest(33, 'elicitation/create', {'message': 'm'});
      final reply = await _pumpReply(fake, 33);
      expect(reply, isNotNull);
      expect((reply!['result'] as Map)['action'], 'cancel');
    });

    test('未装配审批回调：默认拒绝 cancel（默认安全）', () async {
      final fake = _F6Process();
      final session = await _connect(fake);
      addTearDown(session.disconnect);
      expect(session.elicitationHandler, isNull);
      fake.sendServerRequest(34, 'elicitation/create', {'message': 'm'});
      final reply = await _pumpReply(fake, 34);
      expect(reply, isNotNull);
      expect((reply!['result'] as Map)['action'], 'cancel');
    });
  });

  test('F6 未实现方法保持 -32601 兜底', () async {
    final fake = _F6Process();
    final session = await _connect(fake);
    addTearDown(session.disconnect);
    fake.sendServerRequest(41, 'windows/subscribe', {});
    final reply = await _pumpReply(fake, 41);
    expect(reply, isNotNull);
    expect(reply!['error'], isNotNull);
    expect((reply['error'] as Map)['code'], -32601);
  });

  group('F6 manager 接线：elicitation 经 elicitationApprover 审批', () {
    test('approver 同意 → accept（用户文本回填唯一 string 属性）；拒绝 → cancel', () async {
      SharedPreferences.setMockInitialValues({});
      final manager = McpManager.instance;
      Future<void> clearAll() async {
        for (final s in List<McpServerConfig>.from(manager.servers)) {
          await manager.remove(s.id);
        }
      }

      await clearAll();
      addTearDown(clearAll);
      final fake = _F6Process();
      McpSession.processFactoryForTest = (command, args) async => fake;
      addTearDown(() => McpSession.processFactoryForTest = null);
      var approveNext = true;
      var userInputNext = '';
      final asked = <McpElicitationRequest>[];
      manager.elicitationApprover = (request) async {
        asked.add(request);
        return (approved: approveNext, text: userInputNext);
      };
      addTearDown(() => manager.elicitationApprover = null);
      await manager.upsert(
        McpServerConfig(
          id: 'f6-mgr',
          name: 'f6-mgr',
          enabled: true,
          command: 'node',
        ),
      );
      await manager.connect('f6-mgr').timeout(const Duration(seconds: 15));
      expect(manager.statusOf('f6-mgr'), 'connected');
      // 同意分支：用户在单输入框输入文本 → 回填 schema 唯一 string 属性。
      fake.sendServerRequest(51, 'elicitation/create', {
        'message': '请确认',
        'requestedSchema': {
          'type': 'object',
          'properties': {
            'answer': {'type': 'string', 'default': 'yes'},
          },
        },
      });
      userInputNext = '用户输入的回答';
      final reply = await _pumpReply(fake, 51);
      expect(reply, isNotNull);
      final result = reply!['result'] as Map;
      expect(result['action'], 'accept');
      expect(
        (result['content'] as Map)['answer'],
        '用户输入的回答',
        reason: '用户文本覆盖 schema 默认值',
      );
      expect(asked.single.message, '请确认');
      // 空输入：回退 schema 默认值口径。
      fake.sendServerRequest(53, 'elicitation/create', {
        'message': '再答一次',
        'requestedSchema': {
          'type': 'object',
          'properties': {
            'answer': {'type': 'string', 'default': 'yes'},
          },
        },
      });
      userInputNext = '';
      final reply3 = await _pumpReply(fake, 53);
      expect(reply3, isNotNull);
      expect((reply3!['result'] as Map)['action'], 'accept');
      expect(((reply3['result'] as Map)['content'] as Map)['answer'], 'yes');
      // 拒绝分支。
      approveNext = false;
      fake.sendServerRequest(52, 'elicitation/create', {'message': '再问'});
      final reply2 = await _pumpReply(fake, 52);
      expect(reply2, isNotNull);
      expect((reply2!['result'] as Map)['action'], 'cancel');
      expect(asked, hasLength(3));
    });
  });

  group('F6 manager 接线：sampling 策略按设置开关派生', () {
    test('mcpSamplingEnabled=true → 连接派生 forward 档并转发模型补全', () async {
      SharedPreferences.setMockInitialValues({'mcpSamplingEnabled': true});
      await SettingsStore.init();
      final manager = McpManager.instance;
      Future<void> clearAll() async {
        for (final s in List<McpServerConfig>.from(manager.servers)) {
          await manager.remove(s.id);
        }
      }

      await clearAll();
      addTearDown(clearAll);
      addTearDown(() => manager.samplingForwardHandler = null);
      final fake = _F6Process();
      McpSession.processFactoryForTest = (command, args) async => fake;
      addTearDown(() => McpSession.processFactoryForTest = null);
      manager.samplingForwardHandler = (params) async {
        expect(params['messages'], isList);
        return {
          'role': 'assistant',
          'content': {'type': 'text', 'text': 'derived-forward'},
          'model': 'fake',
        };
      };
      await manager.upsert(
        McpServerConfig(
          id: 'f6-mgr-2',
          name: 'f6-mgr-2',
          enabled: true,
          command: 'node',
        ),
      );
      await manager.connect('f6-mgr-2').timeout(const Duration(seconds: 15));
      expect(manager.statusOf('f6-mgr-2'), 'connected');
      // 能力声明：开关开 + handler 已装配 → 如实声明 sampling。
      final initReq = fake.requests.firstWhere(
        (r) => r['method'] == 'initialize',
      );
      expect(
        (initReq['params']['capabilities'] as Map).containsKey('sampling'),
        isTrue,
      );
      // sampling 请求经装配的转发回调应答。
      fake.sendServerRequest(61, 'sampling/createMessage', {
        'messages': [
          {
            'role': 'user',
            'content': {'type': 'text', 'text': 'hi'},
          },
        ],
      });
      final reply = await _pumpReply(fake, 61);
      expect(reply, isNotNull);
      expect((reply!['result'] as Map)['content']['text'], 'derived-forward');
    });
  });
}
