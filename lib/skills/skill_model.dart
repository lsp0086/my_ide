/// Agent Skills（agentskills.io）模型与 SKILL.md 解析。
library;

import 'package:yaml/yaml.dart';

// G5：宽松模式截断统一走 clipRunes（substring 按 UTF-16 码元切，
// emoji/扩展区字符落边界即产生孤代理乱码）。
import '../ai/remote_channel.dart' show clipRunes;

enum SkillScope { project, global }

/// 单个已发现的 Skill。
class AgentSkill {
  AgentSkill({
    required this.name,
    required this.description,
    required this.body,
    required this.directoryPath,
    required this.skillMdPath,
    required this.scope,
    required this.sourceLabel,
    this.license,
    this.compatibility,
    this.version,
    this.author,
    this.metadata = const {},
    this.allowedTools,
    this.params = const {},
    this.parseWarning,
  });

  final String name;
  final String description;
  final String body;
  final String directoryPath;
  final String skillMdPath;
  final SkillScope scope;

  /// 来源目录标签，如 `.cursor/skills`、`~/.claude/skills`。
  final String sourceLabel;

  final String? license;
  final String? compatibility;
  /// 类型化 version/author：frontmatter 里常写成数字或列表，不再一律塞 metadata。
  final String? version;
  final String? author;
  final Map<String, String> metadata;
  final String? allowedTools;

  /// B11（Goose Recipe params 口径）：frontmatter `params:` 参数 schema
  /// （参数名 → 定义）。空 map = 无参数化（正文原样注入，行为不变）。
  final Map<String, SkillParam> params;

  /// 宽松解析时的提示（如 name 与目录名不一致）。
  final String? parseWarning;

  String get id => '$sourceLabel::$name::$directoryPath';

  // R-DEADCODE-COPYWITH：copyWith 已删——全库 Grep（lib/ + test/）零调用。
}

/// B11：单个参数定义（Goose Recipe params schema 子集：
/// description/required/default；其余键忽略）。
class SkillParam {
  const SkillParam({
    required this.name,
    this.description = '',
    this.required = false,
    this.defaultValue,
  });

  final String name;
  final String description;
  final bool required;

  /// 未传参时的默认值（null = 无默认）。
  final String? defaultValue;
}

/// B11：参数校验失败（缺必填参数）——调用方捕获后显式报错，不用未渲染
/// 正文继续（占位符原样进 prompt 即静默参数丢失）。
class SkillParamException implements Exception {
  SkillParamException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// B11：参数解析与正文渲染（纯函数，单测直调）。
class SkillParams {
  SkillParams._();

  /// `/skill-name` 后随参数解析：`key=value` 与 `--key=value`（空白分隔）；
  /// 非键值 token（自由文本提示）忽略不误吞。值为空串保留键（视为显式空）。
  static Map<String, String> parseArgs(String rest) {
    final out = <String, String>{};
    for (final tok in rest.split(RegExp(r'\s+'))) {
      var t = tok.trim();
      if (t.isEmpty) continue;
      if (t.startsWith('--')) t = t.substring(2);
      final i = t.indexOf('=');
      if (i <= 0) continue;
      out[t.substring(0, i).trim()] = t.substring(i + 1).trim();
    }
    return out;
  }

  /// 参数化正文渲染：`{{key}}` / `{{params.key}}` 占位替换为实参（缺省用
  /// default，再缺用空串）；未声明的占位符原样保留（不吞正文）。
  /// 必填参数缺失（无实参且无默认值）抛 [SkillParamException]。
  static String render({
    required String body,
    required Map<String, SkillParam> params,
    required Map<String, String> args,
  }) {
    final missing = <String>[];
    final resolved = <String, String>{};
    for (final e in params.entries) {
      final arg = args[e.key];
      if (arg != null) {
        resolved[e.key] = arg;
      } else if (e.value.defaultValue != null) {
        resolved[e.key] = e.value.defaultValue!;
      } else if (e.value.required) {
        missing.add(e.key);
      } else {
        resolved[e.key] = '';
      }
    }
    if (missing.isNotEmpty) {
      throw SkillParamException('缺少必填参数：${missing.join('、')}');
    }
    return body.replaceAllMapped(
      RegExp(r'\{\{\s*(?:params\.)?([A-Za-z0-9_-]+)\s*\}\}'),
      (m) => resolved[m.group(1)!] ?? m.group(0)!,
    );
  }

  /// 用法提示（缺参报错/帮助文案用）：`env（必填，目标环境）`。
  static String usageOf(Map<String, SkillParam> params) {
    if (params.isEmpty) return '';
    final parts = <String>[];
    for (final e in params.entries) {
      final desc = e.value.description.isEmpty ? '' : '，${e.value.description}';
      parts.add(
        '${e.key}（${e.value.required ? '必填' : '可选'}$desc'
        '${e.value.defaultValue == null ? '' : '，默认 ${e.value.defaultValue}'}）',
      );
    }
    return parts.join('、');
  }
}

class SkillParseException implements Exception {
  SkillParseException(this.message);
  final String message;
  @override
  String toString() => 'SkillParseException: $message';
}

/// 解析 agentskills.io 的 SKILL.md（YAML frontmatter + Markdown body）。
class SkillMdParser {
  SkillMdParser._();

  static final _nameRe = RegExp(r'^[a-z0-9]+(?:-[a-z0-9]+)*$');

  /// [directoryName] 用于校验 / 回退 name。
  static ParsedSkillMd parse(
    String raw, {
    String? directoryName,
    bool strict = false,
  }) {
    final text = raw.replaceFirst(RegExp(r'^\uFEFF'), '');
    if (!text.trimLeft().startsWith('---')) {
      throw SkillParseException('缺少 YAML frontmatter（需以 --- 开头）');
    }

    final match = RegExp(
      r'^---\r?\n([\s\S]*?)\r?\n---\r?\n?([\s\S]*)$',
    ).firstMatch(text);
    if (match == null) {
      throw SkillParseException('frontmatter 格式无效（需要成对的 ---）');
    }

    final front = match.group(1) ?? '';
    final body = (match.group(2) ?? '').trimRight();
    final fields = _parseFrontmatter(front);
    var name = '${fields['name'] ?? ''}'.trim();
    var description = '${fields['description'] ?? ''}'.trim();
    String? warning;

    if (name.isEmpty) {
      if (directoryName != null && directoryName.isNotEmpty) {
        name = directoryName;
        warning = '缺少 name，已用目录名「$directoryName」';
      } else {
        // 轮次1：strict 与非 strict 分支体此前完全相同（重复死代码），
        // 合并。
        throw SkillParseException('缺少必填字段 name');
      }
    }

    if (description.isEmpty) {
      throw SkillParseException('缺少必填字段 description');
    }

    if (name.runes.length > 64) {
      if (strict) throw SkillParseException('name 超过 64 字符');
      // 轮次1：非 strict 同步截断（对齐 description 口径）——此前仅
      // warning 不截断，超长 name 仍进 id/目录名/落盘。
      warning = _joinWarning(warning, 'name 超过 64 字符，已截断');
      // G5：按 rune 截断防孤代理。
      name = clipRunes(name, 64);
    }
    if (!_nameRe.hasMatch(name)) {
      if (strict) {
        throw SkillParseException(
          'name 仅允许小写字母、数字与单连字符：$name',
        );
      }
      warning = _joinWarning(
        warning,
        'name「$name」不符合 agentskills 命名规范',
      );
    }
    if (directoryName != null &&
        directoryName.isNotEmpty &&
        directoryName != name) {
      // B3-8：agentskills 规范要求 SKILL.md 父目录末段与 name 一致——
      // 宽松模式仅告警（进 UI 提示），严格模式直接拒（与 skills-ref
      // 对 invalid 样例的判定一致）。
      if (strict) {
        throw SkillParseException(
          'name「$name」与目录名「$directoryName」不一致（严格模式）',
        );
      }
      warning = _joinWarning(
        warning,
        'name「$name」与目录名「$directoryName」不一致',
      );
    }
    if (description.runes.length > 1024) {
      if (strict) throw SkillParseException('description 超过 1024 字符');
      warning = _joinWarning(warning, 'description 超过 1024 字符');
      // G5：按 rune 截断防孤代理。
      description = clipRunes(description, 1024);
    }

    final license = _optionalString(fields['license']);
    var compatibility = _optionalString(fields['compatibility']);
    // B3-8：compatibility 500 字校验（agentskills 规范上限）——此前完全
    // 不校验，超长兼容性说明照单全收。严格拒、宽松截断+告警。
    if (compatibility != null && compatibility.runes.length > 500) {
      if (strict) throw SkillParseException('compatibility 超过 500 字符');
      warning = _joinWarning(warning, 'compatibility 超过 500 字符，已截断');
      // G5：按 rune 截断防孤代理。
      compatibility = clipRunes(compatibility, 500);
    }
    final version = _optionalString(fields['version']);
    final author = _optionalString(fields['author']);
    // C10：YAML 列表形态（allowed-tools: [a, b]）拍平为逗号串——此前经
    // '$v' 字符串化成 "[a, b]" 切分后工具名带括号恒不匹配而失效。
    final allowedRaw = fields['allowed-tools'] ?? fields['allowed_tools'];
    String? allowedTools;
    if (allowedRaw is List) {
      final joined = allowedRaw
          .map((e) => '$e'.trim())
          .where((e) => e.isNotEmpty)
          .join(',');
      allowedTools = joined.isEmpty ? null : joined;
    } else {
      allowedTools = _optionalString(allowedRaw);
    }
    final metadata = <String, String>{};
    final metaRaw = fields['metadata'];
    if (metaRaw is Map) {
      metaRaw.forEach((k, v) {
        if (v == null) return;
        metadata['$k'] = '$v';
      });
    }
    // B11：params 参数 schema（Map 形态；值容忍为标量=仅 description）。
    final params = <String, SkillParam>{};
    final paramsRaw = fields['params'];
    if (paramsRaw is Map) {
      paramsRaw.forEach((k, v) {
        final pname = '$k'.trim();
        if (pname.isEmpty) return;
        if (v is Map) {
          final req = v['required'];
          final def = v['default'] ?? v['defaultValue'];
          params[pname] = SkillParam(
            name: pname,
            description: v['description'] == null ? '' : '${v['description']}'.trim(),
            required: req == true || '$req'.trim().toLowerCase() == 'true',
            defaultValue: def == null ? null : '$def'.trim(),
          );
        } else if (v != null) {
          params[pname] = SkillParam(
            name: pname,
            description: '$v'.trim(),
          );
        }
      });
    }

    return ParsedSkillMd(
      name: name,
      description: description,
      body: body,
      license: license,
      compatibility: compatibility,
      version: version,
      author: author,
      metadata: metadata,
      allowedTools: allowedTools,
      params: params,
      warning: warning,
    );
  }

  static String? _optionalString(dynamic v) {
    if (v == null) return null;
    final s = '$v'.trim();
    return s.isEmpty ? null : s;
  }

  static String? _joinWarning(String? a, String b) {
    if (a == null || a.isEmpty) return b;
    return '$a；$b';
  }

  /// frontmatter 解析：优先走 yaml 包（引号/冒号/数组/嵌套全支持），
  /// 失败或为空时回退极简手写解析，不丢兼容性。
  static Map<String, dynamic> _parseFrontmatter(String front) {
    try {
      final doc = loadYaml(front);
      final out = _yamlToFlatMap(doc);
      if (out.isNotEmpty) return out;
    } catch (_) {}
    return _parseFrontmatterLegacy(front);
  }

  /// YamlMap/YamlList → 普通 Map/List 递归转换，再拍平 metadata/allowed-tools。
  static Map<String, dynamic> _yamlToFlatMap(dynamic node) {
    final result = <String, dynamic>{};
    if (node is! Map) return result;
    for (final entry in node.entries) {
      final key = _yamlScalar(entry.key);
      if (key.isEmpty) continue;
      result[key] = _yamlValue(entry.value);
    }
    return result;
  }

  static String _yamlScalar(dynamic v) => '$v'.trim();

  static dynamic _yamlValue(dynamic v, [int depth = 0]) {
    // C10：深度上限——深嵌套靠 catch-all 降级会丢字段，显式截断标记可观测。
    if (depth > 32) return '<嵌套过深，已截断>';
    if (v is Map) {
      final out = <String, dynamic>{};
      for (final entry in v.entries) {
        out[_yamlScalar(entry.key)] = _yamlValue(entry.value, depth + 1);
      }
      return out;
    }
    if (v is List) {
      return v.map((e) => _yamlValue(e, depth + 1)).toList();
    }
    return v;
  }

  /// 极简回退解析：仅顶层 key:value + metadata 一层缩进 + `|`/`>` 多行。
  static Map<String, dynamic> _parseFrontmatterLegacy(String front) {
    final result = <String, dynamic>{};
    final lines = front.split(RegExp(r'\r?\n'));
    var i = 0;
    while (i < lines.length) {
      final line = lines[i];
      final trimmed = line.trimRight();
      if (trimmed.trim().isEmpty || trimmed.trimLeft().startsWith('#')) {
        i++;
        continue;
      }
      final top = RegExp(r'^([A-Za-z0-9_-]+)\s*:\s*(.*)$').firstMatch(trimmed);
      if (top == null || line.startsWith(' ') || line.startsWith('\t')) {
        i++;
        continue;
      }
      final key = top.group(1)!;
      var value = (top.group(2) ?? '').trim();

      if (value == '|' || value == '>') {
        final buf = StringBuffer();
        i++;
        while (i < lines.length) {
          final l = lines[i];
          if (l.isNotEmpty &&
              !l.startsWith(' ') &&
              !l.startsWith('\t') &&
              RegExp(r'^[A-Za-z0-9_-]+\s*:').hasMatch(l)) {
            break;
          }
          final content = l.startsWith('  ')
              ? l.substring(2)
              : (l.startsWith('\t') ? l.substring(1) : l);
          if (buf.isNotEmpty) buf.writeln();
          buf.write(content);
          i++;
        }
        result[key] = buf.toString().trim();
        continue;
      }

      if (value.isEmpty && key == 'metadata') {
        final map = <String, String>{};
        i++;
        while (i < lines.length) {
          final l = lines[i];
          if (l.trim().isEmpty) {
            i++;
            continue;
          }
          if (!(l.startsWith(' ') || l.startsWith('\t'))) break;
          final m =
              RegExp(r'^\s+([A-Za-z0-9_-]+)\s*:\s*(.*)$').firstMatch(l);
          if (m != null) {
            map[m.group(1)!] = _unquote((m.group(2) ?? '').trim());
          }
          i++;
        }
        result[key] = map;
        continue;
      }

      result[key] = _unquote(value);
      i++;
    }
    return result;
  }

  static String _unquote(String v) {
    if (v.length >= 2) {
      if ((v.startsWith('"') && v.endsWith('"')) ||
          (v.startsWith("'") && v.endsWith("'"))) {
        return v.substring(1, v.length - 1);
      }
    }
    return v;
  }
}

class ParsedSkillMd {
  ParsedSkillMd({
    required this.name,
    required this.description,
    required this.body,
    this.license,
    this.compatibility,
    this.version,
    this.author,
    this.metadata = const {},
    this.allowedTools,
    this.params = const {},
    this.warning,
  });

  final String name;
  final String description;
  final String body;
  final String? license;
  final String? compatibility;
  final String? version;
  final String? author;
  final Map<String, String> metadata;
  final String? allowedTools;

  /// B11：params 参数 schema（无声明为空 map）。
  final Map<String, SkillParam> params;
  final String? warning;
}

/// Skill 加载结构化结果：调用方按 ok 判定，不用正文前缀猜。
class SkillLoadResult {
  SkillLoadResult({required this.ok, required this.body});

  final bool ok;
  final String body;
}
