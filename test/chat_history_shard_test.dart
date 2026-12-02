import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// H17(a) 大会话分片恢复（VS Code 1.143 长聊天分片恢复同类能力）：
/// 长会话（>200 条）首帧只渲染最近 N 条 + 顶部「加载更早」入口；
/// 短会话不分片；切换会话窗口重置；运行中流式块占位不受分片影响。
void main() {
  // U3.3：「加载更早」入口改 accentSoft 容器条后读取 IdeColors，
  // 宿主必须经 buildIdeTheme 提供主题扩展（F4 断言口径）。
  Widget host(Widget child) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: Scaffold(body: SizedBox(height: 600, child: child)),
  );

  ChatHistoryShardList shard({
    required int messageCount,
    String resetKey = 's1',
    Widget? streamingTail,
    required void Function(int index) onBuild,
  }) {
    return ChatHistoryShardList(
      messageCount: messageCount,
      resetKey: resetKey,
      streamingTail: streamingTail,
      itemBuilder: (context, index) {
        onBuild(index);
        return SizedBox(height: 40, child: Text('msg-$index'));
      },
    );
  }

  group('H17(a) 分片窗口纯函数', () {
    test('阈值内外分界与钳制', () {
      // 短会话（≤200 条）全量渲染。
      expect(
        ChatHistoryShardList.visibleCountForTest(total: 200, window: 60),
        200,
      );
      // 长会话：窗口取初始值；窗口小于初始值仍按初始值（防误传 0 清空列表）。
      expect(
        ChatHistoryShardList.visibleCountForTest(total: 1000, window: 0),
        chatHistoryShardInitialWindow,
      );
      expect(
        ChatHistoryShardList.visibleCountForTest(total: 1000, window: 60),
        chatHistoryShardInitialWindow,
      );
      // 扩窗后钳制到总数。
      expect(
        ChatHistoryShardList.visibleCountForTest(total: 1000, window: 5000),
        1000,
      );
      expect(
        ChatHistoryShardList.visibleCountForTest(total: 130, window: 300),
        130,
      );
    });
  });

  group('H17(a) 1000 条消息会话首帧渲染有界', () {
    testWidgets('首帧只构建最近窗口内条目，最旧消息不可达', (tester) async {
      final built = <int>{};
      await tester.pumpWidget(
        host(shard(messageCount: 1000, onBuild: built.add)),
      );
      await tester.pump();
      expect(built, isNotEmpty);
      // itemBuilder 只会收到 ≥ (1000 - 初始窗口) 的绝对下标：更早的
      // 940 条在点「加载更早」前既不渲染也不解析（分片下界）。
      expect(
        built.reduce(math.min),
        greaterThanOrEqualTo(
          1000 - chatHistoryShardInitialWindow,
        ),
      );
      // 初始渲染条数有界（≤ 初始窗口）。
      expect(built.length, lessThanOrEqualTo(chatHistoryShardInitialWindow));
      // 尾对齐：最近一条始终在窗口内；最旧一条窗口外不可达。
      // 列表为惰性视口（与真实会话一致：打开停在窗口顶部，末条
      // 经滚动到达），末条可见性滚到底部验证。
      expect(find.text('msg-0'), findsNothing);
      // 「加载更早」入口存在并标明剩余条数。
      expect(find.text('加载更早（还有 940 条）'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('msg-999'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('msg-999'), findsOneWidget);
    });

    testWidgets('加载更早：窗口按步长扩，分片下界随之下移', (tester) async {
      final built = <int>{};
      await tester.pumpWidget(
        host(shard(messageCount: 1000, onBuild: built.add)),
      );
      await tester.pump();
      await tester.tap(find.text('加载更早（还有 940 条）'));
      await tester.pump();
      expect(
        built.reduce(math.min),
        greaterThanOrEqualTo(
          1000 -
              chatHistoryShardInitialWindow -
              chatHistoryShardStep,
        ),
      );
      expect(find.text('加载更早（还有 820 条）'), findsOneWidget);
      // 仍为尾对齐：最近消息不被挤掉（窗口内即可，惰性视口滚到底验证）。
      expect(find.text('msg-0'), findsNothing);
      await tester.scrollUntilVisible(
        find.text('msg-999'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('msg-999'), findsOneWidget);
    });

    testWidgets('连续扩窗到头后入口消失，最旧消息可构建', (tester) async {
      final built = <int>{};
      await tester.pumpWidget(
        host(shard(messageCount: 201, onBuild: built.add)),
      );
      await tester.pump();
      expect(find.text('加载更早（还有 141 条）'), findsOneWidget);
      await tester.tap(find.text('加载更早（还有 141 条）'));
      await tester.pump();
      expect(find.text('加载更早（还有 21 条）'), findsOneWidget);
      await tester.tap(find.text('加载更早（还有 21 条）'));
      await tester.pump();
      // 窗口 ≥ 总数：入口消失，全量可滚动构建。
      expect(find.textContaining('加载更早'), findsNothing);
      await tester.scrollUntilVisible(
        find.text('msg-0'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(built.contains(0), isTrue);
    });

    testWidgets('短会话（≤阈值）不分片：无入口，滚动可达最旧消息', (tester) async {
      final built = <int>{};
      await tester.pumpWidget(
        host(shard(messageCount: 150, onBuild: built.add)),
      );
      await tester.pump();
      expect(find.textContaining('加载更早'), findsNothing);
      await tester.scrollUntilVisible(
        find.text('msg-0'),
        500,
        scrollable: find.byType(Scrollable).first,
      );
      expect(built.contains(0), isTrue);
    });

    testWidgets('切换会话（resetKey 变化）：窗口重置回初始分片', (tester) async {
      final built = <int>{};
      Widget panel(String sessionId) => host(
        shard(messageCount: 1000, resetKey: sessionId, onBuild: built.add),
      );
      await tester.pumpWidget(panel('s1'));
      await tester.pump();
      await tester.tap(find.text('加载更早（还有 940 条）'));
      await tester.pump();
      built.clear();
      await tester.pumpWidget(panel('s2'));
      await tester.pump();
      // 新会话回到初始分片：只构建最近窗口内条目，入口重新出现。
      expect(
        built.reduce(math.min),
        greaterThanOrEqualTo(1000 - chatHistoryShardInitialWindow),
      );
      expect(find.text('加载更早（还有 940 条）'), findsOneWidget);
    });

    testWidgets('运行中流式块：占列表末尾一格，不占消息下标', (tester) async {
      await tester.pumpWidget(
        host(
          shard(
            messageCount: 1000,
            streamingTail: const Text('正在生成…'),
            onBuild: (_) {},
          ),
        ),
      );
      await tester.pump();
      // 流式块在列表末尾一格：惰性视口下滚到底部验证（不占消息下标，
      // msg-999 仍是最后一条消息）。
      await tester.scrollUntilVisible(
        find.text('正在生成…'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('正在生成…'), findsOneWidget);
      expect(find.text('msg-999'), findsOneWidget);
    });
  });
}
