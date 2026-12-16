import 'dart:async';

import 'package:meta/meta.dart';

import '../diagnostics/app_logger.dart';
import '../settings/settings_store.dart';
import 'agent_client.dart';
import 'completion_context.dart'
    show alignPrefixToLineStart, alignSuffixToLineEnd;
import 'provider_config.dart';

/// T38：编辑器 inline ghost-text 补全（对标 Continue Autocomplete /
/// Cursor Tab）。本地补全不产生对话轮次、不进 Agent 工具表、usage 不计
/// 费轮——只把光标前后上下文拼成一次极短 chat 请求，取回续写片段。
///
/// 生命周期：编辑器每次输入 debounce 后调 [request]，返回 token 用于
/// 丢弃过期响应；设置项默认关（调用方决定是否启用）。
///
/// E1：补全模型默认跟随会话主模型；设置页配置了独立 provider+model
/// （Continue Autocomplete 独立模型口径）则优先用该配置发请求，请求
/// 失败降级回主模型并 warn 一次。
class InlineCompletionService {
  InlineCompletionService({AgentClient? client})
      : _client = client ?? AgentClient();

  final AgentClient _client;

  /// E1：独立补全模型降级告警只记一次——补全请求高频，逐次 warn 刷屏。
  bool _inlineFallbackWarned = false;

  /// D8：在途流订阅与收尾信号——新请求/invalidate 先取消旧订阅并唤醒
  /// 被取代的请求方。此前在途流不被取消（只丢结果不停流），快速输入
  /// 会堆叠并发请求（限流/计费放大）。
  StreamSubscription<AgentStreamEvent>? _sub;
  Completer<void>? _pendingFinish;

  /// 前后各取的上下文字符上限。合计 4KB 上下去重：足以覆盖常见函数
  /// 签名与最近实现，又不至于把请求撑大拖慢首字延迟。
  static const int contextChars = 2048;

  /// 请求超时：超过即放弃本次补全（不等慢模型，避免幽灵建议）。
  static const Duration timeout = Duration(seconds: 8);

  /// 埋点：发出的请求数/接受/丢弃（与 FimCompletionService 同口径）。
  /// chat 式补全经 LLM 流式生成、非确定性输出，不做内容缓存（同 prompt
  /// 两次输出可不同，缓存会造成"建议跳变"观感）。
  int _requestsSent = 0;
  int _accepts = 0;
  int _dismisses = 0;

  int _seq = 0;

  /// D8：取消在途流订阅并唤醒等待方；返回订阅 cancel 的 Future
  /// （同步入口可 fire-and-forget，请求路径 await 保证先断旧流）。
  Future<void> _cancelInFlight() {
    final sub = _sub;
    _sub = null;
    final finish = _pendingFinish;
    _pendingFinish = null;
    // 先唤醒被取代请求的等待方（cancel 不会触发 onDone，不唤醒会挂到超时）。
    if (finish != null && !finish.isCompleted) finish.complete();
    if (sub == null) return Future<void>.value();
    return sub.cancel().then<void>((_) {}, onError: (Object _) {});
  }

  /// 取一次补全建议。[before]/[after] 为光标前后的文件文本，
  /// [language] 语言 id 供提示词措辞。返回空串表示无建议。
  /// [provider]/[model] 为主循环当前供应商与模型（降级兜底目标）。
  ///
  /// E1：设置里配置了独立补全模型（providerId+modelId 均非空）则优先用
  /// 该供应商的 baseUrl/token/apiStyle 构造请求；未配置时直接走主模型
  /// （行为与现状完全一致）；独立模型请求失败降级回主模型并 warn 一次。
  ///
  /// [contextNote] 为跨文件上下文（CompletionContextBuilder 采集：当前
  /// 文件导入 + 项目符号定义参考），注入 prompt 的参考区——帮助模型
  /// 理解跨文件符号而非臆造签名。
  Future<String> request({
    required String before,
    required String after,
    required String language,
    required AiProviderConfig provider,
    required AiModelOption model,
    String contextNote = '',
  }) async {
    final token = ++_seq;
    // D8：新请求先取消被取代的在途流（断开底层 HTTP 流，不再等它
    // 出事件/超时），防止快速输入堆叠并发请求。
    await _cancelInFlight();
    // 行边界对齐只作用于发生截断的窗口（同 FimCompletionService 口径）。
    final prompt = _buildPrompt(
      before: before.length > contextChars
          ? alignPrefixToLineStart(before.substring(before.length - contextChars))
          : before,
      after: after.length > contextChars
          ? alignSuffixToLineEnd(after.substring(0, contextChars))
          : after,
      language: language,
      contextNote: contextNote,
    );
    _requestsSent++;
    final override = _resolveInlineOverride();
    if (override == null) {
      final r = await _runOnce(token, prompt, provider: provider, model: model);
      return r.reply;
    }
    final first =
        await _runOnce(token, prompt, provider: override.provider, model: override.model);
    // 仅"本次尝试自身失败（流错误/构造异常）且本请求未被新输入取代"才
    // 降级重试——被取代时重试会顶掉更新代次的请求（D8 语义）。
    if (!first.failed) return first.reply;
    if (token != _seq) return '';
    _warnInlineFallbackOnce(
      '补全模型 ${override.provider.id}/${override.model.id} 请求失败，'
      '已降级回主模型 ${provider.id}/${model.id}',
    );
    // 降级重试复用同一代次 token：不 ++_seq，不会顶掉并发的新请求。
    final retried = await _runOnce(token, prompt, provider: provider, model: model);
    return retried.reply;
  }

  /// E1：解析独立补全模型配置——providers 读取走 SettingsStore.providersRaw
  /// 既有解密口径（缓存命中返回明文，不在此重写解密）。返回 null 表示未
  /// 配置（null/空，静默回落主模型）或解析失败（先 warn 一次再回落）。
  ({AiProviderConfig provider, AiModelOption model})? _resolveInlineOverride() {
    final settings = SettingsStore.maybeInstance;
    if (settings == null) return null;
    final providerId = settings.inlineCompletionProviderId?.trim() ?? '';
    final modelId = settings.inlineCompletionModelId?.trim() ?? '';
    // 未配置：保持现状走主模型，不告警。
    if (providerId.isEmpty || modelId.isEmpty) return null;
    try {
      for (final entry in settings.providersRaw) {
        final p = AiProviderConfig.fromJson(entry);
        if (p.id != providerId) continue;
        // 可选协议覆盖：空=跟随该 provider 自身配置。
        final style = settings.inlineCompletionApiStyle?.trim() ?? '';
        if (style.isNotEmpty) {
          p.apiStyle = AiProviderConfig.apiStyleFromJson(style);
        }
        for (final m in p.models) {
          if (m.id == modelId) return (provider: p, model: m);
        }
        // 模型名允许手填（不在供应商模型列表）：合成最小模型项直接发请求
        //（Continue 允许填任意模型 id，不强制先拉表）。
        return (provider: p, model: AiModelOption(id: modelId, enabled: true));
      }
    } catch (_) {}
    _warnInlineFallbackOnce(
      '补全模型配置无法解析（provider=$providerId），已回退主模型',
    );
    return null;
  }

  /// E1：降级告警只记一次（进程级），防高频补全请求刷屏。
  void _warnInlineFallbackOnce(String detail) {
    if (_inlineFallbackWarned) return;
    _inlineFallbackWarned = true;
    try {
      AppLogger.instance.warn('inline', detail);
    } catch (_) {}
  }

  /// 单次补全尝试（原 request 主体抽出）：[token] 为 [request] 分配的
  /// 代次（E1 降级重试复用同代次，不再顶掉并发的新请求）。
  /// 返回 (reply, failed)：failed 仅在"流错误/构造异常且本请求仍是最新
  /// 代次"时为 true，供上层降级主模型；被新输入取代（token 过期）不算
  /// 失败，按现状返回空建议。行为与抽出前逐路径一致。
  Future<({String reply, bool failed})> _runOnce(
    int token,
    String prompt, {
    required AiProviderConfig provider,
    required AiModelOption model,
  }) async {
    final reply = StringBuffer();
    var failed = false;
    try {
      final events = _client.streamChat(
        provider: provider,
        model: model,
        messages: [
          {'role': 'user', 'content': prompt},
        ],
        // 补全不挂工具
        tools: null,
        toolChoiceAuto: false,
      );
      // D13：事件流接超时——慢模型/挂起连接下补全请求永久在途。
      // 超时关闭流并视为无建议，避免幽灵建议与连接占用。
      final timed = events.timeout(
        timeout,
        onTimeout: (sink) => sink.close(),
      );
      final finished = Completer<void>();
      late final StreamSubscription<AgentStreamEvent> sub;
      sub = timed.listen(
        (event) {
          // 过期响应丢弃：期间用户又输入或已切走编辑器。
          if (token != _seq) {
            if (!finished.isCompleted) finished.complete();
            return;
          }
          if (event.content != null) reply.write(event.content);
          if (event.done && !finished.isCompleted) finished.complete();
        },
        onError: (Object _) {
          // 仍是最新代次才定性失败（供降级）；被取代的错误事件按现状丢弃。
          if (token == _seq) failed = true;
          if (!finished.isCompleted) finished.complete();
        },
        onDone: () {
          if (!finished.isCompleted) finished.complete();
        },
        cancelOnError: true,
      );
      _sub = sub;
      _pendingFinish = finished;
      await finished.future;
      // 本请求收尾：若登记仍属本请求则摘除（被取代时已由 _cancelInFlight
      // 摘除并取消）；订阅体统一再 cancel 一次（幂等）释放底层资源。
      if (identical(_sub, sub)) {
        _sub = null;
        _pendingFinish = null;
      }
      try {
        await sub.cancel();
      } catch (_) {}
    } catch (_) {
      // 构造/订阅阶段异常：仍是最新代次定性失败（供降级），否则空建议。
      return (reply: '', failed: token == _seq);
    }
    if (token != _seq) return (reply: '', failed: false);
    return (reply: _sanitize(reply.toString()), failed: failed);
  }

  /// 丢弃所有在途/未决补全（编辑器失焦/切文件时调）。
  /// D8：同时取消在途流订阅——此前只递增 token 丢结果，底层流继续占用
  /// 连接直到下一事件或超时。
  void invalidate() {
    _seq++;
    _cancelInFlight();
  }

  /// E3：释放服务——取消在途流并关闭内部 AgentClient（http 连接）。
  /// CodeEditorPane 卸载时调用；此前无释放路径，client 随 pane 泄漏。
  /// 幂等：重复调用安全。
  void dispose() {
    _seq++;
    _cancelInFlight();
    try {
      _client.dispose();
    } catch (_) {}
  }

  /// 测试可见：清洗逻辑单独回归（围栏剥离/首尾规范/空串）。
  @visibleForTesting
  static String sanitizeForTest(String raw) => _sanitize(raw);

  /// 埋点：接受/丢弃计数（编辑器 Tab 接受/Esc 丢弃时调）。
  void reportAccept() => _accepts++;
  void reportDismiss() => _dismisses++;

  /// 测试/诊断可见：埋点统计。
  @visibleForTesting
  Map<String, int> get statsForTest => <String, int>{
    'requestsSent': _requestsSent,
    'accepts': _accepts,
    'dismisses': _dismisses,
  };

  static String _buildPrompt({
    required String before,
    required String after,
    required String language,
    String contextNote = '',
  }) {
    final contextSection = contextNote.trim().isEmpty
        ? ''
        : '\n【项目参考上下文（仅用于理解符号定义，不要复述）】\n$contextNote\n';
    return '''你在做代码行内补全。根据光标前的代码推断光标处最可能的续写。

规则：
- 只输出应当插入到光标处的**后续代码**，不要重复光标前已有的内容
- 不要输出解释、不要 markdown 代码块围栏、不要省略号占位
- 若光标后已有代码，续写需与其自然衔接
- 可以输出多行（保持与光标处缩进一致），一般不超过 10 行；
  无明显可推断内容时输出空串
- 符号的签名/类型以参考上下文为准，不要臆造不存在的成员

语言：$language
$contextSection
【光标前】
$before
【光标后】
$after''';
  }

  /// 清洗模型输出：去掉围栏/前后空白/尾部分号补全中常见的多余换行。
  /// 多行建议保留（缩进补全、块补全都需要），只清首尾噪声。
  static String _sanitize(String raw) {
    var s = raw.trim();
    // 去掉整段围栏（模型偶尔无视"不要围栏"的指令）。
    if (s.startsWith('```')) {
      final firstNl = s.indexOf('\n');
      if (firstNl > 0) s = s.substring(firstNl + 1);
      final lastFence = s.lastIndexOf('```');
      if (lastFence > 0) s = s.substring(0, lastFence);
      s = s.trim();
    }
    return s;
  }
}
