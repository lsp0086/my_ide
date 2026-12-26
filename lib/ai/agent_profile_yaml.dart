import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../diagnostics/app_logger.dart';
import '../version/checkpoint_store.dart' show CheckpointStore;
import 'agent_profiles.dart';

/// B8：.my_ide/agents/*.yaml 自定义角色档（Roo Code custom modes /
/// Zed Agent Profiles 口径，https://roocodeinc.github.io/Roo-Code/
/// advanced-usage/available-tools/switch-mode/ 、
/// https://zed.dev/docs/ai/agent-profiles ）。
///
/// 两级目录：全局 `~/.my_ide/agents/*.yaml` + 项目
/// `<workspaceRoot>/.my_ide/agents/*.yaml`，项目同名 slug 覆盖全局。
/// 文件字段：slug/id、label/name、description|prompt|systemPrompt（角色提示）、
/// tools（工具名列表或 `readonly` 预设=只读集）、fileRegex（文件范围白名单，
/// 对工作区相对路径匹配）、model（`providerId/modelId` 绑定模型）、
/// steps/budget（推荐步数/预算，可空）。单文件解析失败跳过（warn 可观测），
/// 不阻断其余档与主流程；与审批规则取交集时 deny 优先语义不变
///（白名单/文件范围是额外收紧层，审批 deny 仍最先）。
class AgentProfileYamls {
  /// 扫描两级目录并解析，返回自定义档与随档模型绑定。
  /// [homeDir] 可注入（测试），缺省取环境 HOME。
  static Future<LoadedAgentProfiles> load({
    required String? workspaceRoot,
    String? homeDir,
  }) async {
    final profiles = <String, AgentProfile>{};
    final bindings = <String, AgentProfileBinding>{};
    final home = homeDir ?? Platform.environment['HOME'] ?? '.';
    final dirs = <String>[
      p.join(home, '.my_ide', 'agents'),
      if (workspaceRoot != null && workspaceRoot.trim().isNotEmpty)
        p.join(workspaceRoot.trim(), '.my_ide', 'agents'),
    ];
    for (final dirPath in dirs) {
      final dir = Directory(dirPath);
      List<FileSystemEntity> files;
      try {
        if (!dir.existsSync()) continue;
        files = dir.listSync();
      } catch (_) {
        continue;
      }
      for (final f in files) {
        if (f is! File) continue;
        final lower = p.basename(f.path).toLowerCase();
        if (!lower.endsWith('.yaml') && !lower.endsWith('.yml')) continue;
        try {
          // 有界读（单 FD 判大+读）：HOME/工作区 .my_ide/agents 随克隆即
          // 落地，植入 GB 级 yaml 此前 loadYaml(readAsStringSync) 全量进
          // 内存即 OOM；超 1MB 跳过该文件（缺失/解码错误由外层 catch 处理）。
          final text = CheckpointStore.readTextBoundedSync(f, 1024 * 1024);
          if (text == null) continue;
          final doc = loadYaml(text);
          if (doc is! Map) continue;
          final slug = '${doc['slug'] ?? doc['id'] ?? ''}'.trim();
          if (slug.isEmpty) continue;
          final label = '${doc['label'] ?? doc['name'] ?? slug}'.trim();
          final prompt =
              '${doc['description'] ?? doc['prompt'] ?? doc['systemPrompt'] ?? ''}'
                  .trim();
          Set<String>? allowed;
          final toolsRaw = doc['tools'];
          if (toolsRaw is String && toolsRaw.trim() == 'readonly') {
            allowed = AgentProfile.readOnlyTools;
          } else if (toolsRaw is YamlList) {
            final list = [
              for (final e in toolsRaw) '$e'.trim(),
            ].where((e) => e.isNotEmpty).toSet();
            if (list.isNotEmpty) allowed = list;
          } else if (toolsRaw is List) {
            final list = [
              for (final e in toolsRaw) '$e'.trim(),
            ].where((e) => e.isNotEmpty).toSet();
            if (list.isNotEmpty) allowed = list;
          }
          final regex = '${doc['fileRegex'] ?? doc['fileGlob'] ?? ''}'.trim();
          final steps = doc['steps'] is int ? doc['steps'] as int : 45;
          final budget = doc['budget'] is int ? doc['budget'] as int : 500000;
          profiles[slug] = AgentProfile(
            id: slug,
            label: label,
            systemPrompt: prompt.isEmpty ? '自定义角色档「$label」。' : prompt,
            recommendedSteps: steps,
            recommendedBudget: budget,
            allowedTools: allowed,
            fileRegex: regex.isEmpty ? null : regex,
          );
          final model = '${doc['model'] ?? ''}'.trim();
          if (model.contains('/')) {
            final i = model.indexOf('/');
            final pid = model.substring(0, i).trim();
            final mid = model.substring(i + 1).trim();
            if (pid.isNotEmpty && mid.isNotEmpty) {
              bindings[slug] = AgentProfileBinding(
                providerId: pid,
                modelId: mid,
              );
            }
          }
        } catch (e) {
          try {
            AppLogger.instance.warn(
              'agent',
              '角色档 ${f.path} 解析失败已跳过：$e',
            );
          } catch (_) {}
        }
      }
    }
    return LoadedAgentProfiles(
      profiles: profiles.values.toList(),
      bindings: bindings,
    );
  }
}

/// 加载结果：自定义档列表 + slug→模型绑定。
class LoadedAgentProfiles {
  const LoadedAgentProfiles({
    required this.profiles,
    required this.bindings,
  });

  final List<AgentProfile> profiles;
  final Map<String, AgentProfileBinding> bindings;
}
