/// 原生 Edit 菜单动作到「当前焦点编辑器」的路由。
///
/// 背景：macOS 的 Edit▸Cut/Copy/Paste/Select All 由 AppDelegate
/// `installEditMenuBridge` 劫持后经 'my_ide/window' 通道 `menuEditAction`
/// 送进 Dart（为什么必须走菜单而不是键盘分发：远程桌面/键位映射工具注入
/// 的按键常常只带事件自带 flags、不发 flagsChanged，Flutter framework 的
/// Shortcuts 依赖 HardwareKeyboard 的修饰键状态，于是 ⌘C/⌘V 在自绘编辑器
/// 和输入框里一起失灵；AppKit 的 keyEquivalent 匹配只看事件 flags，这是
/// 豆包/Trae 这类应用能用的原因）。
///
/// 输入框（EditableText）由 IdeShell 直接派发文本编辑 Intent；
/// 自绘编辑器（re_editor）不是 EditableText，靠这里登记的处理器接。
library;

/// 当前持焦的自绘编辑器处理器；同一时刻只应有一个（焦点唯一）。
///
/// 不用 ValueNotifier：读取发生在原生命令到达的瞬间，只需要最新值。
class CodeEditorMenuEditTarget {
  CodeEditorMenuEditTarget._();

  static void Function(String action)? current;

  /// 编辑器失焦时注销：只清自己登记的那个，避免把后一个编辑器的登记抹掉。
  static void release(void Function(String action) handler) {
    if (identical(current, handler)) current = null;
  }
}
