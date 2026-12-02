// 跨会话全文检索回归（ChatStore.searchSessions，会话侧栏搜索的数据源）：
// - 内存会话标题命中（无消息定位）+ 正文命中（带 messageId 与摘录）；
// - 未加载进内存的历史会话文件按预算解压扫描（超出 50 会话加载上限的
//   盘上会话仍可检索）；
// - 大小写不敏感；空查询返回空；
// - 预算保护：单会话命中数上限（分页）、总命中数上限可配；
// - 损坏的会话文件不阻断检索。
// 全部走真实落盘 + loadForProject 读入链路（无测试专用注入钩子）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:path/path.dart' as p;

Map<String, dynamic> _sessionJson(
  String id,
  String title,
  List<Map<String, dynamic>> messages,
) =>
    {
      'id': id,
      'title': title,
      'messages': messages,
    };

Map<String, dynamic> _msg(String id, String role, String text) => {
      'id': id,
      'role': role,
      'text': text,
    };

/// 写会话文件（明文 JSON——readJsonFile 兼容旧明文格式，免 gzip 依赖）。
void _writeSession(Directory root, Map<String, dynamic> json) {
  final dir = Directory(p.join(root.path, '.my_ide', 'chats'));
  dir.createSync(recursive: true);
  File(p.join(dir.path, '${json['id']}.json'))
      .writeAsStringSync(jsonEncode(json));
}

Future<ChatStore> _loadedStore(Directory root) async {
  final chats = ChatStore();
  await chats.loadForProject(root.path);
  return chats;
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('session-search-');
  });

  tearDown(() async {
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  });

  test('3 会话唯一关键词：正文命中返回会话与消息定位', () async {
    _writeSession(root, _sessionJson('s1', 'Alpha 会话', [
      _msg('m1', 'user', '你好'),
      _msg('m2', 'assistant', '这里包含 PineappleUniqueKeyword 的唯一回复'),
    ]));
    _writeSession(root, _sessionJson('s2', 'Beta 会话', [
      _msg('m3', 'user', '请找 PeachUniqueKeyword 相关内容'),
    ]));
    _writeSession(root, _sessionJson('s3', 'Gamma 会话', [
      _msg('m4', 'user', '普通对话'),
      _msg('m5', 'assistant', '没有关键词'),
    ]));
    final chats = await _loadedStore(root);
    addTearDown(chats.dispose);

    final hits = await chats.searchSessions('PineappleUniqueKeyword');
    expect(hits.length, 1);
    expect(hits.single.sessionId, 's1');
    expect(hits.single.messageId, 'm2');
    expect(hits.single.snippet, contains('PineappleUniqueKeyword'));
    expect(hits.single.isTitleHit, isFalse);

    final hits2 = await chats.searchSessions('peachuniquekeyword');
    expect(hits2.length, 1);
    expect(hits2.single.sessionId, 's2');
    expect(hits2.single.messageId, 'm3');

    expect(await chats.searchSessions('不存在的词'), isEmpty);
    expect(await chats.searchSessions('   '), isEmpty);
  });

  test('标题命中无消息定位（messageId 为空）', () async {
    _writeSession(root, _sessionJson('s1', '设计评审会话', [
      _msg('m1', 'user', '随便聊聊'),
    ]));
    final chats = await _loadedStore(root);
    addTearDown(chats.dispose);

    final hits = await chats.searchSessions('设计评审');
    expect(hits.length, 1);
    expect(hits.single.sessionId, 's1');
    expect(hits.single.messageId, isNull);
    expect(hits.single.isTitleHit, isTrue);
  });

  test('未加载进内存的盘上会话文件也可检索（预算内解压扫描）', () async {
    _writeSession(root, _sessionJson('s-loaded', '已加载会话', [
      _msg('m1', 'user', '无关键词内容'),
    ]));
    final chats = await _loadedStore(root);
    addTearDown(chats.dispose);
    // 后置写入的会话文件：在盘上但未进内存（模拟超出加载上限的历史会话）。
    _writeSession(root, _sessionJson('s-disk', '盘上会话', [
      _msg('d1', 'assistant', 'DiskOnlyUniqueKeyword 的历史回复'),
    ]));
    final hits = await chats.searchSessions('DiskOnlyUniqueKeyword');
    expect(hits.length, 1);
    expect(hits.single.sessionId, 's-disk');
    expect(hits.single.messageId, 'd1');
  });

  test('预算保护：单会话命中分页上限 + 总命中上限可配', () async {
    _writeSession(root, _sessionJson('s1', '高频词会话', [
      for (var i = 0; i < 20; i++) _msg('m$i', 'user', '第 $i 条 RepeatKeyword'),
    ]));
    _writeSession(root, _sessionJson('s2', '第二会话', [
      for (var i = 0; i < 20; i++)
        _msg('n$i', 'assistant', '第 $i 条 RepeatKeyword'),
    ]));
    final chats = await _loadedStore(root);
    addTearDown(chats.dispose);

    // 单会话上限默认 5：两个会话共 10 条（每会话 5）。
    final hits = await chats.searchSessions('RepeatKeyword');
    expect(hits.length, 10);
    expect(hits.where((h) => h.sessionId == 's1').length, 5);
    expect(hits.where((h) => h.sessionId == 's2').length, 5);

    // 总命中上限可配：3 条即停。
    final capped = await chats.searchSessions('RepeatKeyword', maxHits: 3);
    expect(capped.length, 3);
  });

  test('损坏的会话文件不阻断检索（跳过继续）', () async {
    _writeSession(root, _sessionJson('s1', '好会话', [
      _msg('m1', 'assistant', 'GoodKeyword 在内存'),
    ]));
    // 合法 JSON 但非对象 → loadForProject 按损坏隔离（rename .corrupt），
    // searchSessions 扫描 .json 时自然跳过；检索不受影响。
    File(p.join(root.path, '.my_ide', 'chats', 'broken.json'))
        .writeAsStringSync(jsonEncode([1, 2, 3]));
    final chats = await _loadedStore(root);
    addTearDown(chats.dispose);

    final hits = await chats.searchSessions('GoodKeyword');
    expect(hits.length, 1);
    expect(hits.single.sessionId, 's1');
  });
}