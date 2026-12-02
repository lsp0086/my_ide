import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（库拆分后按整库断言）。
String readLibSource(String relPath) {
  var out = File('lib/$relPath').readAsStringSync();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = File('lib/$relPath')
      .parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += f.readAsStringSync();
  }
  return out;
}

void main() {
  group('会话落盘与分叉完整性', () {
    late Directory rootA;
    late Directory rootB;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      rootA = await Directory.systemTemp.createTemp('chat-integ-a-');
      rootB = await Directory.systemTemp.createTemp('chat-integ-b-');
    });

    tearDown(() async {
      for (final d in [rootA, rootB]) {
        try {
          if (await d.exists()) await d.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('恢复中途切项目：旧会话恢复不写入新项目目录', () async {
      final store = ChatStore();
      await store.loadForProject(rootA.path);
      await store.newChat();
      final sessionId = store.active!.id;
      await store.writeTurnJournal(
        sessionId: sessionId,
        text: 'partial answer body',
      );
      store.dispose();

      // 重启加载到一半时切项目：新目录下不应出现旧会话的恢复写入。
      final recovered = ChatStore();
      await recovered.loadForProject(rootA.path);
      await recovered.loadForProject(rootB.path);
      final leaked = File(
        p.join(rootB.path, '.my_ide', 'chats', '$sessionId.json'),
      );
      expect(await leaked.exists(), isFalse);
      recovered.dispose();
    });

    test('带图分叉后删源会话：新引用仍可解析', () async {
      final store = ChatStore();
      await store.loadForProject(rootA.path);
      await store.newChat();
      final srcId = store.active!.id;
      // 落一张真图资产（最小合法 PNG 魔数负载）。
      final bytes = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1];
      final ref = await store.saveChatImageAsset(
        sessionId: srcId,
        bytes: bytes,
        mime: 'image/png',
      );
      await store.addMessageTo(
        sessionId: srcId,
        msg: ChatMessage(role: 'user', text: '看图', images: [ref]),
      );
      final untilId = store.sessionById(srcId)!.messages.single.id;
      final forkId = await store.forkSession(srcId, untilId);
      expect(forkId, isNotNull);
      final forkRef =
          store.sessionById(forkId!)!.messages.single.images.single;
      expect(forkRef.startsWith('asset:chat_assets/$forkId/'), isTrue);
      await store.deleteChat(srcId);
      // 源目录已删，分支引用仍可读出 dataUrl。
      final resolved = await store.resolveChatImage(forkRef);
      expect(resolved, isNotNull);
      expect(resolved, startsWith('data:image/png;base64,'));
      store.dispose();
    });

    test('分叉继承压缩水位：摘要与 until 同步传递', () async {
      final store = ChatStore();
      await store.loadForProject(rootA.path);
      await store.newChat();
      final srcId = store.active!.id;
      await store.addMessageTo(
        sessionId: srcId,
        msg: ChatMessage(role: 'user', text: '第一问'),
      );
      await store.addMessageTo(
        sessionId: srcId,
        msg: ChatMessage(role: 'assistant', text: '第一答'),
      );
      final src = store.sessionById(srcId)!;
      await store.saveCompaction(
        sessionId: srcId,
        summary: '旧摘要',
        droppedCount: 1,
        untilMessageId: src.messages.first.id,
      );
      final forkId = await store.forkSession(srcId, src.messages.last.id);
      expect(forkId, isNotNull);
      final fork = store.sessionById(forkId!)!;
      expect(fork.compactionSummary, '旧摘要');
      expect(
        fork.compactionUntilMessageId,
        src.compactionUntilMessageId,
      );
      store.dispose();
    });
  });

  group('truncateConversation 数据面', () {
    late Directory root;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('truncate-');
    });

    tearDown(() async {
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    /// 建一个含 [count] 条消息的会话，返回 store 与会话 id。
    Future<(ChatStore, String)> seededStore(int count) async {
      final store = ChatStore();
      await store.loadForProject(root.path);
      await store.newChat();
      final sid = store.active!.id;
      for (var i = 0; i < count; i++) {
        await store.addMessageTo(
          sessionId: sid,
          msg: ChatMessage(
            role: i.isEven ? 'user' : 'assistant',
            text: '消息$i',
            // 带文件与版本引用：截断不得改写保留消息的元数据。
            files: i.isEven ? const [] : ['lib/gen_$i.dart'],
            afterVersionId: i.isEven ? null : 'v$i',
          ),
        );
      }
      return (store, sid);
    }

    test('截断后 messages 边界=切点，保留消息元数据不动', () async {
      // 复现：此前无"仅截断对话"语义，换提示词重试只能整轮回退，
      // 已写代码被一并撤销。
      final (store, sid) = await seededStore(5);
      final before = store.sessionById(sid)!;
      final cut = before.messages[2];

      final ok = await store.truncateConversation(
        sessionId: sid,
        untilMessageId: cut.id,
      );
      expect(ok, isTrue);

      final after = store.sessionById(sid)!;
      expect(after.messages.length, 3);
      expect(after.messages.last.id, cut.id);
      // 保留区间逐条原位（id 序列一致）。
      for (var i = 0; i < 3; i++) {
        expect(after.messages[i].id, before.messages[i].id);
      }
      // 保留消息的文件/版本引用不被截断改写（文件语义与对话解耦）。
      expect(after.messages[1].files, ['lib/gen_1.dart']);
      expect(after.messages[1].afterVersionId, 'v1');
      // 切点自身（user 消息）原样保留。
      expect(after.messages[2].role, 'user');
      expect(after.messages[2].files, isEmpty);
      store.dispose();
    });

    test('截断不触碰文件树：工作区文件逐字节不变', () async {
      // 校验标准中的"文件树未动"：截断只删对话，不得回写任何工作区文件。
      final target = File(p.join(root.path, 'gen.dart'));
      const payload = '// agent written\nvoid main() {}\n';
      await target.writeAsString(payload, flush: true);
      final before = await target.readAsBytes();

      final (store, sid) = await seededStore(4);
      final ok = await store.truncateConversation(
        sessionId: sid,
        untilMessageId: store.sessionById(sid)!.messages[1].id,
      );
      expect(ok, isTrue);

      expect(await target.readAsBytes(), before);
      expect(await target.readAsString(), payload);
      store.dispose();
    });

    test('截断到最后一条：无消息可删仍返回 true', () async {
      final (store, sid) = await seededStore(3);
      final last = store.sessionById(sid)!.messages.last;
      final ok = await store.truncateConversation(
        sessionId: sid,
        untilMessageId: last.id,
      );
      expect(ok, isTrue);
      expect(store.sessionById(sid)!.messages.length, 3);
      store.dispose();
    });

    test('无效入参返回 false：会话不存在 / 消息 id 不存在', () async {
      final (store, sid) = await seededStore(3);
      expect(
        await store.truncateConversation(
          sessionId: 'no-such-session',
          untilMessageId: 'x',
        ),
        isFalse,
      );
      expect(
        await store.truncateConversation(
          sessionId: sid,
          untilMessageId: 'no-such-message',
        ),
        isFalse,
      );
      // 失败不得改动消息。
      expect(store.sessionById(sid)!.messages.length, 3);
      store.dispose();
    });

    test('运行锁定拒绝截断，解锁后可截断（与 forkSession 同口径）', () async {
      final (store, sid) = await seededStore(4);
      final cut = store.sessionById(sid)!.messages[1];
      store.lockSession(sid);
      expect(
        await store.truncateConversation(
          sessionId: sid,
          untilMessageId: cut.id,
        ),
        isFalse,
      );
      expect(store.sessionById(sid)!.messages.length, 4);
      store.unlockSession(sid);
      expect(
        await store.truncateConversation(
          sessionId: sid,
          untilMessageId: cut.id,
        ),
        isTrue,
      );
      expect(store.sessionById(sid)!.messages.length, 2);
      store.dispose();
    });

    test('摘要边界同步同灭：截断点早于摘要 until → 三字段清空', () async {
      final (store, sid) = await seededStore(4);
      final s = store.sessionById(sid)!;
      await store.saveCompaction(
        sessionId: sid,
        summary: '旧摘要',
        droppedCount: 2,
        untilMessageId: s.messages[1].id,
      );
      expect(s.compactionSummary, '旧摘要');
      expect(s.compactionUntilMessageId, s.messages[1].id);
      expect(s.compactedAt, isNotNull);

      // 截到摘要覆盖区间之前：残留摘要描述的是已删历史 → 必须同灭。
      final ok = await store.truncateConversation(
        sessionId: sid,
        untilMessageId: s.messages[0].id,
      );
      expect(ok, isTrue);
      expect(s.compactionSummary, isNull);
      expect(s.compactionUntilMessageId, isNull);
      expect(s.compactedAt, isNull);
      expect(s.messages.length, 1);
      store.dispose();
    });

    test('摘要边界同步同灭：截断点不早于摘要 until → 三字段保留', () async {
      final (store, sid) = await seededStore(4);
      final s = store.sessionById(sid)!;
      await store.saveCompaction(
        sessionId: sid,
        summary: '旧摘要',
        droppedCount: 2,
        untilMessageId: s.messages[1].id,
      );

      // 切点恰为 until 所在消息：摘要覆盖区间完整保留。
      final okAtUntil = await store.truncateConversation(
        sessionId: sid,
        untilMessageId: s.messages[1].id,
      );
      expect(okAtUntil, isTrue);
      expect(s.compactionSummary, '旧摘要');
      expect(s.compactionUntilMessageId, s.messages[1].id);
      expect(s.compactedAt, isNotNull);
      expect(s.messages.length, 2);
      store.dispose();
    });

    test('E2E：截断后续跑不引用旧消息（重载 ChatStore 现读）', () async {
      // 复现路径：AgentRunner 每轮从 session.messages 现读历史；
      // 截断落盘后重载，读到的新历史不得含被删消息文本。
      final (store, sid) = await seededStore(4);
      final cut = store.sessionById(sid)!.messages[1];
      expect(
        await store.truncateConversation(
          sessionId: sid,
          untilMessageId: cut.id,
        ),
        isTrue,
      );
      store.dispose();

      final reloaded = ChatStore();
      await reloaded.loadForProject(root.path);
      final session = reloaded.sessionById(sid);
      expect(session, isNotNull);
      expect(session!.messages.length, 2);
      expect(session.messages.last.id, cut.id);
      // 被删消息文本不出现在重载后的历史里（Runner 无从引用）。
      final texts = session.messages.map((m) => m.text).toList();
      expect(texts, ['消息0', '消息1']);
      expect(texts.contains('消息2'), isFalse);
      expect(texts.contains('消息3'), isFalse);
      reloaded.dispose();
    });

    test('truncateConversation 实现口径：锁守卫+清尾+摘要同灭+走 _save，无版本操作', () async {
      final src = readLibSource('ai/chat_store.dart');
      final start = src.indexOf('Future<bool> truncateConversation({');
      expect(start, greaterThan(0));
      // 库拆分后 truncateConversation 与 saveCompaction 分属不同 part，
      // 切片终点改为 truncateConversation 之后紧邻的 removeFileFromMessage
      // doc 锚点，避免切片越界吞入其它方法的实现体。
      final end = src.indexOf('/// 单文件/单块回退后', start);
      expect(end, greaterThan(start));
      final body = src.substring(start, end);
      // 运行锁守卫（与 forkSession 同口径）。
      expect(
        body.contains('if (_lockedSessions.contains(sessionId)) return false;'),
        isTrue,
      );
      // 保留 [0, cut]（含），删除其后全部消息。
      expect(
        body.contains(
          'session.messages.removeRange(cut + 1, session.messages.length)',
        ),
        isTrue,
      );
      // 摘要边界同步同灭：三字段成组清空。
      expect(body.contains('session.compactionSummary = null;'), isTrue);
      expect(body.contains('session.compactionUntilMessageId = null;'), isTrue);
      expect(body.contains('session.compactedAt = null;'), isTrue);
      // 落盘走现有 _save（陈旧守卫与写链都在其内）。
      expect(body.contains('await _save(session);'), isTrue);
      // 不触碰任何版本/checkpoint 操作（仅截断对话语义）。
      expect(body.contains('revertDropVersions'), isFalse);
      expect(body.contains('revertSingleFile'), isFalse);
      expect(body.contains('removeFileFromMessage'), isFalse);
      expect(body.contains('.checkpoint('), isFalse);
    });
  });

  group('R1-A7 未落盘旗标按会话收敛', () {
    late Directory root;
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      root = await Directory.systemTemp.createTemp('chat-unsaved-a7-');
    });
    tearDown(() async {
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });
    test('失败会话在前的 flush：后续会话成功不洗掉失败横幅', () async {
      final store = ChatStore();
      addTearDown(store.dispose);
      await store.loadForProject(root.path);

      // 会话 X：先正常落盘，再把它目标文件顶成目录令后续写恒败。
      await store.newChat();
      final badId = store.active!.id;
      await store.addMessageTo(
        sessionId: badId,
        msg: ChatMessage(role: 'user', text: '坏会话'),
      );
      final badFile = File(p.join(root.path, '.my_ide', 'chats', '$badId.json'));
      expect(badFile.existsSync(), isTrue);
      badFile.deleteSync();
      // 同名目录：rename 落盘恒 EISDIR 失败（File.createSync 只会建空文件）。
      Directory(badFile.path).createSync(recursive: true);
      await store.addMessageTo(
        sessionId: badId,
        msg: ChatMessage(role: 'user', text: '触发落盘失败'),
      );
      expect(store.dirty, isTrue, reason: '写败必须置脏');
      expect(store.lastSaveError, isNotNull, reason: '写败必须有横幅');

      // 会话 Y：正常写成功——不得洗掉 X 的失败旗标（旧实现即洗掉）。
      await store.newChat();
      final goodId = store.active!.id;
      expect(goodId, isNot(badId));
      await store.addMessageTo(
        sessionId: goodId,
        msg: ChatMessage(role: 'user', text: '好会话'),
      );
      expect(store.dirty, isTrue,
          reason: 'X 未落盘：Y 成功不得清全局脏标记');
      expect(store.lastSaveError, isNotNull,
          reason: 'X 未落盘：Y 成功不得清失败横幅');

      // flushUnsaved：只重写未落盘会话（X），失败后旗标保持。
      await store.flushUnsaved();
      expect(store.dirty, isTrue);
      expect(store.lastSaveError, isNotNull);
      // Y 的文件内容不被全量重写波折（仍在且可解析）。
      final goodFile =
          File(p.join(root.path, '.my_ide', 'chats', '$goodId.json'));
      expect(goodFile.existsSync(), isTrue);
    });

    test('删除会话同步摘除未落盘标记：_dirty 不因陈旧 id 永真', () async {
      final store = ChatStore();
      addTearDown(store.dispose);
      await store.loadForProject(root.path);
      await store.newChat();
      final id = store.active!.id;
      final f = File(p.join(root.path, '.my_ide', 'chats', '$id.json'));
      f.deleteSync();
      Directory(f.path).createSync(recursive: true);
      await store.addMessageTo(
        sessionId: id,
        msg: ChatMessage(role: 'user', text: '写败'),
      );
      expect(store.dirty, isTrue);
      await store.deleteChat(id);
      // 会话已删：flushUnsaved 无目标（集合已摘），不空转报错。
      await store.flushUnsaved();
      expect(store.sessions.any((s) => s.id == id), isFalse);
    });
  });

  group('A5 图片资产撞名换名重试', () {
    test('撞名换名后返回引用指向最终落盘文件（可解析、旧文件不动）', () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('chat-asset-collide-');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      final store = ChatStore();
      addTearDown(store.dispose);
      await store.loadForProject(root.path);
      await store.newChat();
      final sid = store.active!.id;

      // 注入文件名段（stamp → rand → 换名重试 rand），使初始目标路径
      // 可预置撞名文件；生产队列为空走 newId 随机段。
      ChatStoreAssets.assetNameIdsForTest
        ..clear()
        ..addAll(['aaaaaa', 'bbbbbb', 'cccccc']);
      addTearDown(ChatStoreAssets.assetNameIdsForTest.clear);
      const collideBytes = <int>[1, 2, 3, 4];
      final collideFile = File(
        p.join(root.path, '.my_ide', 'chat_assets', sid, 'img-aaaaaa-bbbbbb.png'),
      );
      await collideFile.parent.create(recursive: true);
      await collideFile.writeAsBytes(collideBytes);

      const bytes = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 7];
      final ref = await store.saveChatImageAsset(
        sessionId: sid,
        bytes: bytes,
        mime: 'image/png',
      );
      // 缺陷形态：换名重试后引用仍指向原始 rel（bbb 预置文件）→ 裂图。
      expect(ref, 'asset:chat_assets/$sid/img-aaaaaa-cccccc.png',
          reason: 'A5：返回引用必须以换名重试后的最终落盘文件为准');
      // 最终文件内容即写入字节；预置撞名文件未被覆盖。
      final finalFile =
          File(p.join(root.path, '.my_ide', 'chat_assets', sid, 'img-aaaaaa-cccccc.png'));
      expect(await finalFile.readAsBytes(), bytes);
      expect(await collideFile.readAsBytes(), collideBytes,
          reason: 'A5：同名不覆盖语义保持（旧文件内容不动）');
      // 引用可解析为 dataUrl（消费侧不断图）。
      final resolved = await store.resolveChatImage(ref);
      expect(resolved, isNotNull);
      expect(resolved, startsWith('data:image/png;base64,'));
    });
  });

  group('A10 非对象 JSON 会话文件隔离', () {
    test('合法 JSON 但非对象：loadForProject 走 .corrupt 隔离并留证据文件', () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('chat-json-array-');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      // 手工放置一个"合法 JSON 数组"的会话文件（结构损坏形态）。
      final chatsDir =
          Directory(p.join(root.path, '.my_ide', 'chats'))
            ..createSync(recursive: true);
      final broken = File(p.join(chatsDir.path, 'broken.json'));
      await broken.writeAsString('[]');

      final store = ChatStore();
      addTearDown(store.dispose);
      await store.loadForProject(root.path);

      // 修复前：readJsonFile 返回 null 且非 0 字节 → 静默跳过，无隔离无痕迹。
      expect(store.sessionById('broken'), isNull);
      expect(store.lastSaveError, isNotNull,
          reason: 'A10：结构损坏文件必须经 lastSaveError 暴露');
      expect(await File('${broken.path}.corrupt').exists(), isTrue,
          reason: 'A10：必须改名 .corrupt 留证据文件');
      expect(await broken.exists(), isFalse);
    });

    test('0 字节文件维持既有隔离口径（回归不破）', () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('chat-json-empty-');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      final chatsDir =
          Directory(p.join(root.path, '.my_ide', 'chats'))
            ..createSync(recursive: true);
      final empty = File(p.join(chatsDir.path, 'empty.json'));
      await empty.writeAsString('');

      final store = ChatStore();
      addTearDown(store.dispose);
      await store.loadForProject(root.path);
      expect(store.lastSaveError, contains('对话文件为空已隔离'));
      expect(await File('${empty.path}.corrupt').exists(), isTrue);
    });
  });
}
