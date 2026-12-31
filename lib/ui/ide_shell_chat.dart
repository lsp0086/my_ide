part of 'ide_shell.dart';

/// AI 对话面板

class _AiPanel extends StatefulWidget {
  const _AiPanel({
    required this.onOpenSettings,
    this.aiFixPrompt,
    this.aiFixNonce = 0,
  });

  /// 打开设置页；可选传入设置分区 id（如 'settings:providers'），缺省回落 Agent 页。
  final void Function([String? section]) onOpenSettings;

  /// Problems 面板“AI 修复”下发的修复指令；nonce 变化时自动发送一次。
  final String? aiFixPrompt;
  final int aiFixNonce;

  @override
  State<_AiPanel> createState() => _AiPanelState();
}

class _AiPanelState extends State<_AiPanel> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();

  /// 应用级 ⌘ 快捷键注销句柄（见 _onNativeShortcut）。
  VoidCallback? _cancelNativeShortcut;
  // 粘贴「文件路径 → 附件块」：Cmd/Ctrl+V 时一次性武装，输入 formatter 命中
  // 「整段为已存在的单个路径」即拒绝文本插入并转附件 chip。时间戳仅用于无
  // 文本编辑消费武装标记时的陈旧兜底（如剪贴板无变化的空粘贴/纯图片）。
  bool _pastePathArmed = false;
  DateTime? _pastePathArmedAt;
  late final TextInputFormatter _pastePathFormatter = _PastePathFormatter(this);
  final _chatListKey = GlobalKey();
  final _composerKey = GlobalKey();
  // B12：Prompt 一键增强——增强中标记（防重复触发）与撤销快照
  //（增强成功后保留原草稿，一键还原；失败草稿不动）。
  bool _enhancing = false;
  String? _undoDraft;
  // F22：未开项目提示气泡跟随锚点——此前坐标为插入时快照，窗口 resize/
  // 面板拖宽后气泡漂移错位；LayerLink+Follower 使其实时跟随 composer。
  final LayerLink _noProjectTipLink = LayerLink();
  // F4：主聊天自动滚底——新消息到达（条数增加/末条 id 变化）时滚到底部；
  // 流式 delta 不强制（用户可上翻历史）。
  final ScrollController _chatScrollCtl = ScrollController();
  // 回到底部入口可见性：上翻历史（距底超过阈值）时浮出，滚回底部自动淡出。
  // 用 ValueNotifier 单独驱动小部件，避免滚动每帧重建整个面板。
  final ValueNotifier<bool> _showJumpToBottom = ValueNotifier<bool>(false);
  // 上次判定所属会话：切会话即清可见性（见 _onChatsChanged）。
  String? _jumpBottomSessionId;
  final _conversationTasks = ConversationTasksModel();
  int _chatLastCount = 0;
  String _chatLastMessageId = '';
  // @ 提及补全（Trae @ 文件引用口径）：输入命中行首/空白后的 @kind 前缀
  // 时弹候选（composer 上方），null=不弹。候选随文本变化同步重算，语料
  // 为内存文件树（与资源管理器同源）。
  _MentionUiState? _mention;
  WorkspaceController? _workspace;

  @override
  void initState() {
    super.initState();
    _chatScrollCtl.addListener(_onChatScroll);
    _controller.addListener(_onComposerTextChanged);
    _focusNode.addListener(_onComposerFocusChanged);
    // 应用级 ⌘ 快捷键里属于聊天面板的两个：⌘⏎ 发送（仅输入框聚焦时）、
    // ⌘N 新对话。原生 NSEvent 监听读事件自带 flags，远程下同样有效
    // （framework 的 HardwareKeyboard 路径在远程注入时拿不到修饰键状态）。
    _cancelNativeShortcut = WindowLauncher.onNativeShortcut(_onNativeShortcut);
    // 「添加到对话」：编辑器右键菜单/⌘L 产出的选区快照从这里进输入区。
    // 面板是工作区常驻单例（叠层不卸载），同一时刻只有一个消费者。
    EditorSelectionBridge.onAddToChat = _addSelectionToChat;
  }

  /// 编辑器选区 → 输入区选区块：去重后追加，聚焦输入框让用户直接接着写。
  /// 返回 false 表示没吃下（面板已卸载/选区为空），调用方给提示。
  bool _addSelectionToChat(EditorSelectionRef ref) {
    if (!mounted) return false;
    if (ref.isEmpty) return false;
    final attachment = _PendingAttachment.fromSelection(ref);
    final dupIndex = _attachments.indexWhere(
      (a) => a.dedupeKey == attachment.dedupeKey,
    );
    if (dupIndex >= 0) {
      _focusNode.requestFocus();
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('这段选区已在输入区，改动文件后再选可加新的一份')));
      return true;
    }
    panelSetState(() => _attachments.add(attachment));
    _focusNode.requestFocus();
    return true;
  }

  /// 应用级 ⌘ 快捷键（聊天面板部分）：enter=发送，n=新对话。
  void _onNativeShortcut(String key, bool shift, bool alt) {
    if (!mounted) return;
    switch (key) {
      case 'enter':
        // 只在输入框内发送：编辑器/终端里的 ⌘⏎ 不抢。
        if (_focusNode.hasFocus) _primaryComposerAction();
      case 'n':
        _startNewChat();
    }
  }

  void _onComposerFocusChanged() {
    if (_focusNode.hasFocus || _mention == null) return;
    panelSetState(() => _mention = null);
  }

  /// 输入变化 → 重算 @ 提及上下文与候选；无上下文/无候选即收弹层。
  void _onComposerTextChanged() {
    if (!mounted) return;
    final ctx = parseMentionContext(
      _controller.text,
      _controller.selection.baseOffset,
    );
    final candidates = ctx == null
        ? const <MentionCandidate>[]
        : _mentionCandidatesFor(ctx);
    if (ctx == null || candidates.isEmpty) {
      if (_mention != null) panelSetState(() => _mention = null);
      return;
    }
    panelSetState(() {
      _mention = _MentionUiState(context: ctx, candidates: candidates);
    });
  }

  List<MentionCandidate> _mentionCandidatesFor(MentionContext ctx) {
    final ws = _workspace;
    final root = ws?.rootPath;
    if (root == null) {
      // 无工作区：chip 模式仍有候选（无路径语料）。
      return ctx.hasSeparator
          ? const <MentionCandidate>[]
          : mentionChipCandidates(ctx.kindText);
    }
    return mentionCandidatesFor(ctx, tree: ws!.tree, rootPath: root);
  }

  /// @ 提及弹层键盘：↑↓ 循环选择、Enter/Tab 确认、Esc 关闭；
  /// 其余键交还 TextField 原生通道。
  KeyEventResult _mentionKeyEvent(LogicalKeyboardKey key) {
    final mention = _mention;
    if (mention == null) return KeyEventResult.ignored;
    final count = mention.candidates.length;
    switch (key) {
      case LogicalKeyboardKey.arrowDown:
        panelSetState(
          () => _mention = mention.withSelected((mention.selected + 1) % count),
        );
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        panelSetState(
          () => _mention = mention.withSelected(
            (mention.selected - 1 + count) % count,
          ),
        );
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.tab:
        _applyMentionCandidate(mention.candidates[mention.selected]);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.escape:
        panelSetState(() => _mention = null);
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  /// 确认提及候选：路径类（@file/@folder）直接转成附件 chip，不把 @token
  /// 留在输入框；其余候选把插入文本替换进 @token 范围、光标落尾。
  void _applyMentionCandidate(MentionCandidate candidate) {
    final mention = _mention;
    if (mention == null) return;
    final text = _controller.text;
    final cursor = _controller.selection.baseOffset;
    final start = mention.context.tokenStart;
    if (cursor < start || cursor > text.length) {
      panelSetState(() => _mention = null);
      return;
    }
    final insertText = candidate.insertText;
    final isPathMention =
        insertText.startsWith('@file ') || insertText.startsWith('@folder ');
    if (isPathMention) {
      final root = _workspace?.rootPath;
      final rel = candidate.id;
      if (root != null && rel.isNotEmpty) {
        final abs = p.normalize(p.join(root, rel));
        // 删除整个 @token 范围，光标前移到起点，附件 chip 走既有拖入管线。
        final next = text.replaceRange(start, cursor, '');
        _controller.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: start),
        );
        panelSetState(() => _mention = null);
        scheduleMicrotask(() {
          if (!mounted) return;
          unawaited(_addDroppedPaths(<String>[abs]));
        });
        return;
      }
    }
    final next = text.replaceRange(start, cursor, candidate.insertText);
    _controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(
        offset: start + candidate.insertText.length,
      ),
    );
  }

  void _onChatScroll() {
    if (!_chatScrollCtl.hasClients) return;
    final pos = _chatScrollCtl.position;
    _showJumpToBottom.value = showJumpToBottomForTest(
      pos.maxScrollExtent,
      pos.pixels,
    );
  }

  void _jumpToChatBottom() {
    if (!_chatScrollCtl.hasClients) return;
    _chatScrollCtl.animateTo(
      _chatScrollCtl.position.maxScrollExtent,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  /// 用户自己发出消息时置位：下一条新消息必须滚到底，无视"上翻保护"
  /// 阈值。此前只有 600px 阈值一条路——上翻状态下发消息，新气泡追加在
  /// 视野外，用户看到的是"发出去了没反应/还是旧对话"（真机复现：一轮
  /// 长回复把列表撑高后连发两条，界面始终停在第一轮）。
  bool _forceScrollOnNextGrow = false;

  void _maybeAutoScrollChat(int count, String lastMessageId) {
    final grew =
        count > _chatLastCount ||
        (count > 0 &&
            lastMessageId != _chatLastMessageId &&
            _chatLastCount > 0);
    _chatLastCount = count;
    _chatLastMessageId = lastMessageId;
    if (!grew) return;
    final force = _forceScrollOnNextGrow;
    _forceScrollOnNextGrow = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScrollCtl.hasClients) return;
      final pos = _chatScrollCtl.position;
      if (!shouldScrollChatToBottomForTest(
        pos.maxScrollExtent,
        pos.pixels,
        force: force,
      )) {
        return;
      }
      _chatScrollCtl.jumpTo(pos.maxScrollExtent);
    });
  }

  /// R20-E6：滚底触发从 itemBuilder 移到 chats 监听——此前在 build 内
  /// 改写实例字段（build 副作用）且依赖末条消息被构建；末条不在构建缓存
  /// 区（用户上翻/列表长）时新消息永不触发滚底。现挂 ChatStore 监听，
  /// 通知即按活动会话消息数与末条 id 判定，与构建解耦。
  ChatStore? _chatsListen;

  /// F2：跨会话检索命中消息的定位标记——切到命中会话后，消息列表按该
  /// id 滚到可视区并高亮（定位完成或切换会话后由 build 链路自然失效，
  /// 再次命中同一 id 时先置空再置位以重触发）。
  String? _locateMessageId;

  void _locateChatMessage(String messageId) {
    // 同 id 二次命中：先置空、下一帧再置位，保证定位子树重建并重新滚动。
    if (_locateMessageId == messageId) {
      setState(() => _locateMessageId = null);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() => _locateMessageId = messageId);
      });
      return;
    }
    setState(() => _locateMessageId = messageId);
  }

  void _onChatsChanged() {
    final s = _chatsListen?.active;
    unawaited(_conversationTasks.syncSession(s?.id ?? ''));
    // 切换会话：列表内容整体替换，旧会话的上翻状态不作数（新列表首帧
    // 在底部），浮钮立即收起，等新列表滚动后再按真实位置判定。
    if (s?.id != _jumpBottomSessionId) {
      _jumpBottomSessionId = s?.id;
      _showJumpToBottom.value = false;
    }
    if (s == null) return;
    _maybeAutoScrollChat(
      s.messages.length,
      s.messages.isEmpty ? '' : s.messages.last.id,
    );
  }

  /// D2：runner 结构态签名——runner 是单一 ChangeNotifier，流式期间每
  /// delta notifyListeners。面板 build 不再直接监听 runner（否则每个
  /// delta 整面板重建、全部气泡 MarkdownBody 重解析）；改挂本监听：仅当
  /// "结构态"（运行中/压缩态/模式/压缩用量角标）变化才 setState，流式
  /// delta 静默丢弃。流式内容本身由尾块子树 `_StreamingTailSlot` 内的
  /// 独立 AnimatedBuilder(runner) 消费（只重建尾块）。
  String _runnerStructureSig = '';
  int _pendingInteractionSig = 0;

  void _onApprovalChanged() {
    final runner = _runner;
    if (runner == null) return;
    final approvals = runner.approvals;
    final total =
        approvals.pendingApprovalGroupSize +
        (approvals.pendingQuestion != null ? 1 : 0);
    final appeared = total > 0 && _pendingInteractionSig == 0;
    _pendingInteractionSig = total;
    if (!appeared || !mounted) return;
    // 审批/提问卡随对话流滚动：新卡出现后滚到底保证可见（用户在
    // 底部附近时），上翻历史时不打断。审批卡不再固定占高，故需此
    // 显式滚底——runner 结构态监听不含 approvals 的每次变更。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScrollCtl.hasClients) return;
      final pos = _chatScrollCtl.position;
      if (pos.maxScrollExtent - pos.pixels > 600) return;
      _chatScrollCtl.jumpTo(pos.maxScrollExtent);
    });
  }

  void _onRunnerStructureChanged() {
    final runner = _runner;
    if (runner == null) return;
    final sid = _chatsListen?.active?.id ?? '';
    final sig =
        '${runner.running}'
        '|${runner.isSessionRunning(sid)}'
        '|${runner.compactingOf(sid)}'
        '|${runner.modeOfSession(sid)}'
        '|${runner.lastTokensBeforeOf(sid)}'
        '|${runner.lastTokensAfterOf(sid)}';
    if (sig == _runnerStructureSig) return;
    // 首次登记为基线快照（didChangeDependencies 建装期），不触发重建。
    final isBaseline = _runnerStructureSig.isEmpty;
    _runnerStructureSig = sig;
    if (isBaseline || !mounted) return;
    panelSetState(() {});
  }

  AgentRunner? _runner;
  int _consumedAiFixNonce = 0;
  OverlayEntry? _noProjectTipEntry;

  /// B2：Watch 模式服务（开关开启且已开项目时挂载，随项目切换重建）。
  WatchModeService? _watchMode;
  String? _watchModeRoot;

  /// R-AIFLAG-PERWINDOW：宿主窗口态缓存——运行标记按窗口实例落位，
  /// 不再写跨窗口共享的静态字段。
  _IdeShellState? _hostShell;

  /// extension 分域拆分桥接：State.setState 标注 @protected，extension
  /// 成员调用会触发 invalid_use_of_protected_member；分域 part 统一经
  /// 此公开入口刷新 UI（与 setState 行为一致）。
  // ignore: invalid_use_of_protected_member
  void panelSetState(VoidCallback fn) => setState(fn);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _hostShell ??= _IdeShellState.maybeOf(context);
    // @ 提及路径候选语料：maybeOf——无 WorkspaceScope 的宿主
    //（测试/独立面板）不弹路径候选，仅 chip 模式。
    _workspace = WorkspaceScope.maybeOf(context);
    // R20-E6：挂/换 chats 监听（滚底触发与构建解耦）。
    final chats = ChatScope.maybeOf(context);
    if (!identical(chats, _chatsListen)) {
      _chatsListen?.removeListener(_onChatsChanged);
      _chatsListen = chats;
      _chatsListen?.addListener(_onChatsChanged);
    }
    unawaited(
      _conversationTasks.sync(
        sessionId: chats?.active?.id ?? '',
        rootPath: WorkspaceScope.maybeOf(context)?.rootPath ?? '',
      ),
    );
    // A19：runner 创建与每轮同步（loadSettings/watch）从 build 内的
    // _agentOf 上移至此——此前每次 build 都 loadSettings、经
    // _syncWatchMode 检查 watcher（root null↔非 null 摆动时反复
    // start/stop 文件监听）。依赖变化时才触发，频次受控。
    final runner = _runner ??= _createRunner(context);
    runner.loadSettings(SettingsScope.of(context));
    _syncWatchMode(context);
    // 语音听写入口的诚实态：后台探测本机 whisper CLI（一次，结果进程内
    // 缓存），未安装时麦克风键置灰 + 安装引导，而非可点但必失败。
    _probeWhisperOnce();
  }

  /// 粘贴/拖入的图片（data URL），仅当模型 supportsVision 时发送。
  final List<_PendingImage> _images = [];

  /// 拖入的文件/文件夹引用（显示在图片行下方）。
  final List<_PendingAttachment> _attachments = [];
  bool _draggingComposer = false;
  static const int _inlineTextLimit = 32 * 1024;

  // 规则2 #1：语音听写（seam/编排/纯函数见 ui/voice_dictation.dart）。
  // 懒构造：首次点麦克风才建 recorder，不拖累常规启动。
  VoiceDictation? _voice;
  VoiceDictation get _voiceDictation => _voice ??= VoiceDictation();

  /// whisper CLI 本机可用性（语音听写的"诚实态"）：null=未探测/探测中，
  /// true=可转写，false=本机未装 whisper——麦克风键置灰并给安装引导，
  /// 不再显示一个「点了也必失败」的入口。面板首次挂载时后台探测一次
  /// （结果在 VoiceInput 侧按进程缓存，切会话不重复起进程）。
  bool? _whisperAvailable;
  bool _whisperProbed = false;

  void _probeWhisperOnce() {
    if (_whisperProbed) return;
    _whisperProbed = true;
    // ignore: discarded_futures
    VoiceInput.isWhisperAvailable().then((ok) {
      if (!mounted) return;
      setState(() => _whisperAvailable = ok);
    });
  }

  /// 录音计时：录音中每 500ms 重建一次输入区，麦克风旁显示 mm:ss；
  /// 停止/取消/转写即停表（与 gemini-cli/系统录音机同款反馈）。
  Timer? _voiceTicker;
  DateTime? _voiceStartedAt;
  // 计时文本独立通知源（D1）：此前每 500ms 整面板 setState 重建消息区。
  // 计时显示改为 ValueListenableBuilder 只重建文本节点，面板构建不变。
  final ValueNotifier<int> _voiceElapsedTick = ValueNotifier<int>(0);
  // merge 身份缓存：build 内新建 Listenable.merge 每次重建都取消/重订阅，
  // 与会话选择器（composer 身份缓存）同口径按 listenable 身份缓存。
  Listenable? _cachedOuterMerge;
  Listenable? _cachedInnerMerge;

  /// 当前录音时长（未录音为 null）。
  Duration? get _voiceElapsed {
    final at = _voiceStartedAt;
    if (at == null || !_voiceDictation.recording) return null;
    return DateTime.now().difference(at);
  }

  void _startVoiceTicker() {
    _voiceTicker?.cancel();
    _voiceTicker = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted || !_voiceDictation.recording) {
        _stopVoiceTicker();
        return;
      }
      _voiceElapsedTick.value++;
    });
  }

  void _stopVoiceTicker() {
    _voiceTicker?.cancel();
    _voiceTicker = null;
    _voiceStartedAt = null;
    _voiceElapsedTick.value = 0;
  }

  /// merge 身份缓存获取：同一对 listenable 复用同一 merge 实例。
  Listenable _outerMerge(ChatStore chats, AgentRunner runner) {
    return _cachedOuterMerge ??= Listenable.merge([chats, runner.approvals]);
  }

  Listenable _innerMerge(Listenable a, Listenable b) {
    return _cachedInnerMerge ??= Listenable.merge([a, b]);
  }

  /// 切换听写：开始/停止录音，停止后转写并把文本追加进输入框；
  /// 失败（权限/whisper 不可用）走 SnackBar 友好提示，不阻塞输入。
  Future<void> _toggleVoiceInput() async {
    final dictation = _voiceDictation;
    // 开始录音前先确认本机 whisper CLI 可用：没装就当场给安装引导，
    // 不进入录音态——避免"录完 30 秒才告诉你没装 whisper"的废体验
    // （也是麦克风键置灰态的统一点击行为）。
    if (!dictation.recording && !dictation.transcribing) {
      bool available;
      try {
        available = _whisperAvailable ?? await VoiceInput.isWhisperAvailable();
      } catch (_) {
        available = false; // 探测本身异常：按不可用处理（fail-closed）
      }
      if (!mounted) return;
      _whisperAvailable = available;
      if (!available) {
        await _showWhisperInstallGuide();
        return;
      }
    }
    final (bool, String) outcome;
    try {
      outcome = await dictation.toggle();
    } catch (e) {
      // 录音/转写链路抛错（平台通道异常等）兜底提示，不静默失败——
      // "失败了也没有提示"反馈的兜底路径（原路径只有控制台报错）。
      if (!mounted) return;
      _stopVoiceTicker();
      setState(() {});
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('语音听写失败：$e')));
      return;
    }
    if (!mounted) return;
    if (dictation.recording) {
      _voiceStartedAt = DateTime.now();
      _startVoiceTicker();
    } else {
      _stopVoiceTicker();
    }
    setState(() {});
    final hint = applyVoiceTranscript(_controller, outcome);
    if (hint != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(hint)));
    }
  }

  /// 取消听写：丢弃录音不转写（与"停止即转写"区分的明确取消入口）。
  Future<void> _cancelVoiceInput() async {
    final dictation = _voiceDictation;
    final cancelled = await dictation.cancel();
    if (!mounted) return;
    _stopVoiceTicker();
    setState(() {});
    if (cancelled && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已取消语音输入（未转写）')));
    }
  }

  /// 本机未安装 whisper CLI 时的安装引导弹窗：说明为什么语音听写不可用
  /// 与两种安装方式（openai-whisper / faster-whisper），装完重启生效。
  Future<void> _showWhisperInstallGuide() async {
    await _showCodexConfirmDialog(
      context: context,
      title: '本机未安装 whisper，语音听写不可用',
      message:
          '语音听写依赖本机 whisper / faster-whisper 命令行工具，'
          '当前未检测到，因此无法录音转写。安装任选其一：\n\n'
          '1. pip install -U openai-whisper（提供 whisper 命令）\n'
          '2. pip install -U faster-whisper（提供 faster-whisper 命令）\n\n'
          '安装完成后重启本 IDE 即可使用麦克风听写；'
          '未安装期间改用键盘输入不受影响。',
      confirmLabel: '知道了',
    );
  }

  @override
  void dispose() {
    _cancelNativeShortcut?.call();
    _cancelNativeShortcut = null;
    EditorSelectionBridge.release(_addSelectionToChat);
    _chatScrollCtl.removeListener(_onChatScroll);
    _chatScrollCtl.dispose();
    _showJumpToBottom.dispose();
    _conversationTasks.dispose();
    _stopVoiceTicker();
    _voiceElapsedTick.dispose();
    // 第6轮-D1：摘除此处重复 dispose——record 包 dispose 非幂等保护，
    // 下方 null 守卫的一次性释放才是唯一收口（重复 dispose 会二次删临时
    // 目录/关 recorder）。
    _hideNoProjectTip();
    _watchMode?.dispose();
    _watchMode = null;
    _chatsListen?.removeListener(_onChatsChanged);
    _runner?.removeListener(_syncAiRunningFlag);
    _runner?.removeListener(_onRunnerStructureChanged);
    _runner?.approvals.removeListener(_onApprovalChanged);
    if (_runner != null) {
      // F7：shutdown 完成后显式清运行标记——面板卸载后 removeListener 不再
      // 收状态，若 shutdown 期间 flag 停在 true，窗口实例 _aiRunnerRunning 永挂，
      // guardAiRunning 会永久拦截切项目/关窗。
      // R-AIFLAG-PERWINDOW：只清本窗口实例标记，不影响并行窗口。
      final host = _hostShell;
      unawaited(
        _runner!.shutdown().then((_) => host?._setAiRunnerRunning(false)),
      );
    }
    _controller.removeListener(_onComposerTextChanged);
    _focusNode.removeListener(_onComposerFocusChanged);
    _controller.dispose();
    _focusNode.dispose();
    // 规则2 #1：听写句柄随面板释放（录音中即停，临时音频清）。
    final voice = _voice;
    if (voice != null) {
      // ignore: discarded_futures
      voice.dispose();
      _voice = null;
    }
    // 切页已改为叠层保活，正常不会走到这里。
    // 若极端情况下面板被卸载，Runner 会统一取消模型与命令进程。
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _AiPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Problems 面板“AI 修复”下发后自动发送一次。
    if (widget.aiFixPrompt != null &&
        widget.aiFixPrompt!.isNotEmpty &&
        widget.aiFixNonce != _consumedAiFixNonce &&
        widget.aiFixNonce != 0) {
      _consumedAiFixNonce = widget.aiFixNonce;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _controller.text = widget.aiFixPrompt!;
        _sendMessage();
      });
    }
  }

  bool get _isMac => Platform.isMacOS;
  String get _sendHint => _isMac ? '⌘ + Enter 发送' : 'Ctrl + Enter 发送';

  void _hideNoProjectTip() {
    try {
      _noProjectTipEntry?.remove();
    } catch (_) {}
    _noProjectTipEntry = null;
  }

  /// 未打开项目时点击输入区：输入框上方弹出提示气泡，点击其它地方/3s 后自动消失。
  void _showNoProjectTip() {
    if (_noProjectTipEntry != null || !mounted) return;
    // 第6轮-D15：Overlay 判空——宿主环境无 Overlay 时 of() 返回 null，
    // 未判空即用会抛（移植到无 Material 宿主/测试环境）。
    final overlayState = Overlay.maybeOf(context);
    if (overlayState == null) return;
    final renderBox =
        _composerKey.currentContext?.findRenderObject() as RenderBox?;
    if (renderBox == null || !renderBox.attached) return;
    final colors = IdeColors.of(context);
    Offset offset;
    try {
      offset = renderBox.localToGlobal(Offset.zero);
    } catch (_) {
      return;
    }
    final size = renderBox.size;
    final showAbove = offset.dy > 180;
    final bubble = Material(
      color: Colors.transparent,
      child: Container(
        constraints: BoxConstraints(maxWidth: size.width - 24),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: colors.panelElevated,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: colors.borderStrong),
          boxShadow: [
            BoxShadow(
              color: colors.shadow,
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.folder_open_rounded, size: 15, color: colors.accent),
                const SizedBox(width: 6),
                Text(
                  '先打开项目，再开始对话',
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '对话会保存在项目的 .my_ide/chats 下',
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 12,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 8),
            GestureDetector(
              onTap: () {
                _hideNoProjectTip();
                context
                    .findAncestorStateOfType<_IdeShellState>()
                    ?._pickAndOpenFolderGuarded();
              },
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: colors.accent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '打开项目',
                  style: TextStyle(
                    color: colors.sendIcon,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    _noProjectTipEntry = OverlayEntry(
      builder: (_) => Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _hideNoProjectTip,
              child: const SizedBox.expand(),
            ),
          ),
          // F22：CompositedTransformFollower 实时跟随 composer——窗口
          // resize/面板拖宽后气泡不漂移（此前为插入时坐标快照）。
          CompositedTransformFollower(
            link: _noProjectTipLink,
            showWhenUnlinked: false,
            targetAnchor: showAbove
                ? Alignment.topCenter
                : Alignment.bottomCenter,
            followerAnchor: showAbove
                ? Alignment.bottomCenter
                : Alignment.topCenter,
            offset: showAbove ? const Offset(12, -6) : const Offset(12, 6),
            child: bubble,
          ),
        ],
      ),
    );
    overlayState.insert(_noProjectTipEntry!);
    // 3s 后自动消失，避免一直挡着。
    // A5-9：闭包捕获本条 entry 做归属校验——期间隐藏后重开的新气泡
    // 不被旧定时误杀（此前只查 mounted，重开的气泡被提前关掉）。
    final entry = _noProjectTipEntry;
    Future.delayed(const Duration(seconds: 3), () {
      if (mounted &&
          _noProjectTipEntry != null &&
          identical(_noProjectTipEntry, entry)) {
        _hideNoProjectTip();
      }
    });
  }

  String _formatDiagnostics(String path, List<IdeDiagnostic> list) {
    final buf = StringBuffer('$path 共 ${list.length} 条诊断：\n');
    for (final d in list.take(50)) {
      buf.writeln(
        '- L${d.displayLine}:${d.displayColumn} [${d.severity.name}] ${d.message}',
      );
    }
    return buf.toString().trimRight();
  }

  /// A19：build 只读——didChangeDependencies 已先于 build 建好 runner
  /// 并完成 loadSettings/watch 同步（副作用移出 build）。
  AgentRunner _agentOf(BuildContext context) {
    return _runner ??= _createRunner(context);
  }

  AgentRunner _createRunner(BuildContext context) {
    {
      // B4：桌面发起的回合与 IM 面板同源转发——主聊天同步路径（无 async
      // gap）直接以 context 取总线构造 tap，delta/step/status 经 WS 事件
      // 总线转发到手机端。
      final mobileTap = MobileRunnerEventTap(
        MobileBridgeScope.maybeOf(context)?.events,
      );
      _runner = AgentRunner(
        chats: ChatScope.of(context),
        checkpoints: CheckpointScope.of(context),
        onFilesTouched: (paths) {
          // 写/删/命令后刷新资源管理器，并驱动已打开编辑器重读磁盘。
          if (context.mounted) {
            WorkspaceScope.of(context).notifyExternalChanges(paths);
          }
        },
        // 读文件跟随打开（用户口径「新增 agent 读哪个打开哪个」）：只读
        // 命中文件后以预览位打开——不堆正式 tab、不抢焦点；已在编辑器里
        // 打开的同一个文件不再重复触发（避免每次重读都改预览位）。
        onFileRead: (absPath) {
          if (!context.mounted) return;
          final ws = WorkspaceScope.of(context);
          if (ws.tabs.any((t) => t.path == absPath)) return;
          ws.openFile(absPath, transient: true);
        },
        // Agent 写入目标若在编辑器里有未保存缓冲，强制人工确认（S1）。
        fileDirtyCheck: (absPath) {
          if (!context.mounted) return false;
          return WorkspaceScope.of(context).isDirty(absPath);
        },
        readDiagnostics: (path) async {
          if (!context.mounted) return '诊断服务不可用';
          final store = DiagnosticsScope.of(context);
          final root = WorkspaceScope.of(context).rootPath;
          if (path != null && path.isNotEmpty) {
            final abs = root == null
                ? path
                : p.normalize(p.isAbsolute(path) ? path : p.join(root, path));
            final list = store.diagnosticsOf(abs);
            if (list.isEmpty) return '$path：暂无诊断';
            return _formatDiagnostics(path, list);
          }
          final all = store.allDiagnostics;
          if (all.isEmpty) return '暂无诊断';
          final buf = StringBuffer('全部诊断 ${all.length} 条：\n');
          for (final d in all.take(50)) {
            final rel = root != null && p.isWithin(root, d.filePath)
                ? p.relative(d.filePath, from: root)
                : d.filePath;
            buf.writeln(
              '- $rel:${d.displayLine}:${d.displayColumn} [${d.severity.name}] ${d.message}',
            );
          }
          return buf.toString().trimRight();
        },
        // R1-Ex E6：lsp_hover 接线 LspClient——此前 readHover 从未注入，
        // lsp_hover 恒回桩文案（工具等于不存在）。与 readDiagnostics 同
        // 注入点、与 lsp_definition/lsp_references 同链路（DefinitionService
        // 按扩展名找 server → clientFor → LspClient.hover）；失败/无结果
        // 回退可读文案，不抛错（hover() 本身已吞异常返 null）。
        readHover: (args) async {
          if (!context.mounted) return 'lsp_hover 不可用：编辑器上下文已失效';
          final rel = '${args['path'] ?? ''}'.trim();
          final line = (args['line'] as num?)?.toInt() ?? 0;
          final character = (args['character'] as num?)?.toInt() ?? 0;
          if (rel.isEmpty) return 'lsp_hover 失败：path 不能为空';
          final root = WorkspaceScope.of(context).rootPath;
          final abs = root == null || p.isAbsolute(rel)
              ? p.normalize(rel)
              : p.normalize(p.join(root, rel));
          try {
            final spec = DefinitionService.instance.specForExtension(
              p.extension(abs).toLowerCase(),
            );
            if (spec == null) return '该文件类型无语言服务器：$rel';
            final client = await DefinitionService.instance.clientFor(
              rootPath: root ?? p.dirname(abs),
              spec: spec,
            );
            if (client == null) {
              return DefinitionService.instance.lastStartError ??
                  '语言服务器不可用，可改用 read_file 查看';
            }
            final text = await client.hover(
              filePath: abs,
              line: line,
              character: character,
            );
            return text ?? '无 hover 信息：$rel:$line:$character';
          } catch (e) {
            return 'lsp_hover 失败：$e';
          }
        },
        // 三个回合事件回调接到 tap（与 IM 面板 _prepareConnection 同构）。
        onStreamDelta: mobileTap.onDelta,
        onToolStep: mobileTap.onStep,
        onTurnStatus: mobileTap.onStatus,
      );
      // Runner 状态同步给窗口关闭拦截：UI 可丢，但运行标记不能丢。
      _runner!.addListener(_syncAiRunningFlag);
      // D2：结构态监听（见 _onRunnerStructureChanged）——面板 build 的
      // Listenable.merge 不再含裸 runner，流式 delta 不再整面板重建。
      _runner!.addListener(_onRunnerStructureChanged);
      _runner!.approvals.addListener(_onApprovalChanged);
      _syncAiRunningFlag();
      _onRunnerStructureChanged();
    }
    // A19：loadSettings/_syncWatchMode 已上移 didChangeDependencies。
    return _runner!;
  }

  /// B2：Watch 模式桥接——开关开启且已开项目时监听工作区文件内的
  /// AI!/AI? 注释触发：在途会话入队追问；空闲会话复用 _sendMessage
  /// 全链路（provider/model/WS 转发/落盘同源）直接发起一轮。
  /// B1：项目未打开（root null）或 Agent 未配置（无启用中的
  /// provider/model）均不触发——入站请求无模型可跑，且 _sendMessage 的
  /// 空配置提示对自动触发是噪音；开关门禁收敛到
  /// WatchAiComment.shouldStartWatcher 纯函数（关闭即零触发）。
  void _syncWatchMode(BuildContext context) {
    final settings = SettingsScope.of(context);
    final root = WorkspaceScope.of(context).rootPath;
    // B1：root null 与开关关闭同分支摘除 watcher；合并判定使 root 在
    // return 后提升为 String（WatchModeService 要求非空）。
    if (root == null ||
        !WatchAiComment.shouldStartWatcher(
          enabled: settings.agentWatchMode,
          rootPath: root,
        )) {
      _watchMode?.dispose();
      _watchMode = null;
      _watchModeRoot = null;
      return;
    }
    if (_watchMode != null && _watchModeRoot == root) return;
    _watchMode?.dispose();
    _watchMode = WatchModeService(
      rootPath: root,
      onTrigger: (t) {
        if (!mounted) return;
        // B1：Agent 未配置时不触发（读取时判定，配置后保存即生效）。
        if (_resolveProvider(settings) == null) return;
        final runner = _runner;
        final sid = ChatScope.of(context).active?.id;
        // B1：按触发语义钉会话模式——AI!（edit）走 Agent 可写；AI?（ask）
        // 走 Plan 只读（复用现有 Plan 门禁：写类工具 Runner 层拒绝）。
        // 有活动会话写会话桶（不影响并行会话）；无活动会话且 Runner 空闲
        // 时才全局切换（新会话入站前 _sendMessage 会 newChat 继承全局）；
        // 无活动会话但有并行会话在途时不动全局（setMode('') 会清桶，
        // 避免波及在途只读闸）。
        if (runner != null) {
          final wantMode = t.sessionModeIntent == 'ask'
              ? AgentMode.plan
              : AgentMode.agent;
          if (sid != null) {
            runner.setMode(wantMode, sessionId: sid);
          } else if (!runner.running) {
            runner.setMode(wantMode);
          }
        }
        if (runner != null && sid != null && runner.isSessionRunning(sid)) {
          // 在途：入队追问，轮末 drain 消费。
          runner.queueMessage(t.queuedText(), sessionId: sid);
          return;
        }
        // 空闲：走发送全链路（输入框填入触发文本后发送）。
        _controller.text = t.queuedText();
        unawaited(_sendMessage());
      },
    );
    _watchModeRoot = root;
    _watchMode!.start();
  }

  void _syncAiRunningFlag() {
    // R-AIFLAG-PERWINDOW：标记写本窗口实例（宿主缓存未建立时跳过）。
    final host = _hostShell;
    if (host != null) {
      host._setAiRunnerRunning(_runner?.running == true);
    }
  }

  /// B12：Prompt 一键增强——草稿 + AGENTS.md 摘要发当前模型改写并替换
  /// 草稿，成功后可一键撤销（原草稿快照保留）。不带 tools（不触发任何
  /// 文件/命令工具）；复用 client 既有重试与超时预算（整体 60s 兜底）；
  /// 失败 toast 且草稿不动；空草稿由按钮禁用态拦截。
  Future<void> _enhancePrompt({
    required AgentRunner runner,
    required AiProviderConfig? provider,
    required AiModelOption? model,
    required String? rootPath,
  }) async {
    if (_enhancing) return;
    final draft = _controller.text.trim();
    if (draft.isEmpty || provider == null || model == null) return;
    final prevDraft = _controller.text;
    // 新一次增强开始即清掉上一次的撤销快照：期间用户可能已编辑过草稿，
    // 旧快照仍挂在 chip 上，点「撤销」会把新内容换回更早的文本。
    setState(() {
      _enhancing = true;
      _undoDraft = null;
    });
    try {
      var rules = '';
      try {
        rules = await loadRules(rootPath, changedFiles: const []);
      } catch (_) {}
      // AGENTS.md 摘要只取头部（项目约定参考，非全文回灌）；
      // rune 级截断统一走 clipRunes（S3-6 口径，防 emoji 拦腰截断）。
      final trimmedRules = rules.trim();
      final rulesDigest = trimmedRules.isEmpty
          ? ''
          : trimmedRules.length > 1200
          ? '${clipRunes(trimmedRules, 1200)}…'
          : trimmedRules;
      final system =
          '你是提示词优化助手。把用户给出的请求改写为更清晰、具体、可执行的中文提示词：'
          '补全可推断的目标与验收口径，不臆造需求，不添加无关要求，直接输出改写后的提示词正文（不要解释、不要前后缀）。'
          '${rulesDigest.isEmpty ? '' : '\n项目约定参考（仅用于让改写贴合项目语境，不得原样照抄整段）：\n$rulesDigest'}';
      final user = '请改写以下请求为高质量提示词，直接输出正文：\n\n$draft';
      final client = AgentClient();
      // D1：try/finally 统一释放 client（内含 http.Client 连接池）——
      // 流消费中途 !mounted 提前 return、60s timeout 抛出、空结果提前
      // return 与正常完成四条路径都必须 dispose（version_panel 同口径），
      // 否则每次点增强泄漏一个连接池。
      try {
        final buf = StringBuffer();
        final stream = client
            .streamChat(
              provider: provider,
              model: model,
              messages: [
                {'role': 'system', 'content': system},
                {'role': 'user', 'content': user},
              ],
              sessionId: 'b12-enhance',
            )
            .timeout(const Duration(seconds: 60));
        await for (final ev in stream) {
          if (!mounted) return;
          if ((ev.content ?? '').isNotEmpty) buf.write(ev.content);
          if (ev.done) break;
        }
        final enhanced = buf.toString().trim();
        if (!mounted) return;
        if (enhanced.isEmpty) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('增强结果为空，草稿未改动')));
          return;
        }
        setState(() {
          _undoDraft = prevDraft;
          _controller.text = enhanced;
          _controller.selection = TextSelection.collapsed(
            offset: enhanced.length,
          );
        });
        _focusNode.requestFocus();
      } finally {
        try {
          client.dispose();
        } catch (_) {}
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('增强失败，草稿未改动')));
    } finally {
      if (mounted) setState(() => _enhancing = false);
    }
  }

  /// B12：撤销增强——还原增强前草稿。
  void _undoEnhancePrompt() {
    final prev = _undoDraft;
    if (prev == null) return;
    setState(() {
      _undoDraft = null;
      _controller.text = prev;
      _controller.selection = TextSelection.collapsed(offset: prev.length);
    });
    _focusNode.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final t = AppStrings.of(context);
    final chats = ChatScope.of(context);
    final workspace = WorkspaceScope.of(context);

    final runner = _agentOf(context);

    // 第6轮-D3：设置/工作区改为只读直取（不监听）——其变化（provider 卡
    // 400ms 防抖、远控凭证 300ms、agent 滑杆、workspace 粗通知）只重建
    // 头部/输入区（内层 ListenableBuilder），消息气泡列表不随之全量
    // 重建 + Markdown 重解析（此前 AnimatedBuilder.merge 含 settings/
    // workspace，任一设置写即整面板重建）。
    final settingsScope = SettingsScope.of(context);
    final workspaceScope = workspace;
    return AnimatedBuilder(
      // D2：外层不再监听裸 runner——流式 delta 期间只有尾块子树
      // （_StreamingTailSlot 内 AnimatedBuilder(runner)）重建，气泡列表/
      // 头部/输入区不随 delta 重建。runner 的结构态变化（开始/结束运行、
      // 压缩、模式切换）经 _onRunnerStructureChanged 显式 setState；
      // 审批队列变化仍由 gate（runner.approvals）本监听覆盖。
      animation: _outerMerge(chats, runner),
      builder: (context, _) {
        final current = chats.active;
        final hasProject = workspace.hasWorkspace;
        // R5-01：多对话并行只锁当前在途对话，其它对话可照常编辑发送；
        // 同文件落盘由 AgentTools 文件锁串行，审批队列串行展示。
        final activeLocked =
            current != null && runner.isSessionRunning(current.id);
        final canCompose = hasProject && !activeLocked;
        // D1：拖拽回调可能在面板卸载后到达（拖拽进行中切页/关窗），
        // setState 前先判活——与本文件其余异步回调守卫口径一致。
        return DropTarget(
          onDragEntered: (_) {
            if (!mounted) return;
            setState(() => _draggingComposer = true);
          },
          onDragExited: (_) {
            if (!mounted) return;
            setState(() => _draggingComposer = false);
          },
          onDragDone: (details) async {
            if (!mounted) return;
            setState(() => _draggingComposer = false);
            if (!canCompose) return;
            await _onComposerDrop(details);
          },
          child: Stack(
            children: [
              GestureDetector(
                // 未打开项目时点对话区空白处也弹提示气泡：可点但有反馈，
                // 而不是点了什么都没发生显得怪。
                behavior: HitTestBehavior.translucent,
                onTap: hasProject ? null : _showNoProjectTip,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 第6轮-D3：头部（模式/模型/模板入口/项目态随设置变化）
                    // 与输入区（模板弹窗/模型名/语音可用性随设置变化）拆到
                    // 内层 ListenableBuilder——SettingsStore/Workspace 写
                    // 只重建这两段，气泡列表不动。
                    ListenableBuilder(
                      listenable: _innerMerge(settingsScope, workspaceScope),
                      builder: (context, _) {
                        final s = settingsScope;
                        final p = _resolveProvider(s);
                        final m = p == null ? null : _resolveModel(s, p);
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            ..._chatHeaderArea(
                              context: context,
                              colors: colors,
                              t: t,
                              chats: chats,
                              runner: runner,
                              workspace: workspaceScope,
                              current: current,
                              settings: s,
                              provider: p,
                              model: m,
                              hasProject: workspaceScope.hasWorkspace,
                              canCompose: canCompose,
                            ),
                          ],
                        );
                      },
                    ),
                    ..._chatMessagesArea(
                      context: context,
                      colors: colors,
                      t: t,
                      chats: chats,
                      runner: runner,
                      current: current,
                      hasProject: hasProject,
                      locateMessageId: _locateMessageId,
                    ),
                    ListenableBuilder(
                      listenable: _innerMerge(settingsScope, workspaceScope),
                      builder: (context, _) {
                        final s = settingsScope;
                        final p = _resolveProvider(s);
                        final m = p == null ? null : _resolveModel(s, p);
                        return _composerArea(
                          context: context,
                          colors: colors,
                          t: t,
                          runner: runner,
                          current: current,
                          provider: p,
                          model: m,
                          hasProject: workspaceScope.hasWorkspace,
                          canCompose: canCompose,
                          rootPath: workspaceScope.hasWorkspace
                              ? workspaceScope.rootPath
                              : null,
                        );
                      },
                    ),
                  ],
                ),
              ),
              // 应用内拖拽（文件树 Draggable）接收：与 desktop_drop 的系统文件
              // 拖入并存——Draggable<String> 的路径落到这里，复用拖入附件管线。
              Positioned.fill(
                child: DragTarget<String>(
                  onWillAcceptWithDetails: (d) => d.data.isNotEmpty,
                  onAcceptWithDetails: (d) {
                    if (!mounted || !canCompose) return;
                    unawaited(_addDroppedPaths(<String>[d.data]));
                  },
                  builder: (context, candidates, rejected) =>
                      const SizedBox.shrink(),
                ),
              ),
              if (_draggingComposer)
                Positioned.fill(
                  child: IgnorePointer(
                    child: ColoredBox(
                      color: colors.accent.withValues(alpha: 0.08),
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: colors.panel,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: colors.accent),
                          ),
                          child: Text(
                            '松开以添加图片 / 文件 / 文件夹',
                            style: TextStyle(
                              color: colors.textPrimary,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  // 第6轮-D4：providersRaw 引用缓存——每次 build 对全部 provider 做
  // fromJson（设置变更即全量 JSON 解析）；引用不变直接复用解析结果。
  Object? _providersCacheSource;
  List<AiProviderConfig>? _providersCache;

  AiProviderConfig? _resolveProvider(SettingsStore settings) {
    final raw = settings.providersRaw;
    if (!identical(raw, _providersCacheSource)) {
      _providersCacheSource = raw;
      _providersCache = raw.map((e) => AiProviderConfig.fromJson(e)).toList();
    }
    final providers = _providersCache ?? const <AiProviderConfig>[];
    if (providers.isEmpty) return null;
    final activeId = settings.activeProviderId;
    final activeModelId = settings.activeModelId;
    if (activeId != null) {
      for (final p in providers) {
        if (p.id != activeId) continue;
        // 仅在「明确选中了该供应商下已启用模型」时返回，不默认落到第一个。
        if (activeModelId != null &&
            p.models.any((m) => m.id == activeModelId && m.enabled)) {
          return p;
        }
        return null;
      }
    }
    return null;
  }

  AiModelOption? _resolveModel(
    SettingsStore settings,
    AiProviderConfig provider,
  ) {
    final activeId = settings.activeModelId;
    if (activeId == null) return null;
    for (final m in provider.models) {
      if (m.id == activeId && m.enabled) return m;
    }
    return null;
  }

  /// 发送 / 中断续跑 / 回退重发被「无可用模型」拦截时的精确原因文案。
  /// 选择有效返回 null；与 [_resolveProvider]/[_resolveModel] 的 null 口径
  /// 对应，但能区分「供应商/模型已被删除」「模型被停用」「尚未选择」。
  String? _activeSelectionBlockedHint(SettingsStore settings) {
    final providers = settings.providersRaw;
    final issue = diagnoseActiveSelection(
      providers,
      settings.activeProviderId,
      settings.activeModelId,
    );
    if (issue == ActiveSelectionIssue.valid) return null;
    return activeSelectionHintMessage(
      issue,
      hasAnyProvider: providers.isNotEmpty,
    );
  }
}
