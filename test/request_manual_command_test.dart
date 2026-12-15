import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/remote_channel.dart';
import 'package:my_ide/ai/tool_registry.dart';

/// request_manual_command（功能二：用户手动执行命令接管提示）回归。
/// 校验口径来自 my_ide_readme/任务清单.md「本轮」小节的校验标准：
/// 1. 单元：60s 去重 / 轮内 5 次上限 / 超时可续跑 / 取消截断 / 三态回流；
/// 2. 词表：RemoteCommands.manualCommandReport 三态识别；
/// 3. Gate：manualCommand 提问走同一队列，isManualCommand 分流判据正确；
/// 4. UI 落点：接管卡分支与 request_manual_command 分发 case 在源码中存在。
void main() {
  AiProviderConfig provider() => AiProviderConfig(
    id: 't',
    name: 't',
    baseUrl: 'http://127.0.0.1',
    fullUrl: true,
  );

  group('request_manual_command 工具执行', () {
    test('三态回报回流：已完成/执行失败/跳过均作为用户答案回到 Agent', () async {
      final gate = ApprovalGate();
      final model = AiModelOption(id: 'm');
      final root = await Directory.systemTemp.createTemp('mcmd-');
      final reg = ToolRegistry(gate: gate);
      try {
        final pending = reg.executeWithGuards(
          toolName: 'request_manual_command',
          args: {'command': 'gh auth login', 'reason': '需要你的 GitHub 登录态'},
          mode: AgentMode.agent,
          provider: provider(),
          model: model,
          rootPath: root.path,
          sessionId: 's1',
        );
        // 队列泵出：pendingQuestion 承载 manualCommand。
        await pumpEventQueue();
        expect(gate.pendingQuestion?.isManualCommand, isTrue);
        expect(gate.pendingQuestion?.manualCommand, 'gh auth login');
        gate.resolveQuestion('已完成');
        final r = await pending;
        expect(r?.ok, isTrue);
        expect(r?.output, contains('已完成'));
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('60s 去重：同命令+同理由第二次调用复用上次结果不弹窗', () async {
      final gate = ApprovalGate();
      final model = AiModelOption(id: 'm');
      final root = await Directory.systemTemp.createTemp('mcmd-dedup-');
      final reg = ToolRegistry(gate: gate);
      try {
        final pending = reg.executeWithGuards(
          toolName: 'request_manual_command',
          args: {'command': 'docker login'},
          mode: AgentMode.agent,
          provider: provider(),
          model: model,
          rootPath: root.path,
          sessionId: 's2',
        );
        await pumpEventQueue();
        gate.resolveQuestion('已完成');
        expect((await pending)?.output, contains('已完成'));
        // 第二次同命令：60s 内命中去重签名，直接复用（不弹新卡）。
        final again = await reg.executeWithGuards(
          toolName: 'request_manual_command',
          args: {'command': 'docker login'},
          mode: AgentMode.agent,
          provider: provider(),
          model: model,
          rootPath: root.path,
          sessionId: 's2',
        );
        expect(again?.ok, isTrue);
        expect(again?.output, contains('同义去重复用'));
        expect(gate.pendingQuestion, isNull);
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('轮内第 6 次请求被拒并给可继续文案（与 ask_question 共用上限桶）', () async {
      final gate = ApprovalGate();
      final model = AiModelOption(id: 'm');
      final root = await Directory.systemTemp.createTemp('mcmd-limit-');
      final reg = ToolRegistry(gate: gate);
      try {
        for (var i = 0; i < 5; i++) {
          final p = reg.executeWithGuards(
            toolName: 'request_manual_command',
            args: {'command': 'cmd$i'},
            mode: AgentMode.agent,
            provider: provider(),
            model: model,
            rootPath: root.path,
            sessionId: 's3',
          );
          await pumpEventQueue();
          gate.resolveQuestion('已完成');
          await p;
        }
        final sixth = await reg.executeWithGuards(
          toolName: 'request_manual_command',
          args: {'command': 'cmd-6'},
          mode: AgentMode.agent,
          provider: provider(),
          model: model,
          rootPath: root.path,
          sessionId: 's3',
        );
        expect(sixth?.ok, isFalse);
        expect(sixth?.output, contains('超过上限'));
        expect(gate.pendingQuestion, isNull);
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('超时不中断整轮：返回 ok:false 可续跑文案', () async {
      ApprovalGate.approvalTimeoutForTest = const Duration(milliseconds: 40);
      addTearDown(() {
        ApprovalGate.approvalTimeoutForTest = const Duration(minutes: 5);
      });
      final gate = ApprovalGate();
      final model = AiModelOption(id: 'm');
      final root = await Directory.systemTemp.createTemp('mcmd-timeout-');
      final reg = ToolRegistry(gate: gate);
      try {
        final r = await reg.executeWithGuards(
          toolName: 'request_manual_command',
          args: {'command': 'sleep 1'},
          mode: AgentMode.agent,
          provider: provider(),
          model: model,
          rootPath: root.path,
          sessionId: 's4',
        );
        expect(r?.ok, isFalse);
        expect(r?.output, contains('超时'));
        // 超时桶被本次消费，后续 takeApprovalTimeout 不得重复命中。
        expect(gate.takeApprovalTimeout('s4'), isFalse);
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('用户取消（null 回答）返回 null 截断整轮', () async {
      final gate = ApprovalGate();
      final model = AiModelOption(id: 'm');
      final root = await Directory.systemTemp.createTemp('mcmd-cancel-');
      final reg = ToolRegistry(gate: gate);
      try {
        final pending = reg.executeWithGuards(
          toolName: 'request_manual_command',
          args: {'command': 'rm -rf build'},
          mode: AgentMode.agent,
          provider: provider(),
          model: model,
          rootPath: root.path,
          sessionId: 's5',
        );
        await pumpEventQueue();
        gate.resolveQuestion(null);
        expect(await pending, isNull);
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('command 为空白被参数校验层拒绝（不弹窗）', () async {
      final gate = ApprovalGate();
      final model = AiModelOption(id: 'm');
      final root = await Directory.systemTemp.createTemp('mcmd-empty-');
      final reg = ToolRegistry(gate: gate);
      try {
        final r = await reg.executeWithGuards(
          toolName: 'request_manual_command',
          args: {'command': '   '},
          mode: AgentMode.agent,
          provider: provider(),
          model: model,
          rootPath: root.path,
          sessionId: 's6',
        );
        expect(r?.ok, isFalse);
        // 空白命令在 args 校验层（required 口径 trim().isEmpty）即被拒，
        // 到不了 exec 层的空命令分支。
        expect(r?.output, contains('request_manual_command'));
        expect(r?.output, contains('command'));
        expect(gate.pendingQuestion, isNull);
      } finally {
        await reg.dispose();
        gate.dispose();
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('request_manual_command 参数校验', () {
    test('command 必填、限长；reason/expected 可缺省', () {
      expect(
        ToolArgs.validate('request_manual_command', {'command': 'ls'}).ok,
        isTrue,
      );
      expect(
        ToolArgs.validate('request_manual_command', {}).ok,
        isFalse,
        reason: 'command 必填',
      );
      expect(
        ToolArgs.validate('request_manual_command', {'command': 'x' * 5000}).ok,
        isFalse,
        reason: '命令超长直接拒绝（防截断半执行）',
      );
    });
  });

  group('RemoteCommands 三态回报词表', () {
    test('已完成/失败/跳过识别与优先级', () {
      expect(RemoteCommands.manualCommandReport('已完成'), '已完成');
      expect(RemoteCommands.manualCommandReport('执行完了'), '已完成');
      expect(RemoteCommands.manualCommandReport('done'), '已完成');
      expect(RemoteCommands.manualCommandReport('报错了'), '执行失败');
      expect(RemoteCommands.manualCommandReport('failed'), '执行失败');
      // 句中汇报（IM 常见语气词）：命中词在句中且右边界合法即识别。
      expect(RemoteCommands.manualCommandReport('命令执行失败了'), '执行失败');
      expect(RemoteCommands.manualCommandReport('done!'), '已完成');
      // 失败语义优先于弱完成词：混合语按失败回报（更保守）。
      expect(RemoteCommands.manualCommandReport('执行失败，先跳过'), '执行失败');
      expect(RemoteCommands.manualCommandReport('先跳过'), '跳过');
      expect(RemoteCommands.manualCommandReport('skip'), '跳过');
      // 闲聊不误判为决议。
      expect(RemoteCommands.manualCommandReport('今天天气怎么样'), isNull);
      expect(RemoteCommands.manualCommandReport(''), isNull);
      // 疑问句式不决议（与 confirmAnswer 同口径）。
      expect(RemoteCommands.manualCommandReport('是否要跳过？'), isNull);
    });
  });

  group('AgentQuestion 接管字段', () {
    test('isManualCommand 分流判据', () {
      expect(
        AgentQuestion(question: 'q', options: const []).isManualCommand,
        isFalse,
      );
      expect(
        AgentQuestion(
          question: 'q',
          options: const [],
          manualCommand: '  ',
        ).isManualCommand,
        isFalse,
        reason: '空白命令不算接管',
      );
      expect(
        AgentQuestion(
          question: 'q',
          options: const [],
          manualCommand: 'ls',
        ).isManualCommand,
        isTrue,
      );
    });
  });

  group('UI/Gate 落点源码断言（契约回归）', () {
    String readLib(String rel) => File('lib/$rel').readAsStringSync();

    test('分发 case 与接管卡分支存在', () {
      final exec = readLib('ai/tool_registry_execute.dart');
      expect(exec, contains("case 'request_manual_command'"));
      final cards = readLib('ui/ide_shell_chat_cards.dart');
      expect(cards, contains('class _ManualCommandCard'));
      final build = readLib('ui/ide_shell_chat_build.dart');
      expect(build, contains('isManualCommand'));
      expect(build, contains('_ManualCommandCard'));
    });

    test('接管卡提供「在终端打开」入口并接到终端预填链', () {
      final cards = readLib('ui/ide_shell_chat_cards.dart');
      expect(cards, contains('onOpenTerminal'));
      expect(cards, contains("label: '在终端打开'"));
      final build = readLib('ui/ide_shell_chat_build.dart');
      expect(build, contains('onOpenTerminal: _openCommandInTerminal'));
    });

    test('接管卡「复制命令」给出一次性「已复制」反馈', () {
      final cards = readLib('ui/ide_shell_chat_cards.dart');
      // 此前点击复制毫无反馈：命令块有「已复制」，接管卡必须同口径。
      expect(cards, contains("_copied ? '已复制' : '复制命令'"));
      expect(cards, contains('class _ManualCommandCardState'));
      expect(cards, contains('_copiedTimer'));
    });

    test('终端 REPL：提示行挂入输出 ListView，独立输入方法已删', () {
      final panel = readLib('ui/terminal_panel.dart');
      expect(panel, contains('_buildPromptRow'));
      // $ 前缀不再写死：输入行与本地命令回显统一调 terminalPromptPrefix 同源生成。
      expect(panel, contains('terminalPromptPrefix('));
      final termModelSrc = readLib('ui/terminal_panel_model.dart');
      expect(termModelSrc, contains('String terminalPromptPrefix('));
      expect(termModelSrc, contains(r"\$ "));
      expect(
        panel,
        isNot(contains('terminalInputHint')),
        reason: '行式提示不再使用输入框占位文案',
      );
      expect(panel, isNot(contains('_buildInput(')), reason: '独立输入框容器已移除');
    });
  });
}
