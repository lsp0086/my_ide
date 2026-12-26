// AI 核心域回归（命名按行为描述，不带轮次编号）：
// 1) spawn_subagent role 经并行扇出透传命中角色模板（A1-1）——此前扇出
//    白名单重建丢 role，角色模板分支仅在 registry 直达路径可达；
// 2) '被拒绝跳过' stopReason 粘滞复位（A1-2）——中途拒绝后后续步骤成功
//    （工具成功/终答收束）轮末恢复'完成'，排队追问恢复消费、Plan 工件
//    恢复落盘；'最后一步被拒'保持原有'被拒绝跳过'终态语义；
// 3) steer 注入 >4 张图片的余量回填桶轮末泄漏清理（A1-3）——轮末 drain
//    返 null（无排队消息可绑）时清空会话图片余量桶，base64 不再滞留。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model({bool vision = false}) =>
    AiModelOption(id: 'test-model', supportsVision: vision);

/// 按调用序回放脚本的假客户端：记录每次请求收到的 messages 供断言。
/// done 事件自动补 terminated（与真实协议形态一致，防"切断自愈"多发续写）。
/// [gatedRequestIndex]/[doneGate]：第 N 个请求的 done 事件前挂起，模拟
/// 慢模型在途，供测试在途期排队消息/审批。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script) : super();

  final List<List<AgentStreamEvent>> script;
  final List<List<Map<String, dynamic>>> requests = [];
  int? gatedRequestIndex;
  Completer<void>? doneGate;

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
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    final idx = requests.length - 1;
    if (idx >= script.length) return;
    for (final event in script[idx]) {
      if (gatedRequestIndex == idx && event.done && doneGate != null) {
        await doneGate!.future;
      }
      yield event.done && !event.terminated
          ? AgentStreamEvent(
              content: event.content,
              reasoning: event.reasoning,
              toolCall: event.toolCall,
              done: event.done,
              terminated: true,
              promptTokens: event.promptTokens,
              completionTokens: event.completionTokens,
              responseId: event.responseId,
              finishReason: event.finishReason,
            )
          : event;
    }
  }
}

/// 本地回环 SSE 端点：子 Agent 的默认 client 直连此 provider.baseUrl，
/// 捕获每个请求体（断言子任务文本）后回一次 content 即完成。
Future<HttpServer> _startSseCapture(List<String> bodies) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    final body = await utf8.decoder.bind(req).join();
    bodies.add(body);
    req.response.headers.contentType = ContentType('text', 'event-stream');
    req.response.statusCode = 200;
    req.response.add(utf8.encode(
      'data: {"choices":[{"delta":{"content":"SUB-RESEARCH-DONE"}}],'
      '"usage":{"prompt_tokens":10,"completion_tokens":4}}\n\n'
      'data: [DONE]\n\n',
    ));
    await req.response.close();
  });
  return server;
}

/// 子 Agent 请求体：取含任务特征词的那条。
String _subBodyWith(List<String> bodies, String marker) => bodies.firstWhere(
      (b) => b.contains(marker),
      orElse: () => '',
    );

Future<Directory> _tempDir(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

void main() {
  setUpAll(() async {
    // run() 轮首 SkillManager.ensureLoaded 会读 SettingsStore，未初始化即崩。
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('spawn_subagent role 并行扇出透传', () {
    test('扇出链路传 role 命中角色模板：子Agent任务含模板正文前导', () async {
      final bodies = <String>[];
      final server = await _startSseCapture(bodies);
      final dir = await _tempDir('role-fanout-');
      // 工作区角色模板：命中后 promptAppendix 拼进子Agent任务前导。
      final agentsDir = Directory('${dir.path}/.my_ide/agents');
      await agentsDir.create(recursive: true);
      await File('${agentsDir.path}/explore.md').writeAsString('''
---
name: explore
description: 只读探索
---

ROLE-APPENDIX-MARKER-K4Q 你是只读探索员，只读不写。
''');
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 's1',
              name: 'spawn_subagent',
              arguments: {
                'task': '子任务 ROLE-FANOUT-TASK-MARKER-9M2',
                'files': const <String>[],
                'role': 'explore',
              },
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [
          AgentStreamEvent(content: '已收到子Agent结论'),
          AgentStreamEvent(done: true),
        ],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        await server.close(force: true);
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      await runner.run(
        sessionId: sid,
        userText: '用 explore 角色派生子Agent调研',
        provider: AiProviderConfig(
          id: 'loopback',
          name: 'Loop',
          baseUrl: 'http://127.0.0.1:${server.port}/v1/chat/completions',
          fullUrl: true,
        ),
        model: _model(),
        rootPath: dir.path,
      );
      // 缺陷形态：spawn_subagent 归类只读恒走 _executeReadOnlyBatch 并行
      // 扇出，FanoutTask/args 白名单重建丢 role → 角色模板分支不可达，
      // 子Agent请求不含模板正文。修复后与 registry 直达同口径透传。
      final subBody = _subBodyWith(bodies, 'ROLE-FANOUT-TASK-MARKER-9M2');
      expect(subBody, isNotEmpty, reason: '子Agent请求应到达回环端点');
      expect(subBody, contains('ROLE-FANOUT-TASK-MARKER-9M2'),
          reason: '原任务仍在');
      expect(subBody, contains('ROLE-APPENDIX-MARKER-K4Q'),
          reason: 'role 经并行扇出透传命中模板，模板正文拼进子Agent上下文');
      final atAppendix = subBody.indexOf('ROLE-APPENDIX-MARKER-K4Q');
      final atTask = subBody.indexOf('ROLE-FANOUT-TASK-MARKER-9M2');
      expect(atAppendix, lessThan(atTask),
          reason: '模板正文为任务前导（promptAppendix 拼在 task 之前）');
    });
  });

  group('被拒绝跳过 stopReason 复位', () {
    test('中间步写被拒+后续步只读成功：轮末 stopReason 为完成', () async {
      final dir = await _tempDir('reject-recover-');
      File('${dir.path}/note.txt').writeAsStringSync('hello\n');
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'w1',
              name: 'write_file',
              arguments: {'path': 'out.txt', 'content': '被拒内容'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'r1',
              name: 'read_file',
              arguments: {'path': 'note.txt'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [
          AgentStreamEvent(content: '已跳过写入并完成读取'),
          AgentStreamEvent(done: true),
        ],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final gate = ApprovalGate();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
        approvals: gate,
      );
      // 写工具走 ask：制造"用户拒绝"窗口。
      runner.approveCreateInside = ApprovalAction.ask;
      addTearDown(() async {
        runner.dispose();
        gate.dispose();
        cps.dispose();
        chats.dispose();
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      final fut = runner.run(
        sessionId: sid,
        userText: '写文件然后读 note',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      for (var i = 0; i < 100 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull, reason: '前置：写审批已弹出');
      gate.resolveApproval(false);
      await fut;
      final last = chats.sessionById(sid)!.messages.last;
      expect(last.role, 'assistant');
      expect(last.stopReason, '完成',
          reason: 'A1-2：中途拒绝后后续步骤成功，轮末不得粘滞"被拒绝跳过"'
              '（否则排队追问不消费、Plan 工件不落盘）');
    });

    test('拒绝后无成功工具仅终答收束：轮末 stopReason 复位为完成', () async {
      // 覆盖终答 break 处复位：拒绝后模型不再调工具、直接给出终答，
      // 最后一步为正常无工具收束 → 轮末语义按'完成'。
      final dir = await _tempDir('reject-final-answer-');
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'w1',
              name: 'write_file',
              arguments: {'path': 'out.txt', 'content': '被拒内容'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [
          AgentStreamEvent(content: '好的，已跳过写入'),
          AgentStreamEvent(done: true),
        ],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final gate = ApprovalGate();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
        approvals: gate,
      );
      runner.approveCreateInside = ApprovalAction.ask;
      addTearDown(() async {
        runner.dispose();
        gate.dispose();
        cps.dispose();
        chats.dispose();
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      final fut = runner.run(
        sessionId: sid,
        userText: '写个文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
      );
      for (var i = 0; i < 100 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull, reason: '前置：写审批已弹出');
      gate.resolveApproval(false);
      await fut;
      final last = chats.sessionById(sid)!.messages.last;
      expect(last.stopReason, '完成',
          reason: 'A1-2：拒绝后无工具终答正常收束，轮末复位为完成');
    });

    test('末步被拒即收束：轮末 stopReason 保持被拒绝跳过（语义不变）', () async {
      // maxSteps=1：拒绝发生在最后一步且无后续步骤收尾——保持原有
      // '被拒绝跳过'终态语义，不被复位。
      final dir = await _tempDir('reject-last-step-');
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'w1',
              name: 'write_file',
              arguments: {'path': 'out.txt', 'content': '被拒内容'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [AgentStreamEvent(content: '不应到此'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final gate = ApprovalGate();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
        approvals: gate,
      );
      runner.approveCreateInside = ApprovalAction.ask;
      addTearDown(() async {
        runner.dispose();
        gate.dispose();
        cps.dispose();
        chats.dispose();
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      final fut = runner.run(
        sessionId: sid,
        userText: '写个文件',
        provider: _provider(),
        model: _model(),
        rootPath: dir.path,
        maxSteps: 1,
      );
      for (var i = 0; i < 100 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull, reason: '前置：写审批已弹出');
      gate.resolveApproval(false);
      await fut;
      final last = chats.sessionById(sid)!.messages.last;
      expect(last.stopReason, '被拒绝跳过',
          reason: 'A1-2：最后一步被拒即本轮终态，复位逻辑不得改写该语义');
    });
  });

  group('排队追问多图余量桶轮末清理', () {
    test('5 张排队图片轮末整批续传且余量桶清空（无 4 张硬上限）', () async {
      final dir = await _tempDir('steer-remainder-');
      File('${dir.path}/a.txt').writeAsStringSync('hello\n');
      const dataUrl = 'data:image/png;base64,iVBORw0KGgo=';
      final client = _ScriptedClient([
        [
          AgentStreamEvent(
            toolCall: AgentToolCall(
              id: 'r1',
              name: 'read_file',
              arguments: {'path': 'a.txt'},
            ),
          ),
          AgentStreamEvent(done: true),
        ],
        [
          AgentStreamEvent(content: '已按转向处理'),
          AgentStreamEvent(done: true),
        ],
        // 轮末排队轮：5 张图整批续传处理。
        [AgentStreamEvent(content: '已按排队追问处理'), AgentStreamEvent(done: true)],
      ]);
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;

      // 初始轮挂起在首个请求 done 前；在途期排队带 5 图追问（旧实现按
      // 4 张截断注入、余量回填图片桶；现口径整批留到轮末续传）。
      client.gatedRequestIndex = 0;
      client.doneGate = Completer<void>();
      final fut = runner.run(
        sessionId: sid,
        userText: '初始任务',
        provider: _provider(),
        model: _model(vision: true),
        rootPath: dir.path,
      );
      for (var i = 0; i < 100 && client.requests.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(client.requests, isNotEmpty, reason: '前置：首个模型请求已发出');
      await runner.run(
        sessionId: sid,
        userText: '转向：看这批图',
        provider: _provider(),
        model: _model(vision: true),
        rootPath: dir.path,
        imageDataUrls: const [dataUrl, dataUrl, dataUrl, dataUrl, dataUrl],
      );
      expect(runner.pendingImagesOf(sid), hasLength(5),
          reason: '前置：5 张排队图片已入桶');

      client.doneGate!.complete();
      await fut;

      // 排队口径（本轮实现）：当前回合不注入排队消息，轮末 drain 把 5 张
      // 图片整批随排队轮续传（4 张硬上限已移除），桶随之清空。
      expect(runner.pendingQueueOf(sid), isEmpty,
          reason: '轮末已消费排队文本');
      expect(runner.pendingImagesOf(sid), isEmpty,
          reason: 'A1-3：余量桶必须清空（base64 不滞留）');
      // 前两次请求（当前回合）不带排队图片；第 3 次（排队轮）带全部 5 张。
      for (final req in client.requests.take(2)) {
        final early = req
            .where((m) => m['content'] is List)
            .expand((m) => (m['content'] as List))
            .whereType<Map>()
            .where((p) => '${p['type']}' == 'image_url');
        expect(early, isEmpty, reason: '排队图片不得中途注入当前回合');
      }
      final queuedContents = client.requests[2]
          .where((m) => m['content'] is List)
          .map((m) => m['content'] as List)
          .toList();
      expect(queuedContents, isNotEmpty, reason: '排队轮带图消息为多模态数组');
      final imgParts = queuedContents
          .expand((c) => c)
          .whereType<Map>()
          .where((p) => '${p['type']}' == 'image_url')
          .toList();
      expect(imgParts, hasLength(5),
          reason: '5 张图片整批随排队轮续传（硬上限已移除）');
    });
  });
}
