import 'dart:convert';

import '../diagnostics/app_logger.dart';
import 'provider_config.dart';

/// Agent 角色档：systemPrompt 片段 + 推荐步数/预算 + 工具白名单。
class AgentProfile {
  const AgentProfile({
    required this.id,
    required this.label,
    required this.systemPrompt,
    required this.recommendedSteps,
    required this.recommendedBudget,
    this.allowedTools,
    this.fileRegex,
  });

  final String id;
  final String label;
  final String systemPrompt;
  final int recommendedSteps;
  final int recommendedBudget;

  /// 工具白名单（B5，Roo Code Modes/Zed Agent Profiles 口径）：
  /// null = 不限制（沿用 mode 级 chat/plan/agent 默认集）；非 null = 只允许
  /// 这些工具（load_skill 恒保留，防锁死无法切档）。与 skill 的
  /// allowed-tools、逐工具路径审批规则叠加，deny 优先语义不变。
  final Set<String>? allowedTools;

  /// B8：文件范围白名单（正则，对工作区相对路径匹配）——非空时写类工具
  /// 目标必须命中，否则执行层拒绝（拒信说明档位与原因）。null = 不限制。
  /// 与审批规则叠加：deny 优先，本范围是额外收紧层。
  final String? fileRegex;

  /// 只读调研档工具集（architect 用）：读文件/搜索/诊断/git 只读 + 只读
  /// 子 Agent 派生。写/命令/浏览器/computer-use 一律不进白名单。
  static const readOnlyTools = <String>{
    'read_file',
    'list_files',
    'search_text',
    'search_symbols',
    'get_diagnostics',
    'lsp_hover',
    'git_status',
    'git_diff',
    'git_log',
    'spawn_subagent',
    'poll_task',
  };
}

/// profile 绑定解析结果：主用 + 可选 fallback + 可选规划模型（G2-A）
/// + 可选 worker 模型（F5 Lead/Worker 双模型分工）。
class AgentProfileBinding {
  const AgentProfileBinding({
    this.providerId,
    this.modelId,
    this.fallback,
    this.fallbacks = const [],
    this.editorProviderId,
    this.editorModelId,
    this.planProviderId,
    this.planModelId,
    this.workerProviderId,
    this.workerModelId,
  });

  final String? providerId;
  final String? modelId;

  /// fallback：失败重试一次的备用 provider/model，格式 "providerId/modelId"。
  final String? fallback;

  /// B4：有序回退链（Claude Code fallbackModel 口径）——主用抛错按序切换，
  /// 链穷尽才报错；下一轮自动回主模型（链按轮解析）。非空时优先生效，
  /// 单条 [fallback] 视为链长 1 的兼容写法。
  final List<String> fallbacks;

  /// B3：editor 模型绑定（Aider architect/editor 双模型分工）——Agent
  /// 执行跳（写文件编辑落盘主链）路由到该绑定模型；Plan/Review 跳由
  /// planBinding 承担。两者皆空（默认）= 沿用会话模型，行为与旧版零差异。
  final String? editorProviderId;
  final String? editorModelId;

  /// G2-A Architect 双模型管线（Aider architect/editor 双模型、Continue
  /// model-roles 口径，https://aider.chat/docs/usage/modes.html 、
  /// https://docs.continue.dev/customize/model-roles/00-intro）：
  /// Plan/Review 阶段请求路由到该绑定模型，Agent 主链仍用会话模型。
  /// 两者皆空（默认）= 沿用会话模型，行为与旧版完全一致。
  final String? planProviderId;
  final String? planModelId;

  /// F5 Lead/Worker 双模型（Goose lead-worker 口径）：
  /// 连续 K 轮普通执行步后主链路由到该 worker 模型；worker 连续失败 M 次
  /// 或 Plan/Review/压缩等关键动作回切 lead。两者皆空（默认）= 不启用
  /// worker，行为与旧版完全一致。
  final String? workerProviderId;
  final String? workerModelId;

  Map<String, dynamic> toJson() => {
    if (providerId != null) 'providerId': providerId,
    if (modelId != null) 'modelId': modelId,
    if (fallback != null) 'fallback': fallback,
    if (fallbacks.isNotEmpty) 'fallbacks': fallbacks,
    if (editorProviderId != null) 'editorProviderId': editorProviderId,
    if (editorModelId != null) 'editorModelId': editorModelId,
    if (planProviderId != null) 'planProviderId': planProviderId,
    if (planModelId != null) 'planModelId': planModelId,
    if (workerProviderId != null) 'workerProviderId': workerProviderId,
    if (workerModelId != null) 'workerModelId': workerModelId,
  };

  static AgentProfileBinding fromJson(Map<String, dynamic> j) =>
      AgentProfileBinding(
        providerId: j['providerId'] == null ? null : '${j['providerId']}',
        modelId: j['modelId'] == null ? null : '${j['modelId']}',
        fallback: j['fallback'] == null ? null : '${j['fallback']}',
        fallbacks: [
          if (j['fallbacks'] is List)
            for (final e in (j['fallbacks'] as List)) '$e',
        ],
        editorProviderId:
            j['editorProviderId'] == null ? null : '${j['editorProviderId']}',
        editorModelId:
            j['editorModelId'] == null ? null : '${j['editorModelId']}',
        planProviderId:
            j['planProviderId'] == null ? null : '${j['planProviderId']}',
        planModelId: j['planModelId'] == null ? null : '${j['planModelId']}',
        workerProviderId:
            j['workerProviderId'] == null ? null : '${j['workerProviderId']}',
        workerModelId:
            j['workerModelId'] == null ? null : '${j['workerModelId']}',
      );
}

/// 内置四档：code / architect / ask / debug。
class AgentProfiles {
  static const builtin = <AgentProfile>[
    AgentProfile(
      id: 'code',
      label: '代码',
      systemPrompt: '你专注于写代码：小步修改、每步可回退，优先用工具落盘。',
      recommendedSteps: 45,
      recommendedBudget: 500000,
    ),
    AgentProfile(
      id: 'architect',
      label: '架构',
      systemPrompt: '你专注于架构设计：先只读调研，再输出分层方案与风险点。',
      recommendedSteps: 30,
      recommendedBudget: 400000,
      // B5：architect 纯只读——工具白名单收紧到只读集，越权工具
      // 连 schema 都不下发（双重保险：schema 层 + 执行层拒绝）。
      allowedTools: AgentProfile.readOnlyTools,
    ),
    AgentProfile(
      id: 'ask',
      label: '问答',
      systemPrompt: '你专注于问答解释：不写文件，简洁中文说明原理与步骤。',
      recommendedSteps: 10,
      recommendedBudget: 100000,
      // B5：与 systemPrompt 的"不写文件"语义对齐——只读白名单。
      allowedTools: AgentProfile.readOnlyTools,
    ),
    AgentProfile(
      id: 'debug',
      label: '调试',
      systemPrompt: '你专注于排错：先复现、再定位、最小改动修复并用诊断自检。',
      recommendedSteps: 40,
      recommendedBudget: 400000,
    ),
  ];

  static AgentProfile? byId(String id) {
    for (final p in builtin) {
      if (p.id == id) return p;
    }
    return _custom[id];
  }

  /// B8：.my_ide/agents/*.yaml 自定义档注册表（每轮由 Runner 重载，
  /// 项目同名 slug 覆盖全局——覆盖语义在 AgentProfileYamls.load 内完成）。
  static final Map<String, AgentProfile> _custom = {};

  /// B8：整表替换自定义档（空列表即清空，切回默认恢复）。
  static void replaceCustomProfiles(List<AgentProfile> profiles) {
    _custom
      ..clear()
      ..addEntries([for (final p in profiles) MapEntry(p.id, p)]);
  }

  /// B8：全量档（内置 + 自定义），UI 下拉与遍历用。
  static List<AgentProfile> get all => [...builtin, ..._custom.values];

  /// 解析 SettingsStore agentProfileBindings JSON：
  /// {profileId: {providerId, modelId, fallback}}，容错空/非法。
  static Map<String, AgentProfileBinding> parseBindings(String? raw) {
    if (raw == null || raw.trim().isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final out = <String, AgentProfileBinding>{};
      decoded.forEach((k, v) {
        if (v is! Map) return;
        out['$k'] = AgentProfileBinding.fromJson(Map<String, dynamic>.from(v));
      });
      return out;
    } catch (_) {
      return {};
    }
  }

  /// 绑定落到本次 run 的 provider/model：绑定未命中时回退传入的默认。
  /// fallback 格式 "providerId/modelId"，缺失任一段即视为无 fallback。
  /// 注意：始终返回新对象，避免调用方 ??= 推荐预算时污染传入的共享 model。
  static ResolvedProfileModel resolveBinding(
    AgentProfileBinding binding,
    AiProviderConfig provider,
    AiModelOption model, {
    List<AiProviderConfig>? providers,
  }) {
    AiProviderConfig copyOf(AiProviderConfig p) => AiProviderConfig(
      id: p.id,
      name: p.name,
      baseUrl: p.baseUrl,
      fullUrl: p.fullUrl,
      token: p.token,
      apiStyle: p.apiStyle,
      anthropicVersion: p.anthropicVersion,
      models: p.models,
      extraHeaders: Map<String, String>.from(p.extraHeaders),
      mcpHeaders: Map<String, String>.from(p.mcpHeaders),
      useApiKeyHeader: p.useApiKeyHeader,
      responsesBackground: p.responsesBackground,
      responsesPreviousResponse: p.responsesPreviousResponse,
      responsesWebSearch: p.responsesWebSearch,
      responsesCodeInterpreter: p.responsesCodeInterpreter,
      responsesToolChoice: p.responsesToolChoice,
    );
    AiModelOption copyOfModel(AiModelOption m, {String? id}) => AiModelOption(
      id: id ?? m.id,
      displayName: m.displayName,
      contextLength: m.contextLength,
      supportsThinking: m.supportsThinking,
      supportsVision: m.supportsVision,
      thinkingLevel: m.thinkingLevel,
      enabled: m.enabled,
      customParams: Map<String, String>.from(m.customParams),
    );
    AiProviderConfig? configuredProvider(String id) {
      if (providers == null) return null;
      for (final candidate in providers) {
        if (candidate.id == id) return candidate;
      }
      return null;
    }

    AiModelOption resolveModel(
      AiProviderConfig resolvedProvider,
      String id,
      AiModelOption fallback,
    ) {
      for (final candidate in resolvedProvider.models) {
        if (candidate.id == id) return copyOfModel(candidate);
      }
      // D6-L20：模型未命中不再静默套用主模型能力——绑定配置打错模型 id
      // 时，此前沿用 main 模型的 contextLength/视觉/思考档位，本地能力
      // 与真实模型不符且无任何提示。现 warn 可观测（仍返回请求 id 的
      // 模型占位，由服务端对不存在的 id 报出真实错误）。
      AppLogger.instance.warn(
        'agent',
        '角色档绑定模型「$id」在供应商「${resolvedProvider.name}」中不存在，'
        '已按请求 id 继续（能力档位为默认值），请检查 agentProfileBindings 配置',
      );
      return copyOfModel(fallback, id: id);
    }

    final providerId = binding.providerId?.trim() ?? '';
    final modelId = binding.modelId?.trim() ?? '';
    final configuredMain = providerId.isEmpty
        ? null
        : configuredProvider(providerId);
    final resolvedProvider = copyOf(configuredMain ?? provider);
    if (providers == null && providerId.isNotEmpty) {
      resolvedProvider.name = providerId;
    }
    final resolvedModel = modelId.isEmpty
        ? copyOfModel(model)
        : resolveModel(resolvedProvider, modelId, model);
    // B4：有序回退链——binding.fallbacks 非空优先；单条 fallback 视为链
    // 长 1 的兼容写法。逐项解析（供应商缺配/打错项跳过并可观测），链穷尽
    // 才由调用方报错；下一轮按轮重解析自动回主模型。
    final chainEntries = <String>[
      if (binding.fallbacks.isNotEmpty)
        for (final e in binding.fallbacks) e.trim(),
      if (binding.fallbacks.isEmpty &&
          (binding.fallback?.trim() ?? '').isNotEmpty)
        binding.fallback!.trim(),
    ];
    final fallbackChain = <(AiProviderConfig, AiModelOption)>[];
    for (final entry in chainEntries) {
      if (!entry.contains('/')) continue;
      final idx = entry.indexOf('/');
      final fbProviderId = entry.substring(0, idx).trim();
      final fbModelId = entry.substring(idx + 1).trim();
      if (fbProviderId.isEmpty || fbModelId.isEmpty) continue;
      final configuredFallback = configuredProvider(fbProviderId);
      // D6-L20：providers 未下发（null）时 fallback 只能落在主供应商上
      // （旧调用方兼容语义保留），但配置打错/供应商表缺失时该静默同主
      // 完全不可见——此处 warn 可观测，重试路径的实际落点不再隐蔽。
      if (providers == null) {
        AppLogger.instance.warn(
          'agent',
          '角色档 fallback「$entry」未校验（供应商表未下发），'
          '重试将落在主供应商上，请确认配置',
        );
        final fbP = copyOf(provider)..name = fbProviderId;
        fallbackChain.add((fbP, resolveModel(fbP, fbModelId, model)));
      } else if (configuredFallback != null) {
        final fbP = copyOf(configuredFallback);
        fallbackChain.add((fbP, resolveModel(fbP, fbModelId, model)));
      } else {
        // D6-L20：fallback 供应商 id 打错——同样可观测，不静默丢弃。
        AppLogger.instance.warn(
          'agent',
          '角色档 fallback 供应商「$fbProviderId」不存在，'
          '本次不启用该级 fallback',
        );
      }
    }
    final fallbackProvider = fallbackChain.isEmpty
        ? null
        : fallbackChain.first.$1;
    final fallbackModel = fallbackChain.isEmpty
        ? null
        : fallbackChain.first.$2;
    return ResolvedProfileModel(
      provider: resolvedProvider,
      model: resolvedModel,
      fallbackProvider: fallbackProvider,
      fallbackModel: fallbackModel,
      fallbackChain: fallbackChain,
    );
  }
}

/// profile 绑定解析结果：主用 + 可选 fallback + 有序回退链（B4）。
class ResolvedProfileModel {
  const ResolvedProfileModel({
    required this.provider,
    required this.model,
    this.fallbackProvider,
    this.fallbackModel,
    this.fallbackChain = const [],
  });

  final AiProviderConfig provider;
  final AiModelOption model;
  final AiProviderConfig? fallbackProvider;
  final AiModelOption? fallbackModel;

  /// B4：有序回退链（fallbacks 非空优先，单条 fallback 为链长 1 兼容）；
  /// 空链 = 未配置回退，行为与旧版零差异。
  final List<(AiProviderConfig, AiModelOption)> fallbackChain;
}
