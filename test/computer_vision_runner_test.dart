// 第8轮 视觉回传与配额/设置链路回归：
// A1 runner 工具结果视觉注入（视觉模型附图/非视觉降级/run 内仅留最近2张）；
// B3 20 步配额审批后计额（拒绝不计/通过计/batch 按子动作权重/超限预检）；
// C2 电脑控制设置解析、钳制、registry 同步与执行层生效、面板源码口径。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_computer_tools.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 执行路径为 macOS 专属（screencapture/sips/cliclick 等桩序列）；Linux
/// 走 xdotool/gnome-screenshot、Windows 走 PowerShell，命令与文案不同，
/// 三平台 CI 下仅 macOS 有效，其余平台跳过。
final _macOnlySkip = Platform.isMacOS
    ? false
    : 'macOS 专属执行路径断言（系统命令桩），其他平台跳过';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'test-provider',
      name: 'Test',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

List<int> _fakeJpeg(int seed) => [
      0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08, //
      0x07, 0xAC, 0x0B, 0xD0, // h=1964 w=3024
      0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01, //
      ...List<int>.filled(24, seed & 0xFF),
      0xFF, 0xD9,
    ];

/// 按脚本回放的假客户端：记录每次请求 messages（Map 浅拷贝，与 runner
/// 后续对 content 的就地替换语义兼容——替换发生在拷贝前的才可见）。
class _ScriptedClient extends AgentClient {
  _ScriptedClient(this.script);
  final List<List<AgentStreamEvent>> script;
  final List<List<Map<String, dynamic>>> requests = [];

  @override
  Stream<AgentStreamEvent> streamChatWithTools({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String? previousResponseId,
    String sessionId = '',
  }) async* {
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    final idx = requests.length - 1;
    if (idx >= script.length) return;
    for (final e in script[idx]) {
      yield e;
    }
  }
}

List<AgentStreamEvent> _shotStep(String id) => [
      AgentStreamEvent(
        toolCall: AgentToolCall(
          id: id,
          name: 'computer_screenshot',
          arguments: const {},
        ),
      ),
      AgentStreamEvent(done: true, terminated: true),
    ];

List<AgentStreamEvent> _textStep(String text) => [
      AgentStreamEvent(content: text),
      AgentStreamEvent(done: true, terminated: true),
    ];

/// 自动批准的审批门（HIGH 档 ask 即时批准）。
/// 必须仅在"有在途审批"时决议：resolveApproval 空队列也会 pump+notify，
/// 无条件决议会形成 resolve→notify→resolve 无限 microtask 循环。
ApprovalGate _autoGate() {
  final gate = ApprovalGate();
  gate.addListener(() {
    if (gate.pendingApprovalGroupSize == 0) return;
    Future<void>.microtask(() {
      if (gate.pendingApprovalGroupSize > 0) gate.resolveApproval(true);
    });
  });
  return gate;
}

/// computer 执行层桩：screencapture/sips 写伪图（seed 递增保证每次新图），
/// osascript 探测/前台/按键全成功，cliclick 全成功。
void _stubComputer(
  AgentComputerTools tools,
  List<String> log, {
  bool varyShot = false,
}) {
  var seed = 0;
  tools.runOverrideForTest = (exe, args,
      {Duration timeout = const Duration(seconds: 15)}) async {
    log.add('$exe ${args.join(' ')}');
    if (exe == 'screencapture' || exe == 'sips') {
      final s = varyShot ? ++seed : seed;
      await File(args.last).writeAsBytes(_fakeJpeg(s));
      return (exitCode: 0, out: '', err: '');
    }
    if (exe == 'osascript') {
      final script = args.join(' ');
      if (script.contains('bounds of window of desktop')) {
        return (exitCode: 0, out: '0, 0, 2560, 1440', err: '');
      }
      if (script.contains('frontmost')) {
        return (exitCode: 0, out: 'Safari', err: '');
      }
      if (script.contains('AXFocusedUIElement')) {
        return (exitCode: 0, out: 'missing value', err: '');
      }
      return (exitCode: 0, out: '', err: '');
    }
    if (exe == 'pbpaste') return (exitCode: 1, out: '', err: '');
    return (exitCode: 0, out: '', err: '');
  };
  tools.clipboardWriterForTest = (text) async => 0;
}

int _imageBlockCount(List<Map<String, dynamic>> messages) {
  var n = 0;
  for (final m in messages) {
    final content = m['content'];
    if (content is List) {
      for (final b in content) {
        if (b is Map && b['type'] == 'image_url') n++;
      }
    }
  }
  return n;
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('A1 runner 工具结果视觉注入', () {
    Future<({AgentRunner runner, ToolRegistry registry, _ScriptedClient client, String sid})>
        setup(
      Directory dir,
      _ScriptedClient client, {
      required bool autoShot,
    }) async {
      final registry = ToolRegistry(gate: _autoGate())
        ..approveComputer = ApprovalAction.auto
        ..computerAutoScreenshot = autoShot;
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(
        chats: chats,
        checkpoints: cps,
        client: client,
        tools: registry,
      );
      runner.approveComputer = ApprovalAction.auto;
      addTearDown(() {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      await chats.loadForProject(dir.path);
      await chats.newChat();
      final sid = chats.active!.id;
      final log = <String>[];
      _stubComputer(registry.computerToolsForTest, log, varyShot: true);
      return (runner: runner, registry: registry, client: client, sid: sid);
    }

    test('视觉模型：截图结果后追加 image_url user 消息', () async {
      final dir = await Directory.systemTemp.createTemp('cv-vision-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final client = _ScriptedClient([_shotStep('c1'), _textStep('完')]);
      final env = await setup(dir, client, autoShot: true);
      await env.runner.run(
        sessionId: env.sid,
        userText: '截图看看',
        provider: _provider(),
        model: AiModelOption(id: 'v', supportsVision: true),
        rootPath: dir.path,
      );
      expect(client.requests.length, 2);
      expect(_imageBlockCount(client.requests[1]), 1);
      final visionMsg = client.requests[1].firstWhere(
        (m) => m['role'] == 'user' && m['content'] is List,
      );
      expect('${visionMsg['content']}', contains('computer_screenshot'));
    }, skip: _macOnlySkip);

    test('非视觉模型：不附图，降级文本说明', () async {
      final dir = await Directory.systemTemp.createTemp('cv-nonvision-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final client = _ScriptedClient([_shotStep('c1'), _textStep('完')]);
      final env = await setup(dir, client, autoShot: true);
      await env.runner.run(
        sessionId: env.sid,
        userText: '截图看看',
        provider: _provider(),
        model: AiModelOption(id: 'm', supportsVision: false),
        rootPath: dir.path,
      );
      expect(client.requests.length, 2);
      expect(_imageBlockCount(client.requests[1]), 0);
      final degraded = client.requests[1].any(
        (m) =>
            m['role'] == 'user' &&
            '${m['content']}'.contains('不支持图片输入'),
      );
      expect(degraded, isTrue);
    }, skip: _macOnlySkip);

    test('连续 3 张截图：run 内仅保留最近 2 张，最老改纯文本占位', () async {
      final dir = await Directory.systemTemp.createTemp('cv-cap-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final client = _ScriptedClient([
        _shotStep('c1'),
        _shotStep('c2'),
        _shotStep('c3'),
        _textStep('完'),
      ]);
      final env = await setup(dir, client, autoShot: true);
      await env.runner.run(
        sessionId: env.sid,
        userText: '连续截图',
        provider: _provider(),
        model: AiModelOption(id: 'v', supportsVision: true),
        rootPath: dir.path,
      );
      expect(client.requests.length, 4);
      final last = client.requests[3];
      expect(_imageBlockCount(last), 2);
      final placeholder = last.any(
        (m) => '${m['content']}'.contains('较早的工具截图已移除'),
      );
      expect(placeholder, isTrue);
    }, skip: _macOnlySkip);
  });

  group('B3 20 步配额审批后计额', () {
    test('deny 拒绝不耗额度；auto 通过后计 1 次', () async {
      final dir = await Directory.systemTemp.createTemp('cv-quota-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final registry = ToolRegistry(gate: _autoGate())
        ..approveComputer = ApprovalAction.deny;
      final denied = await registry.executeWithGuards(
        toolName: 'computer_click',
        args: {'x': 1, 'y': 1, 'coordinate_space': 'pixels'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 's',
      );
      expect(denied, isNull);
      expect(registry.computerOpsForTest('s'), 0);

      registry
        ..approveComputer = ApprovalAction.auto
        ..computerAutoScreenshot = false;
      _stubComputer(registry.computerToolsForTest, <String>[]);
      final ok = await registry.executeWithGuards(
        toolName: 'computer_click',
        args: {'x': 1, 'y': 1, 'coordinate_space': 'pixels'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 's',
      );
      expect(ok?.ok, isTrue, reason: '${ok?.output}');
      expect(registry.computerOpsForTest('s'), 1);
    });

    test('batch 按非 wait 子动作权重计额，超限预检拒绝且不计额', () async {
      final dir = await Directory.systemTemp.createTemp('cv-batch-quota-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final registry = ToolRegistry(gate: _autoGate())
        ..approveComputer = ApprovalAction.auto
        ..computerAutoScreenshot = false;
      _stubComputer(registry.computerToolsForTest, <String>[]);
      List<Map<String, dynamic>> batchActions(int n) => [
            for (var i = 0; i < n; i++)
              {
                'name': 'computer_click',
                'args': {'x': i, 'y': i, 'coordinate_space': 'pixels'},
              },
            {
              'name': 'computer_wait',
              'args': {'ms': 100},
            },
          ];
      Future<AgentToolResult?> runBatch(int n) => registry.executeWithGuards(
            toolName: 'computer_batch',
            args: {'actions': batchActions(n), 'finish': 'none'},
            mode: AgentMode.agent,
            provider: _provider(),
            model: AiModelOption(id: 'm'),
            rootPath: dir.path,
            sessionId: 's',
          );
      // 每批 9 个 click + 1 个 wait（wait 不计，共 10 子动作）→ 权重 9。
      final first = await runBatch(9);
      expect(first?.ok, isTrue, reason: '${first?.output}');
      expect(registry.computerOpsForTest('s'), 9);
      final second = await runBatch(9);
      expect(second?.ok, isTrue, reason: '${second?.output}');
      expect(registry.computerOpsForTest('s'), 18);
      // 已用 18：第三批权重 9 预检 18+9>20 拒绝且不 bump。
      final third = await runBatch(9);
      expect(third?.ok, isFalse);
      expect(third?.output, contains('超过上限'));
      expect(registry.computerOpsForTest('s'), 18);
      // 额度内单步仍可通过（18+1=19≤20），计 19。
      final single = await registry.executeWithGuards(
        toolName: 'computer_click',
        args: {'x': 1, 'y': 1, 'coordinate_space': 'pixels'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 's',
      );
      expect(single?.ok, isTrue, reason: '${single?.output}');
      expect(registry.computerOpsForTest('s'), 19);
    });
  });

  group('C2 电脑控制设置链路', () {
    test('loadSettings 解析/钳制并同步 registry', () async {
      final settings = SettingsStore.instance;
      await settings.setBool('computerAutoScreenshot', false);
      await settings.setInt('computerShotSettleMs', 50);
      await settings.setInt('computerShotMaxEdge', 9999);
      await settings.setString('computerBlockedApps', '1Password\nBitwarden');
      addTearDown(() async {
        await settings.setBool('computerAutoScreenshot', true);
        await settings.setInt('computerShotSettleMs', 400);
        await settings.setInt('computerShotMaxEdge', 1366);
        await settings.setString('computerBlockedApps', '');
      });
      final chats = ChatStore();
      final cps = CheckpointStore();
      final runner = AgentRunner(chats: chats, checkpoints: cps);
      addTearDown(() {
        runner.dispose();
        cps.dispose();
        chats.dispose();
      });
      runner.loadSettings(settings);
      expect(runner.computerAutoScreenshot, isFalse);
      expect(runner.computerShotSettleMs, 100);
      expect(runner.computerShotMaxEdge, 2560);
      expect(runner.computerBlockedApps, ['1Password', 'Bitwarden']);
      expect(runner.registryForTest.computerAutoScreenshot, isFalse);
      expect(runner.registryForTest.computerShotSettleMs, 100);
      expect(runner.registryForTest.computerShotMaxEdge, 2560);
      expect(
        runner.registryForTest.computerBlockedApps,
        ['1Password', 'Bitwarden'],
      );
      // 空列表恢复默认（null）。
      await settings.setString('computerBlockedApps', '  ');
      runner.loadSettings(settings);
      expect(runner.computerBlockedApps, isNull);
    });

    test('执行前同步执行层：自动截图开关即时生效', () async {
      final dir = await Directory.systemTemp.createTemp('cv-settings-');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final registry = ToolRegistry(gate: _autoGate())
        ..approveComputer = ApprovalAction.auto
        ..computerAutoScreenshot = false;
      _stubComputer(registry.computerToolsForTest, <String>[]);
      final r = await registry.executeWithGuards(
        toolName: 'computer_screenshot',
        args: const {},
        mode: AgentMode.agent,
        provider: _provider(),
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 's',
      );
      expect(r?.ok, isTrue, reason: '${r?.output}');
      expect(registry.computerToolsForTest.autoShotAfterAction, isFalse);
      expect(registry.computerToolsForTest.shotMaxEdge,
          AgentComputerTools.defaultShotMaxEdge);
    }, skip: _macOnlySkip);

    test('电脑操控面板含电脑控制分组与 4 个设置键（源码口径）', () {
      final src = File('lib/ui/ide_shell_panels_computer.dart')
          .readAsStringSync();
      expect(src.contains('_ComputerControlSection'), isTrue);
      for (final key in [
        'computerAutoScreenshot',
        'computerShotSettleMs',
        'computerShotMaxEdge',
        'computerBlockedApps',
      ]) {
        expect(src.contains(key), isTrue, reason: key);
      }
      // batch 已入工具清单描述。
      expect(src.contains("'computer_batch'"), isTrue);
    });
  });
}
