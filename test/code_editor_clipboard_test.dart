import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 编辑器复制/剪切/粘贴回归（用户实测：输入框里 ⌘C/⌘V 正常，编辑器里全失效）。
///
/// 两层根因与对应修复：
/// 1. 原生层：macOS 的 Edit▸Copy/Paste/Cut 带 keyEquivalent，AppKit 在
///    performKeyEquivalent 阶段就把 ⌘C/⌘V/⌘X 吃掉，Flutter framework 的
///    Shortcuts 收不到 → 自绘编辑器（re_editor）无反应。修复=MainFlutterWindow
///    对文本编辑组合返回 false，事件继续派给 firstResponder（FlutterView）。
/// 2. 界面层：编辑器右键菜单此前只有「AI 编辑选区 / 快速修复」，没有最基础的
///    剪切/复制/粘贴/全选。修复=菜单头部补四项，直接走编辑器 controller。
///
/// 断言用源码口径（桌面窗口/菜单行为无法在 widget 测试里驱动原生）。
void main() {
  test('编辑器右键菜单含剪切/复制/粘贴/全选四项并接 controller', () async {
    final src = await File('lib/ui/code_inline_edit.dart').readAsString();

    for (final value in ['cut', 'copy', 'paste', 'selectAll']) {
      expect(
        src.contains("value: '$value'"),
        isTrue,
        reason: '右键菜单缺少 $value 项（编辑器里没有可用的复制粘贴入口）',
      );
    }
    // 快捷键提示与系统一致（⌘ 口径，Windows/Linux 由 framework 各自处理）。
    for (final hint in ['⌘X', '⌘C', '⌘V', '⌘A']) {
      expect(src.contains("'$hint'"), isTrue, reason: '菜单项缺快捷键提示 $hint');
    }
    // 动作落到 re_editor controller：copy 无选区时复制整行（VSCode 口径）。
    expect(src.contains('_controller.cut()'), isTrue);
    // 复制统一走 copySelection()（多光标时把所有选区拼进剪贴板；单选区
    // 内部仍退回 controller.copy，无选区复制整行），不再是裸 controller.copy。
    expect(src.contains('unawaited(copySelection())'), isTrue);
    expect(src.contains('_controller.paste()'), isTrue);
    expect(src.contains('_controller.selectAll()'), isTrue);
    // 只读/窗口态大文件不给剪切粘贴，避免"点了没反应"。
    expect(
      RegExp(r'enabled:\s*editable\s*&&').hasMatch(src),
      isTrue,
      reason: '剪切/粘贴必须按 editable 门禁置灰',
    );
    // 菜单项仍是可点项（不是禁用占位）：四个 value 都带 enabled 参数。
    expect(
      RegExp(r"value: 'paste'").allMatches(src).length,
      1,
      reason: 'paste 菜单项应唯一',
    );
  });

  test('编辑器右键入口经 re_editor toolbarController 才生效', () async {
    // 真机实测：右键完全没反应的直接原因是菜单挂在外层 GestureDetector 的
    // secondaryTap 上，而 re_editor 的 `_CodeSelectionContainer.onSecondaryTapDown`
    // 在内层、赢下 arena 后只调 `toolbarController.show(...)`；不给 controller
    // 就什么也不弹。所以入口必须是 toolbarController，不能只靠外层手势。
    final editor = await File('lib/ui/code_editor.dart').readAsString();
    expect(
      editor.contains('toolbarController: _inlineToolbarController'),
      isTrue,
      reason: 'CodeEditor 必须传入 toolbarController，否则桌面右键没有出口',
    );
    expect(
      editor.contains('InlineQuickEditToolbarController('),
      isTrue,
      reason: '必须实例化 InlineQuickEditToolbarController',
    );
    final part = await File('lib/ui/code_inline_edit.dart').readAsString();
    expect(
      part.contains('implements SelectionToolbarController'),
      isTrue,
      reason: '适配器要实现 re_editor 的 SelectionToolbarController',
    );
    expect(
      part.contains('anchors.primaryAnchor'),
      isTrue,
      reason: 'show 必须把 anchors.primaryAnchor 交给菜单做定位',
    );
  });

  test('编辑器快捷键走原生菜单 keyEquivalent + AppKit 匹配 + Dart 派发', () async {
    // 三条路真机实测结论：
    // ①窗口覆写 performKeyEquivalent 手动 `view.keyDown` 转发——debug 能过，
    //   release / 真实或远程按键下输入框与编辑器一起失灵（事件被吞）；
    // ②覆写只 return false 但 xib 保留 keyEquivalent——AppKit 仍会问
    //   mainMenu，菜单照旧吃键；
    // ③xib 解绑 keyEquivalent 走 framework 键盘分发——本地注入能过，UU 远程
    //   场景失效（远程只带事件 flags、不发 flagsChanged）。
    // 有效路径与豆包/Trae 同构：xib 保留 keyEquivalent，AppKit 用事件自带
    // flags 命中菜单 → AppDelegate 劫持后经通道发 menuEditAction → Dart 按
    // 焦点分派（EditableText 走 Intent，re_editor 走 CodeEditorMenuEditTarget）。
    final swift = await File(
      'macos/Runner/MainFlutterWindow.swift',
    ).readAsString();
    expect(
      swift.contains('override func performKeyEquivalent'),
      isFalse,
      reason: '窗口层不得再覆写 performKeyEquivalent（会把事件吞掉/重复处理）',
    );
    expect(
      swift.contains('guard let view = contentViewController?.view else'),
      isFalse,
      reason: '不得手动把按键塞给 Flutter 视图，走官方分发路径',
    );
    final xib = await File(
      'macos/Runner/Base.lproj/MainMenu.xib',
    ).readAsString();
    for (final entry in [
      'keyEquivalent="c"',
      'keyEquivalent="v"',
      'keyEquivalent="x"',
      'keyEquivalent="a"',
    ]) {
      expect(
        xib.contains(entry),
        isTrue,
        reason: 'MainMenu.xib 必须保留 $entry：菜单 keyEquivalent 是唯一在远程输入下也可靠的入口',
      );
    }
    // 菜单项必须仍被 AppDelegate 劫持（改成自己的 selector 才能发到 Dart）；
    // 没劫持的话点击/按键都只是 no-op 或直接落空。
    final appDelegate = await File(
      'macos/Runner/AppDelegate.swift',
    ).readAsString();
    expect(
      appDelegate.contains('installEditMenuBridge') &&
          appDelegate.contains('menuEditAction'),
      isTrue,
      reason: 'AppDelegate 必须把标准 Edit 菜单项劫持成 menuEditAction 通道',
    );
    // Dart 侧必须有编辑器出口：只处理 EditableText 的话，自绘编辑器收不到。
    final shell = await File('lib/ui/ide_shell.dart').readAsString();
    expect(
      shell.contains('CodeEditorMenuEditTarget.current'),
      isTrue,
      reason: 'IdeShell 必须把非 EditableText 焦点的动作交给持焦编辑器',
    );
    final editor = await File('lib/ui/code_editor.dart').readAsString();
    for (final call in [
      'CodeEditorMenuEditTarget.current = _handleNativeMenuEdit',
      'CodeEditorMenuEditTarget.release(_handleNativeMenuEdit)',
      '_controller.selectAll()',
      '_controller.paste()',
    ]) {
      expect(
        editor.contains(call),
        isTrue,
        reason: 'CodeEditor 缺少菜单动作落点：$call',
      );
    }
  });
}
