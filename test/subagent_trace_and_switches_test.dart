import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tool_schemas.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/subagent_runtime.dart';
import 'package:my_ide/ai/subagent_step.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// 子 Agent 对话流丰富度（Trae 子任务口径）四件事：
///  1) 步骤轨迹：每步带工具动作/思考/正文/成败，落盘后可回读；
///  2) 空产出兜底：模型没回正文时按「思考 → 步骤」合成，不再只剩「（无输出）」；
///  3) 卡片渲染：折叠态不拿围栏行当预览，展开态有步骤时间线 + 步数/耗时；
///  4) 权限开关：关掉总开关 schema 不再供给 spawn_subagent。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget host(Widget child, {double width = 320}) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: width, child: child),
        ),
      ),
    ),
  );

  group('步骤轨迹', () {
    test('JSON 往返保留动作/思考/正文/成败，缺字段回退默认值', () {
      final steps = [
        SubAgentStep(
          index: 1,
          action: 'read_file lib/ai/agent_runner.dart',
          thought: '先看主循环',
          text: '读到了',
          status: 'ok',
        ),
        SubAgentStep(index: 2, action: 'search_text todo', status: 'fail'),
      ];
      final back = SubAgentStep.listFromJson(SubAgentStep.listToJson(steps));
      expect(back, hasLength(2));
      expect(back[0].action, contains('read_file'));
      expect(back[0].thought, '先看主循环');
      expect(back[0].text, '读到了');
      expect(back[0].status, 'ok');
      expect(back[1].status, 'fail');
      // 非法元素直接丢弃，不炸整张卡。
      expect(SubAgentStep.listFromJson([1, 'x', null]), isEmpty);
    });

    test('preview 优先工具动作，其次正文，最后思考', () {
      expect(
        SubAgentStep(index: 1, action: 'grep foo', text: '正文行').preview(),
        'grep foo',
      );
      expect(SubAgentStep(index: 1, text: '\n 正文行 \n').preview(), '正文行');
      expect(SubAgentStep(index: 1, thought: '想一想').preview(), '想一想');
      expect(SubAgentStep(index: 1).hasDetail, isFalse);
    });
  });

  group('空产出兜底', () {
    test('有思考时用思考当正文，并标注来源', () {
      final body = SubagentRuntime.digestOfForTest(const [], ' 我在读文件 ', 2);
      expect(body, contains('思考过程'));
      expect(body, contains('我在读文件'));
    });

    test('没思考时按真实动作合成步骤清单，失败步带标注', () {
      final steps = [
        SubAgentStep(index: 1, action: 'read_file a.dart', status: 'ok'),
        SubAgentStep(index: 2, action: 'read_file b.dart', status: 'fail'),
      ];
      final body = SubagentRuntime.digestOfForTest(steps, '', 2);
      expect(body, contains('跑完 2 步'));
      expect(body, contains('1. read_file a.dart'));
      expect(body, contains('read_file b.dart（失败）'));
    });

    test('既没思考也没动作返回空串（由调用方报 ok:false 真实原因）', () {
      expect(SubagentRuntime.digestOfForTest(const [], '   ', 1), '');
    });

    test('步骤过多只保留最近 24 条并给省略提示', () {
      final steps = [
        for (var i = 1; i <= 30; i++)
          SubAgentStep(index: i, action: 'read_file f$i.dart', status: 'ok'),
      ];
      final body = SubagentRuntime.digestOfForTest(steps, '', 30);
      expect(body, contains('前 6 步略'));
      expect(body, contains('read_file f30.dart'));
      expect(body.contains('read_file f6.dart'), isFalse);
    });
  });

  group('记录落盘', () {
    test('steps 与耗时随记录往返（旧数据无字段 → 空表/null）', () {
      final rec = SubAgentRecord(
        task: '只读审计',
        output: '【子 Agent 摘要，仅供参考，涉敏感操作请自行核实】\n结论',
        status: 'done',
        steps: [
          SubAgentStep(index: 1, action: 'grep -RIn todo', status: 'ok'),
        ],
        durationMs: 1234,
      );
      final back = SubAgentRecord.fromJson(rec.toJson());
      expect(back.steps, hasLength(1));
      expect(back.steps.first.action, 'grep -RIn todo');
      expect(back.durationMs, 1234);

      final legacy = SubAgentRecord.fromJson({'task': 't', 'output': 'o'});
      expect(legacy.steps, isEmpty);
      expect(legacy.durationMs, isNull);
    });
  });

  group('权限开关', () {
    test('关掉子 Agent 后主循环 schema 里没有 spawn_subagent', () {
      final before = AgentToolSchemas.subagentEnabled;
      addTearDown(() => AgentToolSchemas.subagentEnabled = before);

      AgentToolSchemas.subagentEnabled = true;
      expect(
        AgentToolSchemas.base().any(
          (t) => '${(t['function'] as Map)['name']}' == 'spawn_subagent',
        ),
        isTrue,
      );

      AgentToolSchemas.subagentEnabled = false;
      final names = AgentToolSchemas.base()
          .map((t) => '${(t['function'] as Map)['name']}')
          .toList();
      expect(names.contains('spawn_subagent'), isFalse);
      // 只摘这一个工具：只读集与其它写/执行工具不受影响。
      expect(names.contains('read_file'), isTrue);
      expect(names.contains('run_command'), isTrue);
    });
  });

  group('卡片渲染', () {
    testWidgets('折叠预览跳过围栏行：不再只剩一句免责声明', (tester) async {
      await tester.pumpWidget(
        host(
          ChatBubble(
            isUser: false,
            text: '答案',
            subAgents: [
              (
                task: '只读审计 /Users/x/my_ide',
                step: '',
                thought: '',
                output: '【子 Agent 摘要，仅供参考，涉敏感操作请自行核实】\n（无输出）',
                running: false,
                status: 'done',
                steps: [
                  SubAgentStep(
                    index: 1,
                    action: 'grep -RIn todo lib',
                    status: 'ok',
                  ),
                ],
                durationMs: 4200,
              ),
            ],
          ),
        ),
      );
      expect(find.textContaining('【子 Agent 摘要'), findsNothing);
      // 折叠预览退到最近一步动作。
      expect(find.textContaining('grep -RIn todo lib'), findsWidgets);
      // 标题右侧量化信息。
      expect(find.textContaining('1 步'), findsWidgets);
      expect(find.textContaining('4s'), findsWidgets);
    });

    testWidgets('展开后有步骤时间线与输出正文', (tester) async {
      await tester.pumpWidget(
        host(
          ChatBubble(
            isUser: false,
            text: '答案',
            subAgents: [
              (
                task: '只读审计',
                step: '',
                thought: '先看差异面板，再搜 todo 兜底',
                output: '【子 Agent 摘要，仅供参考，涉敏感操作请自行核实】\n结论：没问题',
                running: false,
                status: 'done',
                steps: [
                  SubAgentStep(
                    index: 1,
                    action: 'read_file lib/ui/diff_view.dart',
                    text: '看过了差异面板',
                    status: 'ok',
                  ),
                  SubAgentStep(
                    index: 2,
                    action: 'search_text todo',
                    status: 'fail',
                  ),
                ],
                durationMs: 9000,
              ),
            ],
          ),
        ),
      );
      await tester.tap(find.text('只读审计'));
      await tester.pumpAndSettle();
      expect(find.textContaining('步骤 2'), findsOneWidget);
      expect(find.textContaining('read_file lib/ui/diff_view.dart'), findsWidgets);
      expect(find.textContaining('看过了差异面板'), findsWidgets);
      expect(find.text('思考'), findsOneWidget);
      expect(find.text('输出'), findsOneWidget);
      expect(find.textContaining('结论：没问题'), findsWidgets);
    });

    testWidgets('空响应且无步骤时给可操作的原因说明，而不是干巴巴的（无输出）', (tester) async {
      await tester.pumpWidget(
        host(
          ChatBubble(
            isUser: false,
            text: '答案',
            subAgents: [
              (
                task: '空任务',
                step: '',
                thought: '',
                output: '',
                running: false,
                status: 'done',
                steps: const [],
                durationMs: 0,
              ),
            ],
          ),
        ),
      );
      await tester.tap(find.text('空任务'));
      await tester.pumpAndSettle();
      expect(find.textContaining('可能是模型空响应'), findsOneWidget);
    });
  });
}
