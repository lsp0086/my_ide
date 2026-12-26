import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/system_opener.dart';

ProcessRunner fakeRunner(int exitCode, {bool throwIt = false}) =>
    (exe, args) async {
      if (throwIt) {
        throw ProcessException(exe, args, 'launch failed', 1);
      }
      return ProcessResult(1, exitCode, '', '');
    };

void main() {
  group('openPathInSystemApp 退出码与平台', () {
    test('Windows explorer 成功移交返回退出码 1 仍按已发起处理（不误报失败）', () async {
      var exe = '';
      final ok = await openPathInSystemApp(
        r'C:\docs\a.docx',
        debugIsWindows: true,
        debugIsMacOS: false,
        debugRunner: (e, a) async {
          exe = e;
          // explorer 单实例 shell 委托：成功把路径移交已运行 shell 后常返回 1。
          return ProcessResult(1, 1, '', '');
        },
      );
      expect(ok, isTrue);
      expect(exe, 'explorer');
    });

    test('Windows explorer 退出码 0 也返回 true', () async {
      final ok = await openPathInSystemApp(
        r'C:\docs\a.pdf',
        debugIsWindows: true,
        debugIsMacOS: false,
        debugRunner: fakeRunner(0),
      );
      expect(ok, isTrue);
    });

    test('Windows 启动抛 ProcessException 返回 false', () async {
      final ok = await openPathInSystemApp(
        r'C:\docs\a.doc',
        debugIsWindows: true,
        debugIsMacOS: false,
        debugRunner: fakeRunner(1, throwIt: true),
      );
      expect(ok, isFalse);
    });

    test('macOS open 退出码 0 成功、非 0 失败', () async {
      var exe = '';
      final ok0 = await openPathInSystemApp(
        '/tmp/a.docx',
        debugIsWindows: false,
        debugIsMacOS: true,
        debugRunner: (e, a) async {
          exe = e;
          return ProcessResult(1, 0, '', '');
        },
      );
      expect(ok0, isTrue);
      expect(exe, 'open');

      final ok1 = await openPathInSystemApp(
        '/tmp/b.docx',
        debugIsWindows: false,
        debugIsMacOS: true,
        debugRunner: fakeRunner(1),
      );
      expect(ok1, isFalse);
    });

    test('Linux xdg-open 退出码 0 成功、非 0 失败', () async {
      var exe = '';
      final ok0 = await openPathInSystemApp(
        '/tmp/a.ppt',
        debugIsWindows: false,
        debugIsMacOS: false,
        debugRunner: (e, a) async {
          exe = e;
          return ProcessResult(1, 0, '', '');
        },
      );
      expect(ok0, isTrue);
      expect(exe, 'xdg-open');

      final ok1 = await openPathInSystemApp(
        '/tmp/b.ppt',
        debugIsWindows: false,
        debugIsMacOS: false,
        debugRunner: fakeRunner(1),
      );
      expect(ok1, isFalse);
    });
  });
}
