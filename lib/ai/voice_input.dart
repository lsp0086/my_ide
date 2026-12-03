import 'dart:async';

import 'dart:io';

import 'agent_client.dart';
import 'provider_config.dart' show AiModelOption, AiProviderConfig;
import 'process_launch.dart';
import 'remote_channel.dart' show clipRunes;
import '../settings/settings_store.dart';

/// 语音输入：尝试调用本机 whisper / faster-whisper CLI，不新增依赖。
/// CLI 不存在或失败时返回友好提示，由调用方展示。
class VoiceInput {
  /// 尝试用本机 whisper CLI 转写 [wavPath]。
  /// 成功返回 (true, 文本)，失败返回 (false, 友好提示)。
  /// [timeout] 单条命令转写超时，默认 120s（C16：提为可选参数）。
  ///
  /// C16 失败区分：命令不在 PATH（ProcessException）保持「未找到命令」
  /// 安装提示；其他失败（非零退出/超时等）返回带退出码与 stderr 摘要
  /// （≤200 字）的具体错误文案，不再一律谎报「未找到命令」。
  /// [whisperExeForTest] 测试钩子：覆盖首选候选的可执行路径
  /// （默认 `whisper` 走 PATH 查找，测试传入临时假脚本绝对路径）。
  static Future<(bool, String)> tryLocalWhisper(
    String wavPath, {
    Duration timeout = const Duration(seconds: 120),
    String? whisperExeForTest,
  }) async {
    final f = File(wavPath);
    if (!await f.exists()) {
      return (false, '音频文件不存在：$wavPath');
    }
    // C16：whisper 产物落一次性系统临时目录，转录后读取并整体删除，
    // 不再向当前工作目录残留 <音频名>.txt。
    final outputDir = await Directory.systemTemp.createTemp('voice_input');
    try {
      // （可执行名, 参数, 是否从产物文件读结果）。whisper 的 stdout 多为
      // 进度日志，真结果在 --output_dir 下的 .txt；faster-whisper 直接打 stdout。
      final candidates = <(String, List<String>, bool)>[
        (
          whisperExeForTest ?? 'whisper',
          [
            '--model', 'base', '--language', 'Chinese',
            '--output_format', 'txt', '--output_dir', outputDir.path,
          ],
          true,
        ),
        ('faster-whisper', ['--model', 'base'], false),
      ];
      // C16：最近一次「真实失败」摘要；全候选都 ProcessException（未安装）
      // 时保持旧「未找到命令」文案。
      String? failureDetail;
      for (final (exe, args, fromFile) in candidates) {
        Process? process;
        try {
          // S2-4：持句柄启动替代 Process.run(...).timeout——后者超时只丢弃
          // future，底层 whisper 进程继续常驻孤儿。现超时先 kill 再收尸。
          // Windows 直起 .sh 会 "%1 is not a valid Win32 application"——经
          // resolveScriptLauncher 走 bash（用户配置的 whisper 若为
          // shell 脚本，Windows 上同样可跑）。
          final (launchExe, launchArgs) = resolveScriptLauncher(exe);
          process = await Process.start(
            launchExe,
            [...launchArgs, ...args, wavPath],
          );
          final stdoutFuture =
              process.stdout.transform(const SystemEncoding().decoder).join();
          final stderrFuture =
              process.stderr.transform(const SystemEncoding().decoder).join();
          int exitCode;
          try {
            exitCode = await process.exitCode.timeout(timeout);
          } on TimeoutException {
            // R18-07：TERM 后短 grace 未退出升 SIGKILL——whisper 忽略/阻塞
            // SIGTERM（trap '' TERM 等）时只发 TERM 的收尸失败成孤儿。
            await _reap(process);
            // 杀后收尸/丢弃输出，避免僵尸与流挂死（有限等待，不阻塞）。
            try {
              await Future.wait([stdoutFuture, stderrFuture])
                  .timeout(const Duration(seconds: 5));
            } catch (_) {}
            rethrow;
          }
          final out = await stdoutFuture;
          final err = await stderrFuture;
          final result = ProcessResult(process.pid, exitCode, out, err);
          process = null;
          if (result.exitCode == 0) {
            var text = '${result.stdout}'.trim();
            if (fromFile) {
              try {
                final artifact = File(_artifactPath(wavPath, outputDir.path));
                if (await artifact.exists()) {
                  text = (await artifact.readAsString()).trim();
                }
              } catch (_) {}
            }
            return (true, text.isEmpty ? '（识别结果为空）' : text);
          }
          // C16：非零退出——记录带退出码与 stderr 摘要（≤200 字）的具体错误。
          failureDetail = '${exe.trim()} 退出码 ${result.exitCode}：'
              '${_stderrBrief('${result.stderr}')}';
        } on TimeoutException {
          failureDetail = '转写超时（超过 ${timeout.inSeconds}s）';
        } on ProcessException {
          // 命令不在 PATH（未安装）：继续尝试下一候选，最后统一提示安装。
        } catch (e) {
          failureDetail = '$e';
        } finally {
          // 兜底收尸：启动成功但 exitCode 前抛错（如解码）时杀掉残留进程。
          // R18-07：同样走 TERM→grace→KILL 升级收尸，防阻塞 TERM 成孤儿。
          final pending = process;
          if (pending != null) {
            await _reap(pending);
          }
        }
      }
      if (failureDetail != null) {
        return (
          false,
          '语音转写失败：$failureDetail。请检查音频格式后重试，或改用文本输入。'
        );
      }
      return (
        false,
        '本机未找到可用的 whisper / faster-whisper 命令行工具，'
            '请安装后重试（pip install openai-whisper），或改用文本输入。'
      );
    } finally {
      // C16：临时目录（含 whisper 产物 .txt）整体删除，不留垃圾文件。
      try {
        await outputDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// R18-07：TERM 后短 grace（2s）未退出升 SIGKILL 的收尸——先发 SIGTERM，
  /// 宽限内未退出（whisper 阻塞/忽略 TERM）再升 SIGKILL，最后有限等待
  /// 彻底收尸（exitCode 收敛）。任一步抛错均吞掉保底，不掩盖原失败原因。
  static Future<void> _reap(
    Process process, {
    Duration grace = const Duration(seconds: 2),
  }) async {
    try {
      process.kill();
    } catch (_) {}
    try {
      await process.exitCode.timeout(grace);
      return;
    } catch (_) {}
    try {
      process.kill(ProcessSignal.sigkill);
    } catch (_) {}
    try {
      await process.exitCode.timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  /// C16：whisper 产物路径——<临时目录>/<音频去扩展名>.txt。
  static String _artifactPath(String wavPath, String dirPath) {
    final sep = Platform.pathSeparator;
    final base = wavPath.split('\\').last.split('/').last;
    final dot = base.lastIndexOf('.');
    final stem = dot > 0 ? base.substring(0, dot) : base;
    return '$dirPath$sep$stem.txt';
  }

  /// C16：stderr 摘要压成单行并按 rune 截到 200 字。
  static String _stderrBrief(String stderr, {int maxRunes = 200}) {
    final oneLine = stderr.replaceAll(RegExp(r'\s+'), ' ').trim();
    return clipRunes(oneLine, maxRunes);
  }

  /// 本机 whisper / faster-whisper CLI 可用性探测（候选名与
  /// [tryLocalWhisper] 一致）。UI 侧听写入口据此切"诚实态"：未安装时
  /// 麦克风键置灰并给出安装引导，不再"录完音才失败"。
  /// 结果按进程缓存（UI 每帧都可能查）；[probeForTest] 测试钩子覆写
  /// 探测实现，避免依赖机器环境。
  /// 实现为纯 Dart PATH 目录扫描而非起 which/where 进程：面板挂载即触发
  /// 探测，widget 测试的假异步区里 Process.run（及其内部看门狗 Timer）
  /// 于用例结束前不回收，触发 "Timer is still pending even after the
  /// widget tree was disposed" 断言失败（2026-12-03 回归教训：UI 后台
  /// 探测零进程零定时器）。目录扫描与 which 语义等价（存在 + POSIX 可
  /// 执行位），且同步完成、无事件循环依赖。
  static bool? _whisperAvailable;

  static Future<bool> isWhisperAvailable({
    Future<bool> Function(String exe)? probeForTest,
  }) async {
    final cached = _whisperAvailable;
    if (cached != null) return cached;
    bool found;
    if (probeForTest != null) {
      found = await probeForTest('whisper') ||
          await probeForTest('faster-whisper');
    } else {
      found = _onPath(const ['whisper', 'faster-whisper']);
    }
    return _whisperAvailable = found;
  }

  /// PATH 扫描候选可执行名：任一目录命中即返回 true。
  static bool _onPath(List<String> names) {
    final path = Platform.environment['PATH'] ?? '';
    if (path.isEmpty) return false;
    final sep = Platform.isWindows ? ';' : ':';
    for (final dir in path.split(sep)) {
      if (dir.isEmpty) continue;
      for (final name in names) {
        if (_executableIn(dir, name)) return true;
      }
    }
    return false;
  }

  /// 单目录单候选：文件存在且可执行（POSIX 查任一执行位；Windows 按
  /// PATHEXT 习惯补扩展名，存在即可）。探测异常一律按未找到
  /// （fail-closed：宁可置灰引导安装，不可点击后必失败）。
  static bool _executableIn(String dir, String name) {
    final candidates = Platform.isWindows
        ? [name, ...const ['.exe', '.bat', '.cmd'].map((e) => '$name$e')]
        : [name];
    for (final c in candidates) {
      try {
        final f = File('$dir${Platform.pathSeparator}$c');
        if (!f.existsSync()) continue;
        if (Platform.isWindows) return true;
        if (f.statSync().mode & 0x111 != 0) return true;
      } catch (_) {}
    }
    return false;
  }

  /// 测试钩子：重置可用性缓存（各用例注入不同探测结果，避免静态缓存
  /// 跨用例串味）；生产代码不调用。
  static void setWhisperAvailableForTest(bool? value) =>
      _whisperAvailable = value;

  /// H14：转写 + 可选 LLM 清洗管道入口。
  /// 先走 [tryLocalWhisper]；转写成功且设置开关开启时经
  /// [VoiceTranscriptCleaner.cleanIfEnabled] 清洗为可直接粘贴的规范文本，
  /// 开关关闭/清洗失败一律回退原文（不阻塞转写结果进编辑器）。
  static Future<(bool, String)> tryLocalWhisperCleaned(
    String wavPath, {
    Duration timeout = const Duration(seconds: 120),
    String? whisperExeForTest,
    AgentClient? llmClient,
  }) async {
    final (ok, text) = await tryLocalWhisper(
      wavPath,
      timeout: timeout,
      whisperExeForTest: whisperExeForTest,
    );
    if (!ok) return (false, text);
    final cleaned = await VoiceTranscriptCleaner.cleanIfEnabled(
      text,
      client: llmClient,
    );
    return (true, cleaned);
  }
}

/// H14：语音转写 LLM 清洗（对标 VS Code Copilot dictation llmCleanup）。
/// 设置开关（voiceDictationLlmCleanup）默认关；模型与供应商复用当前
/// 会话主模型（与 inline 补全同口径，不另配模型）。
class VoiceTranscriptCleaner {
  VoiceTranscriptCleaner({AgentClient? client})
      : _client = client ?? AgentClient();

  final AgentClient _client;

  /// 单次清洗请求超时：超过即放弃清洗，回退原文（不阻塞听写链路）。
  /// H14 定 8s——听写清洗是轻量一次性补全，久等不如直通原文。
  static const Duration timeout = Duration(seconds: 8);

  /// 清洗管道：开关关闭 → 原文；无可用供应商/模型 → 原文；
  /// 请求失败/超时/输出为空 → 原文。任何路径都不抛错。
  /// [timeoutForTest] 测试钩子：覆写清洗超时（生产恒为 [timeout]）。
  static Future<String> cleanIfEnabled(
    String transcript, {
    AgentClient? client,
    Duration? timeoutForTest,
  }) async {
    final settings = SettingsStore.maybeInstance;
    if (settings == null || !settings.voiceDictationLlmCleanup) {
      return transcript;
    }
    final resolved = _resolveModel(settings);
    if (resolved == null) return transcript;
    // A3：自建实例 try/finally 释放——client 为 null（生产听写路径默认
    // 不传 llmClient）时构造的 AgentClient 内含 http.Client，此前每次
    // 清洗泄漏一个连接池/keep-alive 套接字，长期听写句柄累积。
    final cleaner = VoiceTranscriptCleaner(client: client);
    final owned = client == null;
    try {
      final cleaned = await cleaner.clean(
        transcript: transcript,
        provider: resolved.provider,
        model: resolved.model,
        timeout: timeoutForTest ?? timeout,
      );
      final trimmed = cleaned.trim();
      return trimmed.isEmpty ? transcript : trimmed;
    } catch (_) {
      return transcript;
    } finally {
      if (owned) cleaner.dispose();
    }
  }

  /// A3：释放自建 AgentClient 持有的 http.Client（外部注入实例由调用方
  /// 自管生命周期，不在此释放）。
  void dispose() {
    _client.dispose();
  }

  /// 调一次 LLM 清洗。prompt 要求输出可直接粘贴的规范文本：
  /// 补标点/分段、去口语填充词（嗯/呃/然后然后）、保留专有名词与技术术语、
  /// 不加解释不加围栏。多行输出按原样保留（列表/段落粘进编辑器仍可用）。
  /// [timeout] 默认类级 8s：清洗是转写后的附加步骤，超时即弃，原文直通。
  Future<String> clean({
    required String transcript,
    required AiProviderConfig provider,
    required AiModelOption model,
    Duration timeout = VoiceTranscriptCleaner.timeout,
  }) async {
    final reply = StringBuffer();
    // H14：走有界一次性补全入口（与 MCP sampling 同通道）——输出上限按
    // 转写长度给余量（清洗只补标点去填充词，不扩写），钳在 [512, 4096]。
    final maxTokens = (transcript.runes.length * 3).clamp(512, 4096);
    final events = _client.streamChatBounded(
      provider: provider,
      model: model,
      messages: [
        {'role': 'user', 'content': _buildPrompt(transcript)},
      ],
      maxTokens: maxTokens,
    );
    final timed = events.timeout(
      timeout,
      onTimeout: (sink) => sink.close(),
    );
    await for (final event in timed) {
      if (event.content != null) reply.write(event.content);
      if (event.done) break;
    }
    return _sanitize(reply.toString());
  }

  /// 解析当前供应商 + 模型（与 code_editor_inline._inlineProvidersFor
  /// 同口径；无配置/无启用模型返回 null）。
  static ({AiProviderConfig provider, AiModelOption model})? _resolveModel(
    SettingsStore settings,
  ) {
    try {
      final activeId = settings.activeProviderId;
      if (activeId == null || activeId.isEmpty) return null;
      final raw = settings.providersRaw;
      for (final entry in raw) {
        final provider = AiProviderConfig.fromJson(entry);
        if (provider.id != activeId) continue;
        final modelId = settings.activeModelId;
        if (modelId == null || modelId.isEmpty) return null;
        for (final m in provider.models) {
          if (m.id == modelId) return (provider: provider, model: m);
        }
        return null;
      }
    } catch (_) {}
    return null;
  }

  static String _buildPrompt(String transcript) {
    return '''你在清理一段语音听写的原始转写文本。把它整理成可直接粘贴进文档/代码注释的规范文本。

规则：
- 去掉口语填充词（嗯、呃、然后然后、那个等）与重复啰嗦表达
- 补全标点，按语义分段；语气保持原意，不增删事实内容
- 专有名词、技术术语、代码标识符按听写上下文写成合理拼写（如"达特"→Dart）
- 只输出整理后的文本本身：不要解释、不要 markdown 代码围栏、不要前后缀说明

【原始转写】
$transcript''';
  }

  /// 清洗模型输出：去围栏/首尾空白（模型偶尔无视"不要围栏"指令）。
  static String _sanitize(String raw) {
    var s = raw.trim();
    if (s.startsWith('```')) {
      final firstNl = s.indexOf('\n');
      if (firstNl > 0) s = s.substring(firstNl + 1);
      final lastFence = s.lastIndexOf('```');
      if (lastFence > 0) s = s.substring(0, lastFence);
      s = s.trim();
    }
    return s;
  }
}
