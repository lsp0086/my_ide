// 会话列表搜索 UI 回归（F2 跨会话全文检索的界面链路）：
// - 对话列表弹层顶部搜索框：输入即过滤（仅命中会话在列）；
// - 点击正文命中项：切到命中会话并跳转定位到命中消息。
// 链路：MyIdeApp → 打开临时项目（3 会话落盘）→ 打开「对话列表」→ 输入
// 关键词 → 断言过滤 → 点击命中 → 断言会话切换与消息定位。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/main.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/safe_delete.dart';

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

void _writeSession(Directory root, Map<String, dynamic> json) {
  final dir = Directory(
    '${root.path}${Platform.pathSeparator}.my_ide${Platform.pathSeparator}chats',
  );
  dir.createSync(recursive: true);
  File('${dir.path}${Platform.pathSeparator}${json['id']}.json')
      .writeAsStringSync(jsonEncode(json));
}

void main() {
  testWidgets('会话列表搜索框输入过滤，点击命中消息跳转定位', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // 3 个会话：唯一关键词分属两条用户消息，第三条无关键词。
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('session_search_ui'),
    ))!;
    // Windows 上目录监视/会话落盘的句柄释放有延迟，`deleteSync` 会在清理期
    // 抛 errno 32（The process cannot access the file…）把用例染红——CI 的
    // windows-latest 就是在这里总是红。收尾先卸载整棵树（WorkspaceController
    // 的 watch 与 ChatStore 的落盘定时器随 dispose 停止），再用带重试的
    // safeDeleteDir 兜住迟到的句柄释放。
    addTearDown(() => safeDeleteDir(root));
    await tester.runAsync(() async {
      _writeSession(root, _sessionJson('s1', 'Alpha 设计', [
        _msg('m1', 'user', '菠萝UI关键词 出现在这条消息里'),
      ]));
      _writeSession(root, _sessionJson('s2', 'Beta 开发', [
        _msg('m2', 'user', '这里聊聊 蜜桃UI关键词 的事情'),
      ]));
      _writeSession(root, _sessionJson('s3', 'Gamma 测试', [
        _msg('m3', 'user', '没有关键词的普通对话'),
      ]));
    });

    await tester.pumpWidget(const MyIdeApp());
    await tester.pump();

    final ws = WorkspaceScope.of(
      tester.element(find.text('资源管理器').first),
    );
    await tester.runAsync(() => ws.openFolder(root.path));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final chats = ChatScope.of(
      tester.element(find.byIcon(Icons.forum_rounded).first),
    );
    await tester.runAsync(() => chats.loadForProject(root.path));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(chats.sessions.length, 3);

    // 打开「对话列表」弹层。
    await tester.tap(find.byIcon(Icons.forum_rounded).first);
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    // 搜索框存在（弹层已打开）。
    final searchField = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == '搜索会话或消息内容',
    );
    expect(searchField, findsOneWidget);
    // 空查询：全部会话在列。顶栏会话切换 chips 已按需求移除（只在
    // 「对话列表」弹层里出现），因此每个标题恰好 1 份。
    expect(find.text('Alpha 设计'), findsOneWidget);
    expect(find.text('Beta 开发'), findsOneWidget);
    expect(find.text('Gamma 测试'), findsOneWidget);

    // 输入唯一关键词：列表过滤到唯一命中会话 + 命中摘录。顶栏会话切换
    // chips 已移除，非命中会话在树中一份不剩。
    await tester.enterText(searchField, '蜜桃UI关键词');
    // 防抖 150ms（假时间推进触发）→ searchSessions 真实 IO 解压扫描
    // （假异步区永不完成，须整体包 runAsync 让真实事件循环跑完）。
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.text('Alpha 设计'), findsNothing,
        reason: '非命中会话被弹层过滤');
    expect(find.text('Gamma 测试'), findsNothing);
    expect(find.text('Beta 开发'), findsOneWidget,
        reason: '命中会话在弹层列表中');
    expect(find.textContaining('蜜桃UI关键词'), findsWidgets,
        reason: '命中摘录可见');

    // 点击弹层中的命中项（两份匹配中取弹层那份）：切到命中会话，
    // 且命中消息跳转定位到对话区可见。
    await tester.tap(find.text('Beta 开发').last);
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(chats.active?.id, 's2');
    expect(find.textContaining('蜜桃UI关键词'), findsWidgets,
        reason: '命中消息在对话区定位可见');

    // 摘掉整棵树：释放项目目录 watch 句柄与对话落盘定时器，
    // 否则 Windows 清理临时目录时文件仍被占用（errno 32）。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}