// 契约审计：工具失败结果必须对模型可见地标记。
// OpenAI 兼容协议的 tool 消息没有 isError 字段，先前只靠回执文案里零星出现的
// 「失败 / 拒绝」字样区分成功与失败——措辞一改信号就丢，模型会当成功继续推进
// 或对空输出反复试。现在三处回填统一走 _toolContentForModel，ok=false 加前缀。
// 本文件为源码口径锁定（helper 是 part 文件的私有顶层函数，测试无法直接调用）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('三处 tool 回填统一走失败标记 helper，且 helper 只在失败时加前缀', () {
    final src = File(
      p.join('lib', 'ai', 'agent_runner_turn.dart'),
    ).readAsStringSync();

    expect(
      RegExp(r"'content': _toolContentForModel\(toolResult\)").allMatches(src),
      hasLength(3),
      reason: '纯只读批 / 混合批 / 串行写三处回填都必须走同一 helper',
    );
    expect(
      RegExp(r"'content': toolResult\.output").hasMatch(src),
      isFalse,
      reason: '不得残留绕过 helper 的裸回填',
    );

    final helper = RegExp(
      r'String _toolContentForModel\(AgentToolResult r\) =>\s*'
      r"r\.ok \? r\.output : '\[工具执行失败\] \$\{r\.output\}';",
    );
    expect(
      helper.hasMatch(src),
      isTrue,
      reason: '成功结果原样返回（不加噪），失败结果统一加 [工具执行失败] 前缀',
    );
  });
}
