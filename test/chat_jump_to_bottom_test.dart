import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// 聊天区「回到底部」浮钮：用户上翻历史后自动滚底被抑制（F4 口径
/// 不打断阅读），此前没有任何回到最新的入口，只能一直手滚。
void main() {
  Widget host(Widget child) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: child),
    ),
  );

  group('可见性纯函数', () {
    test('距底超过阈值才显示，不可滚不显示', () {
      // 内容不满一屏：没有可回到底部的意义。
      expect(showJumpToBottomForTest(0, 0), isFalse);
      // 在底部附近（阈值内）：不打扰。
      expect(showJumpToBottomForTest(2000, 2000), isFalse);
      expect(
        showJumpToBottomForTest(2000, 1400),
        isFalse,
        reason: '恰好 600 不显示',
      );
      // 上翻超过阈值：浮出。
      expect(showJumpToBottomForTest(2000, 1399), isTrue);
      expect(showJumpToBottomForTest(2000, 0), isTrue);
    });

    test('自己发的消息无视上翻保护恒滚底（发送没反应的真因）', () {
      // 用户上翻 1400px（远超阈值）：普通新消息不滚（不打断阅读）……
      expect(shouldScrollChatToBottomForTest(2000, 600), isFalse);
      // ……但本条是自己刚发的，必须滚到底让气泡可见。
      expect(
        shouldScrollChatToBottomForTest(2000, 600, force: true),
        isTrue,
      );
      // 已在底部时两种路径都滚（幂等，不产生额外跳动）。
      expect(shouldScrollChatToBottomForTest(2000, 1990), isTrue);
      expect(
        shouldScrollChatToBottomForTest(2000, 1990, force: true),
        isTrue,
      );
    });

    test('流式跟随阈值比新消息滚底更紧：上翻一点即不跟随', () {
      // 停在底部：跟随。
      expect(shouldFollowStreamForTest(2000, 2000), isTrue);
      expect(
        shouldFollowStreamForTest(2000, 1920),
        isTrue,
        reason: '恰好 80 仍跟随',
      );
      // 超过 80：不把刚上翻的用户拽回去。
      expect(shouldFollowStreamForTest(2000, 1919), isFalse);
      // 但仍在「新消息滚底」的 600px 内：两条判定各管各的场景。
      expect(showJumpToBottomForTest(2000, 1919), isFalse);
      // 内容不可滚：无需跟随。
      expect(shouldFollowStreamForTest(0, 0), isFalse);
    });
  });

  testWidgets('浮钮随可见性淡入淡出，点击回调', (tester) async {
    final visible = ValueNotifier<bool>(false);
    addTearDown(visible.dispose);
    var taps = 0;
    await tester.pumpWidget(
      host(ChatJumpToBottomButton(visible: visible, onTap: () => taps++)),
    );

    double opacity() => tester
        .widget<AnimatedOpacity>(find.byKey(const ValueKey('chatJumpToBottom')))
        .opacity;

    bool ignoring() => tester
        .widget<IgnorePointer>(
          find
              .ancestor(
                of: find.byKey(const ValueKey('chatJumpToBottom')),
                matching: find.byType(IgnorePointer),
              )
              .first,
        )
        .ignoring;

    // 初始：不可见且不拦截点击。
    expect(opacity(), 0);
    expect(ignoring(), isTrue);

    visible.value = true;
    await tester.pumpAndSettle();
    expect(opacity(), 1);
    expect(ignoring(), isFalse);

    await tester.tap(find.byTooltip('回到底部'));
    await tester.pump();
    expect(taps, 1);

    // 滚回底部后自动淡出。
    visible.value = false;
    await tester.pumpAndSettle();
    expect(opacity(), 0);
  });
}
