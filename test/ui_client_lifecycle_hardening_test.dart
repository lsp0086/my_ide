import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（库拆分后按整库断言）。
Future<String> readLibSource(String relPath) async {
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent.listSync().whereType<File>().where((f) {
    final name = f.uri.pathSegments.last;
    return name.startsWith('${stem}_') && name.endsWith('.dart');
  }).toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

/// UI 侧 AgentClient 生命周期与发送窗口会话一致性（源码口径）：
/// D1 Prompt 一键增强、D2 选区内联快速编辑均新建 AgentClient（内含
/// http.Client 连接池），三条/四条提前 return 路径必须统一 finally
/// dispose，否则每次触发泄漏一个连接池；注入的 client 不代为释放。
/// D3 _sendMessage 准备窗口（保存/草稿/checkpoint/附件读文件）存在多个
/// 秒级 await，此窗口切项目会置 _activeId=null、删会话会让 active 指向
/// 下一会话——强解 chats.active! 会抛 null-check 或把消息串进错误会话；
/// 入口快照 + runner.run 前复检后方可发送（同 pathAtStart 口径）。
void main() {
  test('D1 _enhancePrompt 客户端 finally 统一释放（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('ui/ide_shell_chat.dart');
    final createIdx = src.indexOf('final client = AgentClient();');
    expect(createIdx, greaterThan(0), reason: '_enhancePrompt 新建客户端');
    final finallyIdx = src.indexOf('} finally {', createIdx);
    expect(finallyIdx, greaterThan(createIdx), reason: '客户端作用域有 finally');
    final disposeIdx = src.indexOf('client.dispose();', createIdx);
    expect(
      disposeIdx,
      greaterThan(finallyIdx),
      reason: 'dispose 在 finally 内（四条 return 路径均释放）',
    );
    // !mounted 提前 return 与 60s timeout 路径同样被 finally 覆盖：
    // 客户端创建后第一个 return 之前不得再出现裸 return 逃脱 finally。
    final tryIdx = src.indexOf('try {', createIdx);
    expect(tryIdx, greaterThan(createIdx), reason: '客户端置于 try 作用域内');
    expect(tryIdx, lessThan(finallyIdx), reason: 'try 覆盖到 finally');
  });

  test('D2 inlineEditGenerate 仅释放本地新建客户端（源码口径）', () async {
    // code_inline_edit.dart 不匹配 `code_editor_` 前缀规则，直接读取。
    // ignore: avoid_slow_async_io
    final src = await readLibSource('ui/code_inline_edit.dart');
    final ownsIdx = src.indexOf('final owns = client == null;');
    expect(ownsIdx, greaterThan(0), reason: '记录客户端归属');
    final guardIdx = src.indexOf('if (owns) {', ownsIdx);
    expect(guardIdx, greaterThan(ownsIdx), reason: '仅 owns 时释放');
    final disposeIdx = src.indexOf('c.dispose();', ownsIdx);
    expect(
      disposeIdx,
      greaterThan(guardIdx),
      reason: 'dispose 受 owns 守卫（不释放注入方持有的 client）',
    );
    // finally 形态：三条 return 路径统一走收尾。
    final finallyIdx = src.indexOf('} finally {', ownsIdx);
    expect(finallyIdx, greaterThan(ownsIdx), reason: '客户端作用域有 finally');
    expect(
      disposeIdx,
      greaterThan(finallyIdx),
      reason: 'dispose 位于 finally 块内部',
    );
  });

  test('D3 _sendMessage 发送前复检活动会话未变（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('ui/ide_shell_chat_streaming.dart');
    // 旧形态（窗口内强解 active）不得回归。
    expect(
      src.contains('chats.active!.id'),
      isFalse,
      reason: '不得再强解 chats.active!.id（切项目会抛 null-check）',
    );
    final snapshotIdx = src.indexOf('final sessionAtStart = chats.active?.id;');
    expect(snapshotIdx, greaterThan(0), reason: '入口快照活动会话 id');
    final recheckIdx = src.indexOf(
      'if (active == null || active.id != sessionAtStart) return;',
    );
    expect(
      recheckIdx,
      greaterThan(snapshotIdx),
      reason: 'runner.run 前复检会话未变，会话已变则放弃本轮',
    );
  });
}