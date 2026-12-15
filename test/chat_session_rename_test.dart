import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';

void main() {
  group('会话手动重命名', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('chat-rename-');
    });

    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('renameChat 置 titleAuto=false、落盘持久化，自动标题不再覆盖', () async {
      final store = ChatStore();
      await store.loadForProject(root.path);
      await store.newChat();
      final id = store.active!.id;

      // 首条用户消息触发首句自动标题（titleAuto=true 路径）。
      await store.addMessageTo(
        sessionId: id,
        msg: ChatMessage(role: 'user', text: '帮我看看这段代码为什么报错'),
      );
      expect(store.sessionById(id)!.title, '帮我看看这段代码为什么报错');
      expect(store.sessionById(id)!.titleAuto, isTrue);

      await store.renameChat(id, '登录模块重构');
      final renamed = store.sessionById(id)!;
      expect(renamed.title, '登录模块重构');
      expect(renamed.titleAuto, isFalse);

      // 手动命名保护：LLM 生成标题（auto=true）不得覆盖用户命名。
      await store.applyGeneratedTitle(id, 'LLM 生成的标题');
      expect(store.sessionById(id)!.title, '登录模块重构');

      // 落盘重启后标题与 titleAuto 均保持。
      store.dispose();
      final reloaded = ChatStore();
      await reloaded.loadForProject(root.path);
      final persisted = reloaded.sessionById(id)!;
      expect(persisted.title, '登录模块重构');
      expect(persisted.titleAuto, isFalse);
      reloaded.dispose();
    });

    test('空标题忽略，不落盘不改动', () async {
      final store = ChatStore();
      await store.loadForProject(root.path);
      await store.newChat();
      final id = store.active!.id;
      final before = store.sessionById(id)!.title;

      await store.renameChat(id, '   ');
      expect(store.sessionById(id)!.title, before);
      expect(store.sessionById(id)!.titleAuto, isTrue);
      store.dispose();
    });

    test('重命名后的会话继续走手动标题：第二条消息不触发自动改名', () async {
      final store = ChatStore();
      await store.loadForProject(root.path);
      await store.newChat();
      final id = store.active!.id;

      await store.renameChat(id, '我的命名');
      await store.addMessageTo(
        sessionId: id,
        msg: ChatMessage(role: 'user', text: '第一条正式提问内容'),
      );
      expect(store.sessionById(id)!.title, '我的命名');
      store.dispose();
    });
  });
}