part of 'ide_shell.dart';

/// 消息回退与信任规则：单文件回退、整轮回退（plan/apply）、
/// 命令审批"永久允许"落库。
extension _AiPanelRevertExt on _AiPanelState {
  /// R20-F2：编辑重发——截断本条及之后对话、文本回填输入框（Cline
  /// 历史消息编辑重生成口径）。复用 forkSession 切点语义（保留本条之前
  /// 的消息，断 response 链/继承摘要边界/资产跟随均由 fork 承担）：
  /// 切点=本条前一条；本条即首条时直接 newChat。文本回填 composer，
  /// 由用户确认后重发（不自动触发模型请求）。
  Future<void> _editResendFrom({
    required String sessionId,
    required String messageId,
  }) async {
    final r = _runner;
    if (r != null && r.isSessionRunning(sessionId)) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('该对话正在运行中，完成后才能编辑重发')));
      return;
    }
    final chats = ChatScope.of(context);
    final session = chats.sessionById(sessionId);
    if (session == null) return;
    final idx = session.messages.indexWhere((m) => m.id == messageId);
    if (idx < 0) return;
    final m = session.messages[idx];
    if (m.role != 'user') return;
    final text = m.text;
    String? targetId;
    if (idx == 0) {
      await chats.newChat();
      targetId = chats.active?.id;
    } else {
      targetId = await chats.forkSession(
        sessionId,
        session.messages[idx - 1].id,
      );
    }
    if (!mounted) return;
    if (targetId == null || targetId.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('编辑重发失败：会话截断未完成')));
      return;
    }
    _controller.text = text;
    _focusNode.requestFocus();
  }

  /// 失败重试（Trae error retry 口径）：在**原会话内原位**重跑——保留原
  /// user 提问气泡，仅删掉失败 assistant；不回填输入框、不清草稿、不另起
  /// 对话。轮内以 retryTurn 模式入账，不重复落 user 消息；流式尾块紧跟原
  /// 提问下方显示「思考中/重试中」，结果到位后原位跟上。
  Future<void> _retryFailedTurn({
    required String sessionId,
    required String messageId,
  }) async {
    final r = _runner;
    if (r != null && r.isSessionRunning(sessionId)) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('该对话正在运行中，完成后才能重试')));
      return;
    }
    final chats = ChatScope.of(context);
    final session = chats.sessionById(sessionId);
    if (session == null) return;
    final idx = session.messages.indexWhere((m) => m.id == messageId);
    if (idx < 1) return;
    final prompt = session.messages[idx - 1];
    if (prompt.role != 'user' || prompt.text.trim().isEmpty) return;

    // 保留失败 assistant（原地接在后面），只把它排除出请求历史；
    // 输入框草稿不动。
    final retained = await chats.retryKeepAssistant(
      sessionId: sessionId,
      messageId: messageId,
    );
    if (!mounted || retained == null) return;

    final settings = SettingsScope.of(context);
    final runner = _agentOf(context);
    final provider = _resolveProvider(settings);
    final model = provider == null ? null : _resolveModel(settings, provider);
    if (provider == null || model == null) {
      if (!mounted) return;
      final hint = _activeSelectionBlockedHint(settings);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(hint ?? '请先在设置勾选要启用的模型')));
      return;
    }
    chats.select(sessionId);
    await runner.run(
      sessionId: sessionId,
      userText: retained.text,
      provider: provider,
      model: model,
      rootPath: WorkspaceScope.of(context).rootPath,
      providers: settings.providersRaw
          .map((e) => AiProviderConfig.fromJson(e))
          .toList(),
      retryTurn: true,
    );
  }

  /// 失败详情复制（Trae error copyRequestDetails 口径）：终止原因/会话与
  /// 消息 id/耗时/token/正文（脱敏、4000 rune 截断）——报错反馈与模型侧
  /// 排查用。
  Future<void> _copyFailureDetails({
    required String sessionId,
    required ChatMessage message,
  }) async {
    final buf = StringBuffer()
      ..writeln('终止原因：${message.stopReason ?? '未知'}')
      ..writeln('会话 ID：$sessionId')
      ..writeln('消息 ID：${message.id}')
      ..writeln('时间：${DateTime.now().toIso8601String()}');
    if (message.durationMs != null) {
      buf.writeln('耗时：${message.durationMs} ms');
    }
    if (message.promptTokens != null || message.completionTokens != null) {
      buf.writeln(
        'Tokens：prompt ${message.promptTokens ?? '-'} / completion ${message.completionTokens ?? '-'}',
      );
    }
    buf
      ..writeln()
      ..writeln('—— 正文 ——')
      ..write(clipRunes(AppLogger.redactSensitiveText(message.text), 4000));
    await Clipboard.setData(ClipboardData(text: buf.toString()));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('已复制失败详情')));
  }

  /// G-R2-5：永久允许——命令类审批把 trustKey 落库为持久
  /// AutoApprovalRule（auto 档，重启后仍生效），随后放行本次审批；
  /// 落库失败不阻断放行（等同普通允许，用户可在设置里手动补规则）。
  /// 放行带 interruptId 配对守卫（用入参 approval 的 id），pending 已
  /// 换代时不误放行后续审批。
  Future<void> _persistApprovalRuleAndApprove(
    AgentRunner runner,
    PendingApproval approval,
  ) async {
    try {
      await runner.persistCommandTrustRule(
        kind: approval.kind,
        trustKey: approval.trustKey!,
      );
    } catch (e) {
      // 落库失败不阻断放行：等同普通允许。
      try {
        AppLogger.instance.warn('chat', '信任规则落库失败：$e');
      } catch (_) {}
    }
    if (!mounted) return;
    runner.approvals.resolveApprovalWithId(true, approval.interruptId);
  }

  /// H11 Working Set Keep：把本轮该文件改动标记为「已保留」（持久化，
  /// 跨重启保留）。只改标记不改磁盘，无破坏性，无需确认弹窗。
  Future<void> _keepWorkingSetFile({
    required String sessionId,
    required String messageId,
    required String relativePath,
  }) async {
    final chats = ChatScope.of(context);
    final ok = await chats.keepFileInMessage(
      sessionId: sessionId,
      messageId: messageId,
      relativePath: relativePath,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? '已保留 $relativePath（本轮工作集标记）' : '保留失败：消息不存在或会话运行中'),
      ),
    );
  }

  Future<void> _revertSingleFileInMessage({
    required String sessionId,
    required String messageId,
    required String versionId,
    required String relativePath,
    required bool isLastFileInTurn,
  }) async {
    // R5-01：回退只禁在途对话本身；空闲对话的版本可照常回退
    // （版本按 chatId 归因，在途对话写新版本不影响旧版本回退）。
    final r = _runner;
    if (r != null && r.isSessionRunning(sessionId)) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('该对话正在运行中，完成后才能回退')));
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    // U3.2：回退确认统一自绘确认框（panelElevated+borderStrong+14 圆角+
    // 软按钮），破坏性回退语义走 destructive=true。
    final ok = await _showCodexConfirmDialog(
      context: context,
      title: '回退此文件？',
      message: isLastFileInTurn
          ? '确定需要回退该改动吗？\n'
                '回退后本轮将没有文件改动，并同时删除该轮对话。'
          : '确定需要回退该改动吗？\n'
                '仅撤销本轮对「$relativePath」的改动，其它文件与对话保留。',
      confirmLabel: '回退此文件',
      destructive: true,
    );
    if (ok != true || !mounted) return;

    final checkpoints = CheckpointScope.of(context);
    final chats = ChatScope.of(context);
    final workspace = WorkspaceScope.of(context);
    // 传进来的 versionId 是本条消息的"轮末节点"，而该文件可能是在更早的
    // 单步节点里改的——轮末节点里没有这个 path，revertSingleFile 会直接
    // 返回 false 并提示"未找到该文件的本轮改动"（点了回退没反应）。因此先
    // 按文件核对归属，不含该 path 时回溯到真正改过它的最近节点。
    var effectiveVersionId = versionId;
    try {
      final covers = (await checkpoints.changesOf(
        versionId,
      )).any((c) => c.path == relativePath);
      if (!covers) {
        effectiveVersionId =
            await checkpoints.latestVersionForPath(sessionId, relativePath) ??
            versionId;
      }
    } catch (_) {}
    // H11：Undo 前复检——目标文件在本轮之后又被人工/外部再改时拒绝回退
    // （内容比对比 mtime 更强的复检，防覆盖人工改动）。
    final blockReason = await workingSetUndoGuardForTest(
      store: checkpoints,
      versionId: effectiveVersionId,
      relativePath: relativePath,
    );
    if (!mounted) return;
    if (blockReason != null) {
      messenger.showSnackBar(SnackBar(content: Text(blockReason)));
      return;
    }
    final existedBefore = checkpoints.checkpoints.any(
      (e) => e.id == effectiveVersionId,
    );
    try {
      final success = await checkpoints.revertSingleFile(
        versionId: effectiveVersionId,
        relativePath: relativePath,
      );
      if (!success) {
        messenger.showSnackBar(const SnackBar(content: Text('未找到该文件的本轮改动')));
        return;
      }
      final versionRemoved =
          existedBefore &&
          !checkpoints.checkpoints.any((e) => e.id == versionId);
      final turnDeleted = await chats.removeFileFromMessage(
        sessionId: sessionId,
        messageId: messageId,
        relativePath: relativePath,
        versionRemoved: versionRemoved,
      );
      await workspace.notifyExternalChanges([relativePath]);
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            turnDeleted
                ? '已回退文件 $relativePath，本轮无剩余改动，已同时删除该轮对话'
                : '已回退文件 $relativePath',
          ),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('单文件回退失败：$e')));
    }
  }

  /// B3-5：回退入口三选对话框（Cline Restore Checkpoints 口径
  /// https://docs.cline.bot/core-workflows/checkpoints）——文件回退与对话
  /// 截断显式解耦：
  /// - 仅回退文件改动（filesOnly）：撤销该轮版本节点，对话记录保留；
  /// - 仅截断对话（taskOnly）：删除该轮及之后对话、文件改动全部保留
  ///   （复用 B1-7 数据层 truncateConversation）；
  /// - 全部回退（both）：先版本回退再删对话记录（顺序执行）。
  /// 提问会填回输入框（输入框已有内容则不覆盖）。
  Future<void> _revertChatMessage(String sessionId, String messageId) async {
    // R5-01：同单文件回退，只禁在途对话本身。
    final r = _runner;
    if (r != null && r.isSessionRunning(sessionId)) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('该对话正在运行中，完成后才能回退')));
      return;
    }
    final chats = ChatScope.of(context);
    final checkpoints = CheckpointScope.of(context);
    final messenger = ScaffoldMessenger.of(context);
    // U3.2：回退三选对话框容器与按钮对齐自绘确认框规格（panelElevated+
    // borderStrong+14 圆角+软按钮），保留三选说明内容；「全部回退」为
    // 回退+删除语义走 destructive。
    final choice = await showGeneralDialog<_ChatRestoreChoice>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'dismiss',
      barrierColor: Colors.black.withValues(alpha: 0.28),
      transitionDuration: const Duration(milliseconds: 140),
      pageBuilder: (dialogContext, _, _) {
        final colors = IdeColors.of(dialogContext);
        return Center(
          child: Material(
            color: Colors.transparent,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 24),
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
                decoration: BoxDecoration(
                  color: colors.panelElevated,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: colors.borderStrong),
                  boxShadow: [
                    BoxShadow(
                      color: colors.shadow,
                      blurRadius: 24,
                      offset: const Offset(0, 10),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '回退此轮？',
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '选择回退范围（仅影响本对话轮次；其它对话的版本会保留并合并差异）：\n\n'
                      '· 仅回退文件改动：撤销该轮版本，对话记录保留\n'
                      '· 仅截断对话：删除该轮及之后对话，文件改动保留\n'
                      '· 全部回退：先撤销版本，再删除对话记录\n\n'
                      '提问会填回输入框（输入框已有内容则不覆盖）。',
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 13,
                        height: 1.45,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        // 取消语义保持不变：pop(null) 上层按取消处理。
                        _CodexSoftButton(
                          label: '取消',
                          onTap: () => Navigator.of(dialogContext).pop(),
                        ),
                        _CodexSoftButton(
                          label: '仅回退文件改动',
                          onTap: () => Navigator.of(
                            dialogContext,
                          ).pop(_ChatRestoreChoice.filesOnly),
                        ),
                        _CodexSoftButton(
                          label: '仅截断对话',
                          onTap: () => Navigator.of(
                            dialogContext,
                          ).pop(_ChatRestoreChoice.taskOnly),
                        ),
                        _CodexSoftButton(
                          label: '全部回退',
                          destructive: true,
                          onTap: () => Navigator.of(
                            dialogContext,
                          ).pop(_ChatRestoreChoice.both),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
      transitionBuilder: (dialogContext, anim, _, child) {
        final curved = CurvedAnimation(
          parent: anim,
          curve: Curves.easeOutCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween(begin: 0.97, end: 1.0).animate(curved),
            child: child,
          ),
        );
      },
    );
    if (choice == null || !mounted) return;
    try {
      ChatRevertPlan? plan;
      var dropIds = <String>{};
      var interruptedOnly = false;
      if (choice != _ChatRestoreChoice.taskOnly) {
        // 版本回退口径与整轮回退一致（撤到本轮）。
        plan = await chats.planRevert(
          sessionId: sessionId,
          messageId: messageId,
          mode: ChatRevertMode.toTurn,
        );
        if (plan != null) {
          dropIds = checkpoints.expandDropForToTurn(
            seedIds: {...plan.versionIdsToDrop},
            chatId: plan.sessionId,
          );
          // 中断态过滤：区间内版本全被中断过滤时提示走中断文案（仅版本
          // 面板可恢复，不随对话回退）。
          if (plan.versionIdsToDrop.isEmpty) {
            final session = chats.sessionById(sessionId);
            if (session != null) {
              for (
                var i = plan.cutFromIndex;
                i < plan.cutToIndexExclusive && i < session.messages.length;
                i++
              ) {
                final msg = session.messages[i];
                if (msg.afterVersionId != null && msg.isInterrupted) {
                  interruptedOnly = true;
                  break;
                }
              }
            }
          }
        }
      }
      final hasVersions = dropIds.isNotEmpty;
      if (choice != _ChatRestoreChoice.taskOnly && hasVersions) {
        // a) 仅回退文件改动 / c) 全部回退：先走版本回退 API。
        await checkpoints.revertDropVersions(dropIds);
      }
      var willDeleteSession = false;
      String? prompt;
      if (choice == _ChatRestoreChoice.taskOnly) {
        // b) 仅截断对话：复用 truncateConversation（保留文件改动与版本）。
        final done = await chats.truncateConversation(
          sessionId: sessionId,
          untilMessageId: messageId,
        );
        if (!done) {
          messenger.showSnackBar(
            const SnackBar(content: Text('截断失败：消息不存在或会话忙')),
          );
          return;
        }
      } else if (plan != null && choice == _ChatRestoreChoice.both) {
        // c) 全部回退：版本回退之后再删对话记录（顺序执行）。
        prompt = await chats.applyRevertPlan(plan);
        willDeleteSession = plan.willDeleteSession;
      } else if (choice == _ChatRestoreChoice.filesOnly) {
        // a) 对话保留：仅版本回退，无对话侧清理。
      }
      if (prompt != null && _controller.text.trim().isEmpty) {
        _controller.text = prompt;
        _controller.selection = TextSelection.collapsed(
          offset: _controller.text.length,
        );
        _focusNode.requestFocus();
      }
      if (mounted) {
        await WorkspaceScope.of(context).notifyExternalChanges();
      }
      final hint = choice == _ChatRestoreChoice.filesOnly
          ? (hasVersions ? '已回退该轮文件改动（对话记录保留）' : '该轮没有文件改动')
          : choice == _ChatRestoreChoice.taskOnly
          ? '已截断后续对话（文件改动与版本保留）'
          : interruptedOnly
          ? '该轮已中断，仅版本面板可恢复，不随对话删除'
          : willDeleteSession
          ? '已回退并清除空对话'
          : (hasVersions ? '已回退该轮对话' : '已撤销该轮对话（无文件改动）');
      messenger.showSnackBar(SnackBar(content: Text(hint)));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('回退失败：$e')));
    }
  }
}
