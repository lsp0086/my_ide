import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart' show TextEditingController;
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/voice_dictation.dart';

/// 规则2 #1：语音听写接线（库早已实现，本轮补依赖/权限/入口/编排）。
/// 用 FakeVoiceRecorder 驱动全链路，不触真麦、不触 record 平台通道。
class FakeVoiceRecorder implements VoiceRecorder {
  FakeVoiceRecorder({this.permission = true});
  bool permission;
  bool started = false;
  bool stopped = false;
  bool disposed = false;
  String? wavPath;

  @override
  Future<bool> start() async {
    if (!permission) return false;
    started = true;
    // 造一个真实临时文件，让"停后转写"链路拿到非空路径。
    wavPath = '${Directory.systemTemp.path}/fake_dictation.wav';
    File(wavPath!).writeAsStringSync('RIFFfake');
    return true;
  }

  @override
  Future<String?> stop() async {
    if (!started) return null;
    stopped = true;
    final path = wavPath;
    try {
      File(path!).deleteSync();
    } catch (_) {}
    return path;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

void main() {
  group('applyVoiceTranscript：转写结果进输入框', () {
    test('成功且正文非空：追加到末尾（补一个分隔空格）', () {
      final c = TextEditingController(text: '修一下崩溃');
      final hint = applyVoiceTranscript(c, (true, '顺便补个测试'));
      expect(hint, isNull);
      expect(c.text, '修一下崩溃 顺便补个测试');
      expect(c.selection.baseOffset, c.text.length);
    });

    test('输入框为空：直接填入（不加前导空格）', () {
      final c = TextEditingController();
      applyVoiceTranscript(c, (true, '第一段文本'));
      expect(c.text, '第一段文本');
    });

    test('成功但转写为空：不动作、无提示', () {
      final c = TextEditingController(text: '原文');
      final hint = applyVoiceTranscript(c, (true, '   '));
      expect(hint, isNull);
      expect(c.text, '原文');
    });

    test('失败：不动正文，返回友好提示文案', () {
      final c = TextEditingController(text: '原文');
      final hint = applyVoiceTranscript(
        c,
        (false, '本机未找到可用的 whisper / faster-whisper 命令行工具'),
      );
      expect(hint, contains('whisper'));
      expect(c.text, '原文', reason: '失败不得污染输入框');
    });
  });

  group('VoiceDictation：录音/停止转写编排', () {
    test('开始→停止→转写全链路（fake 转写函数收到 wav 路径）', () async {
      final rec = FakeVoiceRecorder();
      var transcribedPath = '';
      final dictation = VoiceDictation(
        recorder: rec,
        transcribe: (path) async {
          transcribedPath = path;
          return (true, '转写结果');
        },
      );

      final started = await dictation.toggle();
      expect(started.$1, isTrue, reason: '开始成功返回 (true, "")');
      expect(dictation.recording, isTrue);

      final outcome = await dictation.toggle();
      expect(rec.stopped, isTrue);
      expect(dictation.recording, isFalse);
      expect(dictation.transcribing, isFalse);
      expect(outcome, (true, '转写结果'));
      expect(transcribedPath, rec.wavPath);
    });

    test('权限拒否：不进入录音态并给出错误提示', () async {
      final rec = FakeVoiceRecorder(permission: false);
      final dictation = VoiceDictation(
        recorder: rec,
        transcribe: (path) async => (true, 'x'),
      );
      final outcome = await dictation.toggle();
      expect(outcome.$1, isFalse);
      expect(outcome.$2, contains('麦克风权限'));
      expect(dictation.recording, isFalse);
      expect(rec.started, isFalse);
    });

    test('转写中重复 toggle：返回"正在转写"提示，不重入', () async {
      final rec = FakeVoiceRecorder();
      final gate = Completer<bool>();
      final dictation = VoiceDictation(
        recorder: rec,
        transcribe: (path) async {
          await gate.future;
          return (true, 'ok');
        },
      );
      await dictation.toggle(); // 开始录音
      final stopping = dictation.toggle(); // 停止 → 进入转写（挂起）
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(dictation.transcribing, isTrue);
      final reentrant = await dictation.toggle();
      expect(reentrant.$2, contains('正在转写'));
      gate.complete(true);
      expect((await stopping).$1, isTrue);
    });

    test('dispose 释放 recorder 句柄', () async {
      final rec = FakeVoiceRecorder();
      final dictation = VoiceDictation(recorder: rec);
      await dictation.dispose();
      expect(rec.disposed, isTrue);
    });
  });

  // 2026-12-01：明确取消路径（与"停止即转写"区分）。
  group('VoiceDictation：取消录音（丢弃不转写）', () {
    test('cancel：停止录音 + 丢弃音频，不调转写函数', () async {
      final rec = FakeVoiceRecorder();
      var transcribeCalls = 0;
      final dictation = VoiceDictation(
        recorder: rec,
        transcribe: (path) async {
          transcribeCalls++;
          return (true, '不该被转写');
        },
      );
      await dictation.toggle(); // 开始录音
      expect(dictation.recording, isTrue);

      final cancelled = await dictation.cancel();
      expect(cancelled, isTrue);
      expect(rec.stopped, isTrue);
      expect(dictation.recording, isFalse);
      expect(dictation.transcribing, isFalse);
      expect(transcribeCalls, 0, reason: '取消不得触发 whisper 转写');
    });

    test('未在录音时 cancel 返回 false（调用方可忽略）', () async {
      final rec = FakeVoiceRecorder();
      final dictation = VoiceDictation(recorder: rec);
      expect(await dictation.cancel(), isFalse);
    });
  });

  // 2026-12-01：录音状态 UI 契约（计时/取消钮/转写中反馈）。
  group('录音状态 UI 源码契约', () {
    String readLib(String relPath) {
      var out = File('lib/$relPath').readAsStringSync();
      final base = File('lib/$relPath').parent;
      final stem = relPath.split('/').last.replaceAll('.dart', '');
      for (final f in base.listSync().whereType<File>().toList()
        ..sort((a, b) => a.path.compareTo(b.path))) {
        final name = f.uri.pathSegments.last;
        if (name.startsWith('${stem}_') && name.endsWith('.dart')) {
          out += f.readAsStringSync();
        }
      }
      return out;
    }

    test('输入区：录音计时 + 取消钮 + 转写中反馈', () {
      final build = readLib('ui/ide_shell_chat_build.dart');
      expect(build.contains('_formatVoiceElapsed'), isTrue,
          reason: '录音中显示 mm:ss 计时');
      expect(build.contains('取消语音输入（不转写）'), isTrue,
          reason: '明确的取消入口（tooltip）');
      expect(build.contains('_cancelVoiceInput'), isTrue,
          reason: '取消按钮接 state 的取消方法');
      expect(build.contains('转写中…'), isTrue,
          reason: '转写态有可见反馈');
      final chat = readLib('ui/ide_shell_chat.dart');
      expect(chat.contains('_voiceTicker'), isTrue,
          reason: '计时器周期性重建输入区');
      expect(chat.contains('_stopVoiceTicker()'), isTrue,
          reason: 'dispose/停止路径停表，无悬挂 timer');
    });
  });
}