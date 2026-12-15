import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child, {double width = 360}) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: width, child: child),
        ),
      ),
    ),
  );

  group('isRetryableStopReason', () {
    test('失败类原因可重试', () {
      for (final reason in [
        '连续失败熔断',
        '循环检测熔断',
        'token 超预算',
        '日费用超限',
        '会话费用超限',
        '网关截断',
        '达到最大步数',
        '生命周期Hook中止',
      ]) {
        expect(isRetryableStopReason(reason), isTrue, reason: reason);
      }
    });

    test('成功/空/用户主动拒绝/其它入口执行中不可重试', () {
      expect(isRetryableStopReason(null), isFalse);
      expect(isRetryableStopReason(''), isFalse);
      expect(isRetryableStopReason('完成'), isFalse);
      expect(isRetryableStopReason('被拒绝跳过'), isFalse);
      expect(isRetryableStopReason('另一入口执行中'), isFalse);
    });

    test('中断类不可重试（有「继续」断点续跑入口）', () {
      expect(isRetryableStopReason('用户中断'), isFalse);
      expect(isRetryableStopReason('中断恢复'), isFalse);
      expect(isRetryableStopReason('cancel'), isFalse);
      expect(isRetryableStopReason('interrupted'), isFalse);
    });
  });

  group('失败气泡操作区', () {
    testWidgets('传入 onRetryTurn/onCopyFailure 时渲染对应入口并可点', (
      tester,
    ) async {
      var retried = 0;
      var copied = 0;
      await tester.pumpWidget(
        host(
          ChatBubble(
            isUser: false,
            text: '请求失败：上游返回 500',
            stopReason: '连续失败熔断',
            showFooterMeta: true,
            onRetryTurn: () => retried++,
            onCopyFailure: () => copied++,
          ),
        ),
      );

      expect(find.text('重试'), findsOneWidget);
      expect(find.byTooltip('复制失败详情'), findsOneWidget);

      await tester.tap(find.text('重试'));
      await tester.tap(find.byTooltip('复制失败详情'));
      await tester.pump();
      expect(retried, 1);
      expect(copied, 1);
    });

    testWidgets('未传回调时不渲染重试入口（正常轮次不受影响）', (tester) async {
      await tester.pumpWidget(
        host(
          ChatBubble(
            isUser: false,
            text: '完成',
            stopReason: '完成',
            showFooterMeta: true,
          ),
        ),
      );

      expect(find.text('重试'), findsNothing);
      expect(find.byTooltip('复制失败详情'), findsNothing);
    });
  });
}