// R20-B4：ACP 生产接线——此前 acp/ 模块（server + jsonrpc，约 750 行）
// 仅测试引用、无任何生产调用方，README 宣传的"可被 Zed/JetBrains 等客户端
// 驱动"实际不可达。本文件补齐两段：
// 1. [AcpRunnerBridge]：把 ACP 会话语义映射到真实运行栈（ChatStore +
//    CheckpointStore + ApprovalGate + AgentRunner），流式更新经 runner
//    观察者回调转 AcpAgentUpdate；审批经 gate 监听转发 client 决议
//    （server.requestFromClient，双向帧口径与单测一致）。
// 2. [runAcpStdioServer]：stdio JSON-RPC 主循环（`--acp` 启动参数触发，
//    见 main.dart）——行进帧出，通知/请求实时写 stdout。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../agent_runner.dart';
import '../approval_gate.dart';
import '../chat_store.dart';
import '../provider_config.dart';
import '../../settings/settings_store.dart';
import '../../version/checkpoint_store.dart';

import 'acp_agent_server.dart';

/// 一个 ACP 会话背后的完整运行栈。
class _AcpSession {
  _AcpSession({
    required this.cwd,
    required this.chats,
    required this.checkpoints,
    required this.gate,
    required this.runner,
  });

  final String cwd;
  final ChatStore chats;
  final CheckpointStore checkpoints;
  final ApprovalGate gate;
  final AgentRunner runner;

  /// 当前 prompt 的更新出口（submitPrompt 期间有效；串行闸由 server 侧
  /// promptInProgress 承担，此处无需并发保护）。
  void Function(String sessionId, AcpAgentUpdate update)? onUpdate;
}

/// ACP → IDE 运行栈桥（生产实现）。
class AcpRunnerBridge extends AcpAgentBridge {
  AcpRunnerBridge();

  /// 宿主装配后回填：审批双向帧走 server.requestFromClient。
  AcpAgentServer? server;

  final Map<String, _AcpSession> _sessions = {};
  final Set<String> _approvalAwaiting = {};

  @override
  Future<String> newSession({required String cwd}) async {
    final chats = ChatStore();
    await chats.loadForProject(cwd);
    await chats.newChat();
    // 与 store.active（newChat 后已激活）对齐登记。
    final id = chats.active?.id;
    if (id == null || id.isEmpty) {
      chats.dispose();
      throw StateError('ACP 会话创建失败：newChat 未产出活动会话');
    }
    await _registerStack(chats, cwd, id);
    return id;
  }

  @override
  Future<void> resumeSession({
    required String sessionId,
    required String cwd,
  }) async {
    // R20-F1：已在册直接复用；否则从磁盘持久会话加载（loadForProject 后
    // 按 id 定位），恢复后 prompt 落同一会话（历史上下文随 store 进 runner）。
    if (_sessions.containsKey(sessionId)) return;
    final chats = ChatStore();
    await chats.loadForProject(cwd);
    if (chats.sessionById(sessionId) == null) {
      chats.dispose();
      throw StateError('会话不存在：$sessionId');
    }
    chats.select(sessionId);
    await _registerStack(chats, cwd, sessionId);
  }

  /// 构建运行栈并登记（newSession/resumeSession 共用）。
  Future<void> _registerStack(ChatStore chats, String cwd, String id) async {
    final gate = ApprovalGate()..setWorkspace(cwd);
    final checkpoints = CheckpointStore();
    final session = _AcpSession(
      cwd: cwd,
      chats: chats,
      checkpoints: checkpoints,
      gate: gate,
      runner: AgentRunner(
        chats: chats,
        checkpoints: checkpoints,
        approvals: gate,
        onStreamDelta: (sid, text) => _emit(sid, AcpMessageChunk(text)),
        onToolStep: (sid, {required tool, required args, required status, required ms}) =>
            _emit(
          sid,
          AcpToolCallUpdate(tool: tool, status: status, detail: args),
        ),
        onTurnStatus: (sid, status, {reason}) {
          if (status == 'finished') {
            _emit(sid, const AcpTurnFinished(ok: true));
          } else if (status == 'failed') {
            _emit(sid, AcpTurnFinished(ok: false, reason: reason ?? '回合失败'));
          }
        },
      ),
    );
    gate.addListener(() => _onGateChanged(session, id));
    _sessions[id] = session;
  }

  void _emit(String sessionId, AcpAgentUpdate update) {
    _sessions[sessionId]?.onUpdate?.call(sessionId, update);
  }

  /// 审批转发：gate 出现本会话在途审批 → request_permission → client 决议
  /// 回填 gate（按 interruptId 精确决议，防迟到/错位）。
  Future<void> _onGateChanged(_AcpSession session, String sessionId) async {
    final gate = session.gate;
    final approval = gate.pendingApproval;
    if (approval == null || gate.pendingApprovalSessionId != sessionId) return;
    // 同一会话同一审批只发一次（gate 通知可能因队列/复检多次触发）。
    final key = approval.interruptId ?? 'plain';
    if (!_approvalAwaiting.add('$sessionId|$key')) return;
    try {
      final out = await server?.requestFromClient('session/request_permission', {
        'sessionId': sessionId,
        'tool': {
          'name': approval.kind,
          'title': approval.title,
        },
        'kind': approval.kind,
        'target': approval.filePath ?? approval.detail,
        'detail': approval.detail,
      });
      final allowed = out?['allowed'] == true;
      gate.resolveApprovalWithId(allowed, approval.interruptId);
    } catch (_) {
      // 出口异常按拒绝结算（fail-closed，与审批默认拒绝同口径）。
      gate.resolveApprovalWithId(false, approval.interruptId);
    } finally {
      _approvalAwaiting.remove('$sessionId|$key');
      // A4：决议回填后再泵一次队——gate 通知是同步 listener，首个审批决议
      // 触发 listener 同步再入时，`$sessionId|plain` 键尚未在 finally 摘除，
      // 连续第二个审批的 add 失败即被丢弃，之后无新事件不再转发、卡到 5
      // 分钟超时拒绝。finally 摘键后主动复检转发后续在途审批。
      unawaited(_onGateChanged(session, sessionId));
    }
  }

  @override
  Future<void> submitPrompt({
    required String sessionId,
    required List<AcpContentBlock> prompt,
    required void Function(String sessionId, AcpAgentUpdate update) onUpdate,
  }) async {
    final session = _sessions[sessionId];
    if (session == null) {
      onUpdate(sessionId, const AcpTurnFinished(ok: false, reason: '会话不存在'));
      return;
    }
    // 文本块拼接为用户输入（图片块按占位提示——ACP 客户端图片暂不透传）。
    final text = prompt
        .map((b) => b.text ?? '')
        .where((e) => e.isNotEmpty)
        .join('\n');
    session.onUpdate = onUpdate;
    try {
      final (provider, model) = _resolveModelOrThrow();
      await session.runner.run(
        sessionId: sessionId,
        userText: text,
        provider: provider,
        model: model,
        rootPath: session.cwd,
      );
    } catch (e) {
      onUpdate(sessionId, AcpTurnFinished(ok: false, reason: '$e'));
    } finally {
      session.onUpdate = null;
    }
  }

  /// 会话供应商/模型解析（与主 UI _resolveProvider 同口径：显式启用项）。
  (AiProviderConfig, AiModelOption) _resolveModelOrThrow() {
    final settings = SettingsStore.instance;
    final providers = settings.providersRaw
        .map((e) => AiProviderConfig.fromJson(e))
        .toList();
    final pid = settings.activeProviderId;
    final mid = settings.activeModelId;
    for (final p in providers) {
      if (p.id != pid) continue;
      for (final m in p.models) {
        if (m.id == mid && m.enabled) return (p, m);
      }
    }
    throw StateError('未配置可用模型：请在 IDE 设置中先启用供应商与模型');
  }

  @override
  Future<void> cancelPrompt(String sessionId) async {
    final session = _sessions[sessionId];
    if (session == null) return;
    session.runner.requestCancel(sessionId: sessionId);
    session.gate.requestCancel(sessionId: sessionId);
  }

  @override
  Future<AcpPermissionOutcome> requestPermission(
    AcpPermissionRequest request,
  ) async {
    // 桥侧权限询问统一走 server 双向帧（与 _onGateChanged 同链路）；
    // 无出口时按拒绝结算（fail-closed）。
    final out = await server?.requestFromClient('session/request_permission', {
      'sessionId': request.sessionId,
      'tool': {'name': request.toolName, 'title': request.toolName},
      'kind': request.kind,
      'target': request.target,
      'detail': request.detail,
    });
    if (out?['allowed'] == true) return const AcpPermissionOutcome.allow();
    return const AcpPermissionOutcome.deny();
  }

  @override
  Future<void> disposeSession(String sessionId) async {
    final session = _sessions.remove(sessionId);
    if (session == null) return;
    session.onUpdate = null;
    // A1：ChangeNotifier.dispose() 只清监听器，从不回收 AgentRunner 的
    // http.Client、caffeinate 子进程、cron 定时器、ToolRegistry 的进程
    // 管理器与浏览器句柄——此前每销毁一个 ACP 会话即泄漏一整组资源，
    // 且在途 prompt 不取消即销毁运行栈（use-after-dispose 面）。改为先
    // 取消+停机（shutdown 内含排空等待与资源回收），再做 ChangeNotifier
    // 收尾。停机异常不得阻断后续清理步骤。
    try {
      session.runner.requestCancel();
    } catch (_) {}
    try {
      await session.runner.shutdown();
    } catch (_) {}
    try {
      session.runner.dispose();
    } catch (_) {}
    try {
      session.gate.dispose();
    } catch (_) {}
    try {
      session.chats.dispose();
    } catch (_) {}
  }
}

/// `--acp` stdio 主循环：行进（每行一个 JSON-RPC 帧）帧出。
/// 通知（session/update 等）与 agent→client 请求实时写 stdout；
/// stdin 关闭即退出。返回正常结束（供测试注入 stdin/stdout）。
Future<void> runAcpStdioServer({
  AcpAgentBridge? bridgeOverride,
  Stream<String>? stdinLines,
  void Function(String line)? writeLine,
}) async {
  final bridge = bridgeOverride ?? AcpRunnerBridge();
  final out = writeLine ?? ((line) => stdout.writeln(line));
  final server = AcpAgentServer(
    bridge,
    notifier: (n) => out(jsonEncode(n.toJson())),
    requester: (r) => out(jsonEncode(r.toJson())),
  );
  if (bridge is AcpRunnerBridge) bridge.server = server;
  final lines = stdinLines ?? stdin.transform(utf8.decoder).transform(const LineSplitter());
  await for (final line in lines) {
    // A1：session/prompt 完整轮（runner.run() 分钟级）不再阻塞主循环——
    // 此前逐行 await handleLine 使 stdin 后续帧（尤其 session/cancel）不被
    // 消费，用户取消无效、多会话 prompt 互相阻塞。prompt 帧改后台分派：
    // 响应帧仍按 id 回填（JSON-RPC 响应靠 id 匹配，允许乱序），同会话并发
    // prompt 由 server 内部 _promptInFlight 串行闸照拒。控制帧
    // （cancel/dispose/load）仍同步处理。
    Object? promptRequestId;
    try {
      final decoded = jsonDecode(line);
      if (decoded is Map &&
          decoded['method'] == 'session/prompt' &&
          decoded['id'] != null) {
        promptRequestId = decoded['id'];
      }
    } catch (_) {
      // 非 JSON 帧/解析失败：落回 handleLine 统一报错口径。
    }
    if (promptRequestId != null) {
      unawaited(() async {
        try {
          final resp = await server.handleLine(line);
          if (resp != null) out(jsonEncode(resp));
        } catch (_) {
          out(jsonEncode({
            'jsonrpc': '2.0',
            'id': promptRequestId,
            'error': {'code': -32603, 'message': 'internal error'},
          }));
        }
      }());
      continue;
    }
    try {
      final resp = await server.handleLine(line);
      if (resp != null) out(jsonEncode(resp));
    } catch (_) {
      // 单帧解析异常不终止循环：回 internal error 帧保持协议活性。
      out(jsonEncode({
        'jsonrpc': '2.0',
        'id': null,
        'error': {'code': -32603, 'message': 'internal error'},
      }));
    }
  }
}
