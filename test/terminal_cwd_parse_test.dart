import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/terminal_session.dart';
import 'package:my_ide/ui/terminal_panel.dart';

/// `TerminalSession.extractCdTarget` 的目录提取回归。
///
/// 重点：文件树「在终端中打开」对含空格/单引号的目录用 shell 单引号生成
/// `cd '<path>'`（见 TerminalPanelModel.shellQuotePath）。旧正则用
/// `[^\s;&|]+` 在空格处截断且残留前引号，`cd '/my project/a'` 只得到
/// `'/my`，导致 cwdHint/cwdOf 定位错误、同目录会话无法复用。本组锁定
/// 引号串（含 `'\''` 转义）、双引号与裸 token、复合命令分隔符口径。
void main() {
  group('extractCdTarget', () {
    test('裸路径', () {
      expect(TerminalSession.extractCdTarget('cd /tmp'), '/tmp');
      expect(TerminalSession.extractCdTarget('  cd /var/log  '), '/var/log');
    });

    test('单引号包裹的含空格路径：整体提取并去引号', () {
      expect(
        TerminalSession.extractCdTarget("cd '/my project/a'"),
        '/my project/a',
      );
    });

    test('双引号包裹的含空格路径', () {
      expect(
        TerminalSession.extractCdTarget('cd "/my project/b"'),
        '/my project/b',
      );
    });

    test('单引号内转义单引号按 shell 规则还原', () {
      // 路径 /my dir/a'b → shellQuotePath 生成：
      // cd '/my dir/a'\''b'
      final cmd = "cd '/my dir/a'\\''b'";
      expect(
        TerminalSession.extractCdTarget(cmd),
        "/my dir/a'b",
      );
    });

    test('复合命令中取 cd 后的第一个参数，遇 ;/&/| 分隔停止', () {
      expect(
        TerminalSession.extractCdTarget('echo x; cd /var/log && ls'),
        '/var/log',
      );
      expect(
        TerminalSession.extractCdTarget('cd /a; cd /b'),
        '/a',
        reason: '取第一个 cd 的目标',
      );
    });

    test('相对路径与带引号的相对路径', () {
      expect(TerminalSession.extractCdTarget('cd src/widget'), 'src/widget');
      expect(
        TerminalSession.extractCdTarget("cd 'my folder'"),
        'my folder',
      );
    });

    test('无 cd / 空目标返回 null', () {
      expect(TerminalSession.extractCdTarget('ls -la'), isNull);
      expect(TerminalSession.extractCdTarget('export FOO=1'), isNull);
      expect(TerminalSession.extractCdTarget('cd '), isNull);
    });
  });

  group('shellQuotePath 生成的 cd 命令可被 extractCdTarget 还原', () {
    String roundTrip(String path) {
      final cmd = 'cd ${TerminalPanelModel.shellQuotePath(path)}';
      final extracted = TerminalSession.extractCdTarget(cmd);
      expect(extracted, path, reason: '命令：$cmd');
      return cmd;
    }

    test('安全字符路径不包裹，往返一致', () {
      const p = '/Users/mir/proj/lib/ui';
      final cmd = roundTrip(p);
      expect(cmd, 'cd $p', reason: '安全字符集不应加引号');
    });

    test('含空格路径单引号包裹且往返一致', () {
      roundTrip('/Users/mir/my project/a');
    });

    test('含单引号路径按 shell 转义且往返一致', () {
      roundTrip("/Users/mir/dir/a'b");
    });
  });
}
