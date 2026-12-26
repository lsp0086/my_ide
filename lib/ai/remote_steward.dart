import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../diagnostics/app_logger.dart';
import 'approval_gate.dart';
import 'chat_store.dart';
import 'remote_channel.dart';

/// F1 管家任务服务（CodingTo steward Service 的 Dart 对标，
/// 来源 https://github.com/ShimmerTo/CodingTo ）：
/// 常驻 BotTask（会话绑定+状态机）+ 斜杠命令免 LLM +
/// 审批经 IM 回确认/拒绝 + 结果回传分片。
/// IM 只做指令/审批/回传面，不做手机投屏触控面。
/// 不直调Runner网络：任务下发经调用方注入的回调，
/// 本服务只做路由/任务/审批决议/回传拼装，可单测。
class RemoteSteward extends ChangeNotifier {
  RemoteSteward({
    required ChatStore chats,
    required ApprovalGate gate,
  })  : _chats = chats,
        _gate = gate;

  final ChatStore _chats;
  final ApprovalGate _gate;

  RemoteConnector? _connector;
  RemotePlatform _platform = RemotePlatform.feishu;
  // C12/C14：随 RemoteTask.channelId 删除，原 _channelId 字段已移除。
  bool _enabled = false;
  bool _connected = false;
  String _lastError = '';
  int _seq = 0;

  final Map<String, RemoteTask> _tasks = {};

  // C5：已外发提醒卡的审批 id 集合（对象身份哈希口径），有界防膨胀。
  final Set<int> _remindedApprovalIds = {};
  static const _remindedApprovalKeep = 64;
  // 规则1 #14：id → 挂起审批对象的**弱**关联（Expando 弱键）——旧实现
  // 用 Map<int, Object> 强持 PendingApproval（detail 可能含命令原文/
  // 密钥片段），驻留期内敏感 detail 随集合常驻内存。现集合只留 id/哈希，
  // 对象身份校验走弱关联：对象被 GC 后条目自然消失，不持任何 detail。
  final Expando<int> _remindedApprovalMarks = Expando<int>();

  // MCMD：提问/接管提醒卡去重（与审批同构：id 哈希 + 弱关联），有界防膨胀。
  final Set<int> _remindedQuestionIds = {};
  static const _remindedQuestionKeep = 64;
  final Expando<int> _remindedQuestionMarks = Expando<int>();

  // A18：_tasks 此前只增不减（stop 也不清），/running 与审批匹配遍历线性
  // 变慢。finished 任务仅保留最近 100 条，进行中任务全保留。
  static const _finishedTaskKeep = 100;

  void _boundTasks() {
    // Map 迭代序即插入序：倒序取最新的 N 条 finished，其余剔除。
    final finishedKeys = <String>[];
    for (final e in _tasks.entries) {
      if (e.value.finished) finishedKeys.add(e.key);
    }
    if (finishedKeys.length <= _finishedTaskKeep) return;
    final drop = finishedKeys
        .take(finishedKeys.length - _finishedTaskKeep)
        .toSet();
    _tasks.removeWhere((k, _) => drop.contains(k));
  }

  /// R4-2：发送者白名单（open_id 集合，ide_shell 连接飞书时从设置下发）。
  /// 空集=拒绝全部 IM 入站（fail-closed，无任何平台豁免）。
  Set<String> _allowedSenderIds = const {};

  set allowedSenderIds(Set<String> ids) {
    _allowedSenderIds = Set.unmodifiable(ids);
    notifyListeners();
  }

  Set<String> get allowedSenderIds => _allowedSenderIds;

  bool get enabled => _enabled;
  bool get connected => _connected;
  String get lastError => _lastError;
  RemotePlatform get platform => _platform;
  List<RemoteTask> get tasks => List.unmodifiable(_tasks.values);

  RemoteTask? taskBySession(String sessionId) {
    final direct = _tasks[sessionId];
    if (direct != null) return direct;
    // C6：任务键改为按 platform+threadId 派生的稳定键后，键≠运行会话 id，
    // 这里按 sessionId 兜底反查，/stop、外部调用方继续可用会话 id 定位。
    for (final t in _tasks.values) {
      if (t.sessionId == sessionId) return t;
    }
    return null;
  }

  /// 接入渠道（CodingTo channelManager.start 对标）：
  /// feishu 渠道实现同接口接入。
  Future<void> start({
    required RemoteConnector connector,
    required RemotePlatform platform,
  }) async {
    await stop();
    _connector = connector;
    _platform = platform;
    _enabled = true;
    try {
      await connector.connect(() {
        _connected = true;
        _lastError = '';
        notifyListeners();
      });
    } catch (e) {
      // C15：失败即回滚接入态——此前 _connector/_enabled 残留 true，
      // UI 面板显示"已启用"但连接从未建立（route 照常走死连接器），
      // 且下一次 start 经 stop() 关闭的是失败连接器引用（非期望语义）。
      // 置回未接入态再透出错误，调用方可提示重试。
      _connector = null;
      _platform = RemotePlatform.feishu;
      _enabled = false;
      _connected = false;
      _lastError = '$e';
      notifyListeners();
      rethrow;
    }
    // B4：卡片交互回调接线——连接器支持 CardActionConnector 时，按钮点击
    // 直接决议人审/回灌路由（与文本"确认/拒绝"链路并行，低摩擦交互面）。
    if (connector is CardActionConnector) {
      (connector as CardActionConnector).onCardAction((action) {
        unawaited(_handleCardAction(action));
      });
    }
    notifyListeners();
  }

  Future<void> stop() async {
    try {
      await _connector?.close();
    } catch (_) {}
    _connector = null;
    _connected = false;
    _enabled = false;
    // 规则1 #14：停渠道即清提醒驻留集（只存 id/哈希，会话结束不残留）。
    _remindedApprovalIds.clear();
    _remindedQuestionIds.clear();
    notifyListeners();
  }

  /// 入站路由（CodingTo handleInbound/processNaturalInbound 对标）：
  /// 审批中会话先判确认/拒绝决议 → 斜杠命令 → 普通任务文本。
  /// 返回要外发的文本（调用方经 connector.send 发出并分片）。
  Future<List<RemoteOutbound>> route(
    RemoteInbound msg, {
    required Future<String> Function(RemoteTask task, String text) dispatch,
  }) async {
    final text = msg.text.trim();
    if (text.isEmpty) return const [];
    // 0. R4-2 发送者白名单 fail-closed（larksuite/node-sdk channel
    // allowlist 口径对标）：群内任何成员都可见机器人，无身份校验时任何
    // 人回「确认」即可批准危险命令、发文本即可下发任务。非白名单一律
    // 拒绝并回包其 open_id（自助加入名单）。
    if (!_allowedSenderIds.contains(msg.senderId)) {
      return [
        RemoteOutbound(
          threadId: msg.threadId,
          text: '发送者 ${msg.senderId.isEmpty ? '<空>' : msg.senderId} '
              '不在允许名单，已忽略。请把该 open_id 填入远程面板'
              '「允许的发送者」后重试。',
        ),
      ];
    }
    // 1. 审批决议优先（CodingTo AnswerPermission confirm 对标）：
    // 有在途审批的会话，确认/拒绝文本直接决议，不进任务。
    final pendingSession = _pendingApprovalSession(msg);
    if (pendingSession != null) {
      final answer = RemoteCommands.confirmAnswer(text);
      if (answer != null) {
        _gate.resolveApproval(answer);
        final done = answer ? '已确认，继续执行。' : '已拒绝，操作已取消。';
        return [
          RemoteOutbound(threadId: msg.threadId, text: done),
        ];
      }
    }
    // 1.5 MCMD：接管命令提问决议——本 thread 会话有在途提问
    // （ask_question/request_manual_command）时，先匹配三态回报词
    // （已完成/执行失败/跳过），再退回 confirm/拒绝词表；命中即
    // resolveQuestion，Agent 拿到回报继续对话。非命中继续走下流程
    // （把文本当新任务/闲聊），不进 resolveQuestion。
    final questionSession = _pendingQuestionSession(msg);
    if (questionSession != null) {
      final report = RemoteCommands.manualCommandReport(text);
      if (report != null) {
        _gate.resolveQuestion(report);
        return [
          RemoteOutbound(threadId: msg.threadId, text: '已记录：$report'),
        ];
      }
    }
    // C5：审批卡片激活——本 thread 有在途审批而本条不是确认/拒绝时，
    // 主动补发一次确认卡片提醒（同一审批只提醒一次，防每次入站刷屏），
    // 避免审批在桌面端静默挂死、IM 侧无人知晓要回「确认/拒绝」。
    final reminder = <RemoteOutbound>[
      if (pendingSession != null)
        ?_approvalReminderOutbound(msg.threadId),
      // MCMD：提问/接管提醒卡——本 thread 有在途提问而本条不是三态
      // 回报词时补发一次接管卡（飞书带三态按钮），避免用户在自己
      // 终端执行时 IM 侧不知道要点哪。同一提问只提醒一次
      // （_remindedQuestionIds）。
      if (questionSession != null)
        ?_questionReminderOutbound(msg.threadId),
    ];
    // 2. 斜杠命令免 LLM（CodingTo commands.go 对标）。
    if (RemoteCommands.isCommand(text)) {
      final cmd = RemoteCommands.commandOf(text);
      final args = RemoteCommands.argsOf(text);
      // /send 要走异步 dispatch（真实 Agent 回合），先于同步命令表分流。
      if (cmd == '/send') {
        return _prependReminder(
            reminder, await _handleSend(msg, args, dispatch));
      }
      if (!RemoteCommands.isKnown(cmd)) {
        return _prependReminder(reminder, [
          RemoteOutbound(
            threadId: msg.threadId,
            text: '未知命令：$cmd\n${RemoteCommands.helpText()}',
          ),
        ]);
      }
      return _prependReminder(reminder, [
        RemoteOutbound(threadId: msg.threadId, text: _runCommand(cmd, args)),
      ]);
    }
    // 3. 普通任务：绑定/复用会话建 BotTask（CodingTo resident 长期会话对标，
    // 此处按 thread 建任务会话映射，重启后按 sessionId 恢复见 restore）。
    // C6：绑定失败（无可用的运行会话）不进 runner，回错误提示文本。
    final task = _bindTask(msg, text);
    if (task == null) {
      return _prependReminder(reminder, [
        RemoteOutbound(
          threadId: msg.threadId,
          text: '暂无可用的运行会话，无法下发任务。'
              '请先在桌面端新建/打开一个对话（/sessions 查看），再重发这条消息。',
        ),
      ]);
    }
    String result;
    try {
      result = await dispatch(task, text);
      // C15：/stop 已置 stopped 的任务不再回写 finished/结果——停机语义
      // 优先于在途回合的最终产出，防 run 完成覆盖「已由远控结束」。
      if (!task.stopped) {
        task.status = 'finished';
        task.result = result;
      }
    } catch (e) {
      if (!task.stopped) {
        task.status = 'failed';
        task.result = '$e';
      }
      result = task.result;
    }
    // A18：结算后同样收敛 finished 任务（否则最后一次结算无裁剪时机）。
    _boundTasks();
    notifyListeners();
    // C15：已停机任务不拼任务摘要，保留停机语义直接回执。
    if (task.stopped) {
      return _prependReminder(reminder, [
        RemoteOutbound(
            threadId: msg.threadId,
            text: task.result.isEmpty ? '已由远控结束。' : task.result),
      ]);
    }
    final summary = RemoteCommands.composeResult(
      sessionId: task.sessionId,
      brief: task.brief,
      finalText: result,
      failed: task.status == 'failed',
    );
    return _prependReminder(
      reminder,
      RemoteCommands.splitOutbound(summary)
          .map((p) => RemoteOutbound(threadId: msg.threadId, text: p))
          .toList(),
    );
  }

  // C5/MCMD：提醒卡置顶拼接（审批卡 + 接管卡，heads 为空直通原列表）。
  List<RemoteOutbound> _prependReminder(
    List<RemoteOutbound> heads,
    List<RemoteOutbound> rest,
  ) =>
      heads.isEmpty ? rest : [...heads, ...rest];

  // C5：构造审批提醒卡（同一审批 id 只发一次，见 _remindedApprovalIds）。
  RemoteOutbound? _approvalReminderOutbound(String threadId) {
    final approval = _gate.pendingApproval;
    if (approval == null) {
      // 规则1 #14：无在途审批即清场——提醒集合按"当前挂起项"限时存活，
      // 会话/审批结束（决议、超时、取消）后不残留任何 id。
      _remindedApprovalIds.clear();
      return null;
    }
    // R-REMIND-ID：稳定自增审批 id——identityHashCode 在挂起对象被 GC 后
    // 可被新审批复用，误判"已提醒过"不再发提醒卡。改为按 pendingApproval
    // 身份登记：从入队到决议同一对象 identityHashCode 稳定；对象身份区分
    // 走 _remindedApprovalMarks 弱关联（Expando），集合本体只存 id/哈希，
    // 不持含敏感 detail 的审批对象（规则1 #14）。
    final id = identityHashCode(approval);
    if (_remindedApprovalIds.contains(id) &&
        _remindedApprovalMarks[approval] == id) {
      return null;
    }
    _remindedApprovalIds.add(id);
    _remindedApprovalMarks[approval] = id;
    if (_remindedApprovalIds.length > _remindedApprovalKeep) {
      _remindedApprovalIds.remove(_remindedApprovalIds.first);
    }
    final detail = approval.detail.trim();
    return RemoteOutbound(
      threadId: threadId,
      confirm: true,
      title: '待审批：${approval.title}',
      text: clipRunes(detail.isEmpty ? approval.title : detail, 200),
      // C3：飞书渲染确认/拒绝可点按钮（_buttonValue 映射为
      // {'action':confirm/reject} → decision 分支 resolveApproval）；
      // 钉钉纯文本忽略 cardButtons，靠正文回复「确认/拒绝」词表兜底。
      cardButtons: const ['确认', '拒绝'],
    );
  }

  /// MCMD：构造接管/提问提醒卡（同一提问 id 只发一次，与审批提醒同构）。
  /// 带 [RemoteOutbound.cardButtons] 三态按钮：飞书渲染可点按钮（value
  /// {'report': 标签}），钉钉等纯文本连接器忽略字段、靠正文回复词表。
  /// 无在途提问即清场（同 _approvalReminderOutbound 口径）。
  RemoteOutbound? _questionReminderOutbound(String threadId) {
    final q = _gate.pendingQuestion;
    if (q == null) {
      _remindedQuestionIds.clear();
      return null;
    }
    final id = identityHashCode(q);
    if (_remindedQuestionIds.contains(id) &&
        _remindedQuestionMarks[q] == id) {
      return null;
    }
    _remindedQuestionIds.add(id);
    _remindedQuestionMarks[q] = id;
    if (_remindedQuestionIds.length > _remindedQuestionKeep) {
      _remindedQuestionIds.remove(_remindedQuestionIds.first);
    }
    if (q.isManualCommand) {
      final cmd = q.manualCommand ?? '';
      final body = <String>[
        if (q.reason != null && q.reason!.isNotEmpty) q.reason!,
        cmd,
        if (q.expected != null && q.expected!.isNotEmpty) '期望回报：${q.expected}',
        '',
        '请在你的终端手动执行，执行后回复「已完成」「执行失败」或「跳过」之一（或点下方按钮）。',
      ].join('\n');
      return RemoteOutbound(
        threadId: threadId,
        confirm: true,
        title: '待执行：$cmd',
        text: clipRunes(body, 500),
        cardButtons: const ['已完成', '执行失败', '跳过'],
      );
    }
    // 普通提问：无按钮，仅文本提醒（词表决议复用 manualCommandReport
    // 不适用，普通提问由 confirmAnswer 决议——此处只发提醒不路由）。
    final opts = q.options.isEmpty ? '' : '（候选：${q.options.join(' / ')}）';
    return RemoteOutbound(
      threadId: threadId,
      confirm: false,
      title: '提问：${q.question}',
      text: clipRunes('$opts\n请直接回复内容。', 500),
    );
  }

  /// 有在途审批且归属本 thread 的会话（CodingTo pending+Thread 对标，
  /// Gate 侧按 sessionId 隔离，此处按 thread→task→session 映射）。
  String? _pendingApprovalSession(RemoteInbound msg) {
    if (_gate.pendingApproval == null) return null;
    for (final t in _tasks.values) {
      // 同 thread 且队首审批归属该任务会话即决议（任务 finished 后审批
      // 仍可能在途：先回结果、后等人确认的顺序不能因 finished 误判进模型）。
      if (t.threadId == msg.threadId &&
          t.sessionId == _gate.pendingApprovalSessionId) {
        return t.sessionId;
      }
    }
    return null;
  }

  /// MCMD：本 thread 有在途提问（ask_question/request_manual_command）的
  /// 会话。与 [_pendingApprovalSession] 同构：thread→task→session 映射，
  /// Gate 侧 pendingQuestionSessionId 分账。提问优先级低于审批：两者不会
  /// 同时在途（队列串行），这里只做归属判定不排序。
  String? _pendingQuestionSession(RemoteInbound msg) {
    if (_gate.pendingQuestion == null) return null;
    for (final t in _tasks.values) {
      if (t.threadId == msg.threadId &&
          t.sessionId == _gate.pendingQuestionSessionId) {
        return t.sessionId;
      }
    }
    return null;
  }

  /// B4：默认 dispatch（卡片按钮回灌任务文本时用；接入方下发，与 UI 侧
  /// route(dispatch:) 同实现）。仅决议路径不依赖它（gate 与 Runner 共享，
  /// resolveApproval 即放行在途回合）。
  Future<String> Function(RemoteTask task, String text)? defaultDispatch;

  /// B4：卡片交互回调路由（飞书 card.action.trigger / 钉钉 CardCallback）：
  /// ① 操作者白名单 fail-closed（与入站文本同口径）；
  /// ② 同 thread 有在途审批且负载是 confirm/reject → resolveApproval +
  ///    3 秒内 toast 回执（"已确认/已拒绝"）；
  /// ③ 其余按钮负载按文本回灌 route()（斜杠命令/任务文本），自经
  ///    _connector.send 回包。
  Future<void> _handleCardAction(RemoteCardAction action) async {
    try {
      if (!_allowedSenderIds.contains(action.operatorId)) {
        AppLogger.instance.warn(
          'remote', '卡片回调操作者不在白名单：${action.operatorId}');
        return;
      }
      final decision = action.decision;
      if (decision != null &&
          _pendingApprovalForThread(action.threadId) != null) {
        _gate.resolveApproval(decision);
        final done = decision ? '已确认，继续执行。' : '已拒绝，操作已取消。';
        final connector = _connector;
        if (connector is CardActionConnector) {
          await (connector as CardActionConnector).respondCardAction(
            action,
            toastType: decision ? 'success' : 'error',
            content: done,
          );
        } else if (connector != null) {
          await connector.send(
            RemoteOutbound(threadId: action.threadId, text: done),
          );
        }
        return;
      }
      // MCMD：接管三态按钮（{'report': '已完成'|'执行失败'|'跳过'}）——
      // 本 thread 有在途提问即 resolveQuestion，Agent 拿到回报继续对话。
      // 与审批分支互斥（队列串行，两者不会同时在途）。
      final report = '${action.value['report'] ?? ''}'.trim();
      if (report.isNotEmpty &&
          _pendingQuestionForThread(action.threadId) != null) {
        _gate.resolveQuestion(report);
        final connector = _connector;
        final done = '已记录：$report';
        if (connector is CardActionConnector) {
          await (connector as CardActionConnector).respondCardAction(
            action,
            toastType: report == '已完成' ? 'success' : 'warning',
            content: done,
          );
        } else if (connector != null) {
          await connector.send(
            RemoteOutbound(threadId: action.threadId, text: done),
          );
        }
        return;
      }
      // 过期/重复决议点击：能走到这里，说明审批 decision 或接管 report 的
      // 在途决议成功分支（上方）未 return——对应对象已被决议/清空（双击、
      // 重投帧、去重窗口外，或钉钉空 msgId 无去重键）。明确告知已处理，
      // 勿落到“按钮无有效负载”误导为按钮损坏；pending 为 null 已挡二次决议。
      if (action.decision != null || report.isNotEmpty) {
        final connector = _connector;
        const done = '该审批/接管操作已处理或已过期，无需重复点击。';
        if (connector is CardActionConnector) {
          await (connector as CardActionConnector).respondCardAction(
            action,
            toastType: 'warning',
            content: done,
          );
        } else if (connector != null) {
          await connector.send(
            RemoteOutbound(threadId: action.threadId, text: done),
          );
        }
        return;
      }
      // 非决议按钮：按负载文本回灌路由。
      final text = '${action.value['text'] ?? ''}'.trim();
      // D6-L23：无可用路由时给点击者反馈——此前静默 return，用户点了
      // 按钮（空负载/管家未接 dispatch）得不到任何响应。回发一条提示
      // 文本（send 链路对两平台都可用，避免 toast 类型约束）。
      if (text.isEmpty || defaultDispatch == null) {
        AppLogger.instance.info(
          'remote',
          '非决议按钮无可用路由，回发提示：thread=${action.threadId}',
        );
        await _connector?.send(
          RemoteOutbound(
            threadId: action.threadId,
            text: text.isEmpty ? '按钮无有效负载，已忽略。' : '管家暂不可用，请稍后再试。',
          ),
        );
        return;
      }
      final outs = await route(
        RemoteInbound(
          channelId: 0,
          platform: action.platform,
          senderId: action.operatorId,
          threadId: action.threadId,
          text: text,
        ),
        dispatch: defaultDispatch!,
      );
      for (final out in outs) {
        await _connector?.send(out);
      }
    } catch (e) {
      AppLogger.instance.warn('remote', '卡片回调处理失败：$e');
    }
  }

  String? _pendingApprovalForThread(String threadId) {
    if (_gate.pendingApproval == null) return null;
    for (final t in _tasks.values) {
      if (t.threadId == threadId &&
          t.sessionId == _gate.pendingApprovalSessionId) {
        return t.sessionId;
      }
    }
    return null;
  }

  /// MCMD：本 thread 有在途提问的会话（卡片回调版，与
  /// [_pendingQuestionSession] 同口径，供三态按钮决议判定归属）。
  String? _pendingQuestionForThread(String threadId) {
    if (_gate.pendingQuestion == null) return null;
    for (final t in _tasks.values) {
      if (t.threadId == threadId &&
          t.sessionId == _gate.pendingQuestionSessionId) {
        return t.sessionId;
      }
    }
    return null;
  }

  /// /send <会话id> <消息>：向已有会话续发新消息（CodingTo resident 续聊
  /// 对标）。会话必须已存在（/sessions 查看 id）；dispatch 跑真实 Agent
  /// 回合并回传最终文本，忙时由 Runner 侧排队。
  Future<List<RemoteOutbound>> _handleSend(
    RemoteInbound msg,
    List<String> args,
    Future<String> Function(RemoteTask task, String text) dispatch,
  ) async {
    if (args.length < 2) {
      return [
        RemoteOutbound(
            threadId: msg.threadId, text: '用法：/send <会话id> <消息内容>'),
      ];
    }
    final sessionId = args.first;
    final body = args.skip(1).join(' ').trim();
    if (_chats.sessionById(sessionId) == null) {
      return [
        RemoteOutbound(
          threadId: msg.threadId,
          text: '未找到会话 #$sessionId（先发 /sessions 查看）。'),
      ];
    }
    // C1：跨会话 /send 不得覆盖本线程在途任务的稳定键。本 thread 仍有
    // 未结束任务（在飞回合），或 gate 侧审批/三态提问仍挂在本线程会话时，
    // /send 到另一个会话 B 会让 _newSendTask→_registerTask 用线程稳定键
    // 把 _tasks[K] 从在途任务 A 覆盖成 B，A 脱链：审批/提问归因遍历落空，
    // 接管按钮误报“已处理或已过期”、文本“确认”被误 dispatch 到 B（审批
    // fail-closed 不越权，但 IM 决议失效、/running 与 /stop 丢 A）。此时
    // 拒绝跨会话抢占并引导收尾；同会话 /send（busySid==目标）与空闲线程
    // （无在途任务且无 pending）不拦。
    RemoteTask? inflight;
    for (final t in _tasks.values) {
      if (t.threadId == msg.threadId && !t.finished && !t.stopped) {
        inflight = t;
        break;
      }
    }
    // 审批/提问在途以 gate 归属为准：任务可能已回结果但审批仍挂起
    // （见 _pendingApprovalSession 内“finished 后审批仍在途”注释），
    // 不能只看 !finished。
    final gateBusySid =
        _pendingApprovalSession(msg) ?? _pendingQuestionSession(msg);
    final busySid = inflight?.sessionId ?? gateBusySid;
    if (busySid != null && busySid != sessionId) {
      return [
        RemoteOutbound(
          threadId: msg.threadId,
          text: '本线程有在途任务（会话 #$busySid），可能正在等待审批或执行回报。'
              '请先在原会话处理审批/三态回报，或 /stop $busySid 结束后，'
              '再 /send 到 #$sessionId；跨会话 /send 不会抢占当前线程绑定。',
        ),
      ];
    }
    // C7：复用该会话已有任务；无则新建绑定本 thread 的任务（brief=本次摘要）。
    // 反查必须走 taskBySession——主链 _bindTask 把任务登记在
    // platform+threadId 派生稳定键下（键≠运行会话 id），此处按
    // _tasks[sessionId] 直查恒落空并新建第二个任务：/running 重复
    // 列出、结果回写与 _boundTasks 裁剪分叉。taskBySession 先直查再
    // 按 sessionId 扫描兜底，与主链同口径。
    final task = taskBySession(sessionId) ?? _newSendTask(msg, sessionId, body);
    String result;
    try {
      result = await dispatch(task, body);
      // C15：与 route 主路径同口径——已停机任务不回写状态/结果。
      if (!task.stopped) {
        task.status = 'finished';
        task.result = result;
      }
    } catch (e) {
      if (!task.stopped) {
        task.status = 'failed';
        task.result = '$e';
      }
      result = task.result;
    }
    // A18：结算后同样收敛 finished 任务（同 route 主路径口径）。
    _boundTasks();
    notifyListeners();
    // C15：已停机任务不拼任务摘要，保留停机语义直接回执。
    if (task.stopped) {
      return [
        RemoteOutbound(
            threadId: msg.threadId,
            text: task.result.isEmpty ? '已由远控结束。' : task.result),
      ];
    }
    final summary = RemoteCommands.composeResult(
      sessionId: task.sessionId,
      brief: task.brief,
      finalText: result,
      failed: task.status == 'failed',
    );
    return RemoteCommands.splitOutbound(summary)
        .map((p) => RemoteOutbound(threadId: msg.threadId, text: p))
        .toList();
  }

  RemoteTask _newSendTask(RemoteInbound msg, String sessionId, String body) {
    // C7：新建任务改走 _registerTask 同键登记——此前在此直接
    // _tasks[sessionId] 落位（会话 id 键），与主链 _bindTask 的
    // platform+threadId 派生稳定键不同键位：同一会话普通消息与
    // /send 各建一个任务、/running 重复列出。复用主链登记口径
    // （稳定键派生失败回落 task.id）。
    final stableKey = _stableSessionKey(msg);
    return _registerTask(msg, body, stableKey, sessionId);
  }

  String _runCommand(String cmd, List<String> args) {
    switch (cmd) {
      case '/help':
        return RemoteCommands.helpText();
      case '/sessions':
        final list = _chats.sessions;
        if (list.isEmpty) return '暂无对话。';
        final buf = StringBuffer('全部对话：\n');
        for (final s in list.take(30)) {
          buf.writeln('#${s.id} ${s.title}');
        }
        if (list.length > 30) buf.writeln('…共 ${list.length} 个');
        return buf.toString().trimRight();
      case '/running':
        // C6：任务键改为派生稳定会话键后不再与 ChatStore 会话一一对应，
        // 改扫 _tasks 未结束任务，远控任务不再从 /running 漏掉。
        final running = _tasks.values.where((t) => !t.finished).toList();
        if (running.isEmpty) return '当前没有进行中的对话。';
        final buf = StringBuffer('进行中的对话：\n');
        for (final t in running) {
          final title = _chats.sessionById(t.sessionId)?.title ?? t.brief;
          buf.writeln('#${t.sessionId} $title');
        }
        return buf.toString().trimRight();
      case '/stop':
        if (args.isEmpty) return '用法：/stop <会话id>';
        final t = taskBySession(args.first);
        if (t == null) return '未找到会话 ${args.first}';
        t.status = 'failed';
        t.result = '已由远控结束。';
        // C15：置停机标记——在途回合完成时结算处凭此跳过回写。
        t.stopped = true;
        _gate.requestCancel(sessionId: t.sessionId);
        return '已结束对话 #${t.sessionId}。';
      case '/task':
        if (args.isEmpty) return '用法：/task <会话id>';
        final t = taskBySession(args.first);
        if (t == null) return '未找到会话 ${args.first}';
        return '#${t.sessionId} ${t.brief}\n状态：${t.status}';
      default:
        return RemoteCommands.helpText();
    }
  }

  // C6：按 platform+threadId 派生稳定会话键——同 thread 恒定、跨 thread
  // 互异，键形如 remote-<platform>-<hash>。
  // D6-L23：哈希改走 crypto 库——此前自实现 FNV-1a（按 UTF-16 码元
  // 掩码手算）无回归保护，与库实现偏差不可察；md5 前 13 位十六进制
  // 足够区分 thread 且跨运行稳定（String.hashCode 不承诺稳定）。
  String _stableSessionKey(RemoteInbound msg) {
    final threadId = msg.threadId.trim();
    if (threadId.isEmpty) return '';
    final h = md5
        .convert(utf8.encode('${msg.platform.name}:$threadId'))
        .toString();
    return 'remote-${msg.platform.name}-${h.substring(0, 13)}';
  }

  RemoteTask? _bindTask(RemoteInbound msg, String text) {
    // 同 thread 复用未完成任务（CodingTo resident 常驻会话对标的轻量版）。
    // C15：/stop 置 stopped 的任务不再复用，下条消息开新任务。
    for (final t in _tasks.values) {
      if (t.threadId == msg.threadId && !t.finished && !t.stopped) return t;
    }
    // C6：优先按 platform+threadId 派生稳定会话键查 _tasks 复用——
    // 同 thread 恒定复用同一任务与运行会话；两个 thread 先后建任务
    // 各键各任务，互不覆盖（旧实现都落到 _chats.active 一个登记位，
    // 后到 thread 直接覆盖先到 thread 的任务登记）。
    final stableKey = _stableSessionKey(msg);
    if (stableKey.isNotEmpty) {
      final stable = _tasks[stableKey];
      if (stable != null && !stable.stopped) {
        if (!stable.finished) return stable;
        // 键上任务已结束：续聊同一运行会话（runner 只认 ChatStore 真实
        // 会话），新任务对象登记回同键，thread→会话绑定不漂移。
        return _registerTask(msg, text, stableKey, stable.sessionId);
      }
    }
    // C6：_chats.active 仅作 fallback，且不覆盖既有任务——活跃会话已登记
    // 其他任务时改挂稳定键（派生失败才落保底 task.id），不再抢占其登记位。
    final activeId = _chats.active?.id ?? '';
    // C6：空 sessionId（无活跃会话且派生不出键）不再进 runner 空转
    // （runner 对未知/空会话静默 return），由 route 回错误提示文本。
    if (activeId.isEmpty) return null;
    String mapKey = stableKey;
    if (mapKey.isEmpty) {
      mapKey = _tasks.containsKey(activeId) ? '' : activeId;
    }
    return _registerTask(msg, text, mapKey, activeId);
  }

  RemoteTask _registerTask(
    RemoteInbound msg,
    String text,
    String mapKey,
    String sessionId,
  ) {
    // C10：brief 截断改按 rune，中文/emoji 不再切出乱码。
    final brief = text.runes.length > 100 ? '${clipRunes(text, 100)}…' : text;
    final task = RemoteTask(
      id: 'remote-${++_seq}-${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}',
      // D6-L14：RemoteTask.platform/senderId 字段已删（零读取），构造
      // 赋值同步移除。
      threadId: msg.threadId,
      sessionId: sessionId,
      brief: brief,
    );
    _tasks[mapKey.isEmpty ? task.id : mapKey] = task;
    _boundTasks();
    notifyListeners();
    return task;
  }
}

/// 常驻管家共享：main 持有单例，经 InheritedNotifier 透传给远程面板。
class RemoteStewardScope extends InheritedNotifier<RemoteSteward> {
  const RemoteStewardScope({
    super.key,
    required RemoteSteward steward,
    required ApprovalGate gate,
    required super.child,
  })  : _gate = gate,
        super(notifier: steward);

  final ApprovalGate _gate;

  static RemoteSteward of(BuildContext context) {
    final scope =
        context.dependOnInheritedWidgetOfExactType<RemoteStewardScope>();
    assert(scope != null, 'RemoteStewardScope not found');
    return scope!.notifier!;
  }

  static ApprovalGate gateOf(BuildContext context) {
    final scope =
        context.dependOnInheritedWidgetOfExactType<RemoteStewardScope>();
    assert(scope != null, 'RemoteStewardScope not found');
    return (scope as RemoteStewardScope)._gate;
  }
}
