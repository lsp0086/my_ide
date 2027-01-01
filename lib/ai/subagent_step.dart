/// 子 Agent 单步轨迹：Trae「子任务」展开后的步骤清单口径——一步一行，
/// 记该步调用的工具动作、该步自己的思考与正文、以及该步成败。
///
/// 为什么单独成文件：运行时要就地累积（字段可变），落盘/历史由
/// ChatStore 序列化复用同一结构，避免运行时结构与持久化结构两套分叉
/// （此前子 Agent 只有 thought/output 两段平铺，历史里看不到它做过哪几步）。
class SubAgentStep {
  SubAgentStep({
    required this.index,
    this.action = '',
    this.thought = '',
    this.text = '',
    this.status = 'running',
  });

  /// 步序，从 1 起（与运行时"第 N 步"文案同源）。
  final int index;

  /// 该步工具动作摘要，如 `read_file lib/ai/x.dart`；纯文本步为空。
  String action;

  /// 该步思考（reasoning 增量）。
  String thought;

  /// 该步正文（content 增量）。
  String text;

  /// 该步结局：running / ok / fail。
  String status;

  bool get hasTool => action.trim().isNotEmpty;

  /// 该步是否"有内容可展开"：有工具动作、有思考或有正文。
  bool get hasDetail => hasTool || thought.trim().isNotEmpty || text.trim().isNotEmpty;

  /// 折叠预览一行：优先工具动作，其次正文首行，最后思考首行。
  String preview() {
    if (hasTool) return action.trim();
    for (final raw in [text, thought]) {
      for (final line in raw.split('\n')) {
        final t = line.trim();
        if (t.isNotEmpty) return t;
      }
    }
    return '';
  }

  Map<String, dynamic> toJson() => {
    'index': index,
    if (action.isNotEmpty) 'action': action,
    if (thought.isNotEmpty) 'thought': thought,
    if (text.isNotEmpty) 'text': text,
    if (status != 'ok') 'status': status,
  };

  static SubAgentStep? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final index = raw['index'];
    if (index is! int) return null;
    return SubAgentStep(
      index: index,
      action: '${raw['action'] ?? ''}',
      thought: '${raw['thought'] ?? ''}',
      text: '${raw['text'] ?? ''}',
      status: '${raw['status'] ?? 'ok'}',
    );
  }

  static List<SubAgentStep> listFromJson(Object? raw) {
    if (raw is! List) return const [];
    final out = <SubAgentStep>[];
    for (final e in raw) {
      final s = fromJson(e);
      if (s != null) out.add(s);
    }
    return out;
  }

  static List<Map<String, dynamic>> listToJson(List<SubAgentStep> steps) =>
      [for (final s in steps) s.toJson()];
}
