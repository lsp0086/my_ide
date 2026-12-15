part of 'skill_manager.dart';

/// 加载域：Skill 目录/文件解析与目录拷贝；
/// 路径安全纯函数（原 private static）转同库顶层函数。
extension _SkillManagerScanExt on SkillManager {
Future<AgentSkill?> _tryLoadSkillDir(
  Directory dir, {
  required SkillScope scope,
  required String sourceLabel,
}) async {
  final skillMd = File(p.join(dir.path, 'SKILL.md'));
  if (!await skillMd.exists()) {
    // 兼容 skill.md
    final alt = File(p.join(dir.path, 'skill.md'));
    if (!await alt.exists()) return null;
    return _loadFromFile(
      alt,
      dir: dir,
      scope: scope,
      sourceLabel: sourceLabel,
    );
  }
  return _loadFromFile(
    skillMd,
    dir: dir,
    scope: scope,
    sourceLabel: sourceLabel,
  );
}

Future<AgentSkill?> _loadFromFile(
  File file, {
  required Directory dir,
  required SkillScope scope,
  required String sourceLabel,
}) async {
  try {
    // R-SKILL-LINK：SKILL.md 文件级符号链接 fail-closed——scanRoot 只拒
    // 目录链接与顶层 Link 条目，目录内的 `SKILL.md -> /etc/xxx` 文件链接
    // 此前被 readAsString 跟随，把区外任意文件内容读进 skill body
    // （与 rules_hooks 项目规则拒链接注入同口径）。
    if (FileSystemEntity.isLinkSync(file.path) ||
        FileSystemEntity.isLinkSync(dir.path)) {
      debugPrint('Skill is symlink, skip ${file.path}');
      return null;
    }
    // 大文件门禁：SKILL.md 先 stat，超 1MB 即拒载（8000 截断在拼接后，
    // 无门禁时大文件全量进内存可 OOM）。
    try {
      if (await file.length() > 1024 * 1024) {
        debugPrint('Skill too large, skip ${file.path}');
        return null;
      }
    } catch (_) {}
    // C2：有界读收口——length() 快照与 readAsString() 之间同样存在 await
    // 窗口，窗口内 SKILL.md 被外部涨大即全量进内存（修前的 length 门禁只
    // 护住"读前"这一刻）。改 openRead(0, cap+1) 有界读，读入超过 1MB
    // 返回 null，按上方 too large 同口径跳过（与 agent_tools_paths
    // ._readBoundedText / 版本库 CheckpointStore.readFileBounded 同款）。
    final raw = await _readSkillBoundedText(file, 1024 * 1024);
    if (raw == null) {
      debugPrint('Skill too large, skip ${file.path}');
      return null;
    }
    final parsed = SkillMdParser.parse(
      raw,
      directoryName: p.basename(dir.path),
      // B3-8：严格模式下不合规 skill 抛错被下方 catch 记为跳过原因，
      // 不再告警放行。
      strict: _strictParse,
    );
    final skill = AgentSkill(
      name: parsed.name,
      description: parsed.description,
      body: parsed.body,
      directoryPath: dir.path,
      skillMdPath: file.path,
      scope: scope,
      sourceLabel: sourceLabel,
      license: parsed.license,
      compatibility: parsed.compatibility,
      version: parsed.version,
      author: parsed.author,
      metadata: parsed.metadata,
      allowedTools: parsed.allowedTools,
      params: parsed.params,
      parseWarning: parsed.warning,
    );
    // H9：frontmatter 可选 fingerprints 标记清单——解析后按 skill id 记账
    // （AgentSkill 无此字段，侧车存储；未声明不记账 = 默认启用语义不变）。
    final fps = parseSkillFingerprintsForTest(raw);
    if (fps.isNotEmpty) {
      _fingerprintProfiles[skill.id] = fps;
    } else {
      _fingerprintProfiles.remove(skill.id);
    }
    return skill;
  } catch (e) {
    debugPrint('Skill load failed ${file.path}: $e');
    return null;
  }
}

/// C2：SKILL.md 有界读——openRead(0, cap+1) 逐片累加，读入超过 [cap]
/// 即返回 null（调用方按 too large 跳过）。与全仓既有口径同款：
/// agent_tools_paths._readBoundedText / 版本库 readFileBounded
/// （"length 判定→readAsString 全量读"之间的 TOCTOU 窗口——读前文件
/// 被外部涨大即全量进内存；提前 break 由 await-for 自动取消订阅，FD
/// 不泄漏；IO/utf8 错误原样上抛，由 _loadFromFile 外层 catch 处理）。
Future<String?> _readSkillBoundedText(File file, int cap) async {
  final chunks = <int>[];
  var total = 0;
  await for (final part in file.openRead(0, cap + 1)) {
    chunks.addAll(part);
    total += part.length;
    if (total > cap) return null;
  }
  return utf8.decode(chunks);
}

Future<void> _copyDir(Directory src, Directory dest) async {
  await dest.create(recursive: true);
  // R3-3 导入总量门禁：SKILL.md 的 1MB 门禁只护入口文件，恶意/误选
  // 超大目录（node_modules 等）递归拷贝无界即卡死/撑爆磁盘。
  // 单文件 >64MB、累计 >2000 文件或 >256MB 即中止（agentskills.io
  // 无上限规范 + VS Code 扩展安装大小先例口径）。
  var files = 0;
  var totalBytes = 0;
  Future<void> copy(Directory s, Directory d) async {
    await d.create(recursive: true);
    await for (final entity in s.list(recursive: false, followLinks: false)) {
      final name = p.basename(entity.path);
      // 导入跳过外链：copy 语义跟随外链会把区外文件拷入 skills，
      // 此前 Directory/File 分支按实体类型仍会拷贝外链目标内容。
      try {
        if (FileSystemEntity.typeSync(entity.path, followLinks: false) ==
            FileSystemEntityType.link) {
          continue;
        }
      } catch (_) {
        continue;
      }
      if (entity is Directory) {
        await copy(entity, Directory(p.join(d.path, name)));
      } else if (entity is File) {
        files++;
        if (files > 2000) {
          throw StateError('skill 目录文件数超过 2000，已中止导入');
        }
        var size = 0;
        try {
          size = await entity.length();
        } catch (_) {}
        if (size > 64 * 1024 * 1024) {
          throw StateError('skill 含超过 64MB 的单文件「$name」，已中止导入');
        }
        totalBytes += size;
        if (totalBytes > 256 * 1024 * 1024) {
          throw StateError('skill 目录总大小超过 256MB，已中止导入');
        }
        await entity.copy(p.join(d.path, name));
      }
    }
  }

  await copy(src, dest);
}

/// H9：工作区加载/切换/刷新后同步指纹命中——扫描工作区根目录顶层条目名，
/// 声明了 fingerprints 的 skill 任一标记命中即自动启用，标记全消失即
/// 自动停用（用户显式禁用仍优先，见 isEnabled）。mtime 复扫去重：
/// 根未切换且根目录 mtime 未变时跳过（目录条目增删必更新 mtime，
/// 标记文件的增删正是本检测关心的变化面）。无工作区时清空激活集。
Future<void> _syncFingerprintSkills() async {
  void replaceActive(Set<String> next) {
    var changed = next.length != _fingerprintActiveIds.length;
    if (!changed) {
      for (final id in next) {
        if (!_fingerprintActiveIds.contains(id)) {
          changed = true;
          break;
        }
      }
    }
    _fingerprintActiveIds
      ..clear()
      ..addAll(next);
    if (changed) notifySkillsChanged();
  }

  final root = _workspaceRoot;
  if (root == null || root.isEmpty) {
    _fingerprintScanRoot = null;
    _fingerprintScanStamp = null;
    if (_fingerprintActiveIds.isNotEmpty) replaceActive(const <String>{});
    return;
  }
  DateTime? stamp;
  try {
    stamp = (await Directory(root).stat()).modified;
  } catch (_) {}
  // mtime 复扫去重：根相同且 mtime 未变时，先按已声明标记名做存在性复核，
  // 命中集与当前一致才跳过。Windows/NTFS 目录 mtime 更新有迟滞（标记增删
  // 后短时间内 stat 仍返回旧值），直接按 mtime 跳过会漏检标记变化（Windows
  // CI 实测误判）；复核只是 ≤指纹上限次数的 exists()，开销可控，且与全量
  // 扫描语义等价——激活集只依赖标记名在根目录顶层是否存在。
  if (root == _fingerprintScanRoot &&
      stamp != null &&
      stamp == _fingerprintScanStamp) {
    final rechecked = await _activeByMarkerPresence(root);
    var same = rechecked.length == _fingerprintActiveIds.length;
    if (same) {
      for (final id in rechecked) {
        if (!_fingerprintActiveIds.contains(id)) {
          same = false;
          break;
        }
      }
    }
    if (same) return;
    _fingerprintScanCount++;
    replaceActive(rechecked);
    return;
  }
  _fingerprintScanRoot = root;
  _fingerprintScanStamp = stamp;
  _fingerprintScanCount++;
  final names = <String>{};
  try {
    await for (final e in Directory(root).list(followLinks: false)) {
      names.add(p.basename(e.path));
    }
  } catch (_) {}
  final active = <String>{};
  for (final s in _skills) {
    final fps = _fingerprintProfiles[s.id];
    if (fps == null || fps.isEmpty) continue;
    if (fps.any(names.contains)) active.add(s.id);
  }
  replaceActive(active);
}

/// 按已声明 fingerprints 在工作区根目录的存在性直接计算激活集（与全量
/// 扫描等价：激活集只依赖标记名在根目录顶层是否存在）。
Future<Set<String>> _activeByMarkerPresence(String root) async {
  final active = <String>{};
  for (final s in _skills) {
    final fps = _fingerprintProfiles[s.id];
    if (fps == null || fps.isEmpty) continue;
    var hit = false;
    for (final name in fps) {
      try {
        if (await File(p.join(root, name)).exists()) {
          hit = true;
          break;
        }
      } catch (_) {}
    }
    if (hit) active.add(s.id);
  }
  return active;
}
}

/// H9（测试可见，纯函数）：解析 SKILL.md frontmatter 的可选
/// `fingerprints` 字段（工作区根目录标记文件名清单，如
/// `fingerprints: ["uv.lock", "deno.json", "package.json"]`）。
/// 兼容 YAML 流式与块式（`- uv.lock` 逐行）两种写法；yaml 解析失败时
/// 回退正则提取。条目去空白/去引号、去重，超上限清单/单项按上限截断；
/// 含路径分隔符的条目视为非法丢弃（标记只认工作区根目录顶层文件名）。
/// 无该字段/解析不出返回空表（调用方按"未声明"处理，默认启用语义不变）。
List<String> parseSkillFingerprintsForTest(String raw) {
  final text = raw.replaceFirst(RegExp(r'^\uFEFF'), '');
  final front =
      RegExp(r'^---\r?\n([\s\S]*?)\r?\n---').firstMatch(text)?.group(1);
  if (front == null || front.trim().isEmpty) return const [];
  // 快速预判：字段不存在直接返回，避免每个 SKILL.md 都跑一次 yaml 解析。
  if (!RegExp(r'^\s*fingerprints\s*:', multiLine: true).hasMatch(front)) {
    return const [];
  }
  final out = <String>[];
  void add(String item) {
    var v = item.trim();
    if (v.length >= 2 &&
        ((v.startsWith('"') && v.endsWith('"')) ||
            (v.startsWith("'") && v.endsWith("'")))) {
      v = v.substring(1, v.length - 1).trim();
    }
    if (v.isEmpty) return;
    if (v.contains('/') || v.contains('\\')) return; // 只认根目录顶层文件名
    if (v.length > SkillManager.fingerprintMaxNameLen) {
      v = v.substring(0, SkillManager.fingerprintMaxNameLen);
    }
    if (!out.contains(v) && out.length < SkillManager.fingerprintMaxEntries) {
      out.add(v);
    }
  }

  List<String> fromYamlNode(dynamic node) {
    final list = <String>[];
    if (node is YamlList) {
      for (final e in node) {
        if (e == null) continue;
        list.add('$e');
      }
    } else if (node is String) {
      // 流式非列表形态（fingerprints: uv.lock）：单标记。
      list.add(node);
    }
    return list;
  }

  try {
    final doc = loadYaml(front);
    if (doc is YamlMap && doc['fingerprints'] != null) {
      for (final item in fromYamlNode(doc['fingerprints'])) {
        add(item);
      }
      if (out.isNotEmpty) return out;
    }
  } catch (_) {}
  // 回退一：流式列表 `fingerprints: ["a", 'b', c]`。
  final flow = RegExp(
    r'^\s*fingerprints\s*:\s*\[([^\]]*)\]',
    multiLine: true,
  ).firstMatch(front);
  if (flow != null) {
    for (final item in flow.group(1)!.split(',')) {
      add(item);
    }
    if (out.isNotEmpty) return out;
  }
  // 回退二：块式列表 `fingerprints:` + 缩进 `- a` 行。
  final block = RegExp(
    r'^\s*fingerprints\s*:\s*\r?\n((?:[ \t]+-[^\r\n]*(?:\r?\n|$))*)',
    multiLine: true,
  ).firstMatch(front);
  if (block != null) {
    for (final m in RegExp(r'[ \t]+-\s*(.+)$')
        .allMatches(block.group(1)!)) {
      add(m.group(1)!.trim());
    }
  }
  return out;
}

/// D9：系统敏感目录判定（UI 添加侧）——根、未展开 ~、系统前缀一律拒。
bool _isSystemForbiddenDir(String normalized) {
  final t = p.normalize(normalized).replaceAll('\\', '/');
  if (t == '/' || t.isEmpty) return true;
  if (t.startsWith('~')) return true;
  const forbidden = <String>[
    '/etc', '/usr', '/bin', '/sbin', '/boot', '/dev', '/proc', '/sys',
    '/opt', '/System', '/Library', '/private/etc', '/private/usr',
    '/private/var/log', '/private/var/db', '/private/var/root',
    '/Windows', '/Program Files', '/Program Files (x86)',
    '/var/log', '/var/db', '/var/root',
  ];
  for (final f in forbidden) {
    if (t == f || t.startsWith('$f/')) return true;
  }
  return false;
}

bool _hasDotDotSegment(String path) {
  for (final seg in path.split('/')) {
    if (seg == '..') return true;
  }
  return false;
}

/// 在 SKILL.md frontmatter 的 metadata 块注入 `mcp-server` 与
/// `mcp-skill-uri` 行；无 metadata 块则在 frontmatter 末尾追加。两个值
/// 均以 JSON 字符串字面量写入（冒号/换行/引号安全）。已有同名键时保持
/// 原值不覆写。
String _injectMcpOrigin(String raw, String serverName, String skillUri) {
  final text = raw.replaceFirst(RegExp(r'^\uFEFF'), '');
  final match = RegExp(
    r'^---\r?\n([\s\S]*?)\r?\n---',
  ).firstMatch(text);
  if (match == null) return raw;
  final front = match.group(1) ?? '';
  final hasOrigin =
      RegExp(r'^\s*mcp-server\s*:', multiLine: true).hasMatch(front);
  final hasUri =
      RegExp(r'^\s*mcp-skill-uri\s*:', multiLine: true).hasMatch(front);
  if (hasOrigin && hasUri) return raw;
  final quotedServer = jsonEncode(serverName);
  final quotedUri = jsonEncode(skillUri);
  final metaLine =
      RegExp(r'^metadata\s*:\s*$', multiLine: true).firstMatch(front);
  final String nextFront;
  if (metaLine != null) {
    final added = StringBuffer(metaLine.group(0)!);
    if (!hasOrigin) added.writeln('\n  mcp-server: $quotedServer');
    if (!hasUri) added.writeln('\n  mcp-skill-uri: $quotedUri');
    nextFront = front.replaceFirst(metaLine.group(0)!, added.toString().trimRight());
  } else {
    nextFront = '$front\nmetadata:\n'
        '${hasOrigin ? '' : '  mcp-server: $quotedServer\n'}'
        '${hasUri ? '' : '  mcp-skill-uri: $quotedUri'}';
  }
  return text.replaceFirst(
    RegExp(r'^---\r?\n[\s\S]*?\r?\n---'),
    '---\n$nextFront\n---',
  );
}
