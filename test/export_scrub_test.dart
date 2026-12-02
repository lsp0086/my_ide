import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/export_scrub.dart';

/// 规则1 #15：markdown 导出口径与会话回放 HTML 对齐——密钥脱敏 +
/// token 计数剥除单点维护（export_scrub），杜绝"回放已剥 token、
/// markdown 原样落盘"的两口径不一致。
void main() {
  test('token 计数剥除：计数类文本统一占位', () {
    expect(
      stripExportTokenCounts('本轮消耗 1.2k tokens'),
      contains('tokens 已略'),
    );
    expect(
      stripExportTokenCounts('↑ 350 tokens'),
      isNot(contains('350')),
    );
    expect(
      stripExportTokenCounts('合计 2.5M Token'),
      contains('tokens 已略'),
    );
    // 非计数文本原样保留。
    expect(stripExportTokenCounts('这段没有计数'), '这段没有计数');
  });

  test('sanitizeExportText：密钥先脱敏、token 计数后剥除（顺序同回放）', () {
    final out = sanitizeExportText(
      'Authorization: Bearer sk-supersecretvalue123\n'
      'api_key: AKIAEXAMPLEKEY789\n'
      '本轮消耗 1.2k tokens',
    );
    expect(out.contains('sk-supersecretvalue123'), isFalse);
    expect(out.contains('AKIAEXAMPLEKEY789'), isFalse);
    expect(out.contains('tokens 已略'), isTrue);
  });

  test('无敏感内容的普通文本仅剥计数，文案主体保留', () {
    const raw = '标题：重构计划\n耗时 token：420 tokens';
    final out = sanitizeExportText(raw);
    expect(out.contains('标题：重构计划'), isTrue);
    expect(out.contains('420'), isFalse);
    expect(out.contains('tokens 已略'), isTrue);
  });
}