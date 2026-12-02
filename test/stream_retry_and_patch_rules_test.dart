// F 区（开源对比采纳项）回归：三态恢复互不污染 / 流已产出不重试 /
// glob 触发规则注入 / repo map 预算截断 / apply_patch 统一 diff 兼容 /
// GIT_DIR 隔离。任务清单 F1-F10 的校验口径按项落此文件。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/rules_hooks.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/workspace/semantic_index.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// F5：计数型 mock http client——记录 send 次数，按剧本回响应。
class _ScriptedClient extends http.BaseClient {
  _ScriptedClient(this.script);
  final List<http.StreamedResponse Function()> script;
  int sendCount = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final i = sendCount++;
    if (i >= script.length) {
      throw StateError('意外的第 ${i + 1} 次发送（重试未按剧本收敛）');
    }
    return script[i]();
  }
}

http.StreamedResponse _resp(
  int status,
  Stream<List<int>> body, {
  Map<String, String> headers = const {},
}) {
  return http.StreamedResponse(
    body,
    status,
    headers: {'content-type': 'text/event-stream', ...headers},
  );
}

/// SSE：增量内容 + [DONE]。
Stream<List<int>> _sseBody(String text) async* {
  yield utf8.encode(
    'data: ${jsonEncode({
      'id': 'chatcmpl-1',
      'choices': [
        {
          'delta': {'content': text},
        },
      ],
    })}\n\n',
  );
  yield utf8.encode('data: [DONE]\n\n');
}

/// SSE：先给一条增量，再抛流错误（模拟网关切断）。
Stream<List<int>> _sseThenDrop(String text) async* {
  yield utf8.encode(
    'data: ${jsonEncode({
      'id': 'chatcmpl-2',
      'choices': [
        {
          'delta': {'content': text},
        },
      ],
    })}\n\n',
  );
  throw const HttpException('mid-stream connection reset');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('F5 流已产出不重试', () {
    AiProviderConfig provider() => AiProviderConfig(
      id: 'f5-provider',
      name: 'F5',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );
    final model = AiModelOption(id: 'f5-model');
    const messages = <Map<String, dynamic>>[
      {'role': 'user', 'content': 'hi'},
    ];

    test('已产出增量后流中断：不重发（send 计数保持 1）', () async {
      final client = _ScriptedClient([
        () => _resp(200, _sseThenDrop('hello')),
      ]);
      final agent = AgentClient(httpClient: client, maxRetries: 3);
      final events = <AgentStreamEvent>[];
      Object? caught;
      try {
        await for (final e in agent.streamChatWithTools(
          provider: provider(),
          model: model,
          messages: messages,
        )) {
          events.add(e);
        }
      } catch (e) {
        caught = e;
      }
      expect(caught, isNotNull, reason: '流中断必须上抛而不是假装完成');
      expect(events.map((e) => e.content), contains('hello'));
      expect(
        client.sendCount,
        1,
        reason: '已收到增量后不得重发——重发会让用户看到重复输出',
      );
    });

    test('未产出任何增量时失败：按 maxRetries 重发', () async {
      final client = _ScriptedClient([
        () => _resp(500, Stream.value(utf8.encode('boom'))),
        () => _resp(200, _sseBody('ok')),
      ]);
      final agent = AgentClient(httpClient: client, maxRetries: 1);
      final events = <AgentStreamEvent>[];
      await for (final e in agent.streamChatWithTools(
        provider: provider(),
        model: model,
        messages: messages,
      )) {
        events.add(e);
      }
      expect(client.sendCount, 2, reason: '5xx 且零增量才重试');
      expect(events.map((e) => e.content), contains('ok'));
    });

    test('A2 连接阶段错误纳入退避重试（send 抛错后按契约重发）', () async {
      // 复现：send 阶段（DNS 失败/连接拒绝/TLS 握手/连接超时）此前 catch 后
      // rethrow 穿出整个重试循环，与注释声明的"网络错重试+指数退避"契约
      // 不符——网络抖动时连接类失败只能靠 turn 层 ≤3 次兜底。现 send 失败
      // 记 lastError 并按 maxRetries+退避重试（中止语义保留）。
      final client = _ScriptedClient([
        () => throw const SocketException('A2 连接拒绝（模拟）'),
        () => _resp(200, _sseBody('ok-after-retry')),
      ]);
      final agent = AgentClient(httpClient: client, maxRetries: 2);
      final events = <AgentStreamEvent>[];
      await for (final e in agent.streamChatWithTools(
        provider: provider(),
        model: model,
        messages: messages,
      )) {
        events.add(e);
      }
      expect(client.sendCount, 2,
          reason: '连接阶段失败必须重试而非直接穿出');
      expect(events.map((e) => e.content), contains('ok-after-retry'));
    });
  });

  group('F6 路径触发规则（glob）', () {
    test('命中 glob 才注入、未命中不注入、无上下文全量', () async {
      final root = Directory.systemTemp.createTempSync('f6-').path;
      Directory(p.join(root, '.my_ide', 'rules')).createSync(
        recursive: true,
      );
      File(
        p.join(root, '.my_ide', 'rules', 'api.md'),
      ).writeAsStringSync(
        '---\n'
        'description: API 规范\n'
        'globs: ["src/api/**"]\n'
        '---\n'
        'API 规则正文\n',
      );
      File(
        p.join(root, '.my_ide', 'rules', 'docs.md'),
      ).writeAsStringSync('文档规则正文\n'); // 无 globs：常驻
      final hit = await loadRules(
        root,
        changedFiles: ['src/api/user.dart'],
      );
      expect(hit, contains('API 规则正文'));
      expect(hit, contains('文档规则正文'));
      final miss = await loadRules(root, changedFiles: ['src/ui/main.dart']);
      expect(miss, isNot(contains('API 规则正文')));
      expect(miss, contains('文档规则正文'));
      // 无改动文件上下文：全量挂载（兼容无 diff 场景）。
      final all = await loadRules(root);
      expect(all, contains('API 规则正文'));
    });
  });

  group('F8 apply_patch 统一 diff 兼容', () {
    test('---/+++ 头 + @@ hunk 的 diff 字段正常应用', () async {
      final root = Directory.systemTemp.createTempSync('f8-').path;
      final tools = AgentTools(rootPath: root);
      File(p.join(root, 'a.txt')).writeAsStringSync('x\ny\nz\n');
      final r = await tools.execute('apply_patch', {
        'patches': [
          {
            'path': 'a.txt',
            'diff':
                '--- a/a.txt\n'
                '+++ b/a.txt\n'
                '@@ -1,3 +1,3 @@\n'
                ' x\n'
                '-y\n'
                '+Y\n'
                ' z\n',
          },
        ],
      });
      expect(r.ok, isTrue);
      expect(await File(p.join(root, 'a.txt')).readAsString(), 'x\nY\nz\n');
      // 第二种格式（现格式 oldText/newText）不受影响。
      final r2 = await tools.execute('apply_patch', {
        'patches': [
          {
            'path': 'a.txt',
            'oldText': 'Y',
            'newText': 'YY',
          },
        ],
      });
      expect(r2.ok, isTrue);
      expect(await File(p.join(root, 'a.txt')).readAsString(), 'x\nYY\nz\n');
    });

    test('纯 + diff 判 create、path 可省略取 diff 头', () async {
      final root = Directory.systemTemp.createTempSync('f8b-').path;
      final tools = AgentTools(rootPath: root);
      final r = await tools.execute('apply_patch', {
        'patches': [
          {
            'diff':
                '--- /dev/null\n'
                '+++ b/new.txt\n'
                '@@ -0,0 +1,1 @@\n'
                '+brand new\n',
          },
        ],
      });
      expect(r.ok, isTrue);
      expect(
        await File(p.join(root, 'new.txt')).readAsString(),
        contains('brand new'),
      );
    });
  });

  group('F9 repo map token 预算', () {
    test('maxChars 预算截断且每行完整、注明截断量', () async {
      final root = Directory.systemTemp.createTempSync('f9-').path;
      // 30 个文件，每个一行长内容，默认预算必爆、小预算必截。
      for (var i = 0; i < 30; i++) {
        File(p.join(root, 'file_$i.dart'))
            .writeAsStringSync('class C$i { void m$i() {} }\n');
      }
      final small = await buildRepoMap(root, maxChars: 400);
      expect(small.tree.length + small.symbols.length, lessThan(600));
      expect(
        small.tree.contains('已按') || small.symbols.contains('已按'),
        isTrue,
        reason: '截断必须注明，不得静默丢内容',
      );
      // 不半行切：保留的行都是完整行（树行以文件名结尾，无截半个后缀）。
      for (final line in small.tree.split('\n')) {
        expect(line.isNotEmpty, isTrue);
      }
      // 大预算不截断：全部文件进树。
      final big = await buildRepoMap(root);
      expect(big.tree, contains('file_29.dart'));
      expect(big.tree, isNot(contains('已按')));
    });
  });

  group('F3 三态恢复互不污染', () {
    test('仅恢复文件不动对话 / 仅截断对话不动文件', () async {
      final root = Directory.systemTemp.createTempSync('f3-').path;
      final file = File(p.join(root, 'f.txt'));
      file.writeAsStringSync('v1');
      final store = CheckpointStore();
      await store.bindProject(root);
      await store.checkpoint(message: 'chore: base', kind: 'manual');
      final baseId = store.checkpoints.last.id;

      // 演化：文件改 + 对话加消息。
      file.writeAsStringSync('v2');
      final chats = ChatStore();
      await chats.loadForProject(root);
      await chats.newChat();
      final sessionId = chats.active!.id;
      expect(sessionId.isNotEmpty, isTrue);
      final msg = ChatMessage(id: 'f3-m1', role: 'user', text: 'u1');
      final msg2 = ChatMessage(id: 'f3-m2', role: 'assistant', text: 'a1');
      await chats.addMessageTo(sessionId: sessionId, msg: msg);
      await chats.addMessageTo(sessionId: sessionId, msg: msg2);

      // 态一：仅恢复文件（v2/v3 是未记录改动，force 强制回退）。
      await store.restoreWorkspaceTo(baseId, force: true);
      expect(await file.readAsString(), 'v1');
      expect(chats.active!.messages.map((m) => m.text), ['u1', 'a1'],
          reason: '仅恢复文件不得动对话');

      // 态二：仅截断对话。
      file.writeAsStringSync('v3');
      final ok = await chats.truncateConversation(
        sessionId: sessionId,
        untilMessageId: msg2.id,
      );
      expect(ok, isTrue);
      expect(chats.active!.messages.map((m) => m.text), ['u1', 'a1']);
      final okCut = await chats.truncateConversation(
        sessionId: sessionId,
        untilMessageId: msg.id,
      );
      expect(okCut, isTrue);
      expect(chats.active!.messages.map((m) => m.text), ['u1'],
          reason: '截断到 u1');
      expect(await file.readAsString(), 'v3',
          reason: '仅截断对话不得动文件');

      // 态三（组合）：先截断后再恢复文件，两者叠加生效。
      await store.restoreWorkspaceTo(baseId, force: true);
      expect(await file.readAsString(), 'v1');
      expect(chats.active!.messages.map((m) => m.text), ['u1']);
    });
  });

  group('F10 GIT_DIR 隔离（源码口径）', () {
    test('runProcessBounded 经 _gitSafeEnvironment 剥离 git 定位变量', () {
      final src = File(
        p.join('lib', 'version', 'checkpoint_store_models.dart'),
      ).readAsStringSync();
      expect(src.contains('environment: _gitSafeEnvironment()'), isTrue);
      expect(src.contains("'GIT_DIR'"), isTrue);
      expect(src.contains("'GIT_WORK_TREE'"), isTrue);
      expect(src.contains("'GIT_INDEX_FILE'"), isTrue);
      expect(src.contains("'GIT_OBJECT_DIRECTORY'"), isTrue);
    });
  });
}
