import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import 'remote_channel.dart' show clipRunes;

/// B2：FIM 行内补全服务（Fill-in-the-Middle，对标 Continue Autocomplete
/// 的本地 FIM 链路）。与 T38 的 chat 式补全（InlineCompletionService）
/// 并存：本服务直连 OpenAI 兼容 /v1/completions 端点（Ollama/vLLM），
/// prompt=按可配置 FIM 模板（[fimTemplate]：qwen/codestarp/none）拼接
/// 前缀+后缀，取回 choices[0].text（首行、≤200 字符）作为 ghost text 建议。
///
/// 静默约束（未配置/关闭/离线不打扰输入，由调用方+本服务双层保证）：
/// - 不抛用户可见错误，任何失败（超时/非 2xx/解析失败）返回空串；
/// - 响应超 2s 静默丢弃（[timeout]）；
/// - 单请求输出限长 max_tokens=[maxTokens]（服务端截断）；
/// - 在途请求被新请求取代时按代次 token 丢弃（防错位插入的旧响应）；
/// - B2 熔断：连续 [failureBreakerThreshold] 次失败（超时/连接失败/非 2xx，
///   仅计仍是最新代次的失败）后本会话（服务实例生命周期）不再发请求，
///   防不可达端点在每次停顿都拖 2s 超时、拖垮打字。
class FimCompletionService {
  FimCompletionService({http.Client? client})
      : _client = client ?? http.Client();

  final http.Client _client;

  /// 光标前上下文上限（4KB 字符，超出取最近一段）。
  static const int prefixChars = 4096;

  /// 光标后上下文上限（2KB 字符，B2 规格：prefix 4KB / suffix 2KB）。
  static const int suffixChars = 2048;

  /// B2：单行建议字符上限（按 rune 裁剪，防中文/emoji 拦腰截断）。
  static const int maxSuggestionChars = 200;

  /// 响应超时：超过即静默放弃本次补全（不等慢端点）。
  static const Duration timeout = Duration(seconds: 2);

  /// 单请求输出上限（token）。B2：≤128，小输出足以覆盖行内补全，
  /// 也压低慢端点的单次等待。
  static const int maxTokens = 128;

  /// B2：连续失败熔断阈值与状态。2xx 成功即清零计数；触发后本会话
  /// 不再发任何请求（换文件/接受建议的 invalidate 不重置）。
  static const int failureBreakerThreshold = 3;
  int _consecutiveFailures = 0;
  bool _breakerTripped = false;

  /// 代次 token：每次 request 自增；被新请求取代的旧响应按 token 失效
  /// 丢弃（http 包无请求级 abort，代次失效+调用方光标校验共同兜住
  /// 「在途时继续打字则取消旧请求」语义）。
  int _seq = 0;
  bool _disposed = false;

  /// 取一次 FIM 补全建议。[prefix]/[suffix] 为光标前/后的文件文本（服务
  /// 内按 [prefixChars]/[suffixChars] 截断）。[fimTemplate] 选 prompt 拼
  /// 接模板（'codestarp'|'qwen'|'none'）。返回空串表示无建议。
  Future<String> request({
    required String prefix,
    required String suffix,
    required String endpoint,
    required String model,
    String apiKey = '',
    String fimTemplate = 'qwen',
  }) async {
    final token = ++_seq;
    // B2：熔断已触发（本会话连续失败过多）——静默返回，不发网络请求。
    if (_disposed || _breakerTripped) return '';
    final uri = Uri.tryParse(resolveCompletionsUrlForTest(endpoint));
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return '';
    }
    final p = prefix.length > prefixChars
        ? prefix.substring(prefix.length - prefixChars)
        : prefix;
    final s =
        suffix.length > suffixChars ? suffix.substring(0, suffixChars) : suffix;
    // A27：显式 charset=utf-8——post(body: String) 在无 charset 时按
    // latin1 编码，中文前缀/后缀会被静默改写为 '?'。
    final headers = <String, String>{
      'content-type': 'application/json; charset=utf-8',
    };
    final key = apiKey.trim();
    if (key.isNotEmpty) headers['Authorization'] = 'Bearer $key';
    // B2：/chat/completions 端点（用户按任务示例粘贴整段 URL）发 messages
    // 体（system 指令 + 前缀⟨cursor⟩后缀）；其余按 /v1/completions 发
    // FIM 模板 prompt 体。两类端点都取 choices[0]。
    final isChat = uri.path.endsWith('/chat/completions');
    final req = http.Request('POST', uri)
      ..headers.addAll(headers)
      ..bodyBytes = utf8.encode(jsonEncode(<String, dynamic>{
        'model': model,
        if (isChat)
          'messages': [
            {'role': 'system', 'content': chatSystemPrompt},
            {'role': 'user', 'content': '$p⟨cursor⟩$s'},
          ]
        else
          'prompt':
              fimPromptForTest(
                prefix: p,
                suffix: s,
                model: model,
                fimTemplate: fimTemplate,
              ),
        // B2：stop 序列随模板携带——模型续写撞到 FIM 标记/EOS 即截
        // 断，防把后缀标记原样吐进建议。
        'stop': fimStopsForTest(fimTemplate),
        'max_tokens': maxTokens,
        'temperature': 0,
        'stream': false,
      }));
    // A27：send() 持有在途 future——Future.timeout 只放弃等待、不取消
    // 底层请求（A3/C4 排干口径），超时后持 future 排干迟到响应体归还
    // 连接，防 keep-alive 被半途占用。两段等待共享同一 2s deadline。
    final sendFuture = _client.send(req);
    final deadline = DateTime.now().add(timeout);
    try {
      final streamed = await sendFuture.timeout(timeout);
      final rest = deadline.difference(DateTime.now());
      final resp = await http.Response.fromStream(streamed).timeout(
            rest <= Duration.zero ? const Duration(milliseconds: 1) : rest,
          );
      // 已被新请求/失效取代：旧响应静默丢弃。
      if (token != _seq || _disposed) return '';
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        _registerFailure(); // 非 2xx：计一次失败（可能触发熔断）。
        return '';
      }
      _consecutiveFailures = 0;
      return _parseChoicesText(resp.body);
    } catch (_) {
      // 超时（2s）/连接失败/编码异常：静默返回无建议；持 future 尽力
      // 排干迟到响应（完成即排空 stream，失败忽略），仍是最新代次的
      // 失败才计数（被新输入取代的旧请求失败不归咎当前会话）。
      unawaited(() async {
        try {
          final lateResp = await sendFuture.timeout(const Duration(seconds: 5));
          await lateResp.stream.drain<void>();
        } catch (_) {}
      }());
      if (token == _seq) _registerFailure();
      return '';
    }
  }

  /// B2：登记一次失败；连续达阈值即触发熔断（后续 request 直接短路）。
  void _registerFailure() {
    if (_breakerTripped) return;
    _consecutiveFailures++;
    if (_consecutiveFailures >= failureBreakerThreshold) {
      _breakerTripped = true;
    }
  }

  /// B2 测试可见：熔断是否已触发（本会话不再发请求）。
  @visibleForTesting
  bool get breakerTrippedForTest => _breakerTripped;

  /// 丢弃所有未决响应（换文件/失焦/接受建议时调）。
  void invalidate() => _seq++;

  /// 释放服务：关闭内部 http client；幂等，重复调用安全。
  void dispose() {
    _disposed = true;
    _seq++;
    try {
      _client.close();
    } catch (_) {}
  }

  /// B2 端点归一：容忍整段粘贴——已含 /completions 用原值，以 /v1 结尾补
  /// /completions，其余补 /v1/completions（Ollama 默认 11434 / vLLM 8000）。
  @visibleForTesting
  static String resolveCompletionsUrlForTest(String endpoint) {
    var base = endpoint.trim();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (base.endsWith('/completions')) return base;
    if (base.endsWith('/v1')) return '$base/completions';
    return '$base/v1/completions';
  }

  /// B2：chat 端点 system 指令——只输出应插入光标处的补全体；
  /// ⟨cursor⟩ 标记光标位置（前缀/后缀在 user 消息内各 ≤4KB 截断）。
  @visibleForTesting
  static const String chatSystemPrompt =
      '你是代码行内补全引擎。根据光标位置续写代码，只输出应插入光标处的'
      '补全体，不要解释、不要重复光标前已有内容、不要 markdown 围栏；'
      '⟨cursor⟩ 为光标位置。';

  /// B2：FIM 模板 prompt 拼接。[fimTemplate] 显式指定时按模板口径：
  /// - 'qwen'（默认）：`<|fim_prefix|>{prefix}<|fim_suffix|>{suffix}<|fim_middle|>`
  /// - 'codestarp'：StarCoder 系 `<fim_prefix>{prefix}<fim_suffix>{suffix}<fim_middle>`
  /// - 'none'：不套标记，直接拼 prefix+suffix（由端点自行处理 FIM）。
  /// 空串（历史调用）按模型族启发选择；未知模型默认 Qwen2.5-Coder 风格。
  @visibleForTesting
  static String fimPromptForTest({
    required String prefix,
    required String suffix,
    required String model,
    String fimTemplate = '',
  }) {
    switch (fimTemplate) {
      case 'qwen':
        return '<|fim_prefix|>$prefix<|fim_suffix|>$suffix<|fim_middle|>';
      case 'codestarp':
        return '<fim_prefix>$prefix<fim_suffix>$suffix<fim_middle>';
      case 'none':
        return '$prefix$suffix';
    }
    final m = model.toLowerCase();
    if (m.contains('deepseek')) {
      return '<｜fim▁begin｜>$prefix<｜fim▁hole｜>$suffix<｜fim▁end｜>';
    }
    if (m.contains('codestral')) {
      return '[SUFFIX]$suffix[PREFIX]$prefix';
    }
    if (m.contains('starcoder') || m.contains('codellama')) {
      return '<fim_prefix>$prefix<fim_suffix>$suffix<fim_middle>';
    }
    return '<|fim_prefix|>$prefix<|fim_suffix|>$suffix<|fim_middle|>';
  }

  /// B2：随请求体携带的 stop 序列（按模板口径）——模型续写撞到 FIM
  /// 标记/EOS 即截断，防把标记原样吐进建议；'none' 用通用 EOS 兜底。
  @visibleForTesting
  static List<String> fimStopsForTest(String fimTemplate) {
    switch (fimTemplate) {
      case 'codestarp':
        return const ['<fim_prefix>', '<fim_suffix>', '<fim_middle>'];
      case 'none':
        return const ['</s>', '<|endoftext|>', '<|end▁of▁sentence|>'];
      default:
        return const ['<|fim_prefix|>', '<|fim_suffix|>', '<|fim_middle|>'];
    }
  }

  /// B2 测试可见：建议清洗（首行 + ≤200 rune）。
  @visibleForTesting
  static String parseSuggestionForTest(String body) =>
      _parseChoicesText(body);

  /// 解析 OpenAI 兼容响应：优先 choices[0].message.content（chat
  /// 端点），回退 choices[0].text（completions 端点）；B2 清洗口径——
  /// 只取首行（ghost 单行显示，Tab 插入同源），裁到 [maxSuggestionChars]
  /// 字符；仅去行尾空白（行首缩进是 FIM 输出的有效内容，不得 trimLeft）。
  static String _parseChoicesText(String body) {
    var raw = '';
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return '';
      final choices = decoded['choices'];
      if (choices is List && choices.isNotEmpty) {
        final first = choices.first;
        if (first is Map) {
          final message = first['message'];
          if (message is Map) {
            raw = '${message['content'] ?? ''}';
          } else {
            raw = '${first['text'] ?? ''}';
          }
        }
      }
    } catch (_) {}
    var s = raw.trimRight().split('\n').first.trimRight();
    return clipRunes(s, maxSuggestionChars);
  }
}
