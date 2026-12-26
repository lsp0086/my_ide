import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/lsp/lsp_start_error.dart';

void main() {
  group('humanizeLspStartError', () {
    test('命令找不到：给可执行文件名 + 设置路径指引，不复述栈式英文', () {
      final msg = humanizeLspStartError(
        command: 'dart',
        raw:
            'ProcessException: No such file or directory\n  Command: dart language-server --protocol=lsp',
      );
      expect(msg, contains('语言服务未启动'));
      expect(msg, contains('`dart`'));
      expect(msg, contains('设置 → 语言服务器'));
      expect(msg.contains('ProcessException'), isFalse, reason: '不把原始异常端给用户');
      expect(msg.contains('\n'), isFalse, reason: '必须是单行提示');
    });

    test('command not found 同样归为"找不到可执行文件"', () {
      final msg = humanizeLspStartError(
        command: 'gopls',
        raw: 'sh: gopls: command not found',
      );
      expect(msg, contains('找不到 `gopls`'));
    });

    test('命令名为空时退回通用指引', () {
      final msg = humanizeLspStartError(command: '', raw: 'No such file or directory');
      expect(msg, contains('找不到可执行文件'));
      expect(msg, contains('设置 → 语言服务器'));
    });

    test('其它启动失败：只取首行并截断到 160 字符', () {
      final long = 'Error: ${'x' * 400}\nsecond line 不应出现';
      final msg = humanizeLspStartError(command: 'pyright-langserver', raw: long);
      expect(msg, contains('语言服务未启动'));
      expect(msg.contains('second line'), isFalse);
      expect(msg.endsWith('…'), isTrue);
      expect(msg.length, lessThan(220));
    });

    test('空报错：给检查命令与参数的指引', () {
      final msg = humanizeLspStartError(command: 'rust-analyzer', raw: '   ');
      expect(msg, contains('没有收到响应'));
      expect(msg, contains('设置 → 语言服务器'));
    });
  });
}
