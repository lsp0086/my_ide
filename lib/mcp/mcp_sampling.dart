import 'dart:async';

import '../ai/agent_client.dart';
import '../ai/provider_config.dart';
import '../settings/settings_store.dart';

/// F6：sampling/createMessage → 现有模型通道（AgentClient）有界补全桥。
///
/// main 按设置开关装配为 McpManager.samplingForwardHandler：设置开启且当前
/// 供应商/模型已配置时真实转发，否则返回 null（协议侧回结构化拒绝，绝不
/// 静默烧 token）。有界三重：maxTokens 请求上限钳 16~[maxTokensCap]、回填
/// 文本长度上限 [maxReplyChars]、转发总超时由协议侧
/// mcpSamplingForwardTimeoutForTest（默认 120s）兜底。
class McpSamplingBridge {
  McpSamplingBridge({AgentClient? client})
      : _injected = client,
        _own = client == null ? AgentClient() : null;

  final AgentClient? _injected;
  final AgentClient? _own;

  AgentClient get _client => _injected ?? _own!;

  /// 输出 token 请求上限：server 请求更大值也钳到 1024 封顶（下限 16，
  /// Responses max_output_tokens 服务端下限）。
  static const int maxTokensCap = 1024;

  /// 回填文本字符上限：防超长输出撑爆 MCP server 侧上下文。
  static const int maxReplyChars = 16 * 1024;

  /// 输入有界（C9）：server 声明的 messages 系统提示/单条内容此前无上限，
  /// 万条消息或 MB 级单条可未经修剪全量进模型上下文。
  static const int maxInputMessages = 50;
  static const int maxInputCharsPerMessage = 16 * 1024;
  static const int maxSystemPromptChars = 8 * 1024;

  /// 解析当前供应商+模型（activeProviderId/activeModelId）：未配置返回
  /// null（不转发）。与编辑器 inline 补全同口径。
  ({AiProviderConfig provider, AiModelOption model})? resolveActiveModel(
    SettingsStore settings,
  ) {
    try {
      final activeId = settings.activeProviderId;
      if (activeId == null || activeId.isEmpty) return null;
      for (final entry in settings.providersRaw) {
        final provider = AiProviderConfig.fromJson(entry);
        if (provider.id != activeId) continue;
        final modelId = settings.activeModelId;
        if (modelId == null || modelId.isEmpty) return null;
        for (final m in provider.models) {
          if (m.id == modelId) return (provider: provider, model: m);
        }
        return null;
      }
    } catch (_) {}
    return null;
  }

  /// MCP sampling params → 一次有界补全。返回 null=不可用（消息为空/模型
  /// 通道失败）；结果回填 role/content{type:text}/model。
  Future<Map<String, dynamic>?> forward(
    Map<String, dynamic> params, {
    required AiProviderConfig provider,
    required AiModelOption model,
  }) async {
    final messages = <Map<String, dynamic>>[];
    var system = '${params['systemPrompt'] ?? ''}'.trim();
    if (system.length > maxSystemPromptChars) {
      system = system.substring(0, maxSystemPromptChars);
    }
    if (system.isNotEmpty) {
      messages.add({'role': 'system', 'content': system});
    }
    final raw = params['messages'];
    if (raw is! List || raw.isEmpty) return null;
    // 只取最近 maxInputMessages 条（server 声明超限时保留时序最近段）。
    final boundedRaw = raw.length > maxInputMessages
        ? raw.sublist(raw.length - maxInputMessages)
        : raw;
    for (final m in boundedRaw) {
      if (m is! Map) continue;
      // role 有界收敛：MCP 仅允许 user/assistant，其余按 user 处理。
      final role = '${m['role'] ?? 'user'}' == 'assistant'
          ? 'assistant'
          : 'user';
      final text = _contentText(m['content']);
      messages.add({
        'role': role,
        'content': text.length > maxInputCharsPerMessage
            ? text.substring(0, maxInputCharsPerMessage)
            : text,
      });
    }
    // maxTokens 上限：server 请求值钳 16~1024（缺省 512）。
    // C7：字符串数字形态归一（server 以字符串回 maxTokens 时不再回落 512 误判）。
    final rawMax = params['maxTokens'];
    final requested = rawMax is num
        ? rawMax.toInt()
        : (int.tryParse('$rawMax'.trim()) ?? 512);
    final cap = requested.clamp(16, maxTokensCap);
    final reply = StringBuffer();
    try {
      await for (final e in _client.streamChatBounded(
        provider: provider,
        model: model,
        messages: messages,
        maxTokens: cap,
      )) {
        final c = e.content;
        if (c == null || c.isEmpty) continue;
        final rest = maxReplyChars - reply.length;
        if (rest <= 0) continue;
        reply.write(c.length <= rest ? c : c.substring(0, rest));
      }
    } catch (_) {
      return null;
    }
    return {
      'role': 'assistant',
      'content': {'type': 'text', 'text': reply.toString().trim()},
      'model': model.id,
    };
  }

  static String _contentText(dynamic content) {
    if (content is String) return content;
    if (content is Map && content['text'] is String) {
      return content['text'] as String;
    }
    // C7：数组型 content（多部件混合）拼接 text 部件——此前当空文本丢弃。
    if (content is List) {
      final buf = StringBuffer();
      for (final part in content) {
        if (part is Map && part['text'] is String) {
          buf.write(part['text'] as String);
        } else if (part is String) {
          buf.write(part);
        }
        if (buf.length >= maxInputCharsPerMessage) break;
      }
      final joined = buf.toString();
      return joined.length > maxInputCharsPerMessage
          ? joined.substring(0, maxInputCharsPerMessage)
          : joined;
    }
    return '';
  }
}
