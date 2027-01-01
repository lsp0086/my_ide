part of 'ide_shell.dart';

/// 对话回合文件清单/差异弹窗

/// 对话回合里的一行「改动文件」（气泡折叠列表与总览弹窗共用同一套渲染）。
///
/// 两个此前的死链点：
/// 1. 版本节点 id 为 null 时整行不挂回调——点了既看不到差异也保留/回退不了。
///    id 为 null 的根因是采集侧某节点失败（历史链缺文本），现采集已 fail-soft；
///    但旧数据仍会缺 id，所以这里先按「同对话 + 同路径」回溯最近可查看节点，
///    回溯不到才退化为打开当前文件并提示（行保持可点，不做死链）。
/// 2. 弹窗内点击会叠三层 Dialog（总览 → 差异 → 回退确认），故
///    popDialogBeforeAction=true 时先关总览再开差异。
class _ChatFileChangeRow extends StatelessWidget {
  const _ChatFileChangeRow({
    required this.path,
    this.versionId,
    this.sessionId,
    this.messageId,
    this.canRevertHunk = false,
    this.isLastFileInTurn = false,
    this.kept = false,
    this.onKeepFile,
    this.onRevertFile,
    this.dense = false,
    this.popDialogBeforeAction = false,
  });

  final String path;
  final String? versionId;
  final String? sessionId;
  final String? messageId;
  final bool canRevertHunk;
  final bool isLastFileInTurn;
  final bool kept;
  final ValueChanged<String>? onKeepFile;
  final ValueChanged<String>? onRevertFile;

  /// 弹窗内为紧凑档（8/6、圆角 8），气泡内为 12/10、圆角 10。
  final bool dense;
  final bool popDialogBeforeAction;

  Future<void> _openDiff(BuildContext context) async {
    // 先取齐所有依赖：弹窗被 pop 后行自身 context 会失活。
    final store = CheckpointScope.of(context);
    final navigator = Navigator.of(context);
    // Navigator 自己的 context 在弹窗关闭后仍挂载，用它承接后续 Dialog。
    final hostContext = navigator.context;
    var vid = versionId;
    if (sessionId != null) {
      // 关键：气泡每行拿的是「本轮末节点」id，但该文件可能是在更早的单步
      // 节点（ai-edit-step）里改的——那个节点里根本没有这个 path，问它要
      // 差异只能得到空 diff（正是"点了看不到差异"）。因此按文件核对：当前
      // 节点不含该 path 时，回溯到真正包含它的最近节点。
      var covers = false;
      if (vid != null) {
        try {
          covers = (await store.changesOf(vid)).any((c) => c.path == path);
        } catch (_) {
          covers = false;
        }
      }
      if (!covers) {
        try {
          vid = await store.latestVersionForPath(sessionId!, path) ?? vid;
        } catch (_) {}
      }
    }
    if (popDialogBeforeAction && navigator.canPop()) {
      navigator.pop();
    }
    if (!context.mounted) return;
    if (vid == null) {
      // 版本链真的没有该文件：退化为打开当前文件看现状，并说明差异不可用。
      _openCurrentFile(hostContext);
      ScaffoldMessenger.of(
        hostContext,
      ).showSnackBar(const SnackBar(content: Text('该文件没有可用的版本记录，已打开当前文件')));
      return;
    }
    await _openFileDiff(
      hostContext,
      vid,
      path,
      sessionId: sessionId,
      messageId: messageId,
      canRevertHunk: canRevertHunk,
      isLastFileInTurn: isLastFileInTurn,
      store: store,
    );
  }

  void _openCurrentFile(BuildContext context) {
    try {
      final ws = WorkspaceScope.of(context);
      final root = ws.rootPath;
      if (root == null || root.isEmpty) return;
      final abs = path.startsWith('/') || path.contains(':\\')
          ? path
          : p.join(root, path);
      ws.openFileAt(abs);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final pad = dense
        ? const EdgeInsets.symmetric(horizontal: 8, vertical: 6)
        : const EdgeInsets.symmetric(horizontal: 12, vertical: 10);
    final radius = dense ? 8.0 : 10.0;
    final buttonStyle = TextButton.styleFrom(
      minimumSize: Size.zero,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    // 无 versionId 也可点：先回溯再退化，回调里做解析。
    Future<void> onTap() => _openDiff(context);
    return Container(
      padding: pad,
      decoration: BoxDecoration(
        color: colors.panelHover.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: colors.border),
      ),
      child: Row(
        children: [
          Icon(Icons.difference_rounded, size: 13, color: colors.accent),
          const SizedBox(width: 6),
          Expanded(
            child: InkWell(
              onTap: onTap,
              child: Text(
                path,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: colors.textSecondary,
                  fontSize: 11.5,
                  fontFamily: 'Menlo',
                ),
              ),
            ),
          ),
          TextButton(
            style: buttonStyle,
            onPressed: onTap,
            child: Text(
              '差异',
              style: TextStyle(
                color: colors.accent,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          // H11 Working Set Keep/Undo（与气泡行同口径）：
          // 已保留显标记；未保留提供 保留/回退此文件。
          if (kept)
            Text(
              '已保留',
              style: TextStyle(
                color: colors.statusOk,
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
              ),
            )
          else ...[
            if (onKeepFile != null)
              TextButton(
                style: buttonStyle,
                onPressed: () {
                  if (popDialogBeforeAction && Navigator.of(context).canPop()) {
                    Navigator.of(context).pop();
                  }
                  onKeepFile!(path);
                },
                child: Text(
                  '保留',
                  style: TextStyle(
                    color: colors.statusOk,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            if (onRevertFile != null)
              TextButton(
                style: buttonStyle,
                onPressed: () {
                  if (popDialogBeforeAction && Navigator.of(context).canPop()) {
                    Navigator.of(context).pop();
                  }
                  onRevertFile!(path);
                },
                child: Text(
                  '回退此文件',
                  style: TextStyle(
                    color: colors.textMuted,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _ChatTurnFilesDialog extends StatelessWidget {
  const _ChatTurnFilesDialog({
    required this.files,
    required this.versionId,
    this.sessionId,
    this.messageId,
    this.canRevertHunk = false,
    this.isLastFileInTurn = false,
    this.onRevertFile,
    this.keptFiles = const [],
    this.onKeepFile,
  });

  final List<String> files;
  final String? versionId;
  final String? sessionId;
  final String? messageId;
  final bool canRevertHunk;
  final bool isLastFileInTurn;
  final ValueChanged<String>? onRevertFile;

  /// H11 Working Set：已保留文件与「保留」回调（同气泡行口径）。
  final List<String> keptFiles;
  final ValueChanged<String>? onKeepFile;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Dialog(
      backgroundColor: colors.panel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: SizedBox(
        // F5：随屏自适应——固定 560/520 在小窗溢出，与 _ChatFileDiffDialog 同口径。
        width: math.min(560.0, MediaQuery.sizeOf(context).width * 0.9),
        height: math.min(520.0, MediaQuery.sizeOf(context).height * 0.9),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.difference_rounded,
                    size: 16,
                    color: colors.accent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '本轮文件改动（${files.length}）',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 17,
                      semanticLabel: '关闭',
                      color: colors.textMuted,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.separated(
                padding: const EdgeInsets.all(12),
                itemCount: files.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (context, index) {
                  final f = files[index];
                  return _ChatFileChangeRow(
                    path: f,
                    versionId: versionId,
                    sessionId: sessionId,
                    messageId: messageId,
                    canRevertHunk: canRevertHunk,
                    isLastFileInTurn: isLastFileInTurn,
                    kept: keptFiles.contains(f),
                    onKeepFile: onKeepFile,
                    onRevertFile: onRevertFile,
                    dense: true,
                    popDialogBeforeAction: true,
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> _openFileDiff(
  BuildContext context,
  String versionId,
  String path, {
  String? sessionId,
  String? messageId,
  bool canRevertHunk = false,
  bool isLastFileInTurn = false,
  CheckpointStore? store,
}) async {
  // 调用方已持有 store 时直接复用——总览弹窗被 pop 后其 context 失活，
  // 再 CheckpointScope.of(context) 会抛错并把差异弹窗变成「打开差异失败」。
  final resolvedStore = store ?? CheckpointScope.of(context);
  try {
    final diff = await resolvedStore.lineDiff(versionId, path);
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => _ChatFileDiffDialog(
        title: '$path @ $versionId',
        versionId: versionId,
        path: path,
        initialDiff: diff.isEmpty ? '（无可显示的差异）' : diff,
        sessionId: sessionId,
        messageId: messageId,
        canRevertHunk: canRevertHunk,
        isLastFileInTurn: isLastFileInTurn,
      ),
    );
  } catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('打开差异失败：$e')));
  }
}

class _ChatFileDiffDialog extends StatefulWidget {
  const _ChatFileDiffDialog({
    required this.title,
    required this.versionId,
    required this.path,
    required this.initialDiff,
    this.sessionId,
    this.messageId,
    this.canRevertHunk = false,
    this.isLastFileInTurn = false,
  });

  final String title;
  final String versionId;
  final String path;
  final String initialDiff;
  final String? sessionId;
  final String? messageId;
  final bool canRevertHunk;
  final bool isLastFileInTurn;

  @override
  State<_ChatFileDiffDialog> createState() => _ChatFileDiffDialogState();
}

class _ChatFileDiffDialogState extends State<_ChatFileDiffDialog> {
  late String _diff = widget.initialDiff;
  int? _revertingIndex;

  Future<void> _refreshDiff() async {
    // A22：入口 mounted 复查——调用点（_revertHunk）在多个 await 之后，
    // 对话框被关闭后继续走 CheckpointScope.of(context) 会在失活 element
    // 上抛错，被外层 catch 兜住后弹「回退该块失败」误导性 toast。
    if (!mounted) return;
    final store = CheckpointScope.of(context);
    final stillExists = store.checkpoints.any((e) => e.id == widget.versionId);
    if (!stillExists) {
      _diff = '（该版本已无剩余改动）';
      return;
    }
    final diff = await store.lineDiff(widget.versionId, widget.path);
    if (!mounted) return;
    _diff = diff.isEmpty ? '（无可显示的差异）' : diff;
  }

  Future<void> _revertHunk(int hunkIndex) async {
    if (!widget.canRevertHunk ||
        widget.sessionId == null ||
        widget.messageId == null ||
        _revertingIndex != null) {
      return;
    }
    final hunkCount = _countDiffHunks(_diff);
    final removesLastFileChange =
        widget.isLastFileInTurn && hunkIndex == hunkCount - 1;
    // U3.2：块级回退确认统一自绘确认框，破坏性回退语义走 destructive=true。
    final ok = await _showCodexConfirmDialog(
      context: context,
      title: '回退此块？',
      message: removesLastFileChange
          ? '确定需要回退该改动吗？\n'
                '回退后本轮将没有文件改动，并同时删除该轮对话。'
          : '确定需要回退该改动吗？\n'
                '仅撤销「${widget.path}」的这一处改动，其它块保留。',
      confirmLabel: '回退此块',
      destructive: true,
    );
    if (ok != true || !mounted) return;
    setState(() => _revertingIndex = hunkIndex);
    final checkpoints = CheckpointScope.of(context);
    final chats = ChatScope.of(context);
    final workspace = WorkspaceScope.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final existedBefore = checkpoints.checkpoints.any(
      (e) => e.id == widget.versionId,
    );
    try {
      final success = await checkpoints.revertSingleHunk(
        versionId: widget.versionId,
        relativePath: widget.path,
        hunkIndex: hunkIndex,
      );
      if (!success) {
        // E12：结构化失败原因透出——大文件超限时明确引导整文件回退，
        // 无原因是真正的"无块可退"。
        final reason = checkpoints.lastHunkRevertError;
        messenger.showSnackBar(SnackBar(content: Text(reason ?? '该块已无可回退内容')));
        return;
      }
      final versionRemoved =
          existedBefore &&
          !checkpoints.checkpoints.any((e) => e.id == widget.versionId);
      var fileGone = versionRemoved;
      if (!fileGone) {
        final changes = await checkpoints.changesOf(widget.versionId);
        fileGone = !changes.any((c) => c.path == widget.path);
      }
      var turnDeleted = false;
      if (fileGone) {
        turnDeleted = await chats.removeFileFromMessage(
          sessionId: widget.sessionId!,
          messageId: widget.messageId!,
          relativePath: widget.path,
          versionRemoved: versionRemoved,
        );
      }
      await workspace.notifyExternalChanges([widget.path]);
      await _refreshDiff();
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            turnDeleted
                ? '已回退该块，本轮无剩余改动，已同时删除该轮对话'
                : (fileGone ? '已回退该块，文件无剩余改动' : '已回退该块'),
          ),
        ),
      );
      if (turnDeleted && mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) messenger.showSnackBar(SnackBar(content: Text('回退该块失败：$e')));
    } finally {
      if (mounted) setState(() => _revertingIndex = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final lines = _parseDiffStats(_diff);
    // 随屏自适应：小窗口下按屏幕 90% 缩，避免固定 900×600 溢出。
    final screenSize = MediaQuery.sizeOf(context);
    return Dialog(
      backgroundColor: colors.panel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: SizedBox(
        width: math.min(900.0, screenSize.width * 0.9),
        height: math.min(600.0, screenSize.height * 0.9),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.difference_rounded,
                    size: 16,
                    color: colors.accent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.title,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  _DiffStatChip(
                    label: '+${lines.$1}',
                    // E14：语义状态色随亮暗主题切换。
                    color: colors.statusOk,
                  ),
                  const SizedBox(width: 6),
                  _DiffStatChip(
                    label: '-${lines.$2}',
                    color: colors.statusError,
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 17,
                      semanticLabel: '关闭',
                      color: colors.textMuted,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: DiffView(
                diff: _diff,
                showRevertBubble: widget.canRevertHunk,
                revertingIndex: _revertingIndex,
                onRevertHunk: widget.canRevertHunk ? _revertHunk : null,
                // 多编辑跳转：长 diff 内「上一处/下一处变更」循环导航。
                showHunkNav: true,
                // 对话框顶部已有文件名与统计，不重复渲染文件头。
                showFileHeader: false,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

(int, int) _parseDiffStats(String diff) {
  var adds = 0;
  var dels = 0;
  for (final raw in diff.split('\n')) {
    if (raw.startsWith('+') && !raw.startsWith('+++')) adds++;
    if (raw.startsWith('-') && !raw.startsWith('---')) dels++;
  }
  return (adds, dels);
}

int _countDiffHunks(String diff) {
  // 与 _groupChangeHunks / checkpoint_store 分组一致：<7 行 ctx 不分块，
  // @@/meta 头强制分块。此前一行 ctx 即分块，与两侧错位。
  var count = 0;
  var inHunk = false;
  var pendingCtx = 0;
  bool isMeta(String raw) {
    return raw.startsWith('@@ ') ||
        raw.startsWith('diff ') ||
        raw.startsWith('index ') ||
        raw.startsWith('---') ||
        raw.startsWith('+++');
  }

  for (final raw in diff.split('\n')) {
    if (isMeta(raw)) {
      inHunk = false;
      pendingCtx = 0;
      continue;
    }
    final changed =
        (raw.startsWith('+') && !raw.startsWith('+++')) ||
        (raw.startsWith('-') && !raw.startsWith('---'));
    if (changed) {
      if (!inHunk) {
        count++;
        inHunk = true;
      }
      pendingCtx = 0;
    } else {
      // ctx/空行：攒够 7 行才算分块，否则仍属同一块。
      pendingCtx++;
      if (pendingCtx >= 7) inHunk = false;
    }
  }
  return count;
}

class _DiffStatChip extends StatelessWidget {
  const _DiffStatChip({required this.label, required this.color});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w700,
          fontFamily: 'Menlo',
        ),
      ),
    );
  }
}

/// 对话气泡与流式区共用的 Markdown 样式：两处口径必须一致，
/// 否则"流式原始反引号、答完才渲染"的割裂观感会回来。
MarkdownStyleSheet _chatMarkdownStyle(BuildContext context, IdeColors colors) =>
    // 实现与文件预览共用 appMarkdownStyleSheet（chat_code_block.dart），
    // 单一来源避免聊天气泡 / 流式区 / 文件预览样式漂移。皮肤取全局设置项，
    // 聊天与预览跟随同一套（避免同屏两种 markdown 观感）。
    appMarkdownStyleSheet(context, colors, skin: currentMarkdownSkin());

/// B1-6 Plan→Act 一键延续（测试可见）： plan 模式正常完成的 assistant
/// 消息才允许一键切到 Agent 执行。辨识口径：当前为 plan 模式 + 该条消息
/// 为正常完成（stopReason 为'完成'或历史缺失记录，中断/失败/熔断/被拒
/// 跳过均不放行）+ 会话空闲。模式随 Runner 当前态辨识，不落消息体。
bool planCompletedForExecute({
  required AgentMode mode,
  required String? stopReason,
  required bool sessionRunning,
}) {
  if (mode != AgentMode.plan) return false;
  if (sessionRunning) return false;
  final reason = (stopReason ?? '').trim();
  // 历史消息无 stopReason 记录时按完成论（旧会话格式）。
  if (reason.isEmpty) return true;
  return reason == '完成';
}

/// 失败类终止原因（可重试）判定：成功/空（旧会话按完成论）/用户主动
/// 拒绝/另一入口执行中都不是失败；中断类（含中断/取消/cancel/
/// interrupt，与 ChatMessage.isInterrupted 同口径）有「继续」断点续跑
/// 入口，不走重试。调用侧配合「末条 assistant + 会话空闲 + 前一条为
/// user 消息」使用（build 侧接线）。
bool isRetryableStopReason(String? stopReason) {
  final r = (stopReason ?? '').trim();
  if (r.isEmpty || r == '完成' || r == '被拒绝跳过' || r == '另一入口执行中') {
    return false;
  }
  final lower = r.toLowerCase();
  return !(lower.contains('中断') ||
      lower.contains('取消') ||
      lower.contains('cancel') ||
      lower.contains('interrupt'));
}

/// B1-6 Plan→Act 一键延续（测试可见）：点击"切到 Agent 执行此方案"时
/// 发送的执行指令文本。携带方案引用但不重写历史——方案本体仍是上方的
/// assistant 消息（模型上下文里原样在场），本指令只引导模型按该方案
/// 直接执行、不要重复调研，写入仍走现行审批。
String planExecuteInstruction() =>
    '请按照上面这条 Plan 方案直接执行：分步落实其中每一步，涉及文件与风险点'
    '以该方案为准，不要重复调研，不要改写历史方案；写文件与执行命令按现行'
    '审批流程走。';
