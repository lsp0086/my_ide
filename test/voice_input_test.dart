import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/voice_input.dart';
import 'package:my_ide/settings/secret_vault.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// H14 测试替身：拦截有界一次性补全入口，记录调用并按序回放响应。
class _StubAgentClient extends AgentClient {
  _StubAgentClient([List<Stream<AgentStreamEvent>>? responses])
      : _responses = responses ?? const [];

  final List<Stream<AgentStreamEvent>> _responses;
  int calls = 0;
  List<Map<String, dynamic>>? lastMessages;
  int? lastMaxTokens;
  bool disposed = false;

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }

  @override
  Stream<AgentStreamEvent> streamChatBounded({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    required int maxTokens,
    String sessionId = '',
  }) {
    calls++;
    lastMessages = messages;
    lastMaxTokens = maxTokens;
    if (_responses.isEmpty) {
      return const Stream<AgentStreamEvent>.empty();
    }
    return _responses.removeAt(0);
  }
}

/// H14 测试替身：清洗请求一发出即抛错（网络/服务异常路径）。
class _ThrowingAgentClient extends AgentClient {
  _ThrowingAgentClient() : super();

  int calls = 0;

  @override
  Stream<AgentStreamEvent> streamChatBounded({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    required int maxTokens,
    String sessionId = '',
  }) {
    calls++;
    throw Exception('清洗服务不可用');
  }
}

Future<void> _initH14Settings({required bool cleanupOn, bool withModel = true}) async {
  final dir = await Directory.systemTemp.createTemp('voice-h14-vault-');
  SecretVault.setTestSupportDir(dir.path);
  SecretVault.setTestKeychain(available: false);
  SharedPreferences.setMockInitialValues({
    if (cleanupOn) 'voiceDictationLlmCleanup': true,
  });
  final store = await SettingsStore.init();
  if (withModel) {
    await store.saveProviders([
      {
        'id': 'p1',
        'name': 'p1',
        'baseUrl': 'https://x.test',
        'fullUrl': false,
        'token': 'tok',
        'apiStyle': 'openaiCompatible',
        'models': [
          {'id': 'm1', 'enabled': true},
        ],
      },
    ]);
    await store.setActiveModel('p1', 'm1');
  }
}

void _teardownH14() {
  SecretVault.setTestSupportDir(null);
  SecretVault.setTestKeychain(available: null);
}

/// 伪造 whisper CLI：解析 --output_dir 与末位 wav 路径，向产物 .txt 写入
/// [transcript] 后以 0 退出（模拟真实 whisper stdout 只吐日志、结果在产物）。
Future<File> _writeFakeWhisper(String dirPath, String transcript) async {
  final exe = File('$dirPath/fake-whisper-clean');
  await exe.writeAsString('''
#!/bin/sh
out=""
wav=""
prev=""
for a in "\$@"; do
  if [ "\$prev" = "--output_dir" ]; then out="\$a"; fi
  wav="\$a"
  prev="\$a"
done
stem="\$(basename "\$wav")"
stem="\${stem%.*}"
printf '%s' '$transcript' > "\$out/\$stem.txt"
''');
  await Process.run('chmod', ['+x', exe.path]);
  return exe;
}

Future<File> _writeWav(String dirPath) async {
  final wav = File('$dirPath/probe.wav');
  await wav.writeAsBytes(const [0, 1, 2, 3]);
  return wav;
}

void main() {
  group('whisper CLI 可用性探测（听写入口诚实态）', () {
    test('PATH 命中任一候选即 true（whisper 未装、faster-whisper 装了）', () async {
      VoiceInput.setWhisperAvailableForTest(null);
      final probed = <String>[];
      final ok = await VoiceInput.isWhisperAvailable(
        probeForTest: (exe) async {
          probed.add(exe);
          return exe == 'faster-whisper';
        },
      );
      expect(ok, isTrue);
      expect(probed, ['whisper', 'faster-whisper'],
          reason: '按 tryLocalWhisper 候选顺序探测，命中即止');
    });

    test('两个候选都未命中：false（fail-closed，入口置灰+安装引导）', () async {
      VoiceInput.setWhisperAvailableForTest(null);
      final ok = await VoiceInput.isWhisperAvailable(
        probeForTest: (exe) async => false,
      );
      expect(ok, isFalse);
    });

    test('缓存命中：二次探测不再调 probe（静态缓存防每帧起进程）', () async {
      VoiceInput.setWhisperAvailableForTest(null);
      var calls = 0;
      await VoiceInput.isWhisperAvailable(probeForTest: (exe) async {
        calls++;
        return calls == 1; // whisper 命中
      });
      calls = 0;
      final ok = await VoiceInput.isWhisperAvailable(
        probeForTest: (exe) async {
          calls++;
          return false; // 若再探测会翻面——验证缓存短路
        },
      );
      expect(ok, isTrue, reason: '进程内缓存可用性结果');
      expect(calls, 0);
    });

    test('真实 PATH 探测（未注入）：不抛错，返回布尔', () async {
      VoiceInput.setWhisperAvailableForTest(null);
      final ok = await VoiceInput.isWhisperAvailable();
      expect(ok, isA<bool>());
    });

    test('UI 契约：麦克风键按 _whisperAvailable 置灰 + 安装引导', () {
      final chat = File('lib/ui/ide_shell_chat.dart').readAsStringSync();
      expect(chat.contains('VoiceInput.isWhisperAvailable()'), isTrue,
          reason: '点击听写前置探测 whisper 可用性');
      expect(chat.contains('_showWhisperInstallGuide'), isTrue,
          reason: '不可用时弹安装引导（pip install openai-whisper 等）');
      final build = File('lib/ui/ide_shell_chat_build.dart').readAsStringSync();
      expect(build.contains('_whisperAvailable == false'), isTrue,
          reason: '麦克风键未安装时置灰');
      expect(build.contains('录音中'), isTrue,
          reason: '录音中有显眼提示条');
    });
  });

  group('语音输入超时杀进程', () {
    test('短超时返回超时错误且残留进程被杀', () async {
      if (Platform.isWindows) return;
      final dir = await Directory.systemTemp.createTemp('voice-input-');
      addTearDown(() async {
        try {
          if (await dir.exists()) await dir.delete(recursive: true);
        } catch (_) {}
      });
      final wav = File('${dir.path}/probe.wav');
      await wav.writeAsBytes(const [0, 1, 2, 3]);
      // 假 whisper：忽略 TERM 后 exec 变身 sleep 常驻，模拟转写卡死且
      // 阻塞 SIGTERM（trap '' TERM 对 SIGTERM 置 SIG_IGN，exec 后仍继承，
      // 仅发 TERM 收不掉——必须升 SIGKILL）。exec 后进程同 PID 即 sleep，
      // 产品侧 kill 直接命中，不留孤儿。
      // pgrep 唯一标识：exec sleep 的唯一时长号（31337）——复制 /bin/sleep
      // 改名的旧做法在 busybox 版 coreutils 上按 argv[0] 查 applet 会直接
      // 报 unknown program（CI runner 实测复现），不可用。
      final fakeExe = File('${dir.path}/fake-whisper');
      await fakeExe.writeAsString(
        "#!/bin/sh\ntrap '' TERM\nexec sleep 31337\n",
      );
      await Process.run('chmod', ['+x', fakeExe.path]);

      final (success, message) = await VoiceInput.tryLocalWhisper(
        wav.path,
        timeout: const Duration(milliseconds: 300),
        whisperExeForTest: fakeExe.path,
      );
      // 首选超时后会试 faster-whisper（未安装，ProcessException 跳过），
      // 最终文案为超时失败。关键断言：忽略 TERM 的残留 sleep 必须被
      // SIGKILL 收掉，不得成孤儿。
      expect(success, isFalse);
      expect(message, contains('转写超时'));
      // TERM → grace(2s) → KILL 收敛路径需要数秒；给足收尸时间再断言。
      await Future<void>.delayed(const Duration(seconds: 5));
      final ps = await Process.run('pgrep', ['-f', 'sleep 31337']);
      expect(
        '${ps.stdout}'.trim(),
        isEmpty,
        reason: '超时 whisper 进程必须被 TERM→KILL 升级收尸杀掉',
      );
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('H14 语音转写 LLM 清洗', () {
    test('开关开启：转写先经 LLM 清洗，清洗结果替代原文返回', () async {
      await _initH14Settings(cleanupOn: true);
      addTearDown(_teardownH14);
      final dir = await Directory.systemTemp.createTemp('voice-h14-');
      addTearDown(() async {
        try {
          if (await dir.exists()) await dir.delete(recursive: true);
        } catch (_) {}
      });
      final wav = await _writeWav(dir.path);
      final whisperExe =
          await _writeFakeWhisper(dir.path, '嗯 这个就是原始转写');
      final stub = _StubAgentClient([
        Stream<AgentStreamEvent>.fromIterable([
          AgentStreamEvent(content: '这是清洗后的规范文本。'),
          AgentStreamEvent(done: true),
        ]),
      ]);

      // 管道入口：转写成功后清洗，返回值即调用方要插入编辑器的文本。
      final (success, text) = await VoiceInput.tryLocalWhisperCleaned(
        wav.path,
        timeout: const Duration(seconds: 10),
        whisperExeForTest: whisperExe.path,
        llmClient: stub,
      );

      expect(success, isTrue);
      expect(text, '这是清洗后的规范文本。');
      expect(stub.calls, 1);
      // 输出上限按转写长度钳到下限 512（9 rune * 3 = 27 → 512）。
      expect(stub.lastMaxTokens, 512);
      // prompt 携带原始转写，不丢用户输入。
      final prompt = stub.lastMessages!.first['content'] as String;
      expect(prompt, contains('嗯 这个就是原始转写'));
    });

    test('清洗失败（请求抛错）：回退原文不抛出', () async {
      await _initH14Settings(cleanupOn: true);
      addTearDown(_teardownH14);
      final stub = _ThrowingAgentClient();
      final out = await VoiceTranscriptCleaner.cleanIfEnabled(
        '原始转写文本',
        client: stub,
      );
      expect(out, '原始转写文本');
      expect(stub.calls, 1);
    });

    test('清洗失败（LLM 空输出）：管道回退原文', () async {
      await _initH14Settings(cleanupOn: true);
      addTearDown(_teardownH14);
      final dir = await Directory.systemTemp.createTemp('voice-h14-');
      addTearDown(() async {
        try {
          if (await dir.exists()) await dir.delete(recursive: true);
        } catch (_) {}
      });
      final wav = await _writeWav(dir.path);
      final whisperExe = await _writeFakeWhisper(dir.path, '嗯 原始转写');
      // 无回放响应 → stub 回空流，清洗输出为空。
      final stub = _StubAgentClient();

      final (success, text) = await VoiceInput.tryLocalWhisperCleaned(
        wav.path,
        timeout: const Duration(seconds: 10),
        whisperExeForTest: whisperExe.path,
        llmClient: stub,
      );

      expect(success, isTrue);
      expect(text, '嗯 原始转写');
      expect(stub.calls, 1);
    });

    test('清洗超时：短超时（生产 8s，测试注入）回退原文', () async {
      await _initH14Settings(cleanupOn: true);
      addTearDown(_teardownH14);
      // 永不产出事件也永不结束的流——模拟清洗服务挂起。
      final stub = _StubAgentClient([
        StreamController<AgentStreamEvent>().stream,
      ]);
      final out = await VoiceTranscriptCleaner.cleanIfEnabled(
        '超时前保留的原文',
        client: stub,
        timeoutForTest: const Duration(milliseconds: 80),
      );
      expect(out, '超时前保留的原文');
      expect(stub.calls, 1);
    });

    test('开关关闭：零 LLM 调用，原文直通', () async {
      await _initH14Settings(cleanupOn: false);
      addTearDown(_teardownH14);
      final dir = await Directory.systemTemp.createTemp('voice-h14-');
      addTearDown(() async {
        try {
          if (await dir.exists()) await dir.delete(recursive: true);
        } catch (_) {}
      });
      final wav = await _writeWav(dir.path);
      final whisperExe = await _writeFakeWhisper(dir.path, '原始转写文本');
      final stub = _StubAgentClient();

      final (success, text) = await VoiceInput.tryLocalWhisperCleaned(
        wav.path,
        timeout: const Duration(seconds: 10),
        whisperExeForTest: whisperExe.path,
        llmClient: stub,
      );

      expect(success, isTrue);
      expect(text, '原始转写文本');
      expect(stub.calls, 0);
    });

    test('开关开启但未配置供应商/模型：零调用回退原文', () async {
      await _initH14Settings(cleanupOn: true, withModel: false);
      addTearDown(_teardownH14);
      final stub = _StubAgentClient();
      final out = await VoiceTranscriptCleaner.cleanIfEnabled(
        '没有模型时的原文',
        client: stub,
      );
      expect(out, '没有模型时的原文');
      expect(stub.calls, 0);
    });

    test('A3：外部注入 client 不被清洗流程释放，且自建路径 finally dispose', () async {
      await _initH14Settings(cleanupOn: true);
      addTearDown(_teardownH14);
      final stub = _StubAgentClient();
      await VoiceTranscriptCleaner.cleanIfEnabled('外部注入的原文', client: stub);
      expect(stub.calls, 1);
      expect(stub.disposed, isFalse, reason: '外部实例由调用方自管生命周期');
      // 自建路径（client=null）释放内建 AgentClient：源码口径锁定
      // try/finally dispose，防 http.Client 连接池泄漏。
      final src = File('lib/ai/voice_input.dart').readAsStringSync();
      expect(src.contains('if (owned) cleaner.dispose();'), isTrue);
      expect(src.contains('void dispose()'), isTrue);
    });
  });

}
