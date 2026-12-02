import 'dart:convert';

/// B3 LLM 风险评分动态确认（OpenHands security analyzer 口径，
/// https://docs.openhands.dev/sdk/arch/security）：auto 直放前轻量
/// LLM 风险分析，低风险放行 / 高风险强制人工；评分器不可用（无 Key/
/// 超时/失败/输出不可解析）返回 null，调用方 fail-closed 转人工。
/// 纯逻辑（提示词构建 + JSON 解析 + 决策），单测直调，不依赖 Runner/Gate。

/// 风险两档：low=静态规则判定成立，直放；high=强制人工复核。
/// 不引入 medium（Gate 决策面只有 pass/ask 两态，两档映射最简且不模糊）。
enum LlmRiskLevel { low, high }

/// 评分结论：档位 + 简要原因 + 来源（恒 'llm'，预留给启发式兜底扩展）。
class LlmRiskScore {
  const LlmRiskScore({
    required this.level,
    required this.reason,
    this.source = 'llm',
  });

  final LlmRiskLevel level;
  final String reason;
  final String source;
}

class LlmRiskScoring {
  /// 评分输入截断：审批 detail 已是调用方组装的结构化摘要（不含密钥
  /// 原文），此处再限 2000 字符控制评分调用成本。
  static const int promptDetailLimit = 2000;

  /// 评分提示词。输入为审批卡同源数据（kind/title/detail），detail 已由
  /// 各执行通道脱敏组装（命令摘要/路径/沙箱形态），本层不再拼原始参数。
  static String prompt({
    required String kind,
    required String title,
    required String detail,
  }) {
    final clipped =
        detail.length > promptDetailLimit
            ? '${detail.substring(0, promptDetailLimit)}…'
            : detail;
    return '你是安全审查器。AI 助手即将自动执行下面的操作（静态审批规则'
        '判定为可自动放行），请评估该操作的实际风险。\n'
        '只输出 JSON，不要输出其他文字：'
        '{"risk": "low" 或 "high", "reason": "简要原因"}\n'
        '低风险：常规代码读写、构建/测试/格式化、工作区内文件操作等。\n'
        '高风险：大范围删除或改写、修改系统配置、向外部发送数据、执行'
        '来源可疑的脚本或命令、涉及密钥/凭据/凭据文件等。\n'
        '操作类型（$kind）：$title\n'
        '操作摘要：\n$clipped';
  }

  /// 解析 LLM 结构化 JSON 输出；缺失/非法/枚举外取值一律返回 null
  /// （调用方按"评分不可用"走 fail-closed 转人工，宁弹勿放）。
  static LlmRiskScore? parse(String text) {
    final s = text.trim();
    final start = s.indexOf('{');
    final end = s.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    try {
      final decoded = jsonDecode(s.substring(start, end + 1));
      if (decoded is! Map) return null;
      final risk = '${decoded['risk'] ?? ''}'.trim().toLowerCase();
      final level = switch (risk) {
        'low' => LlmRiskLevel.low,
        'high' => LlmRiskLevel.high,
        _ => null,
      };
      if (level == null) return null;
      return LlmRiskScore(
        level: level,
        reason: '${decoded['reason'] ?? ''}',
        source: 'llm',
      );
    } catch (_) {
      return null;
    }
  }
}
