import 'dart:io';

import 'package:flutter/widgets.dart'
    show TextEditingController, TextSelection;
import 'package:record/record.dart';

import '../ai/voice_input.dart';

/// 规则2 #1：语音听写接线——转写库（lib/ai/voice_input.dart 的
/// VoiceInput/VoiceTranscriptCleaner）早已全实现且有单测，但生产零调用：
/// 无录音依赖、无麦克风权限、无 UI 入口。本文件把链路接起来：
/// - [VoiceRecorder] seam：UI/编排不直接依赖 record 包，测试用 fake 驱动；
/// - [VoiceDictation]：开始/停止/转写编排（whisper CLI 不可用时按库既有
///   友好文案提示，不阻塞输入框）；
/// - [applyVoiceTranscript]：转写结果进输入框的纯函数。
abstract class VoiceRecorder {
  /// 开始录音。返回 false=权限拒否/启动失败（调用方转错误态）。
  Future<bool> start();

  /// 停止录音并返回音频文件路径；未在录音返回 null。
  Future<String?> stop();

  /// 释放句柄并清理临时音频。
  Future<void> dispose();
}

/// record 包的 [VoiceRecorder] 实现：wav 落一次性系统临时目录（whisper
/// CLI 直接读；16kHz 单声道为识别最优，whisper 内部仍会重采样兜底）。
class RecordVoiceRecorder implements VoiceRecorder {
  RecordVoiceRecorder([AudioRecorder? recorder]) : _injected = recorder;
  final AudioRecorder? _injected;
  AudioRecorder? _recorder;
  bool _recording = false;
  String? _wavPath;

  /// 惰性取 recorder：AudioRecorder 构造即走平台通道（widget 测试无实现
  /// 会抛 MissingPluginException），故延迟到真正开始录音才创建。
  AudioRecorder get _recorderInstance =>
      _recorder ??= _injected ?? AudioRecorder();

  @override
  Future<bool> start() async {
    if (_recording) return true;
    final recorder = _recorderInstance;
    final granted = await recorder.hasPermission();
    if (!granted) return false;
    final dir = await Directory.systemTemp.createTemp('my_ide_voice');
    _wavPath = '${dir.path}/dictation.wav';
    await recorder.start(
      const RecordConfig(
        encoder: AudioEncoder.wav,
        sampleRate: 16000,
        numChannels: 1,
      ),
      path: _wavPath!,
    );
    _recording = true;
    return true;
  }

  @override
  Future<String?> stop() async {
    if (!_recording) return null;
    _recording = false;
    return await _recorderInstance.stop();
  }

  @override
  Future<void> dispose() async {
    _recording = false;
    await _recorder?.dispose();
    final wav = _wavPath;
    _wavPath = null;
    if (wav != null) {
      // 用完即清：临时目录连同 whisper 可能残留的产物一并删（库侧也会
      // 自建临时目录收尾，这里是录音侧自己的一份）。
      try {
        await Directory(File(wav).parent.path).delete(recursive: true);
      } catch (_) {}
    }
  }
}

/// 转写函数签名（生产默认 [VoiceInput.tryLocalWhisperCleaned]）。
typedef TranscriptFn = Future<(bool, String)> Function(String wavPath);

/// 语音听写编排：录音态 + 转写态 + 错误提示，UI 只读状态、不碰包细节。
class VoiceDictation {
  VoiceDictation({VoiceRecorder? recorder, TranscriptFn? transcribe})
      : _recorder = recorder ?? RecordVoiceRecorder(),
        _transcribe = transcribe ?? VoiceInput.tryLocalWhisperCleaned;
  final VoiceRecorder _recorder;
  final TranscriptFn _transcribe;

  bool recording = false;
  bool transcribing = false;
  String? error;

  /// 切换听写：未在录→开始录音；在录→停止并转写。
  /// 返回 (ok, 文本)：开始成功返回 (true, '')；转写成功返回 (true, 文本)；
  /// 失败（权限/无产物/whisper 不可用）返回 (false, 友好提示)。
  Future<(bool, String)> toggle() async {
    if (transcribing) return (false, '正在转写，请稍候…');
    if (recording) {
      final path = await _recorder.stop();
      recording = false;
      if (path == null) return (false, '录音未产出音频文件');
      transcribing = true;
      try {
        return await _transcribe(path);
      } finally {
        transcribing = false;
        try {
          await File(path).delete();
        } catch (_) {}
      }
    }
    final ok = await _recorder.start();
    if (!ok) {
      error = '麦克风权限不可用或录音启动失败，请检查系统权限后重试';
      return (false, error!);
    }
    recording = true;
    error = null;
    return (true, '');
  }

  /// 取消听写：停止录音并**直接丢弃音频**（不转写、不进输入框）。
  /// 与 toggle 的"停止即转写"区分——用户误开麦或改了主意时一键取消，
  /// 不必等 whisper 白跑一趟。未在录音返回 false（调用方忽略）。
  /// 转写中不可取消（whisper 子进程已在跑，中止语义留待后续）。
  Future<bool> cancel() async {
    if (!recording) return false;
    final path = await _recorder.stop();
    recording = false;
    if (path != null) {
      try {
        await File(path).delete();
      } catch (_) {}
    }
    return true;
  }

  Future<void> dispose() async {
    await _recorder.dispose();
  }
}

/// 转写结果进输入框（纯函数）：成功且非空→追加到正文末尾（已有内容时空
/// 一个分隔空格）；成功但空文本→不动作；失败→返回提示文案由调用方展示。
String? applyVoiceTranscript(
  TextEditingController controller,
  (bool, String) outcome,
) {
  final (ok, text) = outcome;
  if (!ok) return text.trim().isEmpty ? '语音转写失败' : text;
  final trimmed = text.trim();
  if (trimmed.isEmpty) return null;
  final cur = controller.text;
  final sep =
      (cur.isEmpty || cur.endsWith(' ') || cur.endsWith('\n')) ? '' : ' ';
  controller.text = '$cur$sep$trimmed';
  controller.selection = TextSelection.collapsed(
    offset: controller.text.length,
  );
  return null;
}