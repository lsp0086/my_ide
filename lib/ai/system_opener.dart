import 'dart:io';

/// 用系统默认应用打开本地文件（或 URI）。
///
/// 与 mcp_oauth.dart 打开外部授权页同口径：macOS `open`、Linux `xdg-open`、
/// Windows `cmd /c start`。办公全家桶（旧 doc/xls/ppt、ODF、iWork、WPS 等）
/// 内置无法富渲染时，由用户主动点「外部打开」交 Word/Excel/Pages/LibreOffice/
/// 浏览器处理。返回是否成功发起进程（不代表目标应用一定存在或打开成功）。
Future<bool> openPathInSystemApp(
  String target, {
  ProcessRunner? debugRunner,
  bool? debugIsWindows,
  bool? debugIsMacOS,
}) async {
  final runner = debugRunner ?? _defaultProcessRunner;
  final isWindows = debugIsWindows ?? Platform.isWindows;
  final isMacOS = debugIsMacOS ?? Platform.isMacOS;
  try {
    if (isMacOS) {
      final r = await runner('open', [target]);
      return r.exitCode == 0;
    }
    if (isWindows) {
      // explorer 走 Windows ShellExecute 关联，不经 cmd/start shell，避免文件名
      // 中的 & / 括号等字符被命令解释器解析。explorer 是单实例 shell 委托，成功
      // 把路径移交已运行的资源管理器/关联程序后，新进程常以退出码 1 结束
      // （hand-off 状态而非失败，Micro Focus KB 3253435）。进程能拉起、未抛
      // 异常即视为已发起移交，不把退出码 1 当失败；仅启动异常/超时返回 false。
      await runner('explorer', [target]);
      return true;
    }
    final r = await runner('xdg-open', [target]);
    return r.exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// 可注入的进程启动器（生产默认 Process.run，测试注入假 ProcessResult）。
typedef ProcessRunner =
    Future<ProcessResult> Function(String executable, List<String> arguments);

Future<ProcessResult> _defaultProcessRunner(
  String executable,
  List<String> arguments,
) => Process.run(
  executable,
  arguments,
).timeout(const Duration(seconds: 8));
