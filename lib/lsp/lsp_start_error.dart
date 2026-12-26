/// 语言服务启动失败的文案归一（纯函数，便于单测）。
///
/// 背景：LSP 起不来时此前把 `ProcessException: No such file or directory
/// Command: dart language-server --protocol=lsp` 原样写进一条编辑器诊断——
/// 用户打开任何 `.dart` 文件都看到一段栈式英文 + 问题面板 `⚠1`，既看不懂
/// 也不知道该做什么。这里把"命令找不到"这类环境问题收敛成一句可执行的
/// 提示，原始报错只留首行摘要（详情仍进 app.log）。
String humanizeLspStartError({
  required String command,
  String? raw,
}) {
  final text = (raw ?? '').trim();
  final cmd = command.trim();
  final missingBinary =
      text.contains('No such file or directory') ||
      text.contains('ProcessException') ||
      text.contains('No such file or di') ||
      text.contains('command not found');
  if (missingBinary) {
    return cmd.isEmpty
        ? '语言服务未启动：找不到可执行文件，请在 设置 → 语言服务器 指定路径'
        : '语言服务未启动：找不到 `$cmd`。装好后重试，或在 设置 → 语言服务器 指定可执行文件路径';
  }
  if (text.isEmpty) {
    return '语言服务未启动：没有收到响应，可在 设置 → 语言服务器 检查命令与参数';
  }
  // 其它启动失败：只取首行，避免整段英文栈铺在编辑器顶部。
  final firstLine = text.split('\n').first.trim();
  final clipped = firstLine.length > 160
      ? '${firstLine.substring(0, 160)}…'
      : firstLine;
  return '语言服务未启动：$clipped';
}
