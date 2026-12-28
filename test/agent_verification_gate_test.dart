import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/chat_store.dart';

void main() {
  TodoEntry todo(String content, {String status = 'completed'}) =>
      TodoEntry(id: content, content: content, status: status);

  group('AgentVerificationGate', () {
    test('已完成测试项缺少成功测试轨迹时要求补证据', () {
      final requirements = AgentVerificationGate.detect(
        todos: [todo('完成回归测试')],
        touchedFiles: const ['lib/a.dart'],
      );

      expect(
        requirements.map((r) => r.kind),
        contains(AgentVerificationKind.tests),
      );
      expect(
        AgentVerificationGate.hasEvidence(
          AgentVerificationKind.tests,
          const [],
        ),
        isFalse,
      );
    });

    test('成功的单文件 flutter test 轨迹可作为测试证据', () {
      final trace = [
        CommandRecord(
          command: 'run_command({"command":"flutter test test/a_test.dart"})',
          output: 'All tests passed!',
          exitCode: 0,
        ),
      ];

      expect(
        AgentVerificationGate.hasEvidence(
          AgentVerificationKind.tests,
          trace,
        ),
        isTrue,
      );
    });

    test('失败测试不能作为完成证据', () {
      final trace = [
        CommandRecord(
          command: 'flutter test test/a_test.dart',
          output: 'Some tests failed [E]',
          exitCode: 1,
          ok: false,
        ),
      ];

      expect(
        AgentVerificationGate.hasEvidence(
          AgentVerificationKind.tests,
          trace,
        ),
        isFalse,
      );
    });

    test('Dart 改动且项目规则有 analyze 门禁时生成 analyze 要求', () {
      final requirements = AgentVerificationGate.detect(
        touchedFiles: const ['lib/a.dart'],
        projectRules: '改完必须执行 flutter analyze --no-pub。',
      );

      expect(
        requirements.map((r) => r.kind),
        contains(AgentVerificationKind.analyze),
      );
    });

    test('纯文档改动不自动触发 analyze 门禁', () {
      final requirements = AgentVerificationGate.detect(
        touchedFiles: const ['README.md'],
        projectRules: '改完必须执行 flutter analyze。',
      );

      expect(requirements, isEmpty);
    });

    test('get_diagnostics 通过记录可满足诊断要求，但不能替代 analyze', () {
      final trace = [
        CommandRecord(
          command: 'get_diagnostics({"path":"lib/a.dart"})',
          output: 'lib/a.dart：本地完整性检查通过（括号/引号/JSON 无问题）',
        ),
      ];

      expect(
        AgentVerificationGate.hasEvidence(
          AgentVerificationKind.diagnostics,
          trace,
        ),
        isTrue,
      );
      expect(
        AgentVerificationGate.hasEvidence(
          AgentVerificationKind.analyze,
          trace,
        ),
        isFalse,
      );
    });

    test('用户明确说不要测试时不生成测试要求', () {
      final requirements = AgentVerificationGate.detect(
        userText: '这轮先不要跑测试，只改文案',
        touchedFiles: const ['README.md'],
      );

      expect(
        requirements.map((r) => r.kind),
        isNot(contains(AgentVerificationKind.tests)),
      );
    });

    test('未完成 todo 不进入完成证据闸门', () {
      final requirements = AgentVerificationGate.detect(
        todos: [todo('补回归测试', status: 'pending')],
        touchedFiles: const ['lib/a.dart'],
      );

      expect(requirements, isEmpty);
    });
  });
}
