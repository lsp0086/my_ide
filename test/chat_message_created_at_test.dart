import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:path/path.dart' as p;

import 'support/safe_delete.dart';

/// 会话消息 createdAt 被统一重写为保存/恢复时间的问题回归：
/// ChatMessage 此前 createdAt 缺省为 null、toJson 用 `createdAt ?? DateTime.now()`
/// 回填，任何一次落盘（包括版本恢复后的会话保存）都会把整会话消息的时间
/// 统一写成该次保存时刻。
void main() {
  group('ChatMessage.createdAt 生命周期', () {
    test('构造时未传 createdAt 即落当前时刻，不再为 null', () {
      final before = DateTime.now();
      final m = ChatMessage(role: 'user', text: 'hi');
      final after = DateTime.now();
      expect(m.createdAt, isNotNull);
      expect(
        m.createdAt!.isBefore(before.subtract(const Duration(seconds: 1))),
        isFalse,
      );
      expect(
        m.createdAt!.isAfter(after.add(const Duration(seconds: 1))),
        isFalse,
      );
    });

    test('toJson 写消息自身时间，重复序列化不改写', () async {
      final t = DateTime(2026, 3, 1, 9, 30, 15);
      final m = ChatMessage(role: 'assistant', text: 'ok', createdAt: t);
      final first = m.toJson();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final second = m.toJson();
      expect(first['createdAt'], t.toIso8601String());
      expect(second['createdAt'], first['createdAt']);
    });

    test('fromJson→toJson 往返保留不同 createdAt（不被当前时间覆盖）', () {
      final t1 = DateTime(2026, 1, 2, 3, 4, 5);
      final t2 = DateTime(2026, 1, 2, 3, 4, 6);
      final a = ChatMessage.fromJson({
        'id': 'a',
        'role': 'user',
        'text': 'q',
        'createdAt': t1.toIso8601String(),
      });
      final b = ChatMessage.fromJson({
        'id': 'b',
        'role': 'assistant',
        'text': 'r',
        'createdAt': t2.toIso8601String(),
      });
      expect(a.createdAt, t1);
      expect(b.createdAt, t2);
      expect(a.toJson()['createdAt'], t1.toIso8601String());
      expect(b.toJson()['createdAt'], t2.toIso8601String());
    });

    test('copyWith 保留原 createdAt', () {
      final t = DateTime(2026, 2, 2, 8);
      final m = ChatMessage(role: 'assistant', text: 'a', createdAt: t);
      expect(m.copyWith(text: 'b').createdAt, t);
      expect(m.copyWith(images: const ['asset:x']).createdAt, t);
    });

    test('旧数据缺 createdAt 读入保持 null，序列化不回填当前时间', () {
      final m = ChatMessage.fromJson({
        'id': 'legacy',
        'role': 'user',
        'text': '旧消息',
      });
      expect(m.createdAt, isNull);
      expect(m.toJson().containsKey('createdAt'), isFalse);
    });
  });

  group('ChatStore 落盘/加载/版本恢复保留 createdAt', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('chat-created-at-');
    });

    tearDown(() async {
      await safeDeleteDir(root);
    });

    test('gzip 会话加载后各消息时间互不相同且不被保存时间覆盖', () async {
      final store = ChatStore();
      await store.loadForProject(root.path);
      await store.newChat();
      final sid = store.active!.id;
      final t1 = DateTime(2026, 4, 1, 10, 0, 0);
      final t2 = DateTime(2026, 4, 1, 10, 5, 0);
      await store.addMessageTo(
        sessionId: sid,
        msg: ChatMessage(role: 'user', text: '第一问', createdAt: t1),
      );
      await store.addMessageTo(
        sessionId: sid,
        msg: ChatMessage(role: 'assistant', text: '第一答', createdAt: t2),
      );
      store.dispose();

      final reloaded = ChatStore();
      await reloaded.loadForProject(root.path);
      final s = reloaded.sessionById(sid)!;
      expect(s.messages, hasLength(2));
      expect(s.messages[0].createdAt, t1);
      expect(s.messages[1].createdAt, t2);

      // 再次落盘（如版本恢复后截断对话触发的保存）不得改写已有消息时间。
      final lastId = s.messages.last.id;
      final ok = await reloaded.truncateConversation(
        sessionId: sid,
        untilMessageId: lastId,
      );
      expect(ok, isTrue);
      expect(reloaded.sessionById(sid)!.messages[0].createdAt, t1);
      expect(reloaded.sessionById(sid)!.messages[1].createdAt, t2);
      reloaded.dispose();
    });

    test('手写 gzip 会话（旧版数据）加载→保存后原 createdAt 不被统一重写', () async {
      final dir = Directory(p.join(root.path, '.my_ide', 'chats'));
      await dir.create(recursive: true);
      final legacy = {
        'id': 'legacy-created',
        'title': '旧会话',
        'titleAuto': true,
        'messages': [
          {
            'id': 'm1',
            'role': 'user',
            'text': '旧提问',
            'createdAt': '2025-05-01T08:00:00.000',
          },
          {
            'id': 'm2',
            'role': 'assistant',
            'text': '旧回答',
            'createdAt': '2025-05-01T08:01:00.000',
          },
        ],
      };
      await File(
        p.join(dir.path, 'legacy-created.json'),
      ).writeAsBytes(gzip.encode(utf8.encode(jsonEncode(legacy))));

      final store = ChatStore();
      await store.loadForProject(root.path);
      final s = store.sessionById('legacy-created');
      expect(s, isNotNull);
      expect(s!.messages[0].createdAt, DateTime(2025, 5, 1, 8, 0));
      expect(s.messages[1].createdAt, DateTime(2025, 5, 1, 8, 1));

      // 触发一次落盘（重命名后保存）。
      await store.renameChat('legacy-created', '改名后');
      store.dispose();

      // 磁盘上的 createdAt 仍为原值，不是刚才保存的时刻。
      final again = ChatStore();
      await again.loadForProject(root.path);
      final reloaded = again.sessionById('legacy-created')!;
      expect(reloaded.title, '改名后');
      expect(reloaded.messages[0].createdAt, DateTime(2025, 5, 1, 8, 0));
      expect(reloaded.messages[1].createdAt, DateTime(2025, 5, 1, 8, 1));
      again.dispose();
    });

    test('journal 恢复出的中断消息带自身时间且后续保存不改写', () async {
      final store = ChatStore();
      await store.loadForProject(root.path);
      await store.newChat();
      final sid = store.active!.id;
      store.dispose();

      final writer = ChatStore();
      await writer.loadForProject(root.path);
      await writer.writeTurnJournal(sessionId: sid, text: '半截回答');
      writer.dispose();

      final recovered = ChatStore();
      await recovered.loadForProject(root.path);
      final msg = recovered.sessionById(sid)!.messages.single;
      expect(msg.stopReason, '中断恢复');
      expect(msg.createdAt, isNotNull);
      final recoveredAt = msg.createdAt!;

      await Future<void>.delayed(const Duration(milliseconds: 20));
      await recovered.renameChat(sid, '改名');
      expect(
        recovered.sessionById(sid)!.messages.single.createdAt,
        recoveredAt,
        reason: '后续保存不得重写恢复消息的时间',
      );
      recovered.dispose();
    });
    test('journal 恢复消息沿用 journal 的 updatedAt，而不是加载时刻', () async {
      final store = ChatStore();
      await store.loadForProject(root.path);
      await store.newChat();
      final sid = store.active!.id;
      store.dispose();
      // 直接写带固定 updatedAt 的 journal（模拟崩溃前最后写入时刻）。
      final t = DateTime(2025, 6, 1, 12, 34, 56);
      await File(
        p.join(root.path, '.my_ide', 'chats', '$sid.journal'),
      ).writeAsString(
        jsonEncode({
          'text': '半截回答',
          'thinking': null,
          'files': <String>[],
          'commands': <Object>[],
          'updatedAt': t.toIso8601String(),
        }),
      );
      final recovered = ChatStore();
      await recovered.loadForProject(root.path);
      final msg = recovered.sessionById(sid)!.messages.single;
      expect(msg.stopReason, '中断恢复');
      expect(msg.createdAt, t);
      recovered.dispose();
    });

    test('旧 journal 无 updatedAt 时用文件 mtime 兜底，不回填加载时刻', () async {
      final store = ChatStore();
      await store.loadForProject(root.path);
      await store.newChat();
      final sid = store.active!.id;
      store.dispose();

      final journal = File(
        p.join(root.path, '.my_ide', 'chats', '$sid.journal'),
      );
      // 旧版本（≤1.0.5）写的崩溃残留 journal：没有 updatedAt 字段。
      await journal.writeAsString(
        jsonEncode({
          'text': '旧版半截回答',
          'thinking': null,
          'files': <String>[],
          'commands': <Object>[],
        }),
      );
      // 把最后写入时刻钉在 30 天前（≈崩溃时刻），与本次加载时刻明确区分。
      final fixedMtime = DateTime.now().subtract(const Duration(days: 30));
      await journal.setLastModified(fixedMtime);

      final loadStart = DateTime.now();
      final recovered = ChatStore();
      await recovered.loadForProject(root.path);
      final msg = recovered.sessionById(sid)!.messages.single;
      expect(msg.stopReason, '中断恢复');
      expect(msg.createdAt, isNotNull);
      // 无 updatedAt 时回退 journal 文件 mtime（最后一次落盘≈崩溃时刻）。
      expect(
        msg.createdAt!.difference(fixedMtime).abs(),
        lessThan(const Duration(seconds: 2)),
        reason: '旧 journal 缺 updatedAt 应以文件 mtime 兜底，而非 null/加载时刻',
      );
      // 绝不能回填为本次打开项目/加载会话的时刻（dd556a9 之前的统一时间 bug）。
      expect(
        msg.createdAt!.isAfter(
          loadStart.subtract(const Duration(minutes: 1)),
        ),
        isFalse,
        reason: '恢复消息时间不得被写成加载时刻',
      );
      recovered.dispose();
    });
  });
}
