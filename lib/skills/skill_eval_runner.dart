/// B5：Skill/Agent 本地 eval 评测框架（离线版，参考 Claude Code plugin eval
/// 思路的本地化）。用例放在工作区 `.my_ide/evals/<skill-name>/` 下
/// （YAML/JSON：`input` + `expect` 断言，断言支持 contains/not_contains/
/// equals/regex/tools_used_any/max_rounds）。完整 skill 执行需 token 时，
/// 允许 eval 以"prompt 构造结果"为评测对象（[SkillEvalPromptBuilder] 渲染
/// SKILL.md，零 token），断言即打在渲染后的 prompt/output 文本上；
/// tools_used_any/max_rounds 依赖执行元数据，离线口径无工具使用（空表）、
/// 单轮渲染（rounds=1）。
///
/// 核心 [SkillEvalRunner] 为可单测的纯 Dart 类：逐用例构造输入→执行器
/// 产出输出→断言打分（通过数/总数）→文本报告（每用例 pass/fail 与失败
/// diff 摘要），报告尾部输出"与上次相比 ±N"（上次分数经 loadLastScore
/// 注入、本次分数经 saveLastScore 持久化；工具层经 [SkillEvalScoreArchive]
/// 落 `.my_ide/evals/<skill>.last_results.json`，原子写）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../version/checkpoint_store.dart' show CheckpointStore;
import 'skill_model.dart' show SkillMdParser, SkillParams;

/// 断言关键字：contains（包含）/ not_contains（不包含）/ equals（相等，
/// 忽略首尾空白）/ regex（正则匹配，多行模式）/ tools_used_any（执行至少
/// 用到清单中一个工具，值逗号/空白分隔）/ max_rounds（执行轮数上限）。
/// 文本类断言打在输出上；执行元数据类（tools_used_any/max_rounds）打在
/// 运行记录上——离线 prompt 渲染口径无工具使用、恒 1 轮。
/// C10：有界读（openRead cap+1，超限返回 null）——评测用例/SKILL.md
/// 入口原全量读，毒大文件可撑爆内存；口径与 skill_manager 扫描侧一致。
Future<String?> _evalBoundedRead(File file, int cap) async {
  final chunks = <int>[];
  var total = 0;
  await for (final part in file.openRead(0, cap + 1)) {
    chunks.addAll(part);
    total += part.length;
    if (total > cap) return null;
  }
  return utf8.decode(chunks);
}

enum SkillEvalAssertType { contains, notContains, equals, regex, toolsUsedAny, maxRounds }

/// 单条断言：类型 + 期望值。
class SkillEvalExpectation {
  const SkillEvalExpectation(this.type, this.value);

  final SkillEvalAssertType type;
  final String value;

  /// 判定输出：通过返回 null，不通过返回人类可读的 diff 摘要。
  /// [toolsUsed]/[rounds] 为执行元数据（离线渲染口径默认空表/1 轮）。
  String? check(String actual, {List<String> toolsUsed = const [], int rounds = 1}) {
    switch (type) {
      case SkillEvalAssertType.contains:
        return actual.contains(value)
            ? null
            : '期望包含「${clip(value)}」，实际输出未包含（片段：${clip(actual)}）';
      case SkillEvalAssertType.notContains:
        return actual.contains(value)
            ? '期望不包含「${clip(value)}」，实际输出包含（片段：${clip(actual)}）'
            : null;
      case SkillEvalAssertType.equals:
        return actual.trim() == value.trim()
            ? null
            : '期望完全等于「${clip(value)}」，实际为「${clip(actual)}」';
      case SkillEvalAssertType.regex:
        final ok = _safeRegExp(value)?.hasMatch(actual) ?? false;
        return ok
            ? null
            : '期望匹配正则 /${clip(value)}/，实际输出未匹配（片段：${clip(actual)}）';
      case SkillEvalAssertType.toolsUsedAny:
        final wanted = value
            .split(RegExp(r'[\s,;|]+'))
            .where((e) => e.trim().isNotEmpty)
            .toSet();
        final hit = wanted.intersection(toolsUsed.toSet());
        if (hit.isNotEmpty) return null;
        return '期望至少使用工具之一（${wanted.isEmpty ? '（断言值为空）' : wanted.join('、')}），'
            '实际未使用（已用：${toolsUsed.isEmpty ? '（无）' : toolsUsed.join('、')}）';
      case SkillEvalAssertType.maxRounds:
        final max = int.tryParse(value.trim());
        if (max == null || max < 1) {
          return 'max_rounds 断言值非法：${clip(value)}（需正整数）';
        }
        return rounds <= max
            ? null
            : '期望执行轮数 ≤$max，实际 $rounds 轮';
    }
  }

  /// 非法正则按断言失败处理（不抛异常打断整轮评测）。
  RegExp? _safeRegExp(String pattern) {
    try {
      return RegExp(pattern, multiLine: true);
    } on FormatException {
      return null;
    }
  }

  /// rune 级截断（防 emoji/扩展区中文被 substring 拦腰截断）。
  static String clip(String s, [int max = 80]) {
    if (s.runes.length <= max) return s;
    return '${s.runes.take(max).join()}…';
  }
}

/// 单个评测用例。
class SkillEvalCase {
  const SkillEvalCase({
    required this.name,
    required this.input,
    required this.expects,
    this.loadError,
  });

  final String name;
  final String input;
  final List<SkillEvalExpectation> expects;

  /// 用例文件解析失败时的错误（非空则该用例直接判 FAIL，计入分数，
  /// 不静默丢弃）。
  final String? loadError;
}

/// 单用例结果。
class SkillEvalCaseResult {
  const SkillEvalCaseResult({
    required this.name,
    required this.passed,
    this.detail,
  });

  final String name;
  final bool passed;

  /// 失败 diff 摘要（通过为 null）。
  final String? detail;
}

/// 一次评测的报告。
class SkillEvalReport {
  const SkillEvalReport({
    required this.skillName,
    required this.results,
    this.previousPassed,
  });

  final String skillName;
  final List<SkillEvalCaseResult> results;

  /// 上次评测的通过数（无历史为 null，报告不出对比行）。
  final int? previousPassed;

  int get total => results.length;
  int get passed => results.where((r) => r.passed).length;

  /// 与上次相比的通过数差（无历史为 null）。
  int? get delta => previousPassed == null ? null : passed - previousPassed!;

  /// 文本报告：每用例 PASS/FAIL + 失败 diff 摘要 + 分数 + 与上次对比。
  String render() {
    final buf = StringBuffer();
    buf.writeln('== Skill Eval：$skillName（$total 用例）==');
    for (final r in results) {
      if (r.passed) {
        buf.writeln('PASS  ${r.name}');
      } else {
        buf.writeln('FAIL  ${r.name}${r.detail == null ? '' : ' ｜ ${r.detail}'}');
      }
    }
    buf.writeln('分数：$passed/$total 通过');
    final d = delta;
    if (d != null) {
      if (d > 0) {
        buf.writeln('与上次相比 +$d（上次 $previousPassed/$total）');
      } else if (d < 0) {
        buf.writeln('与上次相比 $d（上次 $previousPassed/$total）');
      } else {
        buf.writeln('与上次相比 ±0（与上次持平：$previousPassed/$total）');
      }
    }
    return buf.toString().trimRight();
  }
}

/// 用例执行器：给 skill 名与用例输入，产出被断言的输出文本。
/// 离线口径=渲染后的 prompt（SkillEvalPromptBuilder）；完整执行可注入
/// 真实调用实现。
typedef SkillEvalExecutor =
    Future<String> Function(String skillName, String input);

/// B5 核心：可单测的纯 Dart eval 运行器。
class SkillEvalRunner {
  SkillEvalRunner({
    required this.execute,
    this.loadLastScore,
    this.saveLastScore,
    this.toolsUsedOf,
    this.roundsOf,
  });

  final SkillEvalExecutor execute;

  /// 读取上次通过数（无历史返回 null）。
  final int? Function()? loadLastScore;

  /// 持久化本次通过数（供下次对比 diff）。
  final void Function(int passed)? saveLastScore;

  /// 本次执行的已用工具清单（tools_used_any 断言数据源；离线渲染口径
  /// 缺省为空表——无真实工具调用）。
  final List<String> Function(String skillName, String input)? toolsUsedOf;

  /// 本次执行的轮数（max_rounds 断言数据源；离线渲染口径缺省 1 轮）。
  final int Function(String skillName, String input)? roundsOf;

  /// 逐用例执行→断言打分→报告。执行器抛错按该用例 FAIL 记录，
  /// 不打断整轮评测（其余用例照常跑完）。
  Future<SkillEvalReport> run({
    required String skillName,
    required List<SkillEvalCase> cases,
  }) async {
    final previous = loadLastScore?.call();
    final results = <SkillEvalCaseResult>[];
    for (final c in cases) {
      if (c.loadError != null) {
        results.add(
          SkillEvalCaseResult(
            name: c.name,
            passed: false,
            detail: '用例文件解析失败：${c.loadError}',
          ),
        );
        continue;
      }
      String output;
      try {
        output = await execute(skillName, c.input);
      } catch (e) {
        results.add(
          SkillEvalCaseResult(name: c.name, passed: false, detail: '执行异常：$e'),
        );
        continue;
      }
      // 执行元数据（工具清单/轮数）异常按缺省口径兜底，不打断评测。
      List<String> used = const [];
      int rounds = 1;
      try {
        used = toolsUsedOf?.call(skillName, c.input) ?? const [];
      } catch (_) {}
      try {
        final r = roundsOf?.call(skillName, c.input);
        if (r != null && r > 0) rounds = r;
      } catch (_) {}
      String? fail;
      for (final ex in c.expects) {
        final reason = ex.check(output, toolsUsed: used, rounds: rounds);
        if (reason != null) {
          fail = reason;
          break;
        }
      }
      results.add(
        SkillEvalCaseResult(name: c.name, passed: fail == null, detail: fail),
      );
    }
    final report = SkillEvalReport(
      skillName: skillName,
      results: results,
      previousPassed: previous,
    );
    try {
      saveLastScore?.call(report.passed);
    } catch (_) {}
    return report;
  }
}

/// 用例文件解析与目录装载（YAML/JSON）。
class SkillEvalCaseSource {
  SkillEvalCaseSource._();

  /// 目录约定：`.my_ide/evals/<skill-name>/` 下的 `*.yaml|*.yml|*.json`。
  /// 解析失败/不可读的文件转成 loadError 用例计入 FAIL（不静默丢）。
  /// 评分存档（`*.last_results.json` / `last_eval.json`）不是用例——存档
  /// 落进用例目录时（旧版 CLI 口径）跳过不解析，不转 FAIL 污染分数。
  static Future<List<SkillEvalCase>> loadFromDir(Directory dir) async {
    final out = <SkillEvalCase>[];
    if (!await dir.exists()) return out;
    final files = <File>[];
    try {
      await for (final e in dir.list(followLinks: false)) {
        if (e is! File) continue;
        final base = p.basename(e.path).toLowerCase();
        if (base.endsWith('.last_results.json') ||
            base == 'last_eval.json' ||
            base.endsWith('.last_eval.json')) {
          continue;
        }
        final ext = p.extension(e.path).toLowerCase();
        if (ext == '.yaml' || ext == '.yml' || ext == '.json') files.add(e);
      }
    } catch (_) {
      return out;
    }
    files.sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    for (final f in files) {
      final sourceName = p.basename(f.path);
      String raw;
      try {
        final bounded = await _evalBoundedRead(f, 1024 * 1024);
        if (bounded == null) {
          out.add(_errorCase(sourceName, '用例文件过大（>1MB），已拒绝'));
          continue;
        }
        raw = bounded;
      } catch (e) {
        out.add(_errorCase(sourceName, '不可读：$e'));
        continue;
      }
      try {
        final lower = f.path.toLowerCase();
        final doc = lower.endsWith('.json')
            ? jsonDecode(raw) as Object?
            : _normalize(loadYamlNode(raw));
        out.addAll(_casesFromDoc(doc, sourceName));
      } catch (e) {
        out.add(_errorCase(sourceName, '$e'));
      }
    }
    return out;
  }

  static SkillEvalCase _errorCase(String name, String msg) =>
      SkillEvalCase(
        name: '$name（解析失败）',
        input: '',
        expects: const [],
        loadError: msg,
      );

  /// YamlMap/YamlList → 普通 Map/List（jsonEncode 兜底，供统一取值）。
  static Object? _normalize(Object? node) {
    final encoded = jsonEncode(node);
    return encoded.isEmpty ? null : jsonDecode(encoded) as Object?;
  }

  /// 顶层三种形态：单用例对象 / `cases:` 列表 / 顶层用例列表。
  static List<SkillEvalCase> _casesFromDoc(Object? doc, String sourceName) {
    List casesRaw;
    if (doc is List) {
      casesRaw = doc;
    } else if (doc is Map) {
      final inner = doc['cases'];
      casesRaw = inner is List ? inner : <Object>[doc];
    } else {
      throw FormatException('用例文件顶层须为对象或列表：$sourceName');
    }
    final out = <SkillEvalCase>[];
    for (var i = 0; i < casesRaw.length; i++) {
      final item = casesRaw[i];
      if (item is! Map) {
        throw FormatException('用例须为对象：$sourceName#${i + 1}');
      }
      out.add(_caseFromMap(item, fallbackName: '$sourceName#${i + 1}'));
    }
    return out;
  }

  /// 用例结构：`name`（可选，缺省用文件名#序号）、`input`、`expect`。
  static SkillEvalCase _caseFromMap(Map m, {required String fallbackName}) {
    final rawName = '${m['name'] ?? ''}'.trim();
    final name = rawName.isEmpty ? fallbackName : rawName;
    final input = '${m['input'] ?? ''}';
    final expectRaw = m['expect'] ?? m['expects'];
    final expects = <SkillEvalExpectation>[];
    if (expectRaw is List) {
      for (final e in expectRaw) {
        final ex = _expectFromNode(e);
        if (ex != null) expects.add(ex);
      }
    } else if (expectRaw != null) {
      final ex = _expectFromNode(expectRaw);
      if (ex != null) expects.add(ex);
    }
    if (expects.isEmpty) {
      throw FormatException('用例「$name」缺少 expect 断言');
    }
    return SkillEvalCase(name: name, input: input, expects: expects);
  }

  static SkillEvalExpectation? _expectFromNode(Object? e) {
    if (e is Map) return _expectFromMap(e);
    if (e is String && e.trim().isNotEmpty) {
      // 字符串简写默认按 contains 处理。
      return SkillEvalExpectation(SkillEvalAssertType.contains, e);
    }
    return null;
  }

  /// 断言条目两种写法：`{contains: 值}`（equals/regex/not_contains 同理，
  /// 键支持 camelCase 枚举名与 snake_case 别名如 tools_used_any）或
  /// `{type: contains, value: 值}`。
  static SkillEvalExpectation? _expectFromMap(Map e) {
    for (final t in SkillEvalAssertType.values) {
      final v = e[t.name] ?? e[_snakeAlias(t.name)];
      if (v != null && (e.containsKey(t.name) || e.containsKey(_snakeAlias(t.name)))) {
        return SkillEvalExpectation(t, '$v');
      }
    }
    final type = '${e['type'] ?? ''}'.trim().replaceAll('_', '').toLowerCase();
    final value = e['value'];
    for (final t in SkillEvalAssertType.values) {
      if (t.name.toLowerCase() == type && value != null) {
        return SkillEvalExpectation(t, '$value');
      }
    }
    return null;
  }

  /// camelCase 枚举名 → snake_case 别名（notContains → not_contains）。
  static String _snakeAlias(String name) {
    final buf = StringBuffer();
    for (var i = 0; i < name.length; i++) {
      final c = name[i];
      if (c.toUpperCase() == c && c.toLowerCase() != c && i > 0) {
        buf.write('_');
        buf.write(c.toLowerCase());
      } else {
        buf.write(c.toLowerCase());
      }
    }
    return buf.toString();
  }
}

/// B5 默认评测对象：skill 的 prompt 构造结果（离线、零 token）。
/// 结构对齐 SkillManager.loadSkillResult 的注入文本：头（name/description/
/// allowed-tools）+ 参数渲染后的正文 + 用例输入回显，断言打在这段文本上。
class SkillEvalPromptBuilder {
  SkillEvalPromptBuilder._();

  /// [skillDir] 为 SKILL.md 所在目录；[input] 中的 `k=v` / `--k=v` 先经
  /// SkillParams.parseArgs 解析为参数（缺必填参数抛 SkillParamException）。
  static Future<String> buildForSkillDir({
    required String skillDir,
    required String input,
  }) async {
    final md = File(p.join(skillDir, 'SKILL.md'));
    final alt = File(p.join(skillDir, 'skill.md'));
    final target = await md.exists() ? md : (await alt.exists() ? alt : null);
    if (target == null) {
      throw StateError('skill 目录缺少 SKILL.md：$skillDir');
    }
    final mdText = await _evalBoundedRead(target, 1024 * 1024);
    if (mdText == null) {
      throw StateError('SKILL.md 过大（>1MB）：$skillDir');
    }
    final parsed = SkillMdParser.parse(
      mdText,
      directoryName: p.basename(skillDir),
    );
    final body = SkillParams.render(
      body: parsed.body,
      params: parsed.params,
      args: SkillParams.parseArgs(input),
    );
    final buf = StringBuffer();
    buf.writeln('# Skill: ${parsed.name}');
    buf.writeln();
    buf.writeln(parsed.description);
    if (parsed.allowedTools != null && parsed.allowedTools!.trim().isNotEmpty) {
      buf.writeln('allowed-tools: ${parsed.allowedTools}');
    }
    buf.writeln();
    buf.writeln(body);
    buf.writeln();
    buf.writeln('【eval 输入】');
    buf.write(input);
    return buf.toString();
  }
}

/// B5：评测分数存档（`.my_ide/evals/<skill>.last_results.json`，原子写）。
/// 工具层经 [load]/[save] 注入 SkillEvalRunner 的 loadLastScore/saveLastScore
/// 回调，"与上次相比 ±N" diff 报告的数据源。
class SkillEvalScoreArchive {
  SkillEvalScoreArchive._();

  /// 存档路径：`<evalsDir>/<skill>.last_results.json`（与用例目录
  /// `<evalsDir>/<skill>/` 平级）。
  static String pathFor(String evalsDir, String skillName) =>
      p.join(evalsDir, '$skillName.last_results.json');

  /// 读取上次通过数；文件缺失/不可读/JSON 损坏/字段非法一律返回 null
  /// （"无历史"语义，diff 报告不出对比行，不因存档损坏打断评测）。
  static int? load(String evalsDir, String skillName) {
    try {
      final f = File(pathFor(evalsDir, skillName));
      if (!f.existsSync()) return null;
      // C10：同步读前长度门禁（历史存档应为小 JSON，超 1MB 按损坏处理）。
      // 有界读（单 FD 判大+读）消除预检后裸 readAsStringSync 的 TOCTOU
      // 窗口；null=超限按损坏处理。
      final text = CheckpointStore.readTextBoundedSync(f, 1024 * 1024);
      if (text == null) return null;
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      final v = decoded['passed'];
      if (v is int && v >= 0) return v;
      if (v is num && v.toInt() >= 0) return v.toInt();
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 原子写：tmp+rename（与 skill 导入 SKILL.md 同口径，防崩溃半写）。
  /// 失败返回 false 不抛错——存档是 diff 对比增强能力，不得打断评测主流程。
  static bool save(String evalsDir, String skillName, int passed) {
    if (passed < 0) return false;
    try {
      final dir = Directory(evalsDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final target = File(pathFor(evalsDir, skillName));
      final rand = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
      final tmp = File('${target.path}.$rand.tmp');
      tmp.writeAsStringSync(jsonEncode({'passed': passed}), flush: true);
      tmp.renameSync(target.path);
      return true;
    } catch (_) {
      return false;
    }
  }
}
