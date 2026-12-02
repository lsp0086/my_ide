// B5 SkillEvalRunner 回归：三用例（全过、contains 失败、regex 断言）打分；
// 报告文本包含分数与"与上次相比 ±N"diff 标记；用例装载（YAML/JSON/解析
// 失败转 FAIL）；默认评测对象 SkillEvalPromptBuilder（SKILL.md 渲染）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/skills/skill_eval_runner.dart';
import 'package:path/path.dart' as p;

void main() {
  /// 离线假执行器：模拟"prompt 构造结果"——固定模板 + 输入回显。
  Future<String> fakeExecute(String skillName, String input) async =>
      'SKILL 渲染结果（skill=$skillName）\n正文包含部署关键词 deploy\n输入：$input';

  group('SkillEvalRunner 打分与报告', () {
    test('三用例：全过 / contains 失败 / regex 断言——分数与 diff 标记入报告', () async {
      final cases = [
        const SkillEvalCase(
          name: '全过用例',
          input: 'a',
          expects: [
            SkillEvalExpectation(SkillEvalAssertType.contains, 'deploy'),
          ],
        ),
        const SkillEvalCase(
          name: 'contains失败',
          input: 'b',
          expects: [
            SkillEvalExpectation(SkillEvalAssertType.contains, '不存在的关键词'),
          ],
        ),
        const SkillEvalCase(
          name: 'regex断言',
          input: 'c',
          expects: [
            SkillEvalExpectation(SkillEvalAssertType.regex, r'输入：\S+'),
          ],
        ),
      ];
      final saved = <int>[];
      final runner = SkillEvalRunner(
        execute: fakeExecute,
        loadLastScore: () => 3,
        saveLastScore: saved.add,
      );
      final report = await runner.run(skillName: 'echo-skill', cases: cases);
      expect(report.total, 3);
      expect(report.passed, 2);
      expect(report.results[0].passed, isTrue);
      expect(report.results[1].passed, isFalse);
      expect(report.results[1].detail, contains('不存在的关键词'),
          reason: '失败 diff 摘要含期望关键字');
      expect(report.results[2].passed, isTrue, reason: 'regex 断言命中');
      expect(saved, [2], reason: '本次通过数持久化供下次对比');
      final text = report.render();
      // 报告含分数与 diff（与上次相比 ±N）标记。
      expect(text, contains('分数：2/3'));
      expect(text, contains('与上次相比 -1'));
      expect(text, contains('PASS'));
      expect(text, contains('FAIL'));
      expect(text, contains('echo-skill'));
    });

    test('equals 断言：trim 相等通过，不相等给出期望/实际 diff', () async {
      final report = await SkillEvalRunner(
        execute: (_, _) async => '  输出正文  \n',
      ).run(
        skillName: 's',
        cases: const [
          SkillEvalCase(
            name: 'equals通过',
            input: 'x',
            expects: [SkillEvalExpectation(SkillEvalAssertType.equals, '输出正文')],
          ),
          SkillEvalCase(
            name: 'equals失败',
            input: 'y',
            expects: [SkillEvalExpectation(SkillEvalAssertType.equals, '别的输出')],
          ),
        ],
      );
      expect(report.passed, 1);
      expect(report.results[0].passed, isTrue);
      expect(report.results[1].passed, isFalse);
      expect(report.results[1].detail, contains('期望完全等于'));
      expect(report.results[1].detail, contains('输出正文'), reason: 'diff 摘要含实际输出');
    });

    test('无历史不出对比行；有历史持平输出 ±0', () async {
      final cases = const [
        SkillEvalCase(
          name: '过',
          input: 'a',
          expects: [SkillEvalExpectation(SkillEvalAssertType.contains, 'deploy')],
        ),
      ];
      final noHistory = await SkillEvalRunner(
        execute: fakeExecute,
      ).run(skillName: 's', cases: cases);
      expect(noHistory.render(), isNot(contains('与上次相比')));
      final same = await SkillEvalRunner(
        execute: fakeExecute,
        loadLastScore: () => 1,
      ).run(skillName: 's', cases: cases);
      expect(same.render(), contains('与上次相比 ±0'));
    });
  });

  group('SkillEvalCaseSource 用例装载', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('skill-eval-');
    });

    tearDown(() async {
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    });

    test('YAML/JSON 用例装载（含 type/value 写法与字符串简写）', () async {
      final dir = Directory(p.join(root.path, 'echo-skill'));
      await dir.create(recursive: true);
      await File(p.join(dir.path, 'a.yaml')).writeAsString('''
name: yaml用例
input: "部署到 staging"
expect:
  - contains: "deploy"
  - regex: "staging\\\\d*"
''');
      await File(p.join(dir.path, 'b.json')).writeAsString(
        '{"name":"json用例","input":"x","expect":[{"type":"contains","value":"deploy"}]}',
      );
      final cases = await SkillEvalCaseSource.loadFromDir(dir);
      expect(cases.length, 2);
      expect(cases[0].name, 'yaml用例');
      expect(cases[0].input, '部署到 staging');
      expect(cases[0].expects[0].type, SkillEvalAssertType.contains);
      expect(cases[0].expects[1].type, SkillEvalAssertType.regex);
      expect(cases[1].name, 'json用例');
    });

    test('解析失败文件转 FAIL 用例（不静默丢）；空目录返回空', () async {
      final dir = Directory(p.join(root.path, 'echo-skill'));
      await dir.create(recursive: true);
      await File(p.join(dir.path, 'bad.yaml')).writeAsString('input: [缺 expect');
      await File(p.join(dir.path, 'noexpect.yaml')).writeAsString(
        'name: 缺断言\ninput: x\n',
      );
      final cases = await SkillEvalCaseSource.loadFromDir(dir);
      expect(cases.length, 2);
      expect(cases.every((c) => c.loadError != null), isTrue);
      // 计入 FAIL 分数。
      final report = await SkillEvalRunner(execute: fakeExecute)
          .run(skillName: 'echo-skill', cases: cases);
      expect(report.total, 2);
      expect(report.passed, 0);
      expect(report.render(), contains('用例文件解析失败'));
      final empty = await SkillEvalCaseSource.loadFromDir(
        Directory(p.join(root.path, 'not-exist')),
      );
      expect(empty, isEmpty);
    });
  });

  group('SkillEvalPromptBuilder（默认评测对象）', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('skill-eval-prompt-');
    });

    tearDown(() async {
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    });

    test('SKILL.md 渲染：占位符替换 + 输入回显 + 头部元信息', () async {
      final skillDir = Directory(p.join(root.path, 'deploy-helper'));
      await skillDir.create(recursive: true);
      await File(p.join(skillDir.path, 'SKILL.md')).writeAsString('''
---
name: deploy-helper
description: 部署辅助技能
allowed-tools: read_file, run_command
params:
  env:
    description: 目标环境
    required: true
---

## 步骤

把 {{env}} 环境构建产物发布到服务器。
''');
      final prompt = await SkillEvalPromptBuilder.buildForSkillDir(
        skillDir: skillDir.path,
        input: 'env=staging',
      );
      expect(prompt, contains('# Skill: deploy-helper'));
      expect(prompt, contains('部署辅助技能'));
      expect(prompt, contains('allowed-tools: read_file, run_command'));
      expect(prompt, contains('把 staging 环境构建产物发布到服务器'),
          reason: 'params 占位符按输入实参渲染');
      expect(prompt, contains('【eval 输入】\nenv=staging'));
      // 断言打在渲染结果上：contains/regex 全链路。
      final report = await SkillEvalRunner(
        execute: (_, input) async => SkillEvalPromptBuilder.buildForSkillDir(
          skillDir: skillDir.path,
          input: input,
        ),
      ).run(
        skillName: 'deploy-helper',
        cases: [
          SkillEvalCase(
            name: '渲染含环境',
            input: 'env=prod',
            expects: const [
              SkillEvalExpectation(SkillEvalAssertType.contains, 'prod 环境构建产物'),
            ],
          ),
        ],
      );
      expect(report.passed, 1);
    });
  });
}
