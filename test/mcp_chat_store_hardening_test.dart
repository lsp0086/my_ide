// G 组（MCP/Skills/会话）加固回归测试。覆盖：
// - G1 工具名 Provider 约束校验（mcp_client_setup/mcp_client_models/
//   tool_registry_mcp）：非法 qualifiedName 跳过+告警，artifact 名走
//   McpManager.safeFileToken；
// - G2 safeToken 折叠连续下划线（mcp_client_models）：server 名含 `__`
//   时 splitQualifiedName 往返一致可路由；
// - G3 OAuth loopback /callback error 参数（mcp_oauth）：authorize 立即
//   上抛 McpOAuthException，不再挂满回调超时；
// - G4 copyWith/fork 统计字段保留（chat_store_models，误报锁定：现状
//   copyWith 无这四个参数，`promptTokens: promptTokens` 绑定实例字段，
//   本组测试锁定"任何 copyWith/fork 都不清空统计"的现状语义）；
// - G5 UTF-16 截断孤代理（agent_templates/skill_model）：clipRunes 统一
//   口径，边界含 emoji 不产生 lone surrogate；
// - G6 SSE 回退流式消费（mcp_client_protocol）：POST 404 且 GET 通道
//   存活时按命中 data 事件快速收敛，不再固定烧满超时。
//
// harness 参考 mcp_client_regression_test（FakeMcpProcess/HTTP
// MockClient.streaming）、remote_channel_security_test（manager 路由/
// lone surrogate 检测）、mcp_oauth_flow_test（OAuth 客户端注入）与
// template_discovery_and_fork_test（AgentTemplateManager.discover），
// 模式复制到本文件，不改原文件。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_ide/ai/agent_templates.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/mcp/mcp_oauth.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/skills/skill_model.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// lone surrogate（被拦腰切开的代理对）检测：emoji/扩展区字符截断乱码
/// 断言用（与 remote_channel_security_test 同名模式一致）。
bool hasLoneSurrogate(String s) {
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c >= 0xD800 && c <= 0xDBFF) {
      if (i + 1 >= s.length) return true;
      final n = s.codeUnitAt(i + 1);
      if (n < 0xDC00 || n > 0xDFFF) return true;
      i++;
    } else if (c >= 0xDC00 && c <= 0xDFFF) {
      return true;
    }
  }
  return false;
}

/// 最小假 MCP 进程：initialize/tools-list/tools/call 应答；
/// [tools] 自定义 tools/list 清单（G1 非法名注入用）。
class _G1Proc implements Process {
  _G1Proc(this.tools);

  final List<Map<String, dynamic>> tools;
  final stdoutCtrl = StreamController<List<int>>();
  final stderrCtrl = StreamController<List<int>>();
  final _exitCode = Completer<int>();

  @override
  IOSink get stdin => _G1Stdin(this);

  @override
  Stream<List<int>> get stdout => stdoutCtrl.stream;
  @override
  Stream<List<int>> get stderr => stderrCtrl.stream;
  @override
  Future<int> get exitCode => _exitCode.future;
  @override
  int get pid => 424245;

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
      result = {'tools': tools};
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

class _G1Stdin implements IOSink {
  _G1Stdin(this._proc);
  final _G1Proc _proc;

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

/// JSON-RPC 应答转 StreamedResponse（MockClient.streaming 闭包统一返回流式）。
http.StreamedResponse _streamedJson(
  Object json, {
  int status = 200,
  Map<String, String> headers = const {},
}) =>
    http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(json))),
      status,
      headers: headers,
    );

http.StreamedResponse _streamedText(String body, {int status = 200}) =>
    http.StreamedResponse(Stream.value(utf8.encode(body)), status);

void main() {
  tearDown(() {
    McpSession.processFactoryForTest = null;
    McpSession.httpClientForTest = null;
    mcpSseFallbackBudgetForTest = const Duration(seconds: 10);
  });

  group('G1 工具名 Provider 约束校验', () {
    test('纯函数：非法名/超长名 qualifiedName 不满足白名单', () {
      // Provider 约束：^[a-zA-Z0-9_-]{1,64}$。
      final badNames = <String>[
        '../x', // 路径穿越
        'a.b', // 点号
        'a b', // 空格
        '工具', // 非 ASCII
        'a' * 66, // 超长
        // 合法字符但 server 前缀（mcp__srv__）吃掉预算后整体超长。
        'x' * 55,
      ];
      for (final n in badNames) {
        final def = McpToolDef(
          serverId: 's1',
          serverName: 'srv',
          name: n,
          description: 'd',
          inputSchema: {'type': 'object'},
        );
        expect(
          McpToolDef.providerToolNamePattern.hasMatch(def.qualifiedName),
          isFalse,
          reason: '非法工具名「$n」的限定名必须被白名单拒绝：'
              '${def.qualifiedName}',
        );
      }
      // server 段超长同样拖垮整体长度。
      final longServer = McpToolDef(
        serverId: 's1',
        serverName: 's' * 70,
        name: 'echo',
        description: 'd',
        inputSchema: {'type': 'object'},
      );
      expect(
        McpToolDef.providerToolNamePattern.hasMatch(longServer.qualifiedName),
        isFalse,
      );
      // 合规名放行（含连字符/下划线；'x'*54 + 前缀恰好 64 位满额）。
      for (final n in <String>['echo', 'a-b_c', 'x' * 54]) {
        final def = McpToolDef(
          serverId: 's1',
          serverName: 'srv',
          name: n,
          description: 'd',
          inputSchema: {'type': 'object'},
        );
        expect(
          McpToolDef.providerToolNamePattern.hasMatch(def.qualifiedName),
          isTrue,
          reason: '合规工具名「$n」必须放行',
        );
      }
    });

    test('行为：tools/list 非法名跳过入库并告警，合规名保留', () async {
      final procs = <_G1Proc>[];
      McpSession.processFactoryForTest = (command, args) async {
        final proc = _G1Proc([
          {
            'name': 'echo',
            'description': '合规',
            'inputSchema': {'type': 'object'},
          },
          {
            'name': '../x',
            'description': '路径穿越',
            'inputSchema': {'type': 'object'},
          },
          {
            'name': 'a.b',
            'description': '点号',
            'inputSchema': {'type': 'object'},
          },
          {
            'name': 'a' * 66,
            'description': '超长',
            'inputSchema': {'type': 'object'},
          },
        ]);
        procs.add(proc);
        return proc;
      };
      final session = McpSession(
        McpServerConfig(id: 'g1-srv', name: 'g1-srv', command: 'fake'),
      );
      addTearDown(session.disconnect);
      await session.connect().timeout(const Duration(seconds: 10));
      // 只有合规工具入库，且全部限定名满足 Provider 白名单。
      expect(session.tools.map((t) => t.name), ['echo']);
      expect(
        session.tools
            .map((t) => t.qualifiedName)
            .every((q) => McpToolDef.providerToolNamePattern.hasMatch(q)),
        isTrue,
      );
      // 非法名逐个告警（跳过可观测，不静默丢弃）。
      final logs = session.logs.join('\n');
      expect(logs, contains('已跳过'));
      expect(logs, contains('../x'));
      expect(logs, contains('a.b'));
      expect(logs, contains('a' * 66));
    });

    test('artifact 文件名：safeFileToken 清洗非法字符并限长', () {
      // 路径分隔/点号不再进文件名（G1 前 qualifiedName 原样内插）。
      final sanitized = McpManager.safeFileToken('mcp__srv__../x');
      expect(sanitized, 'mcp__srv_____x');
      expect(sanitized.contains('/'), isFalse, reason: '不得残留路径分隔符');
      expect(sanitized.contains('.'), isFalse, reason: '不得残留点号');
      expect(McpManager.safeFileToken('mcp__srv__a.b'), 'mcp__srv__a_b');
      expect(McpManager.safeFileToken('x' * 100).length, 48);
      expect(McpManager.safeFileToken(''), 'unknown');
      // 源码口径：tool_registry_mcp 的 artifact 命名必须经 safeFileToken。
      final src = File('lib/ai/tool_registry_mcp.dart').readAsStringSync();
      expect(
        src.contains('McpManager.safeFileToken(toolName)'),
        isTrue,
        reason: 'artifact 名必须复用 safeFileToken 清洗',
      );
    });
  });

  group('G2 safeToken 折叠连续下划线', () {
    test('纯函数：折叠且 splitQualifiedName 往返一致', () {
      expect(McpToolDef.safeToken('a__b'), 'a_b');
      expect(McpToolDef.safeToken('a___b'), 'a_b');
      // 既有语义不回归：空格/连字符/单下划线原样。
      expect(McpToolDef.safeToken('Notion API'), 'Notion_API');
      expect(McpToolDef.safeToken('d1-srv'), 'd1-srv');
      expect(McpToolDef.safeToken('a_b'), 'a_b');
      // 纯中文：全下划线折叠为单下划线。
      expect(McpToolDef.safeToken('中文工具'), '_');

      // server 名 a__b：拼装后首个 __ 分隔落在 server 段之后，往返一致。
      final def = McpToolDef(
        serverId: 'g2-srv',
        serverName: 'a__b',
        name: 'echo',
        description: 'd',
        inputSchema: {'type': 'object'},
      );
      expect(def.qualifiedName, 'mcp__a_b__echo');
      final split = McpToolDef.splitQualifiedName(def.qualifiedName);
      expect(split, isNotNull);
      expect(split!.serverKey, 'a_b', reason: 'server 段不得被 __ 切裂');
      expect(split.toolName, 'echo');

      // 工具名自带 __ 的转义往返不回归。
      final def2 = McpToolDef(
        serverId: 'g2-srv',
        serverName: 'srv',
        name: 'a__b',
        description: 'd',
        inputSchema: {'type': 'object'},
      );
      final split2 = McpToolDef.splitQualifiedName(def2.qualifiedName);
      expect(split2, isNotNull);
      expect(split2!.serverKey, 'srv');
      expect(split2.toolName, 'a__b');

      // 纯中文 server 名（token 折叠为单下划线）：回退解析仍可反解。
      final def3 = McpToolDef(
        serverId: 'cn',
        serverName: '中文工具',
        name: 'echo',
        description: 'd',
        inputSchema: {'type': 'object'},
      );
      final split3 = McpToolDef.splitQualifiedName(def3.qualifiedName);
      expect(split3, isNotNull);
      expect(split3!.serverKey, '_');
      expect(split3.toolName, 'echo');
    });

    test('路由：server 名 a__b 的工具经 qualifiedName 可反查可调用', () async {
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
      McpSession.processFactoryForTest = (command, args) async => _G1Proc([
            {
              'name': 'echo',
              'description': '合规',
              'inputSchema': {'type': 'object'},
            },
          ]);
      await manager.upsert(McpServerConfig(
        id: 'g2-srv',
        name: 'a__b',
        enabled: true,
        command: 'node',
      ));
      await manager.connect('g2-srv');
      final def = manager.allTools.firstWhere((t) => t.serverId == 'g2-srv');
      expect(def.qualifiedName, 'mcp__a_b__echo');
      // 反查 serverId（G2 前首分隔切分落在 server 名内部，恒路由失败）。
      expect(manager.serverIdOfQualified('mcp__a_b__echo'), 'g2-srv');
      final r = await manager
          .callQualifiedTool('mcp__a_b__echo', {})
          .timeout(const Duration(seconds: 10));
      expect(r.ok, isTrue, reason: 'a__b server 工具必须可路由调用');
      expect(r.output, contains('pong'));
    });
  });

  group('G3 OAuth loopback /callback error 参数', () {
    test('loopback：error 回调立即 completeError 并关服', () async {
      final loopback = McpLoopbackCallbackServer();
      await loopback.start();
      // expectLater 先于请求挂监听（error 可能在 drain await 间隙到达，
      // 后挂监听即成 unhandled async error）。
      final waited = loopback.wait(timeout: const Duration(seconds: 10));
      final matched = expectLater(
        waited,
        throwsA(
          isA<McpOAuthException>()
              .having((e) => e.message, 'message', contains('access_denied')),
        ),
      );
      final sw = Stopwatch()..start();
      final client = HttpClient();
      final req = await client.getUrl(loopback.redirectUri.replace(
        queryParameters: {
          'error': 'access_denied',
          'error_description': 'The user denied the request',
        },
      ));
      final resp = await req.close();
      await resp.drain<void>();
      client.close();
      await matched;
      sw.stop();
      expect(sw.elapsed.inSeconds, lessThan(5),
          reason: 'error 回调必须立即收敛（修复前挂满整个回调超时）');
      // 关服：再次显式 close 幂等不抛。
      await loopback.close();
    });

    test('authorize 全流程：授权页拒绝后立即抛 McpOAuthException', () async {
      // launcher 假"浏览器"：收到授权 URL 后模拟授权服务器 302 回
      // loopback 并携带 error 参数（用户拒绝授权）。
      final client = McpOAuthClient(
        serverId: 'g3-srv',
        serverUrl: Uri.parse('http://127.0.0.1:9/mcp'),
        manualAuthorizationEndpoint: Uri.parse('http://127.0.0.1:9/authorize'),
        manualTokenEndpoint: Uri.parse('http://127.0.0.1:9/token'),
        clientId: 'g3-client',
        launcher: (authUrl) async {
          final redirect =
              Uri.parse('${authUrl.queryParameters['redirect_uri']}');
          final errUri = redirect.replace(queryParameters: {
            'error': 'access_denied',
            'error_description': 'The resource owner denied the request',
          });
          final hc = HttpClient();
          final req = await hc.getUrl(errUri);
          final resp = await req.close();
          await resp.drain<void>();
          hc.close();
        },
        callbackTimeout: const Duration(seconds: 30),
      );
      final sw = Stopwatch()..start();
      await expectLater(
        client.authorize(),
        throwsA(
          isA<McpOAuthException>()
              .having((e) => e.message, 'message', contains('access_denied')),
        ),
        reason: '用户拒绝授权必须立即失败，不挂满回调超时（修复前假死 5min）',
      );
      sw.stop();
      expect(sw.elapsed.inSeconds, lessThan(20),
          reason: 'error 回调必须立即收敛，不得烧满 callbackTimeout');
    });
  });

  group('G4 copyWith/fork 统计字段保留（误报锁定）', () {
    // 误报说明：任务清单描述 copyWith 的 promptTokens/completionTokens/
    // contextUsed/contextLimit "直接绑定构造参数漏 ?? this"——实际
    // ChatMessage.copyWith 签名中不存在这四个参数，`promptTokens:
    // promptTokens` 词法解析到实例字段 getter，任何 copyWith 都保留统计。
    // 本组测试锁定该现状语义，防后续重构误引入真回归。
    ChatMessage msgWithStats() => ChatMessage(
          id: 'm1',
          role: 'assistant',
          text: 'done',
          promptTokens: 1200,
          completionTokens: 300,
          contextUsed: 5000,
          contextLimit: 128000,
          files: const ['lib/a.dart'],
        );

    test('copyWith(files:) 统计与既有字段全保留', () {
      final m = msgWithStats();
      final c = m.copyWith(files: const ['lib/b.dart']);
      expect(c.promptTokens, 1200);
      expect(c.completionTokens, 300);
      expect(c.contextUsed, 5000);
      expect(c.contextLimit, 128000);
      expect(c.files, ['lib/b.dart']);
      expect(c.text, 'done');
      // 统计字段不可经 copyWith 清空（现状即如此：无对应参数）。
      final c2 = m.copyWith(userEditedFiles: const ['x.dart']);
      expect(c2.promptTokens, 1200);
      expect(c2.contextUsed, 5000);
    });

    test('fork 会话后消息统计非空', () async {
      final dir = await Directory.systemTemp.createTemp('g4-fork-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      final chats = ChatStore();
      addTearDown(chats.dispose);
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      await chats.addMessageTo(
        sessionId: sid,
        msg: ChatMessage(
          id: 'm0',
          role: 'user',
          text: 'hi',
        ),
      );
      await chats.addMessageTo(sessionId: sid, msg: msgWithStats());
      // 切点到带统计的消息（含其前全部消息）。
      final forkId = await chats.forkSession(sid, 'm1');
      expect(forkId, isNotNull);
      final fork = chats.sessions.firstWhere((s) => s.id == forkId);
      final m = fork.messages.firstWhere((x) => x.id == 'm1');
      expect(m.promptTokens, 1200, reason: 'fork 后统计字段必须保留');
      expect(m.completionTokens, 300);
      expect(m.contextUsed, 5000);
      expect(m.contextLimit, 128000);
    });
  });

  group('G5 截断 clipRunes 防孤代理', () {
    test('skill name 超 64：宽松截断按 rune 不产生孤代理', () {
      // 63 ASCII + 2 emoji = 65 rune / 67 UTF-16：旧 substring(0,64)
      // 切进第二个 emoji 的代理对。
      final raw = '---\nname: ${'a' * 63}😀😀\ndescription: d\n---\nb';
      final parsed = SkillMdParser.parse(raw);
      expect(parsed.name.runes.length, 64);
      expect(hasLoneSurrogate(parsed.name), isFalse,
          reason: '截断不得产生 lone surrogate');
      expect(parsed.warning, contains('64'));
    });

    test('skill description 超 1024：宽松截断按 rune 不产生孤代理', () {
      final raw =
          '---\nname: d\ndescription: ${'x' * 1020}😀😀😀😀😀\n---\nb';
      final parsed = SkillMdParser.parse(raw);
      expect(parsed.description.runes.length, 1024);
      expect(hasLoneSurrogate(parsed.description), isFalse,
          reason: '截断不得产生 lone surrogate');
      expect(parsed.warning, contains('1024'));
    });

    test('skill compatibility 超 500：宽松截断按 rune 不产生孤代理', () {
      final raw =
          '---\nname: c\ndescription: d\ncompatibility: ${'y' * 499}😀😀\n---\nb';
      final parsed = SkillMdParser.parse(raw);
      expect(parsed.compatibility!.runes.length, 500);
      expect(hasLoneSurrogate(parsed.compatibility!), isFalse,
          reason: '截断不得产生 lone surrogate');
      expect(parsed.warning, contains('compatibility'));
    });

    test('agent 模板角色提示超 8000：预算截断按 rune 不产生孤代理', () async {
      final workspace = await Directory.systemTemp.createTemp('g5-tpl-');
      addTearDown(() async {
        try {
          await workspace.delete(recursive: true);
        } catch (_) {}
      });
      final dir = Directory(p.join(workspace.path, '.my_ide', 'agents'));
      await dir.create(recursive: true);
      // 7995 ASCII + 10 emoji = 8005 rune / 8015 UTF-16：旧 substring(0,
      // 8000) 切进第 3 个 emoji 的代理对。
      final body = 'a' * 7995 + '😀' * 10;
      await File(p.join(dir.path, 'big.md')).writeAsString(
        '---\nname: big\ndescription: d\n---\n$body',
      );
      final mgr = AgentTemplateManager();
      final list = await mgr.discover(workspace.path);
      expect(list, hasLength(1));
      final appendix = list.first.promptAppendix;
      // 附加段 = 截断正文 + 提示后缀，按 '\n' 取正文段核对预算。
      final clipped = appendix.split('\n').first;
      expect(clipped.runes.length, 8000);
      expect(hasLoneSurrogate(appendix), isFalse,
          reason: '角色提示截断不得产生 lone surrogate');
      expect(appendix, contains('已按预算截断'));
    });
  });

  group('G6 SSE 回退流式消费', () {
    test('POST 404 且 GET 通道存活：命中 data 即收敛，流不结束也返回', () async {
      mcpSseFallbackBudgetForTest = const Duration(seconds: 3);
      var getCalls = 0;
      Object? echoId;
      McpSession.httpClientForTest = MockClient.streaming((request, body) async {
        if (request.method == 'GET') {
          getCalls++;
          if (getCalls == 1) {
            // 常驻通知通道（connect 期）：405 让其按 D2-补1 永久停开，
            // 不与 G6 回退 GET 混淆。
            return http.StreamedResponse(
              const Stream<List<int>>.empty(),
              405,
            );
          }
          // G6 回退 GET：发一条命中请求 id 的 data 事件后挂住不结束——
          // 旧 client.get 实现必须等流结束，只能烧满超时回错。
          final ctrl = StreamController<List<int>>();
          ctrl.add(utf8.encode(
            'data: ${jsonEncode({
                  'jsonrpc': '2.0',
                  'id': echoId,
                  'result': {
                    'content': [
                      {'type': 'text', 'text': 'pong-via-sse'},
                    ],
                  },
                })}\n\n',
          ));
          // 不 close：模拟真 SSE 广播流常开。
          return http.StreamedResponse(
            ctrl.stream,
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        }
        // POST：initialize/tools-list 正常回；tools/call 回 404 触发回退。
        final text = await body.bytesToString();
        final payload = jsonDecode(text) as Map<String, dynamic>;
        final method = '${payload['method']}';
        final id = payload['id'];
        if (method == 'initialize') {
          return _streamedJson({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'protocolVersion': '2024-11-05',
              'capabilities': <String, dynamic>{},
              'serverInfo': {'name': 'fake', 'version': '0.0.1'},
            },
          });
        }
        if (method == 'tools/list') {
          return _streamedJson({
            'jsonrpc': '2.0',
            'id': id,
            'result': {'tools': []},
          });
        }
        // tools/call：捕获请求 id 供回退 SSE 匹配，回 404。
        echoId = id;
        return _streamedText('not found', status: 404);
      });
      final session = McpSession(
        McpServerConfig(
          id: 'g6-srv',
          name: 'g6-srv',
          transport: McpTransportType.http,
          url: 'http://127.0.0.1:9917/mcp',
        ),
      );
      addTearDown(session.disconnect);
      await session.connect().timeout(const Duration(seconds: 10));
      final sw = Stopwatch()..start();
      final result = await session.callTool('echo', {}).timeout(
            const Duration(seconds: 10),
          );
      sw.stop();
      expect(result.ok, isTrue,
          reason: 'POST 404 后回退 SSE 命中 id 的 data 必须作为结果返回');
      expect(result.output, contains('pong-via-sse'));
      expect(sw.elapsed.inSeconds, lessThan(8),
          reason: '回退必须命中即收敛（修复前 client.get 等流结束固定烧满超时）');
      expect(getCalls, greaterThanOrEqualTo(2),
          reason: '回退 GET 必须真实发起（connect 期通知通道 1 次 + 回退）');
    });

    test('流到期未命中：按预算放弃返回 null，外层落错误路径', () async {
      mcpSseFallbackBudgetForTest = const Duration(milliseconds: 300);
      var getCalls = 0;
      McpSession.httpClientForTest = MockClient.streaming((request, body) async {
        if (request.method == 'GET') {
          getCalls++;
          if (getCalls == 1) {
            return http.StreamedResponse(
              const Stream<List<int>>.empty(),
              405,
            );
          }
          // 回退 GET：流常开但永远不发匹配 id 的 data（广播流无匹配响应）。
          final ctrl = StreamController<List<int>>();
          ctrl.add(utf8.encode(
            ': keepalive\n\n',
          ));
          return http.StreamedResponse(
            ctrl.stream,
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        }
        final text = await body.bytesToString();
        final payload = jsonDecode(text) as Map<String, dynamic>;
        final method = '${payload['method']}';
        final id = payload['id'];
        if (method == 'initialize') {
          return _streamedJson({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'protocolVersion': '2024-11-05',
              'capabilities': <String, dynamic>{},
              'serverInfo': {'name': 'fake', 'version': '0.0.1'},
            },
          }, headers: const {
            'mcp-session-id': 'sess-g6b',
          });
        }
        if (method == 'tools/list') {
          return _streamedJson({
            'jsonrpc': '2.0',
            'id': id,
            'result': {'tools': []},
          });
        }
        return _streamedText('not found', status: 404);
      });
      final session = McpSession(
        McpServerConfig(
          id: 'g6b-srv',
          name: 'g6b-srv',
          transport: McpTransportType.http,
          url: 'http://127.0.0.1:9918/mcp',
        ),
      );
      addTearDown(session.disconnect);
      await session.connect().timeout(const Duration(seconds: 10));
      final sw = Stopwatch()..start();
      final result = await session.callTool('echo', {}).timeout(
            const Duration(seconds: 15),
          );
      sw.stop();
      // 预算到期未命中 → 回退放弃 → 404 落统一错误路径（ok=false），
      // 总耗时约等于注入的 300ms 预算 + 重试/自愈开销，不得烧满原 10s。
      expect(result.ok, isFalse);
      expect(sw.elapsed.inSeconds, lessThan(9),
          reason: '未命中时必须按注入预算收敛（原实现固定烧满 10s）');
    });
  });
}
