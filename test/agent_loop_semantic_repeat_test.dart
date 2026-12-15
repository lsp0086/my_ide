// E1 Agent 级循环熔断（重复动作语义检测，OpenHands Stuck Detector 口径）：
// - 归一化 normalizeSignature：uuid/ISO 时间戳/长数字串/长十六进制 id 一律
//   换占位符，仅易变标识不同的同型调用归一后相等；短数字参数（行号/偏移）
//   保留目标签差异（不同目标不误判为同型）。
// - 同动作同观测：归一化签名连续 ≥4 次触发（触发前 3 次不触发）。
// - 同动作报错：归一化签名连续 ≥3 次且任一次失败触发；成功交错不触发。
// - 正常多样化流程（换路径/换工具/换短数字参数）不误报。
// - 0=关闭时不做语义判重；已有零进展判重（同指纹完全相同）口径不变。
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart';

/// 构造 read_file 指纹（与 _toolCallFingerprint 同形态：工具名 + args JSON）。
String fp(String path, [Map<String, dynamic> extra = const {}]) {
  final buf = StringBuffer('{"path":"$path"');
  for (final e in extra.entries) {
    buf.write(',"${e.key}":"${e.value}"');
  }
  buf.write('}');
  return 'read_file $buf';
}

void main() {
  group('E1 normalizeSignature 语义归一', () {
    test('uuid/时间戳/长数字串/长十六进制 id 归一后相等', () {
      final a = AgentLoopGuard.normalizeSignature(
        fp('a.txt', {
          'req': '9f8e7d6c-5b4a-4c3d-8e2f-1a0b9c8d7e6f',
          'ts': '2026-12-05T10:00:00Z',
          'seq': '1730000000123',
          'sid': 'a1b2c3d4e5f60718293a4b5c',
        }),
      );
      final b = AgentLoopGuard.normalizeSignature(
        fp('a.txt', {
          'req': '01234567-89ab-cdef-0123-456789abcdef',
          'ts': '2026-12-06T23:59:59+08:00',
          'seq': '1899999999999',
          'sid': '00112233445566778899aabbcc',
        }),
      );
      expect(a, b, reason: '仅易变标识不同的同型调用归一后必须相等');
      expect(a, contains('<id>'));
      expect(a, contains('<ts>'));
      expect(a, contains('<num>'));
      // 工具名与稳定参数原样保留。
      expect(a.startsWith('read_file '), isTrue);
      expect(a, contains('"path":"a.txt"'));
    });

    test('短数字参数（行号/偏移）保留：不同目标不误判为同型', () {
      final a = AgentLoopGuard.normalizeSignature(
        fp('a.txt', {'offset': '1', 'limit': '20'}),
      );
      final b = AgentLoopGuard.normalizeSignature(
        fp('a.txt', {'offset': '2', 'limit': '20'}),
      );
      expect(a, isNot(b), reason: '短数字参数差异必须保留');
      final c = AgentLoopGuard.normalizeSignature(fp('b.txt'));
      expect(AgentLoopGuard.normalizeSignature(fp('a.txt')), isNot(c));
    });
  });

  group('E1 同动作同观测语义重复', () {
    test('归一化后仅易变 id 不同的同型调用连续 ≥4 次触发', () {
      final guard = AgentLoopGuard(threshold: 5);
      // 仅 13 位长数字序列号不同的同型调用（归一化后相等）。
      for (var i = 1; i <= 3; i++) {
        guard.record(fp('a.txt', {'req': '173000000000$i'}));
        expect(guard.semanticRepeatTripped, isFalse, reason: '第 $i 次未达阈值 4');
      }
      guard.record(fp('a.txt', {'req': '1730000000004'}));
      expect(guard.semanticRepeatTripped, isTrue, reason: '第 4 次同型重复触发');
      expect(guard.stuckTripped, isTrue, reason: '闩锁纳入 stuckTripped（提示上报通道）');
      expect(guard.stuckReason, '重复动作循环');
      // 闩锁一次性：继续重复不换文案。
      guard.record(fp('a.txt', {'req': '1730000000005'}));
      expect(guard.stuckReason, '重复动作循环');
    });

    test('同型调用夹杂成功/换参数即重新起算，不误报', () {
      final guard = AgentLoopGuard(threshold: 5);
      guard.record(fp('a.txt', {'req': '1730000000001'}));
      guard.record(fp('a.txt', {'req': '1730000000002'}));
      guard.record(fp('a.txt', {'req': '1730000000003'}));
      // 正常流程：第 4 步换成别的文件（稳定参数不同），计数重新起算。
      guard.record(fp('other.txt'));
      expect(guard.semanticRepeatTripped, isFalse);
      guard.record(fp('a.txt', {'req': '1730000000004'}));
      expect(guard.semanticRepeatTripped, isFalse);
      guard.record(fp('a.txt', {'req': '1730000000005'}));
      expect(guard.semanticRepeatTripped, isFalse, reason: '穿插其它动作后不足 4 连');
    });
  });

  group('E1 同动作反复报错', () {
    test('归一化签名连续 ≥3 次且任一次失败即触发', () {
      final guard = AgentLoopGuard(threshold: 5);
      guard.record(
        fp('a.txt', {'req': '1730000000001'}),
        failed: true,
      );
      expect(guard.repeatErrorTripped, isFalse);
      guard.record(
        fp('a.txt', {'req': '1730000000002'}),
        failed: true,
      );
      expect(guard.repeatErrorTripped, isFalse, reason: '第 2 次未达阈值 3');
      guard.record(
        fp('a.txt', {'req': '1730000000003'}),
        failed: false,
      );
      expect(guard.repeatErrorTripped, isTrue, reason: '任一次失败 + 连续 3 次即触发');
      expect(guard.stuckReason, '重复动作报错');
      expect(guard.stuckTripped, isTrue);
    });

    test('同型重复全部成功只走上报阈值 4，不触发报错阈值 3', () {
      final guard = AgentLoopGuard(threshold: 5);
      for (var i = 1; i <= 3; i++) {
        guard.record(fp('a.txt', {'req': '173000000000$i'}));
      }
      expect(guard.repeatErrorTripped, isFalse, reason: '无失败不触发报错阈值');
    });
  });

  group('E1 不误报与关闭口径', () {
    test('多样化流程（不同路径/不同工具/不同短数字参数）不触发', () {
      final guard = AgentLoopGuard(threshold: 5);
      final seq = <String>[
        fp('a.txt'),
        'read_file {"path":"a.txt","offset":"0"}',
        'read_file {"path":"a.txt","offset":"40"}',
        'search_text {"query":"foo"}',
        'read_file {"path":"b.txt"}',
        'read_file {"path":"c.txt"}',
        'read_file {"path":"d.txt"}',
        'read_file {"path":"e.txt"}',
      ];
      for (final s in seq) {
        guard.record(s);
      }
      expect(guard.stuckTripped, isFalse, reason: '正常推进不得误判卡死');
    });

    test('threshold=0（关闭）不做语义判重', () {
      final off = AgentLoopGuard(threshold: 0);
      for (var i = 1; i <= 6; i++) {
        off.record(fp('a.txt', {'req': '173000000000$i'}), failed: true);
      }
      expect(off.semanticRepeatTripped, isFalse);
      expect(off.repeatErrorTripped, isFalse);
      expect(off.stuckTripped, isFalse);
    });

    test('同指纹完全相同仍占既有零进展文案（E1 不覆盖既有口径）', () {
      final guard = AgentLoopGuard(threshold: 5);
      for (var i = 0; i < 4; i++) {
        guard.record('fp-a');
      }
      expect(guard.stuckNoProgressTripped, isTrue);
      expect(guard.stuckReason, '零进展重复');
      expect(guard.semanticRepeatTripped, isTrue,
          reason: '同指纹亦属同型重复，但文案先占者为零进展');
    });
  });
}