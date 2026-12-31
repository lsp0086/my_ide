// T3③（2026-12-31）：run_command / request_manual_command 的 command
// 必填且拒绝纯空白。str(required:true) 以 trim().isEmpty 判空，防止模型
// 发出空命令或仅空格/换行的命令直达执行层（空 shell 调用、无意义审批）。
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/tool_registry.dart' show ToolArgs;

void main() {
  group('命令类工具空/纯空白 command 校验', () {
    test('run_command 缺 command、空串、纯空白均被拒', () {
      for (final args in <Map<String, dynamic>>[
        <String, dynamic>{},
        {'command': ''},
        {'command': '   '},
        {'command': '\n\t  \n'},
      ]) {
        final r = ToolArgs.validate('run_command', args);
        expect(r.ok, isFalse, reason: 'run_command 应拒绝 $args');
        expect(r.error, contains('command'));
      }
    });

    test('request_manual_command 缺 command、纯空白均被拒', () {
      for (final args in <Map<String, dynamic>>[
        <String, dynamic>{'reason': 'x'},
        {'command': '   ', 'reason': 'x'},
      ]) {
        final r = ToolArgs.validate('request_manual_command', args);
        expect(r.ok, isFalse, reason: 'request_manual_command 应拒绝 $args');
        expect(r.error, contains('command'));
      }
    });

    test('非空命令（含首尾空白但有实际内容）通过必填校验', () {
      final r1 = ToolArgs.validate('run_command', {
        'command': '  flutter analyze  ',
      });
      expect(r1.ok, isTrue, reason: r1.error);
      final r2 = ToolArgs.validate('request_manual_command', {
        'command': 'git status',
        'reason': '查看状态',
      });
      expect(r2.ok, isTrue, reason: r2.error);
    });

    test('command 超长被拒（防截断半执行）', () {
      final r = ToolArgs.validate('run_command', {
        'command': 'echo ${'a' * 9000}',
      });
      expect(r.ok, isFalse);
      expect(r.error, contains('过长'));
    });
  });
}
