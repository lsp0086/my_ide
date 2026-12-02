// B5：Skill/Agent 本地 eval CLI（离线，零 token，纯 Dart 可直接运行）。
// 用法：dart run tool/skill_eval.dart <workspaceRoot> <skillName>
// 用例目录：<workspaceRoot>/.my_ide/evals/<skillName>/（*.yaml|*.yml|*.json，
// input + expect 断言：contains/equals/regex）。
// skill 目录按 SkillManager.knownSourceIds 同序在项目级与用户级目录查找，
// 评测对象=SKILL.md 渲染后的 prompt 构造结果（SkillEvalPromptBuilder）。
// 退出码：0=全部通过，1=存在失败，2=输入/定位错误。
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'package:my_ide/skills/skill_eval_runner.dart';

Future<void> main(List<String> args) async {
  if (args.length != 2) {
    stderr.writeln('用法：dart run tool/skill_eval.dart <workspaceRoot> <skillName>');
    exit(2);
  }
  final root = Directory(args[0]);
  if (!root.existsSync()) {
    stderr.writeln('工作区不存在：${args[0]}');
    exit(2);
  }
  final skillName = args[1];
  final skillDir = _findSkillDir(root.path, skillName);
  if (skillDir == null) {
    stderr.writeln('未找到 skill「$skillName」（在项目级/用户级 skills 目录中）');
    exit(2);
  }
  final evalsRoot = p.join(root.path, '.my_ide', 'evals');
  final evalDir = Directory(p.join(evalsRoot, skillName));
  final cases = await SkillEvalCaseSource.loadFromDir(evalDir);
  if (cases.isEmpty) {
    stderr.writeln('无用例：${evalDir.path}（放 *.yaml/*.json，input + expect）');
    exit(2);
  }
  // 存档放 evals 根（用例目录外）：存档落用例目录会被 CaseSource 当用例
  // 解析成 FAIL（与 SkillEvalScoreArchive 平级路径同口径）。
  final lastFile = File(p.join(evalsRoot, '$skillName.last_eval.json'));
  final runner = SkillEvalRunner(
    execute: (_, input) =>
        SkillEvalPromptBuilder.buildForSkillDir(skillDir: skillDir, input: input),
    loadLastScore: () {
      try {
        final v = jsonDecode(lastFile.readAsStringSync());
        if (v is Map && v['passed'] is int) return v['passed'] as int;
      } catch (_) {}
      return null;
    },
    saveLastScore: (passed) {
      try {
        lastFile.parent.createSync(recursive: true);
        lastFile.writeAsStringSync(
          jsonEncode({
            'skill': skillName,
            'passed': passed,
            'total': cases.length,
            'ts': DateTime.now().toIso8601String(),
          }),
          flush: true,
        );
      } catch (_) {}
    },
  );
  final report = await runner.run(skillName: skillName, cases: cases);
  stdout.writeln(report.render());
  exit(report.passed == report.total ? 0 : 1);
}

/// 查找 skill 目录：项目级 `.my_ide/.agents/.cursor/.claude/.codex/skills`
/// 优先，其次用户级 `~/.agents/...`（与 SkillManager 扫描同序同口径）。
String? _findSkillDir(String workspaceRoot, String skillName) {
  const projectSources = [
    '.my_ide/skills',
    '.agents/skills',
    '.cursor/skills',
    '.claude/skills',
    '.codex/skills',
  ];
  const userSources = [
    '.agents/skills',
    '.cursor/skills',
    '.claude/skills',
    '.codex/skills',
  ];
  final home = Platform.environment['HOME'];
  final candidates = <String>[
    for (final s in projectSources) p.join(workspaceRoot, s, skillName),
    if (home != null)
      for (final s in userSources) p.join(home, s, skillName),
  ];
  for (final c in candidates) {
    final dir = Directory(c);
    if (dir.existsSync() &&
        (File(p.join(c, 'SKILL.md')).existsSync() ||
            File(p.join(c, 'skill.md')).existsSync())) {
      return c;
    }
  }
  return null;
}
