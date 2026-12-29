part of 'ide_shell.dart';

/// 会话右键菜单动作（重命名 / 仅删对话 / 删除并合并版本）。
enum _ChatMenuAction { rename, deleteOnly, deleteAndMerge }

/// 会话管理：导出 markdown、手动压缩、切会话、上下文菜单（删除/合并版本）、
/// 悬浮对话入口。
extension _AiPanelSessionsExt on _AiPanelState {
  /// B11：导出格式选择——markdown / 回放 HTML（单文件自包含，断网可看）。
  Future<void> _pickExportFormat(ChatSession session) async {
    final picked = await _showSoftMenu<String>(
      context: context,
      anchorKey: _composerKey,
      width: 220,
      preferBelow: false,
      builder: (ctx, select) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            dense: true,
            leading: const Icon(Icons.description_rounded, size: 16),
            title: const Text('导出 Markdown', style: TextStyle(fontSize: 13)),
            onTap: () => select('md'),
          ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.slideshow_rounded, size: 16),
            title: const Text('导出回放 HTML', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '单文件自包含，按轮折叠可展开',
              style: TextStyle(fontSize: 11),
            ),
            onTap: () => select('html'),
          ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == 'html') {
      await _exportChatReplayHtml(session);
    } else {
      await _exportChat(session);
    }
  }

  /// B11：导出会话回放 HTML——单文件自包含；内容走脱敏与去 token 逻辑
  ///（token 计数与内网路径不进回放），消息按轮折叠、工具入参/出参可展开、
  /// 含耗时与终止原因。
  Future<void> _exportChatReplayHtml(ChatSession session) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final html = buildSessionReplayHtml(session);
      final target = await getSaveLocation(
        suggestedName: 'replay-${session.id}.html',
        acceptedTypeGroups: [
          const XTypeGroup(label: 'html', extensions: ['html']),
        ],
      );
      if (target == null) return;
      await File(target.path).writeAsString(html);
      messenger.showSnackBar(SnackBar(content: Text('已导出：${target.path}')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('导出失败：$e')));
    }
  }

  Future<void> _exportChat(ChatSession session) async {
    final chats = ChatScope.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final dir = await chats.exportChatMarkdown(session);
    final file = File(p.join(dir.path, 'chat-${session.id}.md'));
    final target = await getSaveLocation(
      suggestedName: 'chat-${session.id}.md',
      acceptedTypeGroups: [
        const XTypeGroup(label: 'markdown', extensions: ['md']),
      ],
    );
    if (target == null) {
      // R1-D8：用户取消保存时清理临时导出文件，避免缓存目录残留。
      try {
        await file.delete();
      } catch (_) {}
      return;
    }
    try {
      // 源是 exportChatMarkdown 已流式落盘的临时 md：直接字节拷贝到用户
      // 选定路径，避免 readAsString 整读 + writeAsString 再编码在大会话时
      // 双倍堆内存（utf8 字节原样复制，与文本读写等价；目标已存在时保存
      // 面板已做覆盖确认，copy 覆盖与原 writeAsString 行为一致）。
      await file.copy(target.path);
      messenger.showSnackBar(SnackBar(content: Text('已导出：${target.path}')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('导出失败：$e')));
    }
  }

  /// 会话完整标题（单行化）：优先已存标题，回落首条消息正文。
  /// 用于 tooltip 兜底——标签条内文字截断后仍可读到全名。
  String _chatTitle(ChatSession s) {
    final raw = s.title.trim().isNotEmpty
        ? s.title.trim()
        : (s.messages.isNotEmpty ? s.messages.first.text.trim() : '新对话');
    final oneLine = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    return oneLine.isEmpty ? '新对话' : oneLine;
  }

  /// 会话标签条内的短名：按 rune 截到 18 字 + 单个省略号。
  /// 此前口径是「16 字 + `...` + TextOverflow.ellipsis」——两处省略号
  /// 叠加会出现「……」，且 `length` 按 UTF-16 码元计数（emoji/生僻字
  /// 会被腰斩），此处统一走 clipRunes（rune 级，单省略号）。
  String _chatLabel(ChatSession s) {
    final oneLine = _chatTitle(s);
    if (oneLine.runes.length <= 18) return oneLine;
    return '${clipRunes(oneLine, 18)}…';
  }

  /// G2-1：手动立即压缩当前会话，结果（含摘要长度/压缩前后条数或失败原因）
  /// 以 SnackBar 展示，与面板既有提示形态一致。
  Future<void> _compactNow({
    required AgentRunner runner,
    required ChatSession current,
    required AiProviderConfig provider,
    required AiModelOption model,
    required String? rootPath,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    final message = await runner.compactNow(
      sessionId: current.id,
      provider: provider,
      model: model,
      rootPath: rootPath,
    );
    if (!mounted) return;
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  /// B9：回退最近一次压缩——恢复压缩前快照（摘要/边界/丢弃数），一次性；
  /// 无快照/会话运行中 SnackBar 提示。
  Future<void> _undoCompaction({
    required ChatStore chats,
    required ChatSession current,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await chats.undoLastCompaction(current.id);
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(content: Text(ok ? '已回退最近一次压缩（恢复压缩前摘要边界）' : '无可回退的压缩快照')),
    );
  }

  /// 弹出对话悬浮窗（float_chat 域）：纯对话不调工具、不落盘，
  /// 供 Agent 编辑文件时查资料用；遮罩点击即关闭。
  Future<void> _openFloatChat(
    BuildContext context,
    SettingsStore settings,
    AiProviderConfig? provider,
    AiModelOption? model,
  ) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return _FloatChatDragShell(
          onDismiss: () => Navigator.of(dialogContext).pop(),
          builder: (onHeaderDrag) => _FloatChatDialog(
            provider: provider,
            model: model,
            onHeaderDrag: onHeaderDrag,
          ),
        );
      },
    );
  }

  Future<void> _pickChat(ChatStore chats) async {
    final picked = await _showSoftMenu<({String sessionId, String? messageId})>(
      context: context,
      anchorKey: _chatListKey,
      width: 260,
      preferBelow: true,
      // R1-D4：接回 _ChatPickerList（原 G2-7 死代码）——选择器顶部可切换
      // “显示已归档对话”，归档条目灰显、点击即恢复；列表订阅 ChatStore，
      // 恢复/归档后即时刷新，替代此前无法看到归档会话的内联列表。
      // F2：顶部搜索框做跨会话全文检索，命中项带消息定位（messageId）。
      builder: (ctx, select) {
        return _ChatPickerList(
          chats: chats,
          labelOf: _chatLabel,
          // B1（Agent view 口径）：传入 runner 使条目显示每会话运行态
          // （运行中/待审批 N/排队 N）；并行多会话阻塞态不再只靠 OS 通知。
          runner: _runner,
          onSelect: (sessionId, messageId) =>
              select((sessionId: sessionId, messageId: messageId)),
          onContextMenu: (session, details) {
            // 不关闭对话列表；在其上方再叠一层右键菜单。
            _showChatContextMenu(
              context: context,
              hostContext: ctx,
              globalPosition: details.globalPosition,
              session: session,
            );
          },
        );
      },
    );
    if (picked != null) {
      // R5-01：多对话并行只禁切入在途对话本身；切往空闲对话允许，
      // 切走后在途对话继续跑（按 runSessionId 读写不串台），切回即看流式。
      final r = _runner;
      if (r != null && r.isSessionRunning(picked.sessionId)) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('该对话正在运行中，已为你停留')));
        return;
      }
      chats.select(picked.sessionId);
      // 弹层 await 期间面板可能已卸载（切页/关窗）：后续 _locateChatMessage
      // 是同步 setState，必须先复查，否则 setState after dispose。
      if (!mounted) return;
      // F2：命中消息跳转定位——切会话后按消息 id 滚到可视区并高亮。
      if (picked.messageId != null) _locateChatMessage(picked.messageId!);
    }
  }

  Future<void> _showChatContextMenu({
    required BuildContext context,
    required Offset globalPosition,
    required ChatSession session,
    BuildContext? hostContext,
  }) async {
    final t = AppStrings.of(context);
    // 若从对话列表弹层内右键，用 hostContext 叠在列表上方，不先关掉列表。
    final menuContext = hostContext ?? context;
    final action = await _showCodexContextMenu<_ChatMenuAction>(
      context: menuContext,
      globalPosition: globalPosition,
      width: 220,
      items: [
        _CodexContextMenuItem(
          value: _ChatMenuAction.rename,
          icon: Icons.drive_file_rename_outline_rounded,
          title: '重命名',
          subtitle: '手动命名后不再自动改标题',
        ),
        _CodexContextMenuItem(
          value: _ChatMenuAction.deleteOnly,
          icon: Icons.chat_bubble_outline_rounded,
          title: t.deleteChat,
          subtitle: '仅删除对话，保留版本',
        ),
        _CodexContextMenuItem(
          value: _ChatMenuAction.deleteAndMerge,
          icon: Icons.merge_type_rounded,
          title: t.deleteChatAndMergeVersions,
          subtitle: '删除对话并合并关联版本',
          destructive: true,
        ),
      ],
    );
    if (action == null || !mounted) return;
    // 选定操作后再收起对话列表，避免列表项过期。
    if (hostContext != null &&
        hostContext.mounted &&
        Navigator.of(hostContext).canPop()) {
      Navigator.of(hostContext).pop();
    }
    switch (action) {
      case _ChatMenuAction.rename:
        await _renameChat(session);
      case _ChatMenuAction.deleteOnly:
        await _confirmDeleteChat(session, mergeVersions: false);
      case _ChatMenuAction.deleteAndMerge:
        await _confirmDeleteChat(session, mergeVersions: true);
    }
  }

  /// 手动重命名会话（对话框口径同文件树重命名）：预填当前完整标题，
  /// 确认后走 ChatStore.renameChat（titleAuto 置 false，自动标题不再覆盖）。
  Future<void> _renameChat(ChatSession session) async {
    final controller = TextEditingController(text: _chatTitle(session));
    try {
      final ok = await showDialog<bool>(
        context: context,
        // C4（2026-12-22）：R1-D10 口径——颜色在 builder 内取，弹层挂起期
        // 切主题也能跟随刷新（stats_panel/mcp_settings_panel 先例）。
        builder: (ctx) {
          final colors = IdeColors.of(ctx);
          return AlertDialog(
            backgroundColor: colors.panel,
            title: Text('重命名对话', style: TextStyle(color: colors.textPrimary)),
            content: TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(hintText: '新的对话标题'),
              onSubmitted: (_) => Navigator.pop(ctx, true),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('重命名'),
              ),
            ],
          );
        },
      );
      if (ok != true || !mounted) return;
      final title = controller.text.trim();
      if (title.isEmpty) return;
      await ChatScope.of(context).renameChat(session.id, title);
    } finally {
      controller.dispose();
    }
  }

  Future<void> _confirmDeleteChat(
    ChatSession session, {
    required bool mergeVersions,
  }) async {
    // R5-01：运行期间只禁删在途对话本身；空闲对话可照常删除，
    // 版本归因按 chatId，删空闲对话不影响在途对话的版本链。
    final r = _runner;
    if (r != null && r.isSessionRunning(session.id)) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('该对话正在运行中，完成后才能删除')));
      return;
    }
    final t = AppStrings.of(context);
    final title = mergeVersions ? t.deleteChatAndMergeVersions : t.deleteChat;
    final message = mergeVersions
        ? '${session.title}\n\n${t.confirmDeleteChatAndMerge}'
        : '${session.title}\n\n${t.confirmDeleteChat}';
    final ok = await _showCodexConfirmDialog(
      context: context,
      title: title,
      message: message,
      confirmLabel: title,
      destructive: mergeVersions,
    );
    if (ok != true || !mounted) return;

    final chats = ChatScope.of(context);
    final checkpoints = CheckpointScope.of(context);
    if (mergeVersions) {
      final dropIds = <String>{
        ...chats.versionIdsOfSession(session.id),
        ...checkpoints.versionIdsForChat(session.id),
      };
      if (dropIds.isNotEmpty) {
        try {
          // 只删版本链并重算 diff，不回写工作区源码。
          await checkpoints.dropVersions(dropIds);
        } catch (e) {
          if (!mounted) return;
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('版本合并失败：$e')));
          return;
        }
      }
    }
    await chats.deleteChat(session.id);
  }
}
