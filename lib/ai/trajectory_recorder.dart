import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../diagnostics/app_logger.dart';

/// 一轮 Agent 执行的逐步轨迹记录器——对齐开源 trae-agent 的
/// `TrajectoryRecorder`（bytedance/trae-agent，trae_agent/utils/
/// trajectory_recorder.py）。
///
/// 为什么需要它：trae-agent 每一步都把「发给模型的完整 messages + 模型响应 +
/// 工具调用 + 工具结果 + 步骤状态」落进一份 trajectory JSON，出问题时直接看
/// 这一步到底把什么塞给了模型。my_ide 此前只有轮末一条 assistant 消息
/// （含 toolTrace 摘要），**看不到每步真正发出去的 messages**，于是"上下文
/// 没传/传重/断链"只能靠猜。
///
/// 本文件只做记录，不参与请求构造，不影响任何行为：
/// - 每个会话每轮一份 `.my_ide/trajectory/trajectory_<session>_<时间戳>.json`；
/// - 单条消息正文截断到 [maxMessageChars]（结构完整、体积可控）；
/// - 每步做一次协议自检：assistant.tool_calls 与 tool 结果必须成对，
///   断链写进该步 `protocol_warnings`（这正是"模型失忆/400"的硬证据）；
/// - 任何 IO 失败只 warn，绝不抛给主循环。
class AgentTrajectoryRecorder {
  AgentTrajectoryRecorder({
    required this.rootPath,
    required this.sessionId,
    required this.provider,
    required this.model,
    this.maxMessageChars = 3000,
    this.maxKeptMessages = 60,
  });

  /// 工作区根（落盘目录 `.my_ide/trajectory`）。
  final String rootPath;
  final String sessionId;
  final String provider;
  final String model;
  final int maxMessageChars;

  /// 轨迹里最多保留的消息条数（另加头部 2 条 system）。
  final int maxKeptMessages;

  final Stopwatch _watch = Stopwatch();
  final Map<String, Object?> _data = <String, Object?>{};
  String? _filePath;
  bool _started = false;
  bool _finalized = false;

  /// 轨迹文件绝对路径（start 之前为 null）。
  String? get filePath => _filePath;

  /// 开始一轮记录：写入 task/provider/model/起点。
  Future<void> start({
    required String task,
    required int? maxSteps,
  }) async {
    if (_started) return;
    // 无工作区（纯 chat 会话）不落盘：没有工具调用就谈不上上下文断链，
    // 也避免把文件写到进程 cwd 下去。
    if (rootPath.trim().isEmpty) return;
    _started = true;
    _watch.start();
    final dir = Directory(p.join(rootPath, '.my_ide', 'trajectory'));
    final stamp = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '')
        .replaceAll('.', '')
        .replaceAll('-', '');
    final safeSession = sessionId.isEmpty ? 'session' : sessionId;
    _filePath = p.join(dir.path, 'trajectory_${safeSession}_$stamp.json');
    _data
      ..['task'] = task
      ..['session_id'] = sessionId
      ..['start_time'] = DateTime.now().toIso8601String()
      ..['provider'] = provider
      ..['model'] = model
      ..['max_steps'] = maxSteps
      ..['llm_interactions'] = <Object?>[]
      ..['agent_steps'] = <Object?>[]
      ..['success'] = false
      ..['final_result'] = null;
    await _flush();
  }

  /// 记录一步：messages 是**本步实际发给模型**的完整列表。
  ///
  /// [state] 对齐 trae-agent 的步骤状态：thinking / calling_tool /
  /// completed / error。
  Future<void> recordStep({
    required int step,
    required String state,
    required List<Map<String, dynamic>> messages,
    List<String> toolsAvailable = const <String>[],
    String? responseContent,
    List<Map<String, dynamic>> toolCalls = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> toolResults = const <Map<String, dynamic>>[],
    String? error,
  }) async {
    if (!_started) return;
    final warnings = _checkProtocol(messages);
    // 体积保护：超长会话每次请求都是全量历史，逐步落全量会把轨迹撑到几十 MB。
    // 保留头部 system 段（规则/记忆/待办都在这里）+ 最近 [maxKeptMessages] 条，
    // 中间省略条数写明，结构与断链结论不受影响。
    final kept = messages.length <= maxKeptMessages + 2
        ? messages
        : <Map<String, dynamic>>[
            ...messages.take(2),
            ...messages.skip(messages.length - maxKeptMessages),
          ];
    final omitted = messages.length - kept.length;
    final serialized = <Map<String, Object?>>[
      for (final m in kept) _serializeMessage(m),
    ];
    final clippedResponse = responseContent == null
        ? null
        : _clip(responseContent);
    final stepData = <String, Object?>{
      'step_number': step + 1,
      'timestamp': DateTime.now().toIso8601String(),
      'state': state,
      'message_count': messages.length,
      'message_roles': <String>[for (final m in messages) '${m['role']}'],
      'tools_available': toolsAvailable,
      'llm_messages': serialized,
      if (omitted > 0) 'messages_omitted': omitted,
      if (warnings.isNotEmpty) 'protocol_warnings': warnings,
      'llm_response': ?clippedResponse,
      if (toolCalls.isNotEmpty) 'tool_calls': toolCalls,
      if (toolResults.isNotEmpty) 'tool_results': toolResults,
      'error': ?error,
    };
    final steps = _data['agent_steps'] as List<Object?>;
    // 同一步可能被多次记录（流中断重试）：按 step_number 原地更新，
    // 保留最后一次的真实发出内容。
    final existing = steps.indexWhere(
      (s) => s is Map && s['step_number'] == step + 1,
    );
    if (existing >= 0) {
      steps[existing] = stepData;
    } else {
      steps.add(stepData);
    }
    await _flush();
  }

  /// 收尾：写 success / final_result / 耗时。
  Future<void> finalize({
    required bool success,
    required String finalResult,
    required String stopReason,
  }) async {
    if (!_started || _finalized) return;
    _finalized = true;
    _watch.stop();
    _data
      ..['end_time'] = DateTime.now().toIso8601String()
      ..['success'] = success
      ..['stop_reason'] = stopReason
      ..['final_result'] = _clip(finalResult)
      ..['execution_time'] = _watch.elapsedMilliseconds / 1000.0;
    await _flush();
  }

  /// 协议自检：assistant.tool_calls 里的每个 id 必须有一条 tool 消息对应，
  /// 反之 tool 消息必须挂在某个 assistant.tool_calls 之下。
  ///
  /// 断链在 OpenAI/Anthropic 两条协议里都是硬错误（400），也是长会话
  /// "模型突然失忆"的常见根因；写进轨迹便于一次性定位。
  List<String> _checkProtocol(List<Map<String, dynamic>> messages) {
    final warnings = <String>[];
    final pending = <String>{};
    for (var i = 0; i < messages.length; i++) {
      final m = messages[i];
      final role = '${m['role']}';
      if (role == 'assistant') {
        if (pending.isNotEmpty) {
          warnings.add(
            '第$i条 assistant 之前仍有未回填的 tool_call：${pending.join(', ')}',
          );
          pending.clear();
        }
        final calls = m['tool_calls'];
        if (calls is List) {
          for (final c in calls) {
            if (c is Map) {
              final id = '${c['id'] ?? ''}';
              if (id.isNotEmpty) pending.add(id);
            }
          }
        }
      } else if (role == 'tool') {
        final id = '${m['tool_call_id'] ?? ''}';
        if (id.isEmpty) {
          warnings.add('第$i条 tool 消息缺少 tool_call_id');
        } else if (!pending.remove(id)) {
          warnings.add('第$i条 tool 消息找不到对应的 assistant.tool_calls：$id');
        }
      }
    }
    if (pending.isNotEmpty) {
      warnings.add('末尾仍有未回填的 tool_call：${pending.join(', ')}');
    }
    return warnings;
  }

  Map<String, Object?> _serializeMessage(Map<String, dynamic> m) {
    final out = <String, Object?>{'role': '${m['role']}'};
    final content = m['content'];
    if (content is String) {
      out['content'] = _clip(content);
    } else if (content is List) {
      // 多模态：文本保留，图片只留类型标记（base64 不入轨迹）。
      out['content'] = <Map<String, Object?>>[
        for (final part in content)
          if (part is Map)
            part['type'] == 'text'
                ? {'type': 'text', 'text': _clip('${part['text'] ?? ''}')}
                : {'type': '${part['type']}', 'url': '<omitted>'},
      ];
    }
    for (final key in const ['tool_call_id', 'name']) {
      final v = m[key];
      if (v != null) out[key] = v;
    }
    final calls = m['tool_calls'];
    if (calls is List && calls.isNotEmpty) {
      out['tool_calls'] = <Map<String, Object?>>[
        for (final c in calls)
          if (c is Map)
            {
              'id': c['id'],
              'name': c['function'] is Map
                  ? (c['function'] as Map)['name']
                  : c['name'],
            },
      ];
    }
    return out;
  }

  String _clip(String text) {
    if (text.length <= maxMessageChars) return text;
    return '${text.substring(0, maxMessageChars)}\n…（截断，共 ${text.length} 字符）';
  }

  Future<void> _flush() async {
    final path = _filePath;
    if (path == null) return;
    try {
      final file = File(path);
      await file.parent.create(recursive: true);
      await file.writeAsString(
        const JsonEncoder.withIndent('  ').convert(_data),
        flush: false,
      );
    } catch (e) {
      try {
        AppLogger.instance.warn('trajectory', '轨迹落盘失败：$e');
      } catch (_) {}
    }
  }
}
