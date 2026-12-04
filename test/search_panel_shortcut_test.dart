import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/diagnostics/diagnostics_store.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/shortcut_controller.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Cmd/Ctrl+Shift+F 唤起侧栏全局搜索面板（VS Code 口径）。
/// 2026-12-04：此前搜索面板只能点活动栏图标或经命令面板 panel:search
/// 打开，没有键盘直达入口（用户反馈"快捷键弹不出"）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget ideShellHost() => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: SettingsScope(
      store: SettingsStore.instance,
      child: ThemeScope(
        controller: ThemeController(),
        child: ShortcutScope(
          controller: ShortcutController(),
          child: ChatScope(
            store: ChatStore(),
            child: CheckpointScope(
              store: CheckpointStore(),
              child: DiagnosticsScope(
                store: DiagnosticsStore(),
                child: const IdeShell(),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('Cmd/Ctrl+Shift+F 把侧栏切到全局搜索面板', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;

    await tester.pumpWidget(ideShellHost());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 默认活动栏选中资源管理器：侧栏为文件树空态。
    expect(find.text('尚未打开项目'), findsOneWidget);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.meta);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.meta);
    await tester.pump();

    // 侧栏切到搜索面板：文件树空态消失，搜索面板空态出现。
    expect(find.text('尚未打开项目'), findsNothing);
    expect(find.text('打开项目后即可搜索'), findsOneWidget);
    expect(find.byTooltip('搜索'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('未按 Shift 的 Cmd+F 不切侧栏（留给编辑器查找条）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;

    await tester.pumpWidget(ideShellHost());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.meta);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.meta);
    await tester.pump();

    // 侧栏仍停在资源管理器（无打开文件时编辑器查找条不弹出）。
    expect(find.text('尚未打开项目'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}