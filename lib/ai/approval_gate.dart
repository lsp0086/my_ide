import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, FileStat, FileSystemEntityType;

import 'package:flutter/material.dart';
// H4：策略文件默认落设置目录（ApplicationSupport/my_ide），测试经
// ApprovalReviewPolicy.policyDirForTest 覆盖，不触插件。
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../diagnostics/app_logger.dart';
import '../diagnostics/telemetry.dart';
import '../settings/settings_store.dart';
import 'agent_runner.dart' show AgentQuestion, ApprovalAction, PendingApproval;
import 'llm_risk_scoring.dart';
import 'local_notifier.dart';

part 'approval_gate_allowlist.dart';
part 'approval_gate_cancel.dart';

/// H4 审批自动复核策略化（Codex approvals_reviewer / guardian policy，
/// https://developers.openai.com/codex/agent-approvals-security +
/// https://github.com/openai/codex/blob/main/codex-rs/core/src/guardian/policy.md）：
/// 把"高危二次复核"升级为可配置 reviewer 策略。
///
/// 风险四级（low/medium/high/critical）映射现有八档审批域：
/// write-inside(区内写)/write-outside(区外写)/delete(删除)/command(命令)/
/// browser(浏览器)/fetch(抓取)/read-outside(区外读)/mcp(MCP)
/// （外加 computer/hook/subagent 三个扩展域）。
///
/// 策略文件（JSON，设置目录 approval_review_policy.json，落盘可审计）：
/// ```json
/// {
///   "version": 1,
///   "risks":   {"command": "critical", "browser": "medium"},
///   "actions": {"low": "pass", "medium": "pass", "high": "review",
///                "critical": "deny"}
/// }
/// ```
/// 走向：pass=不干预（走既有八档/规则/信任键求值）；review=强制人工复核
/// （走既有 ask 队列，超时=拒绝 fail-closed）；deny=直接拒绝。
///
/// fail-closed：策略文件存在但 JSON 损坏/version 未知/域或枚举非法 →
/// 一律拒绝（每次求值记 warn 与遥测），修复或删除文件后经热加载恢复；
/// reviewer 判定超时（ask 队列超时）= 拒绝（既有 ask 超时语义）。
/// 默认（无策略文件）：引擎不干预，行为与现状完全一致
/// （含 registry 侧 securitySecondReview 高危复核）。
enum ApprovalRiskLevel { low, medium, high, critical }

class ApprovalReviewPolicy {
  ApprovalReviewPolicy._(this.risks, this.actions);

  /// 各审批域 → 风险级（含默认值；文件只覆盖显式给出的域）。
  final Map<String, ApprovalRiskLevel> risks;

  /// 风险级 → 走向（'pass' | 'review' | 'deny'）。
  final Map<ApprovalRiskLevel, String> actions;

  /// 默认风险映射（策略文件缺省域落此处）：命令/区外写/删除为高危，
  /// 浏览器/MCP 中危，区内写/抓取/区外读低危；computer/hook 高危
  /// （review=ask 与其默认逐次确认行为一致）。
  static const Map<String, ApprovalRiskLevel> defaultRisks = {
    'write-inside': ApprovalRiskLevel.low,
    'write-outside': ApprovalRiskLevel.high,
    'delete': ApprovalRiskLevel.high,
    'command': ApprovalRiskLevel.high,
    'browser': ApprovalRiskLevel.medium,
    'fetch': ApprovalRiskLevel.low,
    'read-outside': ApprovalRiskLevel.low,
    'mcp': ApprovalRiskLevel.medium,
    'computer': ApprovalRiskLevel.high,
    'hook': ApprovalRiskLevel.high,
    'subagent': ApprovalRiskLevel.low,
    'other': ApprovalRiskLevel.low,
  };

  /// 默认走向：低/中危不干预，高危强制人工复核，critical 直接拒绝。
  static const Map<ApprovalRiskLevel, String> defaultActions = {
    ApprovalRiskLevel.low: 'pass',
    ApprovalRiskLevel.medium: 'pass',
    ApprovalRiskLevel.high: 'review',
    ApprovalRiskLevel.critical: 'deny',
  };

  /// 测试注入：策略文件所在目录覆盖（默认 ApplicationSupport/my_ide）。
  /// flutter_test 环境无 path_provider 插件，测试必须注入临时目录。
  @visibleForTesting
  static String? policyDirForTest;

  /// 热加载缓存：mtime 变化即重读（审批频度低，stat 开销可忽略）。
  /// [readAt] 为上次实际读取时刻：Windows 文件时间戳粒度为系统时钟
  /// tick（约 15ms），同一 tick 内的改写 mtime 不前进，仅比 mtime
  /// 相等会漏检热加载。距上次读取在宽容窗内时不信任 mtime 相等，
  /// 按已变更重读（evaluate 频度低，重读成本可忽略）；超过宽容窗后
  /// mtime 仍相等才认定未变（此时任何真实改写都应已推进 mtime）。
  static ({DateTime mtime, DateTime readAt, ApprovalReviewPolicy? policy})?
      _cache;

  /// 热加载 mtime 相等判定宽容窗（须大于平台时钟 tick，见 _cache 注释）。
  static const Duration _hotReloadGrace = Duration(milliseconds: 100);

  /// 测试钩子：清空热加载缓存（改写策略文件后 mtime 同秒精度不变时用）。
  @visibleForTesting
  static void resetPolicyCacheForTest() => _cache = null;

  static File? _policyFile() {
    final dir = policyDirForTest;
    if (dir == null) return null;
    return File(p.join(dir, 'approval_review_policy.json'));
  }

  /// 生产路径（ApplicationSupport/my_ide/approval_review_policy.json）。
  /// 插件不可用/异常返回 null（引擎不干预）。
  static Future<File?> resolvePolicyFile() async {
    if (policyDirForTest != null) return _policyFile();
    try {
      final base = await getApplicationSupportDirectory();
      return File(
        p.join(base.path, 'my_ide', 'approval_review_policy.json'),
      );
    } catch (_) {
      return null;
    }
  }

  /// 求值审批的复核走向。返回 null = 引擎不干预（无策略文件）。
  /// 文件损坏/非法 → deny-all（fail-closed），reason 带 policy-invalid。
  static Future<({String action, ApprovalRiskLevel risk, String domain})?>
      evaluate(PendingApproval approval) async {
    final file = await resolvePolicyFile();
    if (file == null) return null;
    FileStat stat;
    try {
      stat = await file.stat();
    } catch (_) {
      // A2：stat 抛异常 fail-closed → deny（而非 null 放行）。
      return (
        action: 'deny',
        risk: ApprovalRiskLevel.critical,
        domain: 'policy-invalid',
      );
    }
    if (stat.type == FileSystemEntityType.notFound) {
      _cache = null;
      return null;
    }
    final cached = _cache;
    // mtime 相等且距上次读取已超出宽容窗才复用缓存；宽容窗内或 mtime
    // 变化一律重读（Windows 同 tick 改写 mtime 不前进，见 _cache 注释）。
    final cacheUsable = cached != null &&
        cached.mtime == stat.modified &&
        DateTime.now().difference(cached.readAt) >= _hotReloadGrace;
    if (!cacheUsable) {
      ApprovalReviewPolicy? policy;
      try {
        // B3：有界读——策略文件可被替换/膨胀，stat 之后仍不得无界整读；
        // 超过 1MB 按 policy-invalid 走下方 deny-all（fail-closed）。
        const cap = 1024 * 1024;
        final bytes = <int>[];
        var total = 0;
        var tooBig = false;
        await for (final chunk in file.openRead(0, cap + 1)) {
          bytes.addAll(chunk);
          total += chunk.length;
          if (total > cap) {
            tooBig = true;
            break;
          }
        }
        if (tooBig) {
          throw StateError('策略文件超过 $cap 字节上限');
        }
        policy = _parse(utf8.decode(bytes));
      } catch (e) {
        // fail-closed：解析失败按全拒处理，warn 可观测（修复文件即恢复）。
        policy = null;
        try {
          AppLogger.instance.warn(
            'approval',
            '复核策略文件解析失败（fail-closed 全部拒绝，'
            '请修复或删除 approval_review_policy.json）：$e',
          );
        } catch (_) {}
      }
      _cache = (mtime: stat.modified, readAt: DateTime.now(), policy: policy);
    }
    final entry = _cache!;
    if (entry.policy == null) {
      return (
        action: 'deny',
        risk: ApprovalRiskLevel.critical,
        domain: 'policy-invalid',
      );
    }
    final policy = entry.policy!;
    final domain = domainOf(approval);
    final risk = policy.risks[domain] ?? defaultRisks[domain]!;
    final action = policy.actions[risk] ?? defaultActions[risk]!;
    return (action: action, risk: risk, domain: domain);
  }

  /// 八档审批域归类：PendingApproval kind + 标题分区标签（（工作区外）/
  /// （敏感路径）由 registry 写侧拼入 title）。
  static String domainOf(PendingApproval approval) {
    switch (approval.kind) {
      case 'file-delete':
        return 'delete';
      case 'file':
      case 'file-create':
      case 'file-move':
      case 'file-dirty':
      case 'file-bg-conflict':
        return approval.title.contains('工作区外') ||
                approval.title.contains('敏感路径')
            ? 'write-outside'
            : 'write-inside';
      case 'command':
      case 'terminal-command':
      case 'terminal-create':
        return 'command';
      case 'network':
        // I6：web_search（标题含"搜索网络"）与抓取同档（fetch 域风险映射）。
        return approval.title.contains('抓取') || approval.title.contains('搜索网络')
            ? 'fetch'
            : 'browser';
      case 'file-read':
      case 'read':
      case 'search':
        return 'read-outside';
      case 'mcp':
        return 'mcp';
      case 'computer':
        return 'computer';
      case 'hook':
        return 'hook';
      case 'subagent-delegate':
      case 'subagent-task':
        return 'subagent';
      default:
        return 'other';
    }
  }

  static ApprovalRiskLevel _parseRisk(Object? raw) {
    switch ('$raw'.trim().toLowerCase()) {
      case 'low':
        return ApprovalRiskLevel.low;
      case 'medium':
        return ApprovalRiskLevel.medium;
      case 'high':
        return ApprovalRiskLevel.high;
      case 'critical':
        return ApprovalRiskLevel.critical;
      default:
        throw FormatException('非法风险级：$raw（仅 low/medium/high/critical）');
    }
  }

  static String _parseAction(Object? raw) {
    final v = '$raw'.trim().toLowerCase();
    if (v == 'pass' || v == 'review' || v == 'deny') return v;
    throw FormatException('非法走向：$raw（仅 pass/review/deny）');
  }

  /// 严格解析：顶层必须对象、version==1、域/枚举全量校验；
  /// 任何异常上抛（调用方转 fail-closed deny-all）。
  factory ApprovalReviewPolicy.parse(String text) => _parse(text);

  static ApprovalReviewPolicy _parse(String text) {
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw const FormatException('策略文件顶层必须是 JSON 对象');
    }
    if (decoded['version'] != 1) {
      throw const FormatException('version 仅支持 1');
    }
    final risks = Map<String, ApprovalRiskLevel>.from(defaultRisks);
    final rawRisks = decoded['risks'];
    if (rawRisks != null) {
      if (rawRisks is! Map) {
        throw const FormatException('risks 必须是对象');
      }
      rawRisks.forEach((k, v) {
        final key = '$k'.trim();
        if (!defaultRisks.containsKey(key)) {
          throw FormatException('未知审批域：$key');
        }
        risks[key] = _parseRisk(v);
      });
    }
    final actions = Map<ApprovalRiskLevel, String>.from(defaultActions);
    final rawActions = decoded['actions'];
    if (rawActions != null) {
      if (rawActions is! Map) {
        throw const FormatException('actions 必须是对象');
      }
      rawActions.forEach((k, v) {
        actions[_parseRisk(k)] = _parseAction(v);
      });
    }
    return ApprovalReviewPolicy._(risks, actions);
  }
}

/// 审批门禁：把 Completer / pending 状态从 AgentRunner 里抽出来，
/// UI 只订阅这个窄接口，不再直接依赖 Runner 的内部状态。
/// 审批按 FIFO 队列串行展示，连续 ask 不再覆盖挂死；endRun/requestCancel 兜底 complete。

/// A8：审批/提问超时时长——生产默认 5 分钟（不可变常量），测试经
/// 类静态覆盖点改小以加速超时路径；生产代码只读静态覆盖点，
/// 不再引用可变的测试用顶层全局。

class ApprovalGate extends ChangeNotifier {
  /// 分域 part 桥接：extension 内不可直接调用受 @protected 的 notifyListeners。
  void notifyApprovalChanged() => notifyListeners();

  /// A8：生产默认超时——不可变。
  static const Duration approvalTimeout = Duration(minutes: 5);

  /// A8：测试注入点（静态覆盖）——默认即生产值，仅测试改写。
  @visibleForTesting
  static Duration approvalTimeoutForTest = approvalTimeout;

  /// G-R2-13：只读类审批超时继续开关的测试覆盖点——非 null 时优先于
  /// SettingsStore（生产读 prefs 键 approvalTimeoutContinue，默认 false）。
  @visibleForTesting
  static bool? approvalTimeoutContinueForTest;

  /// G-R2-13：只读类审批 kind 白名单——超时继续仅对此类生效（fail-closed）。
  /// file-read=工作区外/敏感路径读取审批；read/search 为只读工具前瞻兼容。
  /// browser 读类与交互/抓取共用 'network' kind，Gate 侧无法安全区分，
  /// 不纳入（防 browser_click 等交互类被误放行）；文件写/删/命令/终端/
  /// MCP/computer/hook 类一律不在白名单——写类超时恒拒绝（A9 口径不变）。
  static bool isReadonlyApprovalKindForTimeout(String kind) =>
      kind == 'file-read' || kind == 'read' || kind == 'search';

  /// 敏感路径读审批判定：kind 'file-read' 且 title 带『敏感路径』标记
  /// （registry 读侧拼入，与 domainOf 写侧同源）。超时继续白名单不含
  /// 敏感读——超时恒拒（fail-closed），仅普通区外读可超时放行。
  static bool isSensitiveReadApprovalForTimeout(PendingApproval approval) =>
      approval.kind == 'file-read' && approval.title.contains('敏感路径');

  /// I4：审批挂起本地通知延迟——审批等待超过该时长仍 pending 时发一次
  /// 本地 OS 通知（窗口可能不在前台）。测试可改小加速触发链路。
  @visibleForTesting
  static Duration pendingApprovalNotifyDelayForTest = const Duration(seconds: 30);

  /// I4：入队即调度一次性 30s 计时——触发时复检该条仍待审（在队列中，
  /// 或已上屏且未结算）才发通知；结算即撤（completer 完成时 cancel）：
  /// 审批经 resolve/drop/cancel/endRun 任何路径结算都会 complete，
  /// 不遗留 Timer（testWidgets pending-timer 不变量要求）。
  void _schedulePendingApprovalNotify(_QueuedApproval entry) {
    final timer = Timer(pendingApprovalNotifyDelayForTest, () {
      if (entry.completer.isCompleted) return;
      final stillPending =
          _approvalQueue.contains(entry) ||
          identical(_approvalCompleter, entry.completer);
      if (!stillPending) return;
      // 开关默认关（notifyDesktopEnabled），关闭时 LocalNotifier 直接短路，
      // 不触平台通道。多条并发挂起同 tag 去重收敛为一条。
      unawaited(
        LocalNotifier.instance.notifyApprovalPending(
          title: entry.approval.title,
          detail: entry.approval.detail,
        ),
      );
    });
    unawaited(
      entry.completer.future
          .whenComplete(timer.cancel)
          .catchError((Object _) => false),
    );
  }

  static bool _approvalTimeoutContinue() {
    final override = approvalTimeoutContinueForTest;
    if (override != null) return override;
    try {
      return SettingsStore.maybeInstance?.approvalTimeoutContinue ?? false;
    } catch (_) {
      return false;
    }
  }

  /// B18：审批/提问超时时长可配——此前恒 5 分钟，命令类审批（用户需先
  /// 查资料再放行）5 分钟即拒且无扩展点。读 prefs 键 approvalTimeoutSeconds
  /// （默认 300，钳 60~3600）。
  @visibleForTesting
  static int? approvalTimeoutSecondsForTest;

  /// 生效超时时长。优先级：原 Duration 测试钩子（若被改写）> 秒级测试
  /// 钩子 > prefs > 默认 5 分钟。
  static Duration effectiveApprovalTimeout() {
    if (approvalTimeoutForTest != approvalTimeout) return approvalTimeoutForTest;
    final secOverride = approvalTimeoutSecondsForTest;
    if (secOverride != null) {
      return Duration(seconds: secOverride.clamp(60, 3600));
    }
    try {
      final sec = SettingsStore.maybeInstance?.approvalTimeoutSeconds;
      if (sec == null || sec == 300) return approvalTimeout;
      return Duration(seconds: sec.clamp(60, 3600));
    } catch (_) {
      return approvalTimeout;
    }
  }

  PendingApproval? _pendingApproval;
  AgentQuestion? _pendingQuestion;
  Completer<bool>? _approvalCompleter;
  Completer<String?>? _questionCompleter;
  // A5：当前上屏提问条目（计时句柄归属；resolve/收尾时撤销）。
  _QueuedQuestion? _pendingQuestionEntry;
  // R7-01：队首归属会话。UI 单卡片展示队首时副标题带会话短 id，
  // 决议只落本会话，避免 A 点头放行 B 的删库（反第二真相源）。
  String _pendingApprovalSessionId = '';
  String _pendingQuestionSessionId = '';
  // 待展示的审批队列：同一时刻 UI 只弹队首，前一个 resolve 后自动弹下一个。
  // R7-01 多对话并行按会话隔离（OpenClaw session键lane口径）：
  // 队列项带 sessionId，begin/end 只动本会话项，他会话在途审批不再被误拒；
  // 取消仍全局广播（requestCancel 不分区，避免孤儿烧 token）。
  // UI 单卡片仍只看队首 _pendingApproval：多会话并发审批时队首代表最早未决项，
  // 卡片副标题带会话短 id，避免决议落错会话（munderdifflin 反第二真相源口径）。
  final List<_QueuedApproval> _approvalQueue = [];
  // 提问同样排队：并发 askUser 不再覆盖 _questionCompleter 导致悬挂，
  // 与审批队列同理串行展示。
  final List<_QueuedQuestion> _questionQueue = [];
  static const maxQueueLength = 64;
  static const _legacyWorkspace = '__legacy__';
  static const _allowlistTtl = Duration(days: 30);
  bool _cancelRequested = false;
  final Set<String> _cancelledSessions = {};
  // R5-2：审批超时会话标记——超时与拒绝/取消同口径返回false，
  // 下游凭 takeApprovalTimeout 消费区分审计与重试语义。
  // A10：计数而非集合——同会话并行两笔同时超时各计一笔，首个消费者
  // 只归还一笔，第二笔不再被误记用户拒绝。
  final Map<String, int> _timedOutSessions = {};
  // A3：提问超时独立桶——此前 askUser 超时与审批超时共用 _timedOutSessions，
  // 提问超时后同会话用户主动拒绝写审批会被 takeApprovalTimeout 误回
  // "审批超时未决"。分桶后 takeApprovalTimeout 先查审批桶再兜提问桶
  //（ask_user 工具的占位消费口径不变），拒绝定性不再被提问残留污染。
  final Map<String, int> _questionTimedOutSessions = {};
  // S1-12：队列背压会话标记——askApproval 因队列满未送审时置位并返回
  // false，下游凭 takeBackpressured 消费区分"背压未送审"与"用户拒绝"。
  final Map<String, int> _backpressuredSessions = {};

  /// 取走本会话审批超时标记：true=上次false源于超时，false=用户拒绝/取消。
  /// A3：先查审批超时桶（真审批超时），未命中再兜提问超时桶——ask_user
  /// 工具凭该入口把提问超时回成"提问超时可继续"占位；提问超时标记在
  /// 消费后即摘除，不污染后续审批拒绝的定性。
  bool _takeCount(Map<String, int> bucket, String sessionId) {
    final n = bucket[sessionId] ?? 0;
    if (n <= 0) return false;
    if (n == 1) {
      bucket.remove(sessionId);
    } else {
      bucket[sessionId] = n - 1;
    }
    return true;
  }

  void _bumpCount(Map<String, int> bucket, String sessionId) {
    bucket[sessionId] = (bucket[sessionId] ?? 0) + 1;
  }

  bool takeApprovalTimeout(String sessionId) {
      // A7+A10：两桶无条件各取一笔再取或（计数逐笔归还）——此前 `a || b`
      // 短路与集合单次消费都使同轮第二笔超时被误记用户拒绝。
      final approvalTimedOut = _takeCount(_timedOutSessions, sessionId);
      final questionTimedOut =
          _takeCount(_questionTimedOutSessions, sessionId);
      return approvalTimedOut || questionTimedOut;
    }


  /// S1-12：取走本会话背压标记：true=上次false源于审批队列满未送审。
  /// 消费即摘除（与 takeApprovalTimeout 同口径）。
  bool takeBackpressured(String sessionId) =>
      _takeCount(_backpressuredSessions, sessionId);

  /// B1（Claude Code Agent view 口径，https://code.claude.com/docs/en/whats-new/ ）：
  /// 按会话统计在途审批数（队首归属本会话 1 + 队列中本会话条目数）——
  /// 会话选择器据此显示「待审批 N」，多会话并行时用户停在其它会话也能
  /// 看见本会话被审批阻塞（此前仅 OS 通知兜底，打开选择器无从知晓）。
  /// 空 sessionId = 全局口径（队首 + 全队列，与空会话兜底一致）。
  int approvalCountForSession(String sessionId) {
    if (sessionId.isEmpty) {
      return _approvalQueue.length + (_approvalCompleter == null ? 0 : 1);
    }
    var n = 0;
    for (final e in _approvalQueue) {
      if (e.sessionId == sessionId) n++;
    }
    if (_approvalCompleter != null && _pendingApprovalSessionId == sessionId) {
      n++;
    }
    return n;
  }

  String _workspaceScope = _legacyWorkspace;

  /// A6（测试注入）：持久化窗口竞态动作——非 null 时在"加键 → 落盘"间隙
  /// 触发，确定性等价复现 setWorkspace 切区发生在 _persistAllowlist 的
  /// await 窗口内（内存集被清空）的竞态形态；生产恒 null。
  @visibleForTesting
  static void Function()? trustPersistWindowHookForTest;

  PendingApproval? get pendingApproval => _pendingApproval;
  AgentQuestion? get pendingQuestion => _pendingQuestion;
  bool get cancelRequested => _cancelRequested;

  bool isSessionCancelled(String sessionId) =>
      _cancelRequested ||
      (sessionId.isEmpty
          ? _cancelRequested
          : _cancelledSessions.contains(sessionId));

  /// R7-01：队首归属会话（UI 卡片副标题用，避免决议落错会话）。
  String get pendingApprovalSessionId => _pendingApprovalSessionId;
  String get pendingQuestionSessionId => _pendingQuestionSessionId;

  /// R2：本轮已信任的命令 key（安全命令"本轮都允许"后不再弹窗）。
  /// R11R2：按会话分桶——此前全局单桶，A 会话信任 `flutter test` 后
  /// B 会话同 key 自动放行（反第二真相源：B 点头放行 A 的删库语义）。
  /// 空 sessionId 走全局兜底（旧单测/关窗异常路径）。
  /// D1-M2：键改 (workspace, session) 复合——此前仅按 sessionId 分桶，
  /// 并行多项目会话（A=X 区、B=Y 区）每次工具执行都调 setWorkspace 切区，
  /// 切区即 clear 全桶，在途信任被反复清空致同命令反复弹窗。复合键后
  /// 各 (工作区, 会话) 信任互不干扰，切区只影响新区的查找口径
  /// （R3-06 跨区不复用语义由键本身保证，不再靠清桶）。
  final Map<String, Set<String>> _trustedRunKeys = {};

  /// 复合键：当前工作区作用域 + 会话 id。
  String _trustedRunKey(String sessionId) => '$_workspaceScope|$sessionId';

  Set<String> _trustedBucket(String sessionId) =>
      _trustedRunKeys.putIfAbsent(_trustedRunKey(sessionId), () => <String>{});

  /// 摘除某会话在所有工作区的信任桶（轮起/轮末/会话删除用）。
  void _dropSessionTrustBuckets(String sessionId) {
    if (sessionId.isEmpty) {
      _trustedRunKeys.clear();
      return;
    }
    _trustedRunKeys.removeWhere((key, _) => key.endsWith('|$sessionId'));
  }

  /// 持久白名单：用户"永久信任"后跨轮、跨重启生效，存 approval_allowlist。
  final Set<String> _persistentAllowlist = {};
  static const allowlistKey = 'approval_allowlist';
  bool _allowlistLoaded = false;

  /// A8：最近一次白名单加载失败时间（null=无失败记录）——冷却窗内
  /// `_ensureAllowlist` 按空集返回不再反复读盘（字段声明在主类，
  /// part 扩展不能声明实例字段）。
  DateTime? _allowlistLoadFailedAt;

  /// A8：加载失败冷却窗（生产 30s）；测试经 ForTest 覆写驱动窗口流转。
  static const Duration allowlistLoadFailureCooldown = Duration(seconds: 30);
  @visibleForTesting
  static Duration allowlistLoadFailureCooldownForTest =
      allowlistLoadFailureCooldown;

  /// B7：按作用域的白名单互斥缓存——并行多项目会话每次工具执行都会交替
  /// setWorkspace，切区即清缓存+重读 prefs，IO 抖动且旧区在途加载频繁作废。
  /// 缓存按 scope 键隔离；本作用域内 trust/revoke 后主动丢弃，保证读到的
  /// 永远不是自己被改脏前的旧值；跨作用域切换最多命中 TTL 内的缓存。
  final Map<String, Set<String>> _allowlistCacheByScope = {};
  // 按 scope 独立时间戳：此前全局单字段被任意 scope 加载刷新，使其它
  // scope 的旧缓存误判仍在 TTL 内（跨窗口撤销信任后仍用旧快照放行）。
  final Map<String, DateTime> _allowlistCacheAtByScope = {};
  static const _allowlistCacheTtl = Duration(seconds: 30);

  void _cacheAllowlistScope() {
    _allowlistCacheByScope[_workspaceScope] = _persistentAllowlist.toSet();
    _allowlistCacheAtByScope[_workspaceScope] = DateTime.now();
  }

  void _invalidateAllowlistCache() {
    _allowlistCacheByScope.remove(_workspaceScope);
    _allowlistCacheAtByScope.remove(_workspaceScope);
  }
  // 白名单加载世代：setWorkspace 切区即 +1，在途旧区异步回填时比对，
  // 世代/工作区任一不一致即丢弃，避免旧区白名单污染新区。
  int _allowlistLoadGen = 0;

  void setWorkspace(String? workspaceRoot) {
    // A10：scope 为 null/空不再提前 return——关工作区/回到无项目状态时
    // 按切区同流程回落 legacy：清运行期信任 _trustedRunKeys（上一工作区
    // “本轮都允许”的命令信任不得带进 legacy 会话），并清持久白名单缓存，
    // 由 legacy 作用域懒加载自己的白名单。
    final raw = workspaceRoot?.trim();
    final scope = (raw == null || raw.isEmpty) ? _legacyWorkspace : raw;
    if (scope == _workspaceScope) return;
    // 切区世代保护：在途 _ensureAllowlist 回填前先比对 scope，
    // 此前旧区异步加载完成后无条件写 _persistentAllowlist，新区被旧区白名单污染。
    final loadGen = _allowlistLoadGen + 1;
    _allowlistLoadGen = loadGen;
    _workspaceScope = scope;
    // B7：命中互斥缓存（TTL 30s）时恢复而非清空重读——并行多项目交替
    // setWorkspace 场景下原逻辑每次切区都重新读盘。
    final cached = _allowlistCacheByScope[scope];
    final cachedAt = _allowlistCacheAtByScope[scope];
    if (cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < _allowlistCacheTtl) {
      _persistentAllowlist
        ..clear()
        ..addAll(cached);
      _allowlistLoaded = true;
    } else {
      _persistentAllowlist.clear();
      _allowlistLoaded = false;
    }
    // S3-切区孤立在途加载：旧区 _loadAllowlist 在飞时切区，此前 _allowlistLoading
    // 仍指向旧 future，新区首个 _ensureAllowlist 直接 await 旧 future 即返回，
    // 旧 future 世代守卫丢弃不置位，新区本次误判为空集。现直接孤立旧 future
    // （旧 future 世代守卫保证不污染新区），落到 _ensureAllowlist 发起新区加载。
    _allowlistLoading = null;
    // R3-06 切区即清本轮信任：_trustedRunKeys 按轮清但跨区同轮可复用，
    // A 区信任的命令在 B 区同轮免审（Privateer 越界拒不弹窗口径纵深）。
    // D1-M2：不再无条件 clear 全桶——并行多项目会话（A=X 区、B=Y 区）
    // 每次工具执行都触发 setWorkspace 切区，清全桶会把另一项目在途会话
    // 的本轮信任反复冲掉（同命令反复弹窗）。跨区不复用改由 (workspace,
    // session) 复合键天然保证：新区查找只命中新区桶；旧区桶留给仍在
    // 旧区运行的会话，轮起/轮末/删会话时按会话摘除，不跨区泄漏。
  }

  // R2-3：在途加载 future——并发第二调用等待同一 future，不再空集返回。
  Future<void>? _allowlistLoading;
  // Round2：持久化串行链——_persistAllowlist 读-改-写无锁，并发 trust/ revoke
  // 交错即丢条目。进程内按调用序排队，前一个落盘后下一个再读最新盘面。
  Future<void> _persistChain = Future<void>.value();
  /// A7：同步版 isTrusted 已删——生产零调用（tool_registry/hooks 均走
  /// isTrustedAsync），留着即"looks-alive 死代码"：它不触发
  /// _ensureAllowlist 加载，持久白名单未就绪时会与异步版给出不同答案，
  /// 测试桩改走 isTrustedAsync，保证校验口径与生产一致。

  Future<bool> isTrustedAsync(String? key, {String sessionId = ''}) async {
    if (key == null) return false;
    if ((_trustedRunKeys[_trustedRunKey(sessionId)]?.contains(key) ??
        false)) {
      return true;
    }
    await _ensureAllowlist();
    return _persistentAllowlist.contains(key);
  }

  /// 永久信任并通过：写入持久白名单，跨轮生效。
  /// R1-A2 竞态收敛：快照 pending 与会话，await 期 pending 已换/取消即不误放行。
  Future<void> trustPermanentlyAndApprove() async {
    final key = _pendingApproval?.trustKey;
    final snapApproval = _pendingApproval;
    final snapSession = _pendingApprovalSessionId;
    final snapCompleter = _approvalCompleter;
    if (key != null) {
      _trustedBucket(snapSession).add(key);
      await _ensureAllowlist();
      // await 期被取消/pending 已换代：只落白名单不放行旧 completer。
      // R3-1：复检不过摘除本轮信任——此前await间隙取消已污染
      // _trustedBucket，同轮同key下次isTrustedAsync即auto免审残留。
      if (isSessionCancelled(snapSession) ||
          !identical(_approvalCompleter, snapCompleter) ||
          !identical(_pendingApproval, snapApproval)) {
        _trustedBucket(snapSession).remove(key);
        notifyListeners();
        return;
      }
      _persistentAllowlist.add(key);
      // B7：本作用域内容变更，丢弃缓存避免命中改前旧值。
      _invalidateAllowlistCache();
      // A6：持久化窗口内切区竞态——_persistAllowlist 的 await 期间
      // setWorkspace 换 scope 会清空 _persistentAllowlist，排队持久化以
      // 新 scope 落盘即丢本条信任。落盘后复检 scope：未变即正常收尾；
      // 变了把该条目在新 scope 重放落盘（用户点的永久信任跨轮仍生效）。
      final scopeAtAdd = _workspaceScope;
      // A6（测试钩子）：注入"加键后、落盘前"的切区动作（见字段注释）。
      trustPersistWindowHookForTest?.call();
      await _persistAllowlist();
      if (_workspaceScope != scopeAtAdd) {
        _persistentAllowlist.add(key);
        _invalidateAllowlistCache();
        await _persistAllowlist();
      }
    }
    // 同样守卫无 key 路径：pending 已换即不 resolve 旧轮。
    if (!identical(_pendingApproval, snapApproval) ||
        !identical(_approvalCompleter, snapCompleter)) {
      return;
    }
    resolveApproval(true);
  }

  Future<void> revokeTrust(String key) async {
    await _ensureAllowlist();
    for (final bucket in _trustedRunKeys.values) {
      bucket.remove(key);
    }
    _persistentAllowlist.remove(key);
    // B7：revoke 后同样丢弃缓存，切回本区不得读到已撤销的 key。
    _invalidateAllowlistCache();
    await _persistAllowlist();
    notifyListeners();
  }

  /// 信任当前审批的 trustKey 并通过。无 trustKey 时等同普通通过。
  void trustCurrentAndApprove() {
    final key = _pendingApproval?.trustKey;
    if (key != null) _trustedBucket(_pendingApprovalSessionId).add(key);
    resolveApproval(true);
  }

  void beginRun({String? workspaceRoot, String sessionId = ''}) {
    // R7-01：按会话分区兜底，只结算本会话的旧 future；他会话在途审批保留。
    // 此前全局清队列，B 对话开轮直接把 A 对话在途审批 complete(false) 误拒。
    for (final q in _approvalQueue.where((e) => e.sessionId == sessionId)) {
      if (!q.completer.isCompleted) q.completer.complete(false);
    }
    for (final q in _questionQueue.where((e) => e.sessionId == sessionId)) {
      if (!q.completer.isCompleted) q.completer.complete(null);
    }
    if (_approvalCompleter != null &&
        !_approvalCompleter!.isCompleted &&
        _pendingApprovalSessionId == sessionId) {
      _approvalCompleter!.complete(false);
    }
    if (_questionCompleter != null &&
        !_questionCompleter!.isCompleted &&
        _pendingQuestionSessionId == sessionId) {
      _questionCompleter!.complete(null);
    }
    setWorkspace(workspaceRoot);
    // R11R1：beginRun 按会话摘取消标记（与 requestCancel 同口径）：
    // 空 sessionId=全局兜底才清全局；per-session 开轮只摘本会话，
    // 此前任一会话开轮即清全局，他会话取消态被提前洗掉致中断后仍执行。
    if (sessionId.isEmpty) {
      _cancelRequested = false;
      // A13：超时标记随轮起清——残留会把同会话后续"用户拒绝"误判为
      // "审批超时可重试"（takeApprovalTimeout 语义混淆）。
      _timedOutSessions.clear();
      // A3：提问超时独立桶随轮起同清。
      _questionTimedOutSessions.clear();
      // S1-12：背压标记随轮起清——旧轮队列满不代表新轮仍满。
      _backpressuredSessions.clear();
    } else {
      _cancelledSessions.remove(sessionId);
      _timedOutSessions.remove(sessionId);
      // A3：提问超时桶随轮起同清。
      _questionTimedOutSessions.remove(sessionId);
      _backpressuredSessions.remove(sessionId);
    }
    if (_approvalCompleter == null || _pendingApprovalSessionId == sessionId) {
      _pendingApproval = null;
      _approvalCompleter = null;
      _pendingApprovalSessionId = '';
      _pendingApprovalEntryId = '';
      // P2-#10：队首真身随展示态摘除（结算撤销见 _armApprovalTimeout）。
      _approvalHeadEntry = null;
    }
    if (_questionCompleter == null || _pendingQuestionSessionId == sessionId) {
      // A3（2026-12-22）：beginRun 结算队首提问同口径撤销超时 Timer，
      // 防取消后 Timer 空转与 _pendingQuestionEntry stale 残留。
      _pendingQuestionEntry?.timeoutTimer?.cancel();
      _pendingQuestionEntry = null;
      _pendingQuestion = null;
      _questionCompleter = null;
      _pendingQuestionSessionId = '';
    }
    _approvalQueue.removeWhere((e) => e.sessionId == sessionId);
    _questionQueue.removeWhere((e) => e.sessionId == sessionId);
    // 本轮信任只在本轮有效：上一轮"本轮都允许"不得泄漏到下一轮，
    // 否则 flutter test 信任后，下一轮 flutter test --evil 同前缀自动放行。
    // R11R2：按会话分桶后只清本会话桶（此前 Map.clear 误清他会话在途信任，
    // B 开轮即把 A 同轮已信任 key 洗掉致重复弹窗）。
    // D1-M2：桶键改 (workspace, session) 复合后，清本会话=摘除该会话在
    // 所有工作区的桶（新轮不得继承旧工作区的信任）；空会话才全局清。
    _dropSessionTrustBuckets(sessionId);
    // S1-7：清理本会话队首/队列后必须重新泵队——此前旧队首被结算后，
    // 若其他在途 completer 恰为空，本会话/他会话排队的下一项不展示，
    // 审批卡死到超时。pump 幂等：无排队项时仅复位 pending 态。
    _pumpApprovalQueue();
    _pumpQuestionQueue();
    notifyListeners();
  }

  void endRun({String sessionId = ''}) {
    // R7-01：同 beginRun，只结算本会话；空 sessionId=全局兜底（关窗/异常）。
    // 此前无参全局清，并行下 A 收尾把 B 在途审批一起 complete(false) 误拒。
    if (sessionId.isEmpty) {
      for (final q in _approvalQueue) {
        if (!q.completer.isCompleted) q.completer.complete(false);
      }
      _approvalQueue.clear();
      for (final q in _questionQueue) {
        if (!q.completer.isCompleted) q.completer.complete(null);
      }
      _questionQueue.clear();
      if (_approvalCompleter != null && !_approvalCompleter!.isCompleted) {
        _approvalCompleter!.complete(false);
      }
      if (_questionCompleter != null && !_questionCompleter!.isCompleted) {
        _questionCompleter!.complete(null);
      }
      _pendingApproval = null;
      _pendingQuestion = null;
      _pendingQuestionEntry?.timeoutTimer?.cancel();
      _pendingQuestionEntry = null;
      _approvalCompleter = null;
      _questionCompleter = null;
      _pendingApprovalSessionId = '';
      _pendingApprovalEntryId = '';
      // P2-#10：全局兜底收尾同步摘队首真身（结算撤销见 _armApprovalTimeout）。
      _approvalHeadEntry = null;
      _pendingQuestionSessionId = '';
      notifyListeners();
      return;
    }
    for (final q in _approvalQueue.where((e) => e.sessionId == sessionId)) {
      if (!q.completer.isCompleted) q.completer.complete(false);
    }
    _approvalQueue.removeWhere((e) => e.sessionId == sessionId);
    for (final q in _questionQueue.where((e) => e.sessionId == sessionId)) {
      if (!q.completer.isCompleted) q.completer.complete(null);
    }
    _questionQueue.removeWhere((e) => e.sessionId == sessionId);
    if (_approvalCompleter != null &&
        !_approvalCompleter!.isCompleted &&
        _pendingApprovalSessionId == sessionId) {
      _approvalCompleter!.complete(false);
    }
    if (_questionCompleter != null &&
        !_questionCompleter!.isCompleted &&
        _pendingQuestionSessionId == sessionId) {
      _questionCompleter!.complete(null);
    }
    if (_pendingApprovalSessionId == sessionId) {
      _pendingApproval = null;
      _approvalCompleter = null;
      _pendingApprovalSessionId = '';
      _pendingApprovalEntryId = '';
      // P2-#10：队首真身随展示态摘除（结算撤销见 _armApprovalTimeout）。
      _approvalHeadEntry = null;
    }
    if (_pendingQuestionSessionId == sessionId) {
      _pendingQuestionEntry?.timeoutTimer?.cancel();
      _pendingQuestionEntry = null;
      _pendingQuestion = null;
      _questionCompleter = null;
      _pendingQuestionSessionId = '';
    }
    // R5-1：按会话收尾同步摘本会话取消态——此前 endRun 不清
    // _cancelledSessions，取消后不再开轮则该会话在 Gate 侧永久取消态
    // （Runner 侧 finally 已摘，两侧口径分叉；下次同会话 beginRun 才摘）。
    _cancelledSessions.remove(sessionId);
    // A13：轮末同步摘本会话超时标记，与取消态同口径（beginRun 也清），
    // 防残留标记把下次拒绝误定性为超时。
    _timedOutSessions.remove(sessionId);
    // A3：提问超时独立桶轮末同清。
    _questionTimedOutSessions.remove(sessionId);
    // S1-12：轮末同步摘本会话背压标记，与超时标记同口径。
    _backpressuredSessions.remove(sessionId);
    // R11R2：轮末同样只清本会话信任桶——信任有效期为"本会话本轮"，
    // A 收尾不得洗掉 B 同轮已信任（与 beginRun 只清本桶同口径）。
    // 空 session 全局兜底才全清；此处 sessionId 非空。
    // D1-M2：桶键改 (workspace, session) 复合后按会话跨区摘除。
    _dropSessionTrustBuckets(sessionId);
    // 队首空出来后泵下一项（可能是他会话的审批，UI 单卡片继续展示最早未决）。
    _pumpApprovalQueue();
    _pumpQuestionQueue();
    notifyListeners();
  }

  void requestCancel({String sessionId = ''}) {
    // R11R1：per-session 取消不再置全局 _cancelRequested（与 AgentRunner
    // isRunSessionCancelled 同口径：Runner 侧按会话隔离 runtime/命令，
    // 此前 Gate 侧任一会话取消即全局 true，他会话审批/只读批连带误停）。
    // 空 sessionId=全局兜底（关窗/shutdown），才置全局广播。
    // R2-04：requestCancel(localOnly=true)只清排队不置取消标记——
    // 只读批单工具超时熔断用，写串行不再被误标"用户中断"。
    _requestCancelInner(sessionId: sessionId);
  }

  void requestCancelLocal({String sessionId = ''}) {
    _requestCancelInner(sessionId: sessionId, localOnly: true);
  }

  /// D1-S2：新一轮语义释放全局取消闩锁（run 入口调用）。
  /// 全局取消（关窗/shutdown/无参停止）置位的 _cancelRequested 原本只有
  /// beginRun(sessionId:'') 能清，而生产入口恒 per-session 开轮，闩锁
  /// 常驻致新会话的审批/工具经 isSessionCancelled 全拒（新轮跑不起来）。
  /// per-session 取消态（_cancelledSessions）不受本方法影响：各会话
  /// 轮起/轮末自行摘除，并行在途会话不依赖全局闩锁表达取消。
  void releaseGlobalCancel() {
    _cancelRequested = false;
    notifyListeners();
  }

  // R1-4：在途审批/排队项的 entry id——超时可按 id 精确摘除单条审批。
  String _pendingApprovalEntryId = '';
  int _approvalEntrySeq = 0;
  // P2-#10：上屏起算超时——当前展示项（队首）的队列对象真身。
  // _pumpApprovalQueue 把某一项置为 _approvalCompleter（上屏）时同步
  // 登记此处；分组卡成员快照（_approvalGroupEntries）与超时计时
  // （_refreshApprovalTimeoutTimers）都以它为真身，避免"副本展示、
  // 真身计时"分叉导致分组卡片与实际决议错位。
  _QueuedApproval? _approvalHeadEntry;

  /// R1-4：entry id 生成（两侧同一口径），供 runner 超时摘除定位。
  static String approvalEntryIdFor(
    String sessionId,
    String toolName,
    String path,
  ) => '$sessionId|$toolName|$path';

  /// R1-4：按 entry id 精确摘除本条审批——单只读工具超时只摘本工具那一条，
  /// 不再 requestCancelLocal 连坐同会话其它在途/排队审批。
  /// 已升级为队首展示的按正常拒绝决议并泵下一项；返回是否命中。
  bool dropApprovalEntry(String entryId) {
    if (entryId.isEmpty) return false;
    if (_approvalCompleter != null && _pendingApprovalEntryId == entryId) {
      resolveApproval(false);
      return true;
    }
    final idx = _approvalQueue.indexWhere((e) => e.entryId == entryId);
    if (idx < 0) return false;
    final entry = _approvalQueue.removeAt(idx);
    if (!entry.completer.isCompleted) entry.completer.complete(false);
    notifyListeners();
    // P2-#10：摘除后刷新上屏计时集（被摘项结算即撤；其余在展项保持不变）。
    _refreshApprovalTimeoutTimers();
    return true;
  }

  void resolveApproval(bool approved) {
    resolveApprovalWithId(approved, null);
  }

  /// R4按id决议：interruptId非空且与队首不符即拒绝误恢复（多中断映射口径）。
  /// id为空走旧单值口径（旧调用/单分支兼容）。
  /// D1-L1：调用方带 id 而队首审批无 id（pendingId 空/null）同样判不匹配
  /// 拒绝对——此前守卫要求"双方都有 id 且不符"才拦，队首是普通审批
  /// （无 interruptId）时，任何迟到/错分支的 interruptId 决议都静默放行
  /// （历史恢复点掉当期危险操作的按钮）。pendingId 空按空串参与比对。
  void resolveApprovalWithId(bool approved, String? interruptId) {
    final pendingId = _pendingApproval?.interruptId;
    if (interruptId != null &&
        interruptId.isNotEmpty &&
        interruptId != (pendingId ?? '')) {
      return;
    }
    final completer = _approvalCompleter;
    _approvalCompleter = null;
    _pendingApproval = null;
    _pendingApprovalSessionId = '';
      _pendingApprovalEntryId = '';
    // P2-#10：队首真身随展示态一并摘除（结算路径的 Timer 撤销由
    // completer 完成时的 whenComplete 统一承担，见 _armApprovalTimeout）。
    _approvalHeadEntry = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete(approved);
    }
    _pumpApprovalQueue();
  }

  // ── G5：连续同类只读审批批量分组（对照 Roo Code v3.48 分组块
  // Save All/Deny All）───────────────────────────────────────────────
  // 组定义：队首审批 + _approvalQueue 中紧随其后、同会话且 kind 属只读
  // 白名单的连续条目。只读判定复用既有分类函数
  // isReadonlyApprovalKindForTimeout（file-read/read/search，与 G-R2-13
  // 超时继续同一口径，不新造判定）；写类/其它类审批插入即断组（该条
  // 不入组，后续只读重新开组）。组只是批量决议视图：组内条目仍各自
  // 可复检/超时/按 id 摘除，取消与超时语义保持按条不变。

  /// G5：队首审批所在组的成员快照（含队首；无在途审批返回空表）。
  /// 队首非只读类或无同类后续条目时组大小为 1，UI 退化为普通单卡。
  List<PendingApproval> get pendingApprovalGroup =>
      [for (final e in _approvalGroupEntries()) e.approval];

  /// G5：组大小（无在途审批时为 0）。
  int get pendingApprovalGroupSize => _approvalGroupEntries().length;

  /// G5：组允许逐条复检注入点（测试/debug）——非 null 时组允许对每条
  /// 先调用，返回 false 的条目单独拒绝，不因组允许直放。生产恒 null：
  /// 逐条复检语义在工具侧既有路径生效（T2 审批后执行前取消复检 +
  /// 写侧 TOCTOU 复检），组允许逐条走既有 allow 路径即逐条过复检。
  @visibleForTesting
  static bool Function(PendingApproval approval)? approvalGroupRecheckForTest;

  /// G5：当前组条目快照（队首 + 队列前导同会话只读连续段）。
  /// 复用 _QueuedApproval 承载（completer 供组决议逐条结算）。
  List<_QueuedApproval> _approvalGroupEntries() {
    final head = _pendingApproval;
    final headCompleter = _approvalCompleter;
    if (head == null || headCompleter == null) return const [];
    final headSession = _pendingApprovalSessionId;
    // P2-#10：队首真身已在册时直接复用（超时计时挂在真身上，分组卡
    // 展示与计时同一对象，不会出现"卡片在展示、倒计时在别处"的错位）；
    // 真身缺失（异常路径）才按快照字段兜底构造等价副本。
    final entries = <_QueuedApproval>[
      _approvalHeadEntry ??
          _QueuedApproval(
            head,
            headCompleter,
            sessionId: headSession,
            entryId: _pendingApprovalEntryId,
          ),
    ];
    if (!isReadonlyApprovalKindForTimeout(head.kind)) return entries;
    for (final q in _approvalQueue) {
      // 会话不同或写类/其它类审批插入即断组（前导连续段到此为止）。
      if (q.sessionId != headSession) break;
      if (!isReadonlyApprovalKindForTimeout(q.approval.kind)) break;
      entries.add(q);
    }
    return entries;
  }

  /// G5：组内单条放行前复检——复检不过的条目单独拒绝（deny 优先口径），
  /// 其余条照常结算。
  bool _groupEntryRecheckPass(_QueuedApproval entry) {
    final hook = approvalGroupRecheckForTest;
    if (hook != null) return hook(entry.approval);
    // 生产默认：取消态条目拒绝（与工具侧 T2 审批后执行前取消复检同源
    // 收敛），其余放行——执行期工具侧既有复检逐条照常生效。
    return !isSessionCancelled(entry.sessionId);
  }

  /// G5：组允许——逐条走既有 allow 路径：队首经 resolveApproval 泵队，
  /// 组内其余条逐条结算 completer；每条先过逐条复检。
  void allowApprovalGroup() => _resolveApprovalGroup(true);

  /// G5：组拒绝——逐条 deny（组拒绝全部 denied，deny 优先语义不变）。
  void denyApprovalGroup() => _resolveApprovalGroup(false);

  void _resolveApprovalGroup(bool approved) {
    final headCompleter = _approvalCompleter;
    if (headCompleter == null) return;
    final group = _approvalGroupEntries();
    // 组形态：队首为只读类且组大小≥2；否则退化为既有单条决议
    // （单条只读组退化为普通卡，与现状一致）。
    final groupable =
        group.length >= 2 &&
        isReadonlyApprovalKindForTimeout(group.first.approval.kind);
    if (!groupable) {
      resolveApproval(approved);
      return;
    }
    // 先把组内排队成员按原队列顺序摘出，再按队首→成员次序逐条结算：
    // 摘出必须在 resolveApproval 泵队之前，否则下一成员被泵成新队首、
    // 其 completer 又被直接结算，队首展示态与决议态错位。
    // 组内成员即 _approvalQueue 的前 group.length-1 项，按下标摘除
    // 免依赖对象相等性。
    final memberCount = group.length - 1;
    final members = <_QueuedApproval>[
      for (var i = 0; i < memberCount; i++) _approvalQueue.removeAt(0),
    ];
    final head = group.first;
    // 队首同样过逐条复检：复检不过的那条按拒绝决议，不因组允许直放。
    resolveApproval(approved && _groupEntryRecheckPass(head));
    for (final member in members) {
      if (!member.completer.isCompleted) {
        member.completer.complete(approved && _groupEntryRecheckPass(member));
      }
    }
    notifyListeners();
  }

  void resolveQuestion(String? answer) {
    _pendingQuestionEntry?.timeoutTimer?.cancel();
    _pendingQuestionEntry = null;
    final completer = _questionCompleter;
    _questionCompleter = null;
    _pendingQuestion = null;
    _pendingQuestionSessionId = '';
    if (completer != null && !completer.isCompleted) {
      completer.complete(answer);
    }
    _pumpQuestionQueue();
  }

  void _pumpQuestionQueue() {
    if (_questionCompleter != null) return;
    if (_questionQueue.isEmpty) {
      _pendingQuestion = null;
      _pendingQuestionSessionId = '';
      notifyListeners();
      return;
    }
    final next = _questionQueue.removeAt(0);
    _pendingQuestion = next.question;
    _questionCompleter = next.completer;
    _pendingQuestionSessionId = next.sessionId;
    _pendingQuestionEntry = next;
    // A5：上屏起算——提问成为当前展示项才启动超时（与审批同口径），
    // 排队期间倒计时不跑，用户看不见的提问永不被提前超时清掉。
    next.timeoutTimer = Timer(effectiveApprovalTimeout(), () {
      if (next.completer.isCompleted) return;
      if (_questionCompleter == next.completer) {
        resolveQuestion(null);
      } else {
        _questionQueue.remove(next);
        next.completer.complete(null);
        notifyListeners();
      }
      _bumpCount(_questionTimedOutSessions, next.sessionId);
    });
    notifyListeners();
  }

  Future<bool> askApproval(
    PendingApproval approval, {
    String sessionId = '',
    // R1-4：调用方可传入 entry id（ ApprovalGate.approvalEntryIdFor ），
    // 超时可按 id 精确摘除本条审批。
    String? entryId,
  }) {
    // A14-R2：取消态会话发起审批拆独立早退分支——此前与队列满共用分支，
    // 取消被记成背压（_backpressuredSessions 置位 + 遥测 backpressured），
    // 遥测/下游占位口径失真（用户已取消 ≠ 队列满未送审）。
    if (isSessionCancelled(sessionId)) {
      try {
        // ignore: unawaited_futures
        Telemetry.record('approval', {
          'kind': approval.kind,
          'decision': 'cancelled',
        });
      } catch (_) {}
      return Future.value(false);
    }
    // R8-01：背压按会话分桶——此前全局单桶64，单会话幻觉占满后他会话ask直接false。
    // 单会话桶64（与旧全局同值防单会话胀），全局仍64兜底防多会话总和胀。
    // S1-12：背压置位标记——false 与"用户拒绝"同返回值不可区分，
    // 置位后下游凭 takeBackpressured 回填"未送审"占位而非误记用户拒绝。
    // A19：空会话队首（全局兜底 pending，id 为 ''）不计入各会话本地分桶
    // 计数——此前 `isEmpty ? 1 : 0` 让每个并行会话本地计数各虚高 1。
    if (_sessionQueueLen(_approvalQueue, sessionId) +
                (_approvalCompleter == null
                    ? 0
                    : (_pendingApprovalSessionId == sessionId ? 1 : 0)) >=
            maxQueueLength ||
        _approvalQueue.length + (_approvalCompleter == null ? 0 : 1) >=
            maxQueueLength) {
      _bumpCount(_backpressuredSessions, sessionId);
      // A9：背压独立遥测——此前与"用户拒绝"同返回值且无任何记录，
      // 遥测里两类事件口径失真（幻觉循环挤爆队列被记成用户持续拒绝）。
      try {
        // ignore: unawaited_futures
        Telemetry.record('approval', {
          'kind': approval.kind,
          'decision': 'backpressured',
          'queueLength': _approvalQueue.length,
        });
      } catch (_) {}
      return Future.value(false);
    }
    final completer = Completer<bool>();
    // R1-4：entry id——未显式传入时自增生成分队id，供超时精确摘除定位。
    final entry = _QueuedApproval(
      approval,
      completer,
      sessionId: sessionId,
      entryId: entryId ?? '__auto${_approvalEntrySeq++}',
    );
    _approvalQueue.add(entry);
    _pumpApprovalQueue();
    // P2-#10：上屏起算——本条成为当前展示项（队首或分组卡成员）时才
    // 启动超时 Timer；仅入队未上屏不跑倒计时（_refreshApprovalTimeoutTimers
    // 按展示集武装/撤销）。入队只登记，计时起点从"用户真正看得见"起算。
    _refreshApprovalTimeoutTimers();
    // I4：审批挂起超 30s 仍无人处理时发一次本地通知（触发时复检，
    // 已结算/被摘除不发）——入队即调度，与超时计时起点无关，保持原口径。
    _schedulePendingApprovalNotify(entry);
    // 1.6 审批超时：5 分钟无人点按拒绝处理，避免无限挂死。
    // 关窗/取消仍走 endRun/requestCancel 兜底。
    // 超时只处理属于自己的排队项：排队中移除本项，已展示则按正常 resolve，
    // 避免后排超时误拒队首导致队列错位。
    // R5-2：超时打标记——此前超时与用户拒绝/取消同口径返回false，
    // 下游无法区分审计与重试语义。现超时置位，调用方凭 wasApprovalTimeout 区分。
    final kind = approval.kind;
    return completer.future.then((approved) async {
          // A9：遥测定性区分——此前审批超时与日常拒绝一律记 denied，
          // 下游无法分辨"没人点按"与"用户主动拒绝"；现按本会话超时标记
          // 区分 timeout，背压在早退分支独立记录（见上）。
          // G-R2-13：超时放行记 timeout_continue，与 A9 三口径
          // （approved/denied/timeout）并列，下游可按口径归因。
          // A15-R2：timeout 定性改读本条审批局部 timedOut 旗标——此前读
          // 会话级 _timedOutSessions，同会话并发审批互相污染（A 超时后
          // B 主动拒被误记 timeout）；局部旗标只反映本条审批自身。
          // P2-#10：旗标随条目对象走（上屏起算后由 _onApprovalTimeout
          // 在结算前置位），不再依赖入队时捕获的闭包变量。
          // A15-R2：遥测落盘后再结算 askApproval 返回值——此前 record 为
          // fire-and-forget，与调用方拿到 false 后的即刻收尾竞态时该条
          // 遥测可能整体丢失（审批"为什么被拒"无从归因，A15 校验口径
          // 依赖遥测可读）。record 全程吞错、仅本地小写入，await 不影响
          // 交互时延（实测 ≤30ms，仅 telemetryEnabled 开启时有 IO）。
          try {
            await Telemetry.record('approval', {
              'kind': kind,
              'decision': approved
                  ? (entry.timedOut ? 'timeout_continue' : 'approved')
                  : (entry.timedOut ? 'timeout' : 'denied'),
            });
          } catch (_) {}
          return approved;
        });
  }

  Future<String?> askUser(AgentQuestion question, {String sessionId = ''}) {
    final inFlightOne =
        _questionCompleter == null
            ? 0
            : (_pendingQuestionSessionId == sessionId ||
                    _pendingQuestionSessionId.isEmpty
                ? 1
                : 0);
    if (isSessionCancelled(sessionId) ||
        _sessionQueueLen(_questionQueue, sessionId) + inFlightOne >=
            maxQueueLength ||
        _questionQueue.length + (_questionCompleter == null ? 0 : 1) >=
            maxQueueLength) {
      // A5：队列满（非取消）置背压标记——此前与取消/拒绝同回 null 不可
      // 区分，下游凭 takeBackpressured 区分"未送审"与"用户拒绝"。
      if (!isSessionCancelled(sessionId)) {
        _bumpCount(_backpressuredSessions, sessionId);
      }
      return Future.value(null);
    }
    final completer = Completer<String?>();
    final entry = _QueuedQuestion(question, completer, sessionId: sessionId);
    _questionQueue.add(entry);
    _pumpQuestionQueue();
    // A5：超时改上屏起算——_pumpQuestionQueue 武装 Timer，超时结算时
    // 置提问超时桶（_questionTimedOutSessions）；此处只返条目 future，
    // 排队期间倒计时不跑（此前入队即起算吞掉可见时长）。
    return completer.future;
  }

  /// B3 LLM 风险评分动态确认（OpenHands security analyzer 口径，
  /// https://docs.openhands.dev/sdk/arch/security）：auto 直放前轻量 LLM
  /// 风险分析，低风险维持直放 / 高风险强制人工复核；评分器不可用（无
  /// Key / 超时 / 失败 / 输出不可解析）fail-closed 转人工（走既有 ask
  /// 队列）。评分入脱敏审计（security.llm-risk）。默认关（成本控制，
  /// 同 F2 口径），读 prefs 键 agentLlmRiskScoring。

  /// 评分器回调：AgentRunner 注入（具备供应商客户端与会话绑定快照）。
  /// 返回 null = 评分不可用（无 Key/超时/失败），调用方 fail-closed 转人工。
  Future<LlmRiskScore?> Function(PendingApproval approval, String sessionId)?
  llmRiskScorer;

  /// B3：测试注入——开关（非 null 时优先于 prefs）。
  @visibleForTesting
  static bool? llmRiskScoringForTest;

  /// B3：测试注入——评分调用超时（生产 10s；评分卡在工具执行主链上，
  /// 超时上限取保守值不阻塞审批流）。
  @visibleForTesting
  static Duration llmRiskScoringTimeoutForTest = const Duration(seconds: 10);

  static bool _llmRiskScoringEnabled() {
    final o = llmRiskScoringForTest;
    if (o != null) return o;
    try {
      return SettingsStore.maybeInstance?.agentLlmRiskScoring ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 仅对静态模糊命令做 LLM 后台分类（与全量评分开关独立）。
  static bool _llmScoringUncertainEnabled() {
    try {
      return SettingsStore.maybeInstance?.agentLlmScoringUncertain ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 评分执行：包超时（超时/抛错→null=fail-closed），结果与不可用均入
  /// 脱敏审计（只记决策/档位/原因/摘要前120字，不记操作原文）。
  Future<LlmRiskScore?> _runLlmRiskScoring(
    PendingApproval approval,
    String sessionId,
  ) async {
    if (isSessionCancelled(sessionId)) return null;
    final scorer = llmRiskScorer;
    LlmRiskScore? score;
    if (scorer == null) {
      score = null;
    } else {
      try {
        score = await scorer(approval, sessionId).timeout(
          llmRiskScoringTimeoutForTest,
        );
      } catch (_) {
        score = null;
      }
    }
    try {
      final summary =
          approval.detail.length <= 120
              ? approval.detail
              : approval.detail.substring(0, 120);
      AppLogger.instance.audit('security.llm-risk', {
        'kind': approval.kind,
        'decision':
            score == null
                ? 'ask'
                : (score.level == LlmRiskLevel.high ? 'ask' : 'pass'),
        'risk': score?.level.name ?? 'unavailable',
        'commandKind': score?.kind ?? 'unknown',
        'reason': AppLogger.redactSensitiveText(score?.reason ?? ''),
        'summary': AppLogger.redactSensitiveText(summary),
        'session': sessionId,
      });
    } catch (_) {}
    return score;
  }

  Future<bool> shouldProceed(
    ApprovalAction action,
    PendingApproval approval, {
    String sessionId = '',
    // R1-4：透传 entry id——二次审批经 shouldProceed 走 ask 队列时
    // 仍可按 id 精确摘除（调用方与直调 askApproval 同口径）。
    String? entryId,
  }) async {
    // 取消优先：用户点取消后 auto 也不再执行，避免取消后仍写文件。
    if (isSessionCancelled(sessionId)) return Future.value(false);
    // 全部允许总闸：旁路所有档位、复核策略与弹窗，一律直放（取消态已在
    // 上方优先拒绝）。对应设置面板「全部允许」，开启后各档位变灰禁用。
    if (bypassAllApproval) {
      try {
        // ignore: unawaited_futures
        Telemetry.record('approval', {
          'kind': approval.kind,
          'decision': 'bypass',
        });
      } catch (_) {}
      return Future.value(true);
    }
    // H4 审批自动复核策略（Codex approvals_reviewer）：策略文件存在时按
    // 文件执行——critical 拒绝、high 强制人工复核（走既有 ask 队列，
    // 超时=拒绝 fail-closed）、low/medium 走既有档位；无策略文件时引擎
    // 不干预，保持现有行为（含 registry 侧 securitySecondReview 高危复核）。
    // 策略文件损坏/非法 → deny-all（fail-closed），修复后热加载恢复。
    final verdict = await ApprovalReviewPolicy.evaluate(approval);
    if (verdict != null) {
      if (verdict.action == 'deny') {
        try {
          // ignore: unawaited_futures
          Telemetry.record('approval', {
            'kind': approval.kind,
            'decision': 'policy_deny',
            'domain': verdict.domain,
            'risk': verdict.risk.name,
          });
        } catch (_) {}
        try {
          AppLogger.instance.warn(
            'approval',
            '复核策略拒绝：kind=${approval.kind} domain=${verdict.domain} '
            'risk=${verdict.risk.name}',
          );
        } catch (_) {}
        return false;
      }
      if (verdict.action == 'review' && action != ApprovalAction.deny) {
        // 强制人工复核：无论既有档位是否 auto 都走 ask 队列；
        // 队列超时=拒绝（fail-closed，既有 ask 超时语义不变）。
        try {
          // ignore: unawaited_futures
          Telemetry.record('approval', {
            'kind': approval.kind,
            'decision': 'policy_review',
            'domain': verdict.domain,
            'risk': verdict.risk.name,
          });
        } catch (_) {}
        return askApproval(approval, sessionId: sessionId, entryId: entryId);
      }
      // pass：走既有档位求值（下方原 switch，行为不变）。
    }
    switch (action) {
      case ApprovalAction.auto:
        // D4：auto-approve 总开关关闭——所有 auto 档写/副作用操作
        // fail-closed 回到人工审批（ask 队列；超时=拒绝、背压/取消语义
        // 与下方 ApprovalAction.ask 完全一致）。总开关默认开，仅用户在
        // composer 旁显式关闭后生效（见 autoApproveMasterEnabled）。
        if (!autoApproveMasterEnabled) {
          return askApproval(approval, sessionId: sessionId, entryId: entryId);
        }
        // G-R2-1（用户裁定撤销）：自动审批上限次数限制按迭代规则明确
        // 不做——auto 直放行，无计数无强制提级。
        // B3：开关开启时 auto 直放前先过 LLM 风险评分——低风险维持直放；
        // 高风险或评分不可用（null）fail-closed 强制人工复核（ask 队列，
        // 超时=拒绝语义不变）。
        // 增量：静态模糊命令（规则兜底放行、非白名单只读、非明确高危）在
        // 单独开关 agentLlmScoringUncertain 开启时也走一次后台分类，避免
        // 词表未覆盖的写/外联动作被静默直放。
        final needScore = _llmRiskScoringEnabled() ||
            (approval.uncertain && _llmScoringUncertainEnabled());
        if (needScore) {
          final score = await _runLlmRiskScoring(approval, sessionId);
          if (score == null || score.level == LlmRiskLevel.high) {
            return askApproval(approval, sessionId: sessionId, entryId: entryId);
          }
        }
        return Future.value(true);
      case ApprovalAction.deny:
        return Future.value(false);
      case ApprovalAction.ask:
        return askApproval(approval, sessionId: sessionId, entryId: entryId);
    }
  }
}

class _QueuedApproval {
  _QueuedApproval(
    this.approval,
    this.completer, {
    this.sessionId = '',
    this.entryId = '',
  });

  final PendingApproval approval;
  final Completer<bool> completer;

  /// R7-01：发起审批的会话 id，begin/end 按会话分区，只动本会话项。
  final String sessionId;

  /// R1-4：entry id——超时按 id 精确摘除本条审批，不连坐同会话其它项。
  final String entryId;

  /// P2-#10：上屏起算超时——本条成为当前展示项（队首/分组卡成员）时
  /// 武装的倒计时 Timer；未上屏/已结算/离开展示集时为 null。
  /// 用 Timer 而非 future.timeout：倒计时起点必须是上屏时刻，入队时刻
  /// 不跑表（队列后排/分组卡成员未展示即遭 complete(false) 会与实际
  /// 决议错位）。
  Timer? timeoutTimer;

  /// P2-#10：本条自身超时旗标——遥测定性（timeout/timeout_continue）读它，
  /// 不读会话级 _timedOutSessions（A15-R2 同会话并发不互相污染）。
  bool timedOut = false;
}

/// R4中断决议：LangGraph多中断`Map<interruptId,resumeValue>`同口径——
/// 并行分支各带interruptId，恢复时按id配对，不再单值广播误恢复多分支。
/// 来源 https://docs.langchain.com/oss/python/langgraph/interrupts
/// （采纳：id→resume映射；不采纳：单resume广播）。
/// A10：ApprovalResume 全库零引用已删除——R4 多中断映射模型未接线，
/// 保留徒增死代码；审批恢复语义由 _QueuedApproval.entryId 精确摘除承担。

class _QueuedQuestion {
  _QueuedQuestion(this.question, this.completer, {this.sessionId = ''});

  final AgentQuestion question;
  final Completer<String?> completer;

  /// A5：上屏计时句柄——提问上屏（_pumpQuestionQueue 取为队首）才起算
  /// 超时（与审批 P2-#10 同口径），入队排队期间不跑倒计时。
  Timer? timeoutTimer;

  /// R7-01：同审批队列，按会话分区。
  final String sessionId;
}
