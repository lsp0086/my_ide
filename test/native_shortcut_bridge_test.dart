import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 应用级 ⌘ 快捷键回归：⌘S/⌘K/⌘F/⌥⌘F/⌘D/⌘⏎/⌘N 全部走原生 NSEvent 监听。
///
/// 为什么不是 framework 快捷键：UU 远程 / 键位映射工具注入的按键只带事件
/// 自带 modifierFlags、不发 flagsChanged，Flutter 的 HardwareKeyboard 修饰键
/// 状态因此为空——所有按 HardwareKeyboard / Shortcuts 判定的快捷键在远程下
/// 全部失灵（本地却正常）。原生监听读的是事件自带 flags，与 AppKit 菜单
/// keyEquivalent 匹配同源，是远程下唯一可靠来源。
///
/// 断言用源码口径（原生按键分发无法在 widget 测试里驱动）。
void main() {
  test('原生监听：只认事件自带 flags，白名单与排除项正确', () async {
    final swift = await File('macos/Runner/AppDelegate.swift').readAsString();

    // 必须是 local monitor（sendEvent 之前，能读到原始事件）。
    expect(
      swift.contains('NSEvent.addLocalMonitorForEvents(matching: .keyDown)'),
      isTrue,
      reason: '应用快捷键必须经 NSEvent 本地监听拿到事件自带 flags',
    );
    // 关键：判定用 event.modifierFlags，不能依赖任何"按下状态"缓存。
    expect(
      swift.contains(
        'event.modifierFlags.intersection(.deviceIndependentFlagsMask)',
      ),
      isTrue,
      reason: '修饰键判定必须取事件自带 modifierFlags（远程注入只有这个）',
    );
    // 白名单：已实现的七个动作。
    for (final key in ['"s"', '"k"', '"f"', '"d"', '"n"']) {
      expect(swift.contains(key), isTrue, reason: '白名单缺少 $key：该组合在远程下仍会失灵');
    }
    expect(
      swift.contains('key = "enter"'),
      isTrue,
      reason: '⌘⏎ 发送必须接（keyCode 36/76 → enter）',
    );
    // 排除项：文本编辑四键/撤销由 Edit 菜单那条已验证的路径负责，
    // ⌘W 保持系统关窗语义；重复接入会导致双触发或抢系统行为。
    final whitelistLine = RegExp(
      r'case "s".*?: key = String\(scalar\)',
    ).firstMatch(swift)?.group(0);
    expect(whitelistLine, isNotNull, reason: '找不到白名单 switch');
    for (final excluded in ['a', 'c', 'v', 'x', 'z', 'w']) {
      expect(
        whitelistLine!.contains('"$excluded"'),
        isFalse,
        reason: '白名单不得包含 $excluded（Edit 菜单/系统语义负责它）',
      );
    }
  });

  test('录制态暂停：避免吞掉用户正在录入的组合', () async {
    final swift = await File('macos/Runner/AppDelegate.swift').readAsString();
    expect(
      swift.contains('shortcutMonitorSuspended'),
      isTrue,
      reason: '设置页录入快捷键时必须暂停监听，否则按下的组合被吞、录制收不到',
    );
    final window = await File(
      'macos/Runner/MainFlutterWindow.swift',
    ).readAsString();
    expect(
      window.contains('setShortcutMonitorSuspended'),
      isTrue,
      reason: 'Dart 需要通道开关暂停原生命中',
    );
    final launcher = await File(
      'lib/workspace/window_launcher.dart',
    ).readAsString();
    expect(
      launcher.contains('setShortcutMonitorSuspended'),
      isTrue,
      reason: 'WindowLauncher 必须暴露暂停开关',
    );
    final shell = await File('lib/ui/ide_shell.dart').readAsString();
    expect(
      shell.contains('_syncShortcutCaptureSuspend'),
      isTrue,
      reason: 'IdeShell 必须在 capturingAction 变化时同步暂停/恢复',
    );
  });

  test('Dart 分派：nativeShortcut 落到既有处理器，不新建平行机制', () async {
    final launcher = await File(
      'lib/workspace/window_launcher.dart',
    ).readAsString();
    expect(
      launcher.contains("case 'nativeShortcut':"),
      isTrue,
      reason: '窗口通道必须处理 nativeShortcut',
    );
    expect(
      launcher.contains('onNativeShortcut'),
      isTrue,
      reason: '必须提供多播注册口（shell 与聊天面板各取所需）',
    );

    final shell = await File('lib/ui/ide_shell.dart').readAsString();
    // 六个键落到既有处理器：保存/命令面板/查找/多光标。
    for (final call in [
      '_saveActiveFile()',
      '_handlePaletteShortcut()',
      'openFindBar(replace: alt)',
      'addNextOccurrenceCursor()',
      'ActivityItem.search',
    ]) {
      expect(
        shell.contains(call),
        isTrue,
        reason: 'nativeShortcut 分派缺少落点：$call',
      );
    }
    expect(
      shell.contains('WindowLauncher.onNativeShortcut(_onNativeShortcut)'),
      isTrue,
      reason: 'IdeShell 必须注册通道',
    );

    // ⌘⏎/⌘N 属于聊天面板语义（只在输入框内发送），由面板自己注册。
    final chat = await File('lib/ui/ide_shell_chat.dart').readAsString();
    expect(
      chat.contains('WindowLauncher.onNativeShortcut'),
      isTrue,
      reason: '聊天面板必须自己接 ⌘⏎/⌘N（避免从 shell 触碰面板私有状态）',
    );
    expect(
      chat.contains('_primaryComposerAction()'),
      isTrue,
      reason: '⌘⏎ 必须复用既有发送入口',
    );
    expect(chat.contains('_startNewChat()'), isTrue, reason: '⌘N 必须复用既有新对话入口');

    // 编辑器侧新增的两个公开入口（外壳拿不到内层私有 state）。
    final editor = await File('lib/ui/code_editor.dart').readAsString();
    expect(editor.contains('void openFindBar({bool replace = false})'), isTrue);
    expect(editor.contains('void addNextOccurrenceCursor()'), isTrue);
  });
}
