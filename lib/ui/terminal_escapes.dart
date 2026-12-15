// 终端转义序列清理（展示口径，不改落盘原文）。
//
// 命令输出与终端面板都直接渲染后端原文，而真实命令（ls --color / npm /
// cargo / pytest）几乎都带 ANSI 色码与控制序列：不剥离就会显示成
// `[32m` 之类乱码，还会占掉行截断的字符配额。

/// CSI/SGR、OSC、其余 ESC 序列（含 DEC 私有的 `ESC 7` / `ESC 8`）。
final RegExp _ansiEscape = RegExp(
  r'\u001b\][^\u0007\u001b]*(?:\u0007|\u001b\\)' // OSC … BEL / ST
  r'|\u001b\[[0-9;?]*[ -/]*[@-~]' // CSI（含 SGR）
  r'|\u001b[ -/]*[0-~]', // 其余 ESC 序列
);

/// 剥掉终端转义序列；不含 ESC 的文本原样返回（含普通方括号，不误删）。
String stripTerminalEscapes(String text) =>
    text.contains('\u001b') ? text.replaceAll(_ansiEscape, '') : text;
