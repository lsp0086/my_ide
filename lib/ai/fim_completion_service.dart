import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import 'completion_context.dart'
    show alignPrefixToLineStart, alignSuffixToLineEnd;
import 'remote_channel.dart' show clipRunes;

/// B2：FIM 行内补全服务（Fill-in-the-Middle，对标 Continue Autocomplete
/// 的本地 FIM 链路）。与 T38 的 chat 式补全（InlineCompletionService）
/// 并存：本服务直连 OpenAI 兼容 /v1/completions 端点（Ollama/vLLM），
/// prompt=按可配置 FIM 模板（[fimTemplate]：qwen/codestarp/none）拼接
/// 前缀+后缀，取回 choices[0].text 作为 ghost text 建议。
///
/// 静默约束（未配置/关闭/离线不打扰输入，由调用方+本服务双层保证）：
/// - 不抛用户可见错误，任何失败（超时/非 2xx/解析失败）返回空串；
/// - 响应超 2s 静默丢弃（[timeout]）；
/// - 单请求输出限长 max_tokens=[maxTokens]（服务端截断）；
/// - 在途请求被新请求取代时按代次 token 丢弃（防错位插入的旧响应）；
/// - 熔断：连续 [failureBreakerThreshold] 次失败（超时/连接失败/非 2xx，
///   仅计仍是最新代次的失败）后进入冷却期 [breakerCooldown]，期间不发
///   请求；冷却期满放行一次探测请求，失败即重新熔断（可恢复，不再一
///   次熔断永久停摆——端点重启/网络恢复后自动复活）。
///
/// 增强（2026-12）：
/// - 多行建议：解析不再截首行，保留至多 [maxSuggestionLines] 行、
///   总量 ≤[maxSuggestionChars]（对标 Copilot 多行 ghost）；
/// - 内容缓存：temperature=0 请求确定性高，按 prompt 内容 sha1 做
///   有界 LRU 缓存，同上下文重复停顿零网络直出；
/// - 窗口按行边界对齐截断（不再从行中间切入，减少残缺 token 干扰）；
/// - [contextNote] 跨文件上下文仅注入 chat 端点 system 指令；纯 FIM
///   模板端点保持 prompt 纯净不注入；
/// - 接受/丢弃埋点计数（[reportAccept]/[reportDismiss]）。
class FimCompletionService {
  FimCompletionService({http.Client? client})
      : _client = client ?? http.Client();

  final http.Client _client;

  /// 光标前上下文上限（4KB 字符，超出取最近一段）。
  static const int prefixChars = 4096;

  /// 光标后上下文上限（2KB 字符，B2 规格：prefix 4KB / suffix 2KB）。
  static const int suffixChars = 2048;

  /// 建议总字符上限（按 rune 裁剪，防中文/emoji 拦腰截断）。多行口径：
  /// 至多 [maxSuggestionLines] 行、单行 ≤[maxLineChars]、总量 ≤此值。
  static const int maxSuggestionChars = 1200;

  /// 多行建议行数上限（对标 Copilot 多行 ghost；更多行由解析截断）。
  static const int maxSuggestionLines = 8;

  /// 单行字符上限（防异常长行把总量撑爆）。
  static const int maxLineChars = 300;

  /// 响应超时：超过即静默放弃本次补全（不等慢端点）。
  static const Duration timeout = Duration(seconds: 2);

  /// 单请求输出上限（token）。B2：≤128，小输出足以覆盖行内补全，
  /// 也压低慢端点的单次等待。
  static const int maxTokens = 128;

  /// B2：连续失败熔断阈值。2xx 成功即清零计数；触发后进入冷却期。
  static const int failureBreakerThreshold = 3;

  /// 熔断冷却期：期满后放行一次探测请求（半开态），失败即重新熔断。
  static const Duration breakerCooldown = Duration(seconds: 30);
  int _consecutiveFailures = 0;
  DateTime? _breakerTrippedAt;

  /// 内容缓存（有界 LRU，插入序即淘汰序）：key=请求要素 sha1，
  /// value=清洗后的建议。仅缓存非空建议；invalidate/dispose 不清缓存
  /// （内容寻址，天然无陈旧问题）。
  static const int _cacheMaxEntries = 64;
  final Map<String, String> _cache = <String, String>{};
  int _cacheHits = 0;

  /// 埋点：发出的请求数/缓存命中/接受/丢弃（接受率 = accepts /
  /// (accepts+dismisses) 的粗口径，供设置页或诊断导出观测补全质量）。
  int _requestsSent = 0;
  int _accepts = 0;
  int _dismisses = 0;

  /// 代次 token：每次 request 自增；被新请求取代的旧响应按 token 失效
  /// 丢弃（http 包无请求级 abort，代次失效+调用方光标校验共同兜住
  /// 「在途时继续打字则取消旧请求」语义）。
  int _seq = 0;
  bool _disposed = false;

  /// 取一次 FIM 补全建议。[prefix]/[suffix] 为光标前/后的文件文本（服务
  /// 内按 [prefixChars]/[suffixChars] 截断，行边界对齐）。[fimTemplate]
  /// 选 prompt 拼接模板（'codestarp'|'qwen'|'none'）。[contextNote] 为
  /// 跨文件上下文（仅 chat 端点注入 system 指令；纯 FIM 模板端点忽略，
  /// 保持 prompt 纯净）。返回空串表示无建议。
  Future<String> request({
    required String prefix,
    required String suffix,
    required String endpoint,
    required String model,
    String apiKey = '',
    String fimTemplate = 'qwen',
    String contextNote = '',
  }) async {
    final token = ++_seq;
    // 熔断冷却期内——静默返回，不发网络请求（期满自动半开放行探测）。
    if (_disposed || _breakerOpen()) return '';
    final uri = Uri.tryParse(resolveCompletionsUrlForTest(endpoint));
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return '';
    }
    // 行边界对齐只作用于**发生截断**的窗口：未截断时首/尾行是完整行，
    // 对齐算法（丢弃残行）会误伤，直接原样使用。
    final p = prefix.length > prefixChars
        ? alignPrefixToLineStart(prefix.substring(prefix.length - prefixChars))
        : prefix;
    final s = suffix.length > suffixChars
        ? alignSuffixToLineEnd(suffix.substring(0, suffixChars))
        : suffix;
    // 内容缓存：temperature=0 同 prompt 输出确定性高，命中即零网络直出。
    final isChatEndpoint = uri.path.endsWith('/chat/completions');
    final cacheKey = _cacheKey(
      endpoint: endpoint,
      model: model,
      fimTemplate: fimTemplate,
      isChat: isChatEndpoint,
      prefix: p,
      suffix: s,
      // 跨文件上下文只注入 chat 端点 system；纯 FIM 端点请求体不含它，
      // 仅 chat 端点把 contextNote 纳入键，避免同前后缀不同上下文命中旧建议。
      contextNote: isChatEndpoint ? contextNote : '',
    );
    final cached = _cache[cacheKey];
    if (cached != null) {
      _cacheHits++;
      return cached;
    }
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
    final req = http.Request('POST', uri)
      ..headers.addAll(headers)
      ..bodyBytes = utf8.encode(jsonEncode(<String, dynamic>{
        'model': model,
        if (isChatEndpoint)
          'messages': [
            // 跨文件上下文仅注入 chat 端点 system 指令；纯 FIM 模板
            // 端点不注入（标记序列间塞入额外文本会破坏小模型的 FIM
            // 先验，得不偿失）。
            {
              'role': 'system',
              'content': contextNote.trim().isEmpty
                  ? chatSystemPrompt
                  : '$chatSystemPrompt\n\n[项目参考上下文（仅用于理解符号定义，不要复述）]\n$contextNote',
            },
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
    _requestsSent++;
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
      _breakerTrippedAt = null;
      final suggestion = _parseChoicesText(resp.body);
      // 非空建议入缓存（有界 LRU；空建议不缓存——"无建议"可能是瞬时
      // 负载所致，缓存它会把无建议固化）。
      if (suggestion.isNotEmpty) {
        _cache[cacheKey] = suggestion;
        while (_cache.length > _cacheMaxEntries) {
          _cache.remove(_cache.keys.first);
        }
      }
      return suggestion;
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

  /// 熔断是否处于冷却期（open）。冷却期满时转半开：清熔断标记但把
  /// 失败计数压回阈值——放行一次探测，再失败立即重新熔断。
  bool _breakerOpen() {
    final trippedAt = _breakerTrippedAt;
    if (trippedAt == null) return false;
    if (DateTime.now().difference(trippedAt) >= breakerCooldown) {
      _breakerTrippedAt = null;
      _consecutiveFailures = failureBreakerThreshold;
      return false;
    }
    return true;
  }

  /// B2：登记一次失败；连续达阈值即触发熔断（冷却期内后续 request
  /// 直接短路）。半开探测失败（已处熔断标记）即重置冷却时刻。
  void _registerFailure() {
    if (_breakerTrippedAt != null) {
      _breakerTrippedAt = DateTime.now();
      return;
    }
    _consecutiveFailures++;
    if (_consecutiveFailures >= failureBreakerThreshold) {
      _breakerTrippedAt = DateTime.now();
    }
  }

  /// 熔断是否已触发（冷却期内不再发请求）。
  @visibleForTesting
  bool get breakerTrippedForTest => _breakerTrippedAt != null;

  /// 测试可见：重置熔断（回归可恢复性用）。
  @visibleForTesting
  void resetBreakerForTest() {
    _breakerTrippedAt = null;
    _consecutiveFailures = 0;
  }

  /// 埋点：接受/丢弃计数（编辑器 Tab 接受/Esc 丢弃时调）。
  void reportAccept() => _accepts++;
  void reportDismiss() => _dismisses++;

  /// 测试/诊断可见：埋点与缓存统计。
  @visibleForTesting
  Map<String, int> get statsForTest => <String, int>{
    'requestsSent': _requestsSent,
    'cacheHits': _cacheHits,
    'accepts': _accepts,
    'dismisses': _dismisses,
  };

  /// 内容缓存 key：请求要素 sha1（endpoint/model/模板/端点形态/截断后
  /// 前后缀）。要素含 apiKey 无关——key 不落盘、仅进程内，且同上下文
  /// 不同 key 的响应一致（temperature=0）。
  static String _cacheKey({
    required String endpoint,
    required String model,
    required String fimTemplate,
    required bool isChat,
    required String prefix,
    required String suffix,
    required String contextNote,
  }) {
    final raw =
        '$endpoint\n$model\n$fimTemplate\n$isChat\n$prefix\n$suffix\n$contextNote';
    return sha1.convert(utf8.encode(raw)).toString();
  }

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

  /// B2 测试可见：建议清洗（多行口径）。
  @visibleForTesting
  static String parseSuggestionForTest(String body) =>
      _parseChoicesText(body);

  /// 解析 OpenAI 兼容响应：优先 choices[0].message.content（chat
  /// 端点），回退 choices[0].text（completions 端点）。清洗口径——
  /// 多行建议保留至多 [maxSuggestionLines] 行（单行 ≤[maxLineChars]、
  /// 总量 ≤[maxSuggestionChars]，均按 rune 裁剪防中文/emoji 拦腰）；
  /// 去首部空行与尾部空行；仅去各**行尾**空白（行首缩进是 FIM 输出的
  /// 有效内容，不得 trimLeft）。ghost 覆盖层多行渲染、Tab 整体插入。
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
    final lines = raw
        .split('\n')
        .map((l) => clipRunes(l.trimRight(), maxLineChars))
        .toList();
    // 去首部空行（模型偶尔先吐换行再给代码）。
    while (lines.isNotEmpty && lines.first.trim().isEmpty) {
      lines.removeAt(0);
    }
    if (lines.length > maxSuggestionLines) {
      lines.removeRange(maxSuggestionLines, lines.length);
    }
    // 去尾部空行。
    while (lines.isNotEmpty && lines.last.trim().isEmpty) {
      lines.removeLast();
    }
    if (lines.isEmpty) return '';
    return clipRunes(lines.join('\n'), maxSuggestionChars);
  }
}
