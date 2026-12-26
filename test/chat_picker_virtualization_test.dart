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

/// A5-3 回归：对话列表弹层虚拟化——千级会话走 ListView.builder 懒构建，
/// 仅构建可见项（此前 ListView(shrinkWrap:true) 全量构建所有会话+归档
/// 条目，打开弹层即全量 build）。_ChatPickerList 为私有 part 类，经公开
/// 链路（MyIdeApp → 打开临时项目 → 注入 1000 会话 → 打开「对话列表」）
/// 以 finder 断言：SliverChildBuilderDelegate 生效 + 条目构建数远小于总量。
void main() {
  testWidgets('1000 会话仅构建可见项（builder 懒加载）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // 注入 1000 个会话 json（ChatStore.loadForProject 逐文件读取）。
    // 真实 IO 在 FakeAsync zone 永不完成，须整体包 runAsync。
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('chat_picker_virt'),
    ))!;
    addTearDown(() => safeDeleteDir(root));
    await tester.runAsync(() async {
      final chatsDir = Directory(
        '${root.path}${Platform.pathSeparator}.my_ide'
        '${Platform.pathSeparator}chats',
      );
      chatsDir.createSync(recursive: true);
      for (var i = 0; i < 1000; i++) {
        File('${chatsDir.path}${Platform.pathSeparator}s$i.json').writeAsStringSync(
          jsonEncode({
            'id': 's$i',
            'title': '会话 $i',
            // 空会话收敛（只保留最新一个空壳，其余不进列表）已上线，
            // 注入的会话必须带一条消息才算真实会话，否则 1000 个会被
            // 收敛成 1 个，虚拟化断言失去意义。
            'messages': [
              {'role': 'user', 'text': 'hello $i'},
            ],
          }),
        );
      }
    });

    await tester.pumpWidget(const MyIdeApp());
    await tester.pump();

    // 真实 IO（目录扫描/文件读取）在 widget 假异步区须包 runAsync
    // （与 workspace_multiroot_test 同口径）。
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
    // ChatStore 有 50 会话加载上限（内存保护，D6 口径：仅留最近 50 个）——
    // 盘上写 1000 个文件，实际进列表的是最近 50 个（id 非时间戳格式时回退
    // 字典序 → s999..s950）。列表规模 50 仍远超虚拟化阈值（8），足以驱动
    // builder 分支并断言"仅构建可见项"。
    expect(chats.sessions.length, 50);

    // 打开「对话列表」弹层。
    await tester.tap(find.byIcon(Icons.forum_rounded).first);
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('显示已归档对话'), findsOneWidget, reason: '弹层已打开');

    // A5-3 断言一：懒构建生效（SliverChildBuilderDelegate，而非
    // shrinkWrap 全量的 SliverChildListDelegate）。用弹层特有的
    // padding: EdgeInsets.zero 精确命中（IDE 其它区域也有 builder ListView）。
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is ListView &&
            w.childrenDelegate is SliverChildBuilderDelegate &&
            w.padding == EdgeInsets.zero,
      ),
      findsOneWidget,
    );

    // A5-3 断言二：仅构建可见项（320 高 ≈ 7 项 + cacheExtent 预热若干）。
    // 若仍是 shrinkWrap 全量构建，50 条会话 + 归档切换共 51 项全在树上。
    final builtItems =
        tester.widgetList(find.byIcon(Icons.chat_bubble_outline_rounded)).length;
    expect(builtItems, greaterThan(0));
    expect(builtItems, lessThan(35),
        reason: '只应构建可见项+少量缓存（≤35），而非全部 50 项');
    // 最新会话在弹层顶部且可见（聊天 header 也显示同名，findsWidgets）；
    // 上限裁剪掉的旧会话未进 store、弹层树中也不存在。
    expect(find.text('会话 999'), findsWidgets);
    expect(find.text('会话 500'), findsNothing);
  });
}
