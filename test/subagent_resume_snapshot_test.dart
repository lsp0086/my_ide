// D2 子 Agent 续跑快照回归：
// 1) 存储口径：按 spawnId 落盘可取回；轨迹裁剪有界（只留 role/content、
//    条数与单条长度封顶）；目录内快照超上限逐出；坏数据/超限读 null。
// 2) 续跑口径：结算即落快照 → 结果被消费后 resume 仍能取回上下文，
//    且同一 spawnId 二次 resume 不再调用模型（不重复烧 token）。
// 3) 运行时口径：lastMessages 随 run 结算暴露完整轨迹。
// 测试不写轮次标签（迭代规则），按能力命名。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/subagent_resume_store.dart';
import 'package:my_ide/ai/subagent_runtime.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
  id: 'test-provider',
  name: 'Test',
  baseUrl: 'http://127.0.0.1:1/v1/chat/completions',
  fullUrl: true,
);

AiModelOption _model() => AiModelOption(id: 'test-model');

/// 区分主流与子 Agent 的假客户端：user 消息含 [subMarker] 即视为子 Agent
/// 请求（回固定结论），否则首轮发 spawn 调用、之后回终答。请求计数供
/// "resume 不再调模型"断言。
class _ResumeClient extends AgentClient {
  _ResumeClient({required this.subMarker});

  final String subMarker;
  int requests = 0;
  bool _spawned = false;

  @override
  Stream<AgentStreamEvent> streamChatWithTools({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String? previousResponseId,
    String sessionId = '',
  }) async* {
    requests++;
    final isSub = messages.any(
      (m) => m['role'] == 'user' && '${m['content'] ?? ''}'.contains(subMarker),
    );
    if (isSub) {
      yield AgentStreamEvent(
        content: '子Agent结论：调研完成',
        done: true,
        terminated: true,
      );
      return;
    }
    if (!_spawned) {
      _spawned = true;
      yield AgentStreamEvent(
        toolCall: AgentToolCall(
          id: 'c-spawn',
          name: 'spawn_subagent',
          arguments: {
            'task': '$subMarker 调研X',
            'files': const <String>[],
            'async': true,
            'spawnId': 'sp-resume',
          },
        ),
      );
      yield AgentStreamEvent(done: true, terminated: true);
      return;
    }
    yield AgentStreamEvent(content: '主流继续', done: true, terminated: true);
  }
}

/// 子 Agent 走真实 AgentClient（Runner 未注入客户端），故用本地回环
/// SSE 端点回一段固定 OpenAI 流式响应。
Future<HttpServer> _sseServer() async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    await utf8.decoder.bind(req).join();
    req.response.headers.contentType = ContentType(
      'text',
      'event-stream',
      charset: 'utf-8',
    );
    // 中文正文按 UTF-8 字节写出（String.write 走 ISO-8859-1 会拒非 ASCII）。
    req.response.add(
      utf8.encode(
        'data: ${jsonEncode({
          'choices': [
            {
              'delta': {'content': '子Agent结论：调研完成'},
            },
          ],
        })}\n\n',
      ),
    );
    req.response.add(utf8.encode('data: [DONE]\n\n'));
    await req.response.close();
  });
  return server;
}

SubagentResumeSnapshot _snap({
  String spawnId = 'sp-1',
  List<Map<String, dynamic>> transcript = const [],
}) => SubagentResumeSnapshot(
  spawnId: spawnId,
  sessionId: 's1',
  task: '调研X',
  mode: 'research',
  files: const ['a.dart'],
  status: 'ok',
  summary: '结论摘要',
  transcript: transcript,
  settledAtMs: 1,
);

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('续跑快照存储', () {
    test('写入后可按 spawnId 读回，任务/模式/轨迹/摘要完整', () async {
      final dir = await Directory.systemTemp.createTemp('resume-store-');
      addTearDown(() async => await dir.delete(recursive: true));
      final store = SubagentResumeStore.forRoot(dir.path);
      addTearDown(() => SubagentResumeStore.debugDropCacheForTest(dir.path));
      await store.write(
        _snap(
          transcript: const [
            {'role': 'system', 'content': 'ctx'},
            {'role': 'user', 'content': '调研X'},
            {'role': 'assistant', 'content': '结论'},
          ],
        ),
      );
      final back = await SubagentResumeStore.read(dir.path, 'sp-1');
      expect(back, isNotNull);
      expect(back!.spawnId, 'sp-1');
      expect(back.task, '调研X');
      expect(back.files, ['a.dart']);
      expect(back.transcript.length, 3);
      expect(back.transcript.last['content'], '结论');
      expect(back.summary, '结论摘要');
      // 快照目录固定在工作区 .my_ide 下（一 spawnId 一文件）。
      expect(
        Directory(
          p.join(dir.path, '.my_ide', 'subagent_resume'),
        ).listSync().length,
        1,
      );
      expect(await SubagentResumeStore.read(dir.path, 'nope'), isNull);
    });

    test('轨迹裁剪：只留 role/content、条数封顶、单条超长截断', () {
      final many = [
        for (var i = 0; i < SubagentResumeStore.maxTranscriptMessages + 10; i++)
          {'role': 'user', 'content': 'm$i'},
      ];
      final clipped = SubagentResumeStore.clipTranscriptForTest(many);
      expect(
        clipped.length,
        SubagentResumeStore.maxTranscriptMessages,
        reason: '超限从头部丢最旧，保留最近轨迹',
      );
      expect(clipped.last['content'], 'm${many.length - 1}');
      // 无 role 的脏条目直接丢弃。
      expect(
        SubagentResumeStore.clipTranscriptForTest(const [
          {'content': 'no role'},
          {'role': '', 'content': 'empty role'},
        ]),
        isEmpty,
      );
      // 单条超长截断（非字符串内容按 JSON 序列化后同样受管）。
      final long = SubagentResumeStore.clipTranscriptForTest([
        {
          'role': 'tool',
          'content': 'x' * (SubagentResumeStore.maxMessageChars + 50),
        },
        {
          'role': 'tool',
          'content': {'a': 1},
        },
      ]);
      expect(
        long.first['content'].length,
        lessThan(maxMessageCharsGuard + 64),
        reason: '截断后长度受 maxMessageChars 约束（另加截断提示后缀）',
      );
      expect(long.first['content'], contains('截断'));
      expect(long[1]['content'], contains('"a":1'));
    });

    test('目录内快照超上限按最旧逐出，总量不越界', () async {
      final dir = await Directory.systemTemp.createTemp('resume-evict-');
      addTearDown(() async => await dir.delete(recursive: true));
      final store = SubagentResumeStore.forRoot(dir.path);
      addTearDown(() => SubagentResumeStore.debugDropCacheForTest(dir.path));
      for (var i = 0; i < SubagentResumeStore.maxSnapshots + 6; i++) {
        await store.write(_snap(spawnId: 'sp-$i'));
      }
      final files = Directory(
        p.join(dir.path, '.my_ide', 'subagent_resume'),
      ).listSync();
      expect(
        files.length,
        lessThanOrEqualTo(SubagentResumeStore.maxSnapshots),
        reason: '超限即逐出最旧，目录总量不得无界增长',
      );
      expect(files.length, greaterThan(SubagentResumeStore.maxSnapshots - 6));
    });

    test('陈旧 tmp 独立 GC、tmp 不占 json 快照配额、新快照可读回', () async {
      final dir = await Directory.systemTemp.createTemp('resume-tmp-gc-');
      addTearDown(() async => await dir.delete(recursive: true));
      final store = SubagentResumeStore.forRoot(dir.path);
      addTearDown(() => SubagentResumeStore.debugDropCacheForTest(dir.path));
      final resumeDir = Directory(
        p.join(dir.path, '.my_ide', 'subagent_resume'),
      );
      await resumeDir.create(recursive: true);

      // 2h 前的旧格式 tmp（rename 失败/崩溃残留）+ 一个新鲜 tmp（在途/近期）。
      final staleTmp = File(p.join(resumeDir.path, 'dead.json.tmp-111'));
      await staleTmp.writeAsString('partial');
      await staleTmp.setLastModified(
        DateTime.now().subtract(const Duration(hours: 2)),
      );
      final freshTmp = File(p.join(resumeDir.path, 'fresh.json.222-nonce.tmp'));
      await freshTmp.writeAsString('partial-fresh');

      // 预置 maxSnapshots 个 json（evict 不解析内容，仅按扩展名+mtime 逐出）。
      for (var i = 0; i < SubagentResumeStore.maxSnapshots; i++) {
        await File(p.join(resumeDir.path, 'j$i.json')).writeAsString('{}');
      }

      // 一次成功写：新增 1 json → 65 个 json，逐出最旧 1 个；陈旧 tmp 被
      // GC，新鲜 tmp 保留；tmp 不计入 64 配额（否则会多删真实 json）。
      await store.write(_snap(spawnId: 'quota'));

      expect(await staleTmp.exists(), isFalse, reason: '超 1h 的 tmp 残留应被独立清理');
      expect(await freshTmp.exists(), isTrue, reason: '新鲜/在途 tmp 不得被误删');
      final jsonFiles = resumeDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .toList();
      expect(jsonFiles.length, SubagentResumeStore.maxSnapshots,
          reason: '64 预置 + 1 新写 - 1 逐出 = 64');
      expect(await SubagentResumeStore.read(dir.path, 'quota'), isNotNull,
          reason: '新快照完整可读回');
    });

    test('同 spawnId 并发双写：tmp 名不撞、无残留、json 完整', () async {
      final dir = await Directory.systemTemp.createTemp('resume-concurrent-');
      addTearDown(() async => await dir.delete(recursive: true));
      final store = SubagentResumeStore.forRoot(dir.path);
      addTearDown(() => SubagentResumeStore.debugDropCacheForTest(dir.path));
      await Future.wait([
        store.write(_snap(spawnId: 'dup')),
        store.write(_snap(spawnId: 'dup')),
      ]);
      final resumeDir = Directory(
        p.join(dir.path, '.my_ide', 'subagent_resume'),
      );
      final residualTmp = resumeDir
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).contains('.tmp'))
          .toList();
      expect(residualTmp, isEmpty, reason: '两次写的 tmp 都应 rename 成功，无残留');
      expect(await SubagentResumeStore.read(dir.path, 'dup'), isNotNull);
    });

    test('坏数据与超限文件读取返回 null（不抛）', () async {
      final dir = await Directory.systemTemp.createTemp('resume-bad-');
      addTearDown(() async => await dir.delete(recursive: true));
      final d = Directory(p.join(dir.path, '.my_ide', 'subagent_resume'));
      await d.create(recursive: true);
      // spawnId 的落盘名是 sha1(spawnId)，与读取侧同口径算出。
      String fileName(String id) => '${_sha1FileName(id)}.json';

      await File(
        p.join(d.path, fileName('bad-json')),
      ).writeAsString('{not json');
      await File(
        p.join(d.path, fileName('no-spawn')),
      ).writeAsString('{"sessionId":"s"}');
      await File(
        p.join(d.path, fileName('big')),
      ).writeAsString('{"spawnId":"big","transcript":[]}');
      expect(await SubagentResumeStore.read(dir.path, 'bad-json'), isNull);
      expect(
        await SubagentResumeStore.read(dir.path, 'no-spawn'),
        isNull,
        reason: '缺 spawnId 的快照视为坏数据',
      );
      expect(
        await SubagentResumeStore.read(dir.path, 'big'),
        isNotNull,
        reason: '未超限的正常快照照常读回',
      );
      // 超过 maxFileBytes 的文件直接放弃（有界读，不全量进内存）。
      final big = File(p.join(d.path, fileName('huge')));
      await big.writeAsString(
        '{"spawnId":"huge","transcript":"${'y' * (SubagentResumeStore.maxFileBytes + 10)}"}',
      );
      expect(await SubagentResumeStore.read(dir.path, 'huge'), isNull);
    });

    test('渲染含 spawnId/状态/任务与消息轨迹', () {
      final text = SubagentResumeStore.render(
        _snap(
          transcript: const [
            {'role': 'user', 'content': '调研X'},
            {'role': 'assistant', 'content': '结论'},
          ],
        ),
      );
      expect(text, contains('sp-1'));
      expect(text, contains('调研X'));
      expect(text, contains('[assistant] 结论'));
      expect(text, contains('结论摘要'));
    });
  });

  group('子 Agent 续跑取回', () {
    test('结算即落快照：运行时轨迹随 run 暴露', () async {
      final dir = await Directory.systemTemp.createTemp('resume-runtime-');
      addTearDown(() async => await dir.delete(recursive: true));
      final runtime = SubagentRuntime(client: _ResumeClient(subMarker: 'RM1'));
      await runtime.run(
        task: 'RM1 调研X',
        files: const [],
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      final trail = runtime.lastMessages;
      expect(trail, isNotEmpty);
      expect(trail.first['role'], 'system');
      expect(
        trail.any((m) => m['role'] == 'assistant'),
        isTrue,
        reason: '结算后轨迹须含模型回复',
      );
    });

    test('结果被消费后 resume 取回上下文，二次 resume 不再调模型', () async {
      final dir = await Directory.systemTemp.createTemp('resume-poll-');
      addTearDown(() async => await dir.delete(recursive: true));
      final server = await _sseServer();
      addTearDown(() async => await server.close(force: true));
      final client = _ResumeClient(subMarker: 'RM2');
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
      );
      runner.retryRounds = 0;
      addTearDown(() async {
        try {
          runner.requestCancel();
        } catch (_) {}
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      await runner.run(
        sessionId: sid,
        userText: '派生一个子任务',
        provider: AiProviderConfig(
          id: 'test-provider',
          name: 'Test',
          baseUrl: 'http://127.0.0.1:${server.port}/v1/chat/completions',
          fullUrl: true,
        ),
        model: _model(),
        rootPath: dir.path,
      );
      // 结算落快照是异步的（unawaited），等它落盘。
      var snapReady = false;
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(deadline)) {
        if (await _snapshotReady(dir.path, 'sp-resume')) {
          snapReady = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(snapReady, isTrue, reason: '结算即落续跑快照');

      // 先按常规 poll 消费池内结果（tombstone 落位）。
      final first = await runner.pickAsyncSubagentForTest(
        'sp-resume',
        dir.path,
        sessionId: sid,
      );
      expect(first, isNotNull);
      expect(first!.ok, isTrue);

      // 池已空 → resume 走读盘分支：取回上下文，且不新增模型请求。
      final before = client.requests;
      final a = await runner.pickAsyncSubagentForTest(
        'sp-resume',
        dir.path,
        sessionId: sid,
        resume: true,
      );
      final b = await runner.pickAsyncSubagentForTest(
        'sp-resume',
        dir.path,
        sessionId: sid,
        resume: true,
      );
      expect(a, isNotNull, reason: '已消费后仍能按 spawnId 取回上下文');
      expect(a!.ok, isTrue);
      expect(a.output, contains('sp-resume'));
      expect(a.output, contains('子Agent结论'));
      expect(b!.output, a.output, reason: '同一 spawnId 反复 resume 结果一致');
      expect(
        client.requests,
        before,
        reason: 'resume 只读盘，不得触发新的模型调用（不重复烧 token）',
      );
      expect(a.untrusted, isTrue, reason: '子 Agent 产出标不可信');
    });
  });
}

/// 单条内容上限的测试侧别名（避免断言里重复长名）。
const int maxMessageCharsGuard = SubagentResumeStore.maxMessageChars;

Future<bool> _snapshotReady(String root, String spawnId) async {
  final snap = await SubagentResumeStore.read(root, spawnId);
  return snap != null && snap.transcript.isNotEmpty;
}

/// 与 SubagentResumeStore 同口径的落盘文件名（sha1(spawnId) 十六进制）。
String _sha1FileName(String input) =>
    sha1.convert(utf8.encode(input)).toString();
