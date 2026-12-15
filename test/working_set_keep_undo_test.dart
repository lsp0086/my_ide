import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ui/version_panel.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;

/// H11 AI 改动 Working Set Keep/Undo（VS Code 1.143 同类能力）校验：
/// - Keep：keepFileInMessage 标记持久化（幂等/路径归属/锁定拒绝/跨实例恢复）；
/// - Undo：revertSingleFile 单文件回退不影响本轮其他文件，
///   配合 removeFileFromMessage 收敛消息文件清单。
void main() {
  late Directory root;
  late CheckpointStore store;
  late ChatStore chats;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('h11-ws-');
    store = CheckpointStore();
    await store.bindProject(root.path);
    chats = ChatStore();
    await chats.loadForProject(root.path);
    await chats.newChat();
  });

  tearDown(() async {
    chats.dispose();
    store.dispose();
    if (await root.exists()) {
      await root.delete(recursive: true).catchError((_) => root);
    }
  });

  File f(String name) => File(p.join(root.path, name));

  /// 造一轮"AI 改了两个文件"的现场：v0 基线（两文件旧内容）→
  /// v1（两文件新内容）→ 助手消息挂 files + afterVersionId。
  Future<ChatMessage> seedTurn() async {
    await f('a.txt').writeAsString('a-old\n');
    await f('b.txt').writeAsString('b-old\n');
    final v0 = await store.checkpoint(message: 'chore: v0', kind: 'manual');
    expect(v0, isNotNull);

    await f('a.txt').writeAsString('a-new\n');
    await f('b.txt').writeAsString('b-new\n');
    final v1 = await store.checkpoint(message: 'ai turn', kind: 'ai-edit');
    expect(v1, isNotNull);

    final msg = ChatMessage(
      id: 'h11-assistant',
      role: 'assistant',
      text: '已修改 a.txt 与 b.txt',
      files: const ['a.txt', 'b.txt'],
      afterVersionId: v1!.id,
    );
    chats.active!.messages.add(msg);
    return msg;
  }

  group('H11 Working Set Keep', () {
    test('保留标记入消息体：幂等、持久化、新实例恢复可见', () async {
      final msg = await seedTurn();

      final ok = await chats.keepFileInMessage(
        sessionId: chats.active!.id,
        messageId: msg.id,
        relativePath: 'a.txt',
      );
      expect(ok, isTrue);
      expect(chats.sessionById(chats.active!.id)!.messages.first.keptFiles, [
        'a.txt',
      ]);

      // 幂等：重复保留仍成功且不重复登记。
      final again = await chats.keepFileInMessage(
        sessionId: chats.active!.id,
        messageId: msg.id,
        relativePath: 'a.txt',
      );
      expect(again, isTrue);
      expect(chats.sessionById(chats.active!.id)!.messages.first.keptFiles, [
        'a.txt',
      ]);

      // 跨实例（重启语义）：新 ChatStore 读同一项目，标记仍在。
      final reloaded = ChatStore();
      addTearDown(reloaded.dispose);
      await reloaded.loadForProject(root.path);
      expect(reloaded.active!.messages.first.keptFiles, [
        'a.txt',
      ], reason: 'Keep 标记持久化到消息体，跨重启保留');
    });

    test('目录后缀命中路径归属；未知路径返回 false；锁定会话拒绝', () async {
      final msg = ChatMessage(
        id: 'h11-nested',
        role: 'assistant',
        text: 'nested',
        files: const ['lib/inner/c.txt'],
        afterVersionId: 'v-x',
      );
      chats.active!.messages.add(msg);

      // 目录前缀路径按后缀命中（与 removeFileFromMessage 同口径）。
      expect(
        await chats.keepFileInMessage(
          sessionId: chats.active!.id,
          messageId: msg.id,
          relativePath: 'c.txt',
        ),
        isTrue,
      );
      expect(chats.active!.messages.first.keptFiles, ['lib/inner/c.txt']);

      // 不在 files 中：拒绝。
      expect(
        await chats.keepFileInMessage(
          sessionId: chats.active!.id,
          messageId: msg.id,
          relativePath: 'nope.txt',
        ),
        isFalse,
      );
      // 消息不存在：拒绝。
      expect(
        await chats.keepFileInMessage(
          sessionId: chats.active!.id,
          messageId: 'ghost',
          relativePath: 'c.txt',
        ),
        isFalse,
      );
      // 运行锁定：拒绝（防 runner 遍历竞争）。
      chats.lockSession(chats.active!.id);
      expect(
        await chats.keepFileInMessage(
          sessionId: chats.active!.id,
          messageId: msg.id,
          relativePath: 'c.txt',
        ),
        isFalse,
      );
      chats.unlockSession(chats.active!.id);
    });

    test('ChatMessage 序列化往返保留 keptFiles', () {
      final m = ChatMessage(
        id: 'm-rt',
        role: 'assistant',
        text: 'rt',
        files: const ['a.txt'],
        keptFiles: const ['a.txt'],
      );
      final restored = ChatMessage.fromJson(m.toJson());
      expect(restored.keptFiles, ['a.txt']);
    });

    test('思考折叠态回写：持久化、幂等、锁定/未知消息拒绝、跨实例恢复', () async {
      final msg = ChatMessage(
        id: 'think-1',
        role: 'assistant',
        text: '答案',
        thinking: '推理',
      );
      chats.active!.messages.add(msg);
      expect(
        chats.active!.messages.first.thinkingCollapsed,
        isTrue,
        reason: '默认折叠',
      );

      // 展开（collapsed=false）写回消息并落盘。
      expect(
        await chats.setThinkingCollapsed(
          sessionId: chats.active!.id,
          messageId: msg.id,
          collapsed: false,
        ),
        isTrue,
      );
      expect(chats.active!.messages.first.thinkingCollapsed, isFalse);
      // 幂等：同值再写仍成功。
      expect(
        await chats.setThinkingCollapsed(
          sessionId: chats.active!.id,
          messageId: msg.id,
          collapsed: false,
        ),
        isTrue,
      );

      // 跨实例（重启语义）：新 ChatStore 读同一项目，展开态仍在。
      final reloaded = ChatStore();
      addTearDown(reloaded.dispose);
      await reloaded.loadForProject(root.path);
      expect(
        reloaded.active!.messages.first.thinkingCollapsed,
        isFalse,
        reason: '展开态持久化到消息体，跨重启保持',
      );

      // 未知消息 / 锁定会话：拒绝。
      expect(
        await chats.setThinkingCollapsed(
          sessionId: chats.active!.id,
          messageId: 'ghost',
          collapsed: true,
        ),
        isFalse,
      );
      chats.lockSession(chats.active!.id);
      expect(
        await chats.setThinkingCollapsed(
          sessionId: chats.active!.id,
          messageId: msg.id,
          collapsed: true,
        ),
        isFalse,
      );
      chats.unlockSession(chats.active!.id);
    });
  });

  group('H11 Working Set Undo', () {
    test('单文件回退：a.txt 回基线，b.txt 不受影响；消息文件清单收敛', () async {
      final msg = await seedTurn();
      final v1Id = msg.afterVersionId!;

      // 先 Keep b.txt（用户确认保留），再 Undo a.txt——两文件互不影响。
      final kept = await chats.keepFileInMessage(
        sessionId: chats.active!.id,
        messageId: msg.id,
        relativePath: 'b.txt',
      );
      expect(kept, isTrue);

      final ok = await store.revertSingleFile(
        versionId: v1Id,
        relativePath: 'a.txt',
      );
      expect(ok, isTrue, reason: '单文件回退应成功');

      // 磁盘：a.txt 回基线，b.txt 保持本轮改动（不被波及）。
      expect(await f('a.txt').readAsString(), 'a-old\n');
      expect(await f('b.txt').readAsString(), 'b-new\n');

      // 版本差量：a.txt 摘除、b.txt 仍在；节点仍在链上（还有剩余改动）。
      expect(
        store.checkpoints.any((e) => e.id == v1Id),
        isTrue,
        reason: '仍有 b.txt 改动时节点不删除',
      );
      final changes = await store.changesOf(v1Id);
      expect(changes.map((e) => e.path), ['b.txt']);

      // 消息侧：Undo 后从 files 清单摘除 a.txt，b.txt（已 Keep）保留。
      final turnDeleted = await chats.removeFileFromMessage(
        sessionId: chats.active!.id,
        messageId: msg.id,
        relativePath: 'a.txt',
      );
      expect(turnDeleted, isFalse, reason: '仍有文件改动时本轮对话不删除');
      final after = chats.active!.messages.first;
      expect(after.files, ['b.txt']);
      expect(after.keptFiles, ['b.txt'], reason: 'Keep 标记不随其他文件 Undo 丢失');
    });

    test('回退本轮最后一个文件：节点删除、本轮对话随之删除', () async {
      final msg = await seedTurn();
      final v1Id = msg.afterVersionId!;

      // 先撤 a.txt（上一用例已覆盖），再撤最后一个 b.txt。
      expect(
        await store.revertSingleFile(versionId: v1Id, relativePath: 'a.txt'),
        isTrue,
      );
      expect(
        await chats.removeFileFromMessage(
          sessionId: chats.active!.id,
          messageId: msg.id,
          relativePath: 'a.txt',
        ),
        isFalse,
      );

      // 此时节点只剩 b.txt；revertSingleFile(b.txt) 后节点删除。
      expect(
        await store.revertSingleFile(versionId: v1Id, relativePath: 'b.txt'),
        isTrue,
      );
      expect(
        store.checkpoints.any((e) => e.id == v1Id),
        isFalse,
        reason: '最后一条改动撤销后节点删除',
      );
      expect(await f('a.txt').readAsString(), 'a-old\n');
      expect(await f('b.txt').readAsString(), 'b-old\n');

      // removeFileFromMessage(versionRemoved: true)：本轮无剩余改动，
      // 连同提问一并删除该轮对话。
      final turnDeleted = await chats.removeFileFromMessage(
        sessionId: chats.active!.id,
        messageId: msg.id,
        relativePath: 'b.txt',
        versionRemoved: true,
      );
      expect(turnDeleted, isTrue);
      // 本轮是唯一一轮：删除后该轮对话连同会话一并移除。
      expect(
        chats.active?.messages.isEmpty ?? true,
        isTrue,
        reason: '会话删空或轮次清空二择一，不得残留该轮消息',
      );
      expect(
        chats.sessionById(chats.active?.id ?? '')?.messages.isEmpty ?? true,
        isTrue,
      );
    });
  });

  group('H11 Working Set 待审清单与 Undo 复检', () {
    test('未 Keep 待审；Keep 后不再列出；文件被再改后重新出现', () async {
      final pending = await workingSetPendingFilesForTest(
        files: const ['a.txt', 'b.txt', 'c.txt'],
        keptFiles: const ['b.txt', 'c.txt'],
        contentDrifted: (rel) async => rel == 'c.txt',
      );
      // a 未 Keep → 待审；b 已 Keep 且无漂移 → 不再列出；
      // c 已 Keep 但被再改（盘面漂移）→ 重新进入待审。
      expect(pending.map((e) => e.path), ['a.txt', 'c.txt']);
      expect(pending.first.reopened, isFalse);
      expect(pending.last.reopened, isTrue, reason: '被再改的已保留文件应重新待审');
    });

    test('Undo 前复检：人工再改拒绝；未再改放行；拒绝不动盘', () async {
      final msg = await seedTurn();
      final v1Id = msg.afterVersionId!;

      // 本轮刚完成、无人再改：两文件都放行。
      expect(
        await workingSetUndoGuardForTest(
          store: store,
          versionId: v1Id,
          relativePath: 'a.txt',
        ),
        isNull,
      );

      // 人工再改 a.txt（未记录进版本）：拒绝并点名文件。
      await f('a.txt').writeAsString('a-new-human\n');
      final reason = await workingSetUndoGuardForTest(
        store: store,
        versionId: v1Id,
        relativePath: 'a.txt',
      );
      expect(reason, isNotNull, reason: '人工再改后 Undo 必须被拒绝');
      expect(reason, contains('a.txt'));
      // guard 只拦截不动盘：人工内容原样保留。
      expect(await f('a.txt').readAsString(), 'a-new-human\n');
      // 未被再改的 b.txt 仍放行（拒绝只作用于漂移文件，不影响其他文件 Undo）。
      expect(
        await workingSetUndoGuardForTest(
          store: store,
          versionId: v1Id,
          relativePath: 'b.txt',
        ),
        isNull,
      );
    });

    test('Undo 前复检：文件被人工删除时拒绝（fail-closed）', () async {
      final msg = await seedTurn();
      final v1Id = msg.afterVersionId!;
      await f('a.txt').delete();
      expect(
        await workingSetUndoGuardForTest(
          store: store,
          versionId: v1Id,
          relativePath: 'a.txt',
        ),
        isNotNull,
      );
    });
  });
}
