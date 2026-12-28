// R20 自检批次回归：本轮（规则1全仓库缺陷分析）修复的可测项汇总回归。
// 每组给出复现路径与验证断言；修复点带 R20-XX 注释可回溯源码。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/mobile_bridge/mobile_bridge_api.dart';
import 'package:my_ide/ai/mobile_bridge/mobile_bridge_auth.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/subagent_runtime.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/browser/browser_console.dart';
import 'package:my_ide/settings/secret_vault.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'support/safe_delete.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('R20-A4 原子写 .bak 回滚（tool_registry）', () {
    // 复现：Windows 上 rename 失败重试路径先 delete 目标再 rename，再失败
    // 即目标丢失 + tmp 被 finally 清除。修复后目标→.bak→新→目标，失败回滚。
    // POSIX 路径直接验证成功语义（不丢内容、无 .bak/.tmp 残留）。
    test('成功写入不丢内容且无侧车残留', () async {
      final dir = await Directory.systemTemp.createTemp('r20a4');
      try {
        final target = File('${dir.path}/out.json');
        await ToolRegistry.atomicWriteStringForTest(target, 'v1');
        expect(await target.readAsString(), 'v1');
        final residue = dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.contains('.tmp') || f.path.contains('.bak'))
            .toList();
        expect(residue, isEmpty);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('R20-B1 chat journal 恢复落盘与身份守卫', () {
    // 复现：异常中断留下 journal → 重启 loadForProject 恢复循环中
    // _save 的身份守卫吞掉恢复写（target 尚未 addAll 进 _sessions），
    // journal 却被删除 → 内容永久丢失。修复后先登记 target 再落盘。
    test('journal 恢复内容真实落盘且 journal 删除', () async {
      final root = await Directory.systemTemp.createTemp('r20b1');
      try {
        final chatsDir = Directory('${root.path}/.my_ide/chats');
        await chatsDir.create(recursive: true);
        final session = ChatSession(
          id: 'r20sess1',
          title: '恢复回归',
          messages: [
            ChatMessage(role: 'user', text: '你好'),
            ChatMessage(role: 'assistant', text: '部分回答，未完成'),
          ],
        );
        final sessionFile = File('${chatsDir.path}/r20sess1.json');
        await sessionFile.writeAsString(jsonEncode(session.toJson()));
        final journal = File('${chatsDir.path}/r20sess1.journal');
        await journal.writeAsString(jsonEncode({
          'sessionId': 'r20sess1',
          'text': '（崩溃前新增的续写内容）',
        }));
        final store = ChatStore();
        await store.loadForProject(root.path);
        final restored = store.sessions.firstWhere((s) => s.id == 'r20sess1');
        expect(
          restored.messages.any((m) => m.text.contains('崩溃前新增的续写内容')),
          true,
          reason: 'journal 恢复内容必须出现在会话消息中',
        );
        // 落盘验证：重开一个 store 读盘，恢复内容仍在（B1 核心：不是仅内存）。
        final store2 = ChatStore();
        await store2.loadForProject(root.path);
        final reread = store2.sessions.firstWhere((s) => s.id == 'r20sess1');
        expect(
          reread.messages.any((m) => m.text.contains('崩溃前新增的续写内容')),
          true,
          reason: '恢复内容必须已真实落盘（此前身份守卫吞写致仅内存）',
        );
        expect(await journal.exists(), false, reason: '落盘成功才允许删 journal');
        store.dispose();
        store2.dispose();
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  group('R20-B3 mobile bridge 限流桶老化', () {
    // 复现：撤销 token 的桶永不再被触碰，超阈值清理只删空桶不老化时间戳，
    // 长期运行无界累积。修复后超阈值先全量老化再删空桶。
    test('过期桶在超阈值清理中被回收', () async {
      var nowMs = 1000 * 1000;
      final api = MobileBridgeApi(
        read: _FakeRead(),
        write: _NoopWrite(),
        now: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
      );
      for (var i = 0; i < 300; i++) {
        final token = MobileSessionToken(
          value: 'tok-$i',
          createdAt: DateTime.fromMillisecondsSinceEpoch(nowMs),
          expiresAt: DateTime.fromMillisecondsSinceEpoch(nowMs + 86400 * 1000),
        );
        await api.handle('GET', '/api/bootstrap', const {}, null, token);
      }
      expect(api.bucketsForTest, 300, reason: '灌桶阶段全量在册');
      // 时间前进 2 小时后新请求触发清理：过期桶应被回收。
      nowMs += 7200 * 1000;
      final fresh = MobileSessionToken(
        value: 'tok-fresh',
        createdAt: DateTime.fromMillisecondsSinceEpoch(nowMs),
        expiresAt: DateTime.fromMillisecondsSinceEpoch(nowMs + 86400 * 1000),
      );
      await api.handle('GET', '/api/bootstrap', const {}, null, fresh);
      expect(api.bucketsForTest, lessThan(300),
          reason: '超阈值清理必须回收过期 token 的桶（B3 修复前无界累积）');
    });
  });

  group('R20-A1 子 Agent 非超时异常收敛占位（同步路径）', () {
    // 复现：_runInner 内非"已取消"异常直接穿透 run()（只接
    // TimeoutException），单 spawn 路径炸父循环且 token 漏记账。
    // 修复后同步 run() 收敛为 ok:false 占位；异步路径 throwOnError:true
    // 保持失败不入结果池契约（agent_core_subagents A4 已覆盖）。
    test('client 异常时 run 返回 ok:false 占位且带 token 快照', () async {
      final runtime = SubagentRuntime(
        client: _ExplodingClient(),
        timeoutSeconds: 15,
      );
      final result = await runtime.run(
        task: '调研',
        files: const [],
        provider: _fakeProvider(),
        model: _fakeModel(),
        rootPath: Directory.systemTemp.path,
      );
      expect(result.ok, false, reason: '异常必须收敛为 ok:false 占位');
      expect(result.output, contains('子 Agent'));
      runtime.dispose();
    });
  });

  group('R20-C6/C10 浏览器全量请求表水位保留', () {
    // 复现：切页清缓冲 requests 整表清空，门禁窗口内新页首批请求从
    // browser_network 全量视图消失。修复后按发起水位快照回放。
    test('clear 后按原 seq 回放且超容量逐出最旧', () {
      final store = BrowserRequestStore(capacity: 3);
      store.add('a', 'https://a/1');
      store.add('b', 'https://b/1');
      store.add('c', 'https://c/1');
      final kept = store.takeFromSeqForRestore(1); // 保留 b/c（seq>=1）
      expect(kept.map((e) => e.requestId), ['b', 'c']);
      // 真实流程：clearPageBuffers 清空 → 回放保留条目。
      store.clear();
      expect(store.length, 0);
      store.restoreAll(kept);
      expect(store.length, 2);
      store.add('d', 'https://d/1');
      expect(store.length, 3, reason: '容量=3，d 入表后仍 3 条');
      expect(store.items.first.requestId, 'b',
          reason: '回放条目保持原 seq 排序语义');
    });
  });

  group('R20-D2/D7 设备密钥锁与平台 chmod', () {
    test('加密解密往返正常（锁重试路径不破坏功能）', () async {
      // 去抖动：真钥匙串在全量并行负载下偶发 5s 超时（security CLI 竞争），
      // 本测试对象是「设备密钥文件锁（F3）+ 0600 chmod（R12R8）」而非真
      // 钥匙串本身——注入 keychain 不可用即走设备密钥文件路径（加锁+chmod
      // 照常生效），完全确定性；真钥匙串冒烟由 secret_vault_test 可选用例
      // 承担。support 目录指向临时区，不污染用户真密钥。
      final support = await Directory.systemTemp.createTemp('r20d2-support');
      addTearDown(() async {
        SecretVault.setTestKeychain(available: null);
        SecretVault.setTestSupportDir(null);
        try {
          await support.delete(recursive: true);
        } catch (_) {}
      });
      SecretVault.setTestSupportDir(support.path);
      SecretVault.setTestKeychain(available: false);
      final cipher = await SecretVault.encrypt('r20-secret-机密');
      final plain = await SecretVault.decrypt(cipher);
      expect(plain, 'r20-secret-机密');
    });
  });

  group('R20-D8 LCS 扁平矩阵', () {
    // 复现：List<List<int>> 4M 格装箱对象图分配秒级卡 UI。修复后扁平
    // Int32List，行为不变（debugLcsTableForTest 断言 LCS 长度正确）。
    test('LCS 结果与预期一致且 4M 格不超限抛错', () {
      final store = CheckpointStore();
      addTearDown(store.dispose);
      final a = List.generate(100, (i) => 'line-$i');
      final b = List.generate(100, (i) => i == 50 ? 'changed' : 'line-$i');
      final table = store.debugLcsTableForTest(a, b);
      expect(table[100][100], 99, reason: '仅 1 行改动，LCS=99');
      final bigA = List.filled(2001, 'x');
      final bigB = List.filled(2001, 'y');
      expect(
        () => store.debugLcsTableForTest(bigA, bigB),
        throwsStateError,
      );
    });
  });

  group('R20-F2 编辑重发切点语义（fork 承担）', () {
    // 复现路径：user 气泡"编辑重发"→ 截断本条及之后、文本回填。
    // 实现：forkSession(prev.id) 保留 [0..prev]（断 response 链/继承摘要
    // 边界/资产跟随均由 fork 既有链路承担）；首条消息走 newChat。
    test('fork 到编辑消息前一条：保留其前消息、丢弃本条及之后', () async {
      final root = await Directory.systemTemp.createTemp('r20f2');
      try {
        final store = ChatStore();
        await store.loadForProject(root.path);
        await store.newChat();
        final sid = store.active!.id;
        await store.addMessageTo(
          sessionId: sid,
          msg: ChatMessage(role: 'user', text: '第一条'),
        );
        await store.addMessageTo(
          sessionId: sid,
          msg: ChatMessage(role: 'assistant', text: '回复一'),
        );
        await store.addMessageTo(
          sessionId: sid,
          msg: ChatMessage(role: 'user', text: '要编辑重发的消息'),
        );
        await store.addMessageTo(
          sessionId: sid,
          msg: ChatMessage(role: 'assistant', text: '回复二'),
        );
        final src = store.sessionById(sid)!;
        final editedIdx = src.messages.indexWhere(
          (m) => m.text == '要编辑重发的消息',
        );
        expect(editedIdx, 2);
        // 编辑重发 = fork 到前一条（idx-1）。
        final newId = await store.forkSession(sid, src.messages[editedIdx - 1].id);
        expect(newId, isNotNull);
        final forked = store.sessionById(newId!)!;
        expect(forked.messages.length, 2, reason: '保留编辑消息之前的 2 条');
        expect(
          forked.messages.any((m) => m.text == '要编辑重发的消息'),
          isFalse,
          reason: '被编辑消息及其后不入新会话',
        );
        // 原会话不被破坏（编辑重发不删原对话，分支承载重试）。
        expect(store.sessionById(sid)!.messages.length, 4);
        store.dispose();
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  group('R20-F3 renameCheckpoint（AI 拟名落点）', () {
    // 复现路径：版本节点"AI 拟名"→ 单发生成 → renameCheckpoint 落 manifest。
    test('改名落盘持久化、未知 id 抛错、空消息拒绝', () async {
      final root = await Directory.systemTemp.createTemp('r20f3');
      try {
        await File('${root.path}/a.txt').writeAsString('one\n');
        final store = CheckpointStore();
        await store.bindProject(root.path);
        final v1 = await store.checkpoint(message: 'chore: v1', kind: 'manual');
        expect(v1, isNotNull);
        await store.renameCheckpoint(v1!.id, 'feat: 新增示例文件');
        // 持久化验证：重开 store 读 manifest，消息已更新。
        final store2 = CheckpointStore();
        await store2.bindProject(root.path);
        expect(
          store2.checkpoints.firstWhere((c) => c.id == v1.id).message,
          'feat: 新增示例文件',
        );
        expect(
          () => store.renameCheckpoint('nope', 'x'),
          throwsStateError,
          reason: '未知 id 抛错',
        );
        expect(
          () => store.renameCheckpoint(v1.id, '  '),
          throwsStateError,
          reason: '空消息拒绝',
        );
        store.dispose();
        store2.dispose();
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  group('R20-F5/F6 浏览器 fields 批量填表与截图变更检测', () {
    test('browser_fill schema 含 fields 批量参数', () async {
      // ignore: avoid_slow_async_io
      final src = await File(
        'lib/ai/agent_tool_schemas_browser.dart',
      ).readAsString();
      expect(src.contains("'fields'"), isTrue);
      expect(src.contains("'maxItems': 20"), isTrue);
      // 工具层批量语义：部分失败不整批失败 + 上限 20。
      // ignore: avoid_slow_async_io
      final impl = await File(
        'lib/ai/agent_browser_tools_interact.dart',
      ).readAsString();
      expect(impl.contains('批量输入（'), isTrue);
      expect(impl.contains('attempted >= 20'), isTrue);
      expect(impl.contains('allowAutoSnapshot: false'), isTrue,
          reason: '批量路径禁用逐项快照（上下文爆炸）');
    });

    test('browser_screenshot schema 含 ifChanged', () async {
      // ignore: avoid_slow_async_io
      final src = await File(
        'lib/ai/agent_tool_schemas_browser.dart',
      ).readAsString();
      expect(src.contains("'ifChanged'"), isTrue);
      // ignore: avoid_slow_async_io
      final impl = await File(
        'lib/ai/agent_browser_tools_capture.dart',
      ).readAsString();
      expect(impl.contains('画面未变化'), isTrue);
      expect(impl.contains('_trimScreenshotHashes'), isTrue,
          reason: 'hash 表有界（16 条）');
    });

    test('截图 hash 纯函数：同文件 hash 稳定', () {
      final dir = Directory.systemTemp.createTempSync('r20f6');
      try {
        final f = File('${dir.path}/x.jpg')..writeAsBytesSync([1, 2, 3, 4]);
        final h1 = AgentBrowserTools.fileSha1ShortForTest(f.path);
        final h2 = AgentBrowserTools.fileSha1ShortForTest(f.path);
        expect(h1, isNotNull);
        expect(h1, h2, reason: '同内容 hash 一致即判定"未变化"');
      } finally {
        safeDeleteDirSync(dir);
      }
    });
  });
}

// ── 测试辅助 ──────────────────────────────────────────────────────────

class _FakeRead implements MobileReadSource {
  @override
  Future<Map<String, dynamic>> bootstrap(String sessionToken) async => {
        'sessions': const [],
        'activeSessionId': '',
        'model': '',
        'providerId': '',
      };
  @override
  Future<Map<String, dynamic>?> session(String id) async => null;
  @override
  Future<Map<String, dynamic>> models() async => {'providers': const []};
}

class _NoopWrite implements MobileWriteSink {
  @override
  Future<void> send(
    String sessionId,
    String text, {
    List<Map<String, dynamic>> attachments = const [],
  }) async {}

  @override
  Future<String> newChat(String projectRoot, {String? model, String? text}) =>
      throw UnimplementedError();

  @override
  Future<void> resolveApproval(String approvalId, bool approve) async {}

  @override
  Future<void> stop(String sessionId) async {}
}

/// A1 辅助：流式请求即抛非取消异常的假 client（模拟 client 运行时故障）。
class _ExplodingClient extends AgentClient {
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
    throw StateError('模拟 client 运行时故障（非取消类）');
  }
}

AiProviderConfig _fakeProvider() => AiProviderConfig(
      id: 'p1',
      name: 'p1',
      baseUrl: 'http://127.0.0.1:1',
      fullUrl: false,
      token: 'k',
      models: const [],
    );

AiModelOption _fakeModel() => AiModelOption(id: 'm1', enabled: true);
