part of 'ide_shell.dart';

/// 对话流最底部「已更改 xxx」行（用户口径：每改一个文件追加一行）。
///
/// Trae 式只读 diff：点任意一行即可在原地展开该文件的 unified diff
/// （只读，不带回退气泡），再点收起。diff 不落进会话 JSON——展开时按
/// 当前轮最新 checkpoint 版本 id 现算（`CheckpointStore.lineDiff`），
/// 历史轮次同理，旧会话不需要迁移。
///
/// 只报本轮、按发生顺序；超过 [shownMax] 条时前面折成「另有 N 个」。
class ChangedFilesFooter extends StatefulWidget {
  const ChangedFilesFooter({
    super.key,
    required this.paths,
    this.versionId,
    this.turnStartedAt,
    this.shownMax = 4,
  });

  /// 本轮已更改文件的展示路径（工作区内收敛为相对路径）。
  final List<String> paths;

  /// 指定版本 id（历史轮次用 afterVersionId）；空则取 store 最新版本。
  final String? versionId;

  /// 本轮起始时间：传给 lineDiffForTurn 作跨轮硬边界，防止本轮净零写时
  /// 回溯到上一轮同文件 diff。历史轮次（versionId 已固定）可不传。
  final DateTime? turnStartedAt;

  final int shownMax;

  @override
  State<ChangedFilesFooter> createState() => _ChangedFilesFooterState();
}

class _ChangedFilesFooterState extends State<ChangedFilesFooter> {
  /// path → diff（null = 加载中/失败，见 _error）。
  final Map<String, String?> _diffs = {};
  final Set<String> _expanded = {};
  final Set<String> _loading = {};
  final Map<String, String> _errors = {};

  /// 每个 path 的加载代次：store 连续变更会触发多次并发 _load，只有最新一次
  /// 允许落状态，避免旧请求晚返回覆盖新 diff（乱序竞态）。
  final Map<String, int> _loadGen = {};

  Future<void> _toggle(String path) async {
    if (_expanded.contains(path)) {
      setState(() => _expanded.remove(path));
      return;
    }
    setState(() => _expanded.add(path));
    if (_diffs.containsKey(path) || _loading.contains(path)) return;
    await _load(path);
  }

  /// 取一次差异（展开、版本库变更后补算共用）。
  Future<void> _load(String path) async {
    final gen = (_loadGen[path] ?? 0) + 1;
    _loadGen[path] = gen;
    final store = CheckpointScope.maybeOf(context);
    if (store == null) {
      if (!mounted || _loadGen[path] != gen) return;
      setState(() => _errors[path] = '当前环境没有版本库，无法显示差异');
      return;
    }
    // 最新节点是 `checkpoints.first`（capture 以 insert(0) 追加，restore/
    // 回退也取 first 当最新）。此前取 last 拿到的是**最老**节点，对比它自己
    // 之前（prevId 为空）只能得到两行文件头——用户看到的"说改了却空白"。
    final versionId =
        widget.versionId ??
        (store.checkpoints.isEmpty ? null : store.checkpoints.first.id);
    if (versionId == null) {
      if (!mounted || _loadGen[path] != gen) return;
      setState(() => _errors[path] = '本轮还没有版本快照（改动刚落盘时可能延迟）');
      return;
    }
    setState(() {
      _loading.add(path);
      _errors.remove(path);
    });
    try {
      // 轮末 `ai-edit` 节点对末步已写过的文件是零差异，直接 lineDiff 只剩
      // 文件头；lineDiffForTurn 会回溯本轮 step 节点取回真实增删。
      // turnStartedAt 作跨轮硬边界：本轮净零写、没有新节点时也不会把上一轮
      // 同文件 diff 误当本轮。
      final diff = await store.lineDiffForTurn(
        versionId,
        path,
        since: widget.turnStartedAt,
      );
      if (!mounted || _loadGen[path] != gen) return;
      setState(() {
        _loading.remove(path);
        _diffs[path] = diff;
      });
    } catch (e) {
      if (!mounted || _loadGen[path] != gen) return;
      setState(() {
        _loading.remove(path);
        _errors[path] = '读取差异失败：$e';
      });
    }
  }

  /// 监听版本库：轮末节点落地/回退后重新取一次差异，避免"展开时快照还没
  /// 采集完"导致永久停在无内容状态。
  CheckpointStore? _store;
  String _storeSig = '';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = CheckpointScope.maybeOf(context);
    if (!identical(store, _store)) {
      _store?.removeListener(_onStoreChanged);
      _store = store;
      _store?.addListener(_onStoreChanged);
      _storeSig = _signatureOf(store);
    }
  }

  String _signatureOf(CheckpointStore? store) {
    if (store == null || store.checkpoints.isEmpty) return '0';
    return '${store.checkpoints.length}:${store.checkpoints.first.id}';
  }

  void _onStoreChanged() {
    final store = _store;
    if (store == null || !mounted) return;
    final sig = _signatureOf(store);
    if (sig == _storeSig) return;
    _storeSig = sig;
    // 只补算「已展开且还没有真实增删」的行，已取到内容的行不重算。
    final pending = <String>[
      for (final path in _expanded)
        if (_diffs[path] == null || !DiffView.hasChanges(_diffs[path]!)) path,
    ];
    if (pending.isEmpty) return;
    for (final path in pending) {
      _diffs.remove(path);
    }
    for (final path in pending) {
      _load(path);
    }
  }

  @override
  void dispose() {
    _store?.removeListener(_onStoreChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final total = widget.paths.length;
    final shown = total > widget.shownMax
        ? widget.paths.sublist(total - widget.shownMax)
        : widget.paths;
    final hidden = total - shown.length;
    final lineStyle = TextStyle(color: colors.textMuted, fontSize: 12);
    return Padding(
      key: const ValueKey('changedFilesFooter'),
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (hidden > 0)
            Padding(
              padding: const EdgeInsets.only(left: 18, bottom: 1),
              child: chatCopyableText(
                context,
                '另有 $hidden 个文件已更改',
                style: lineStyle,
                maxLines: 1,
              ),
            ),
          for (final path in shown) ...[
            _fileRow(context, colors, path, lineStyle),
            if (_expanded.contains(path)) _diffPane(context, colors, path),
          ],
        ],
      ),
    );
  }

  Widget _fileRow(
    BuildContext context,
    IdeColors colors,
    String path,
    TextStyle lineStyle,
  ) {
    final open = _expanded.contains(path);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: InkWell(
        onTap: () => _toggle(path),
        borderRadius: BorderRadius.circular(4),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(0, 1, 0, 1),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.edit_outlined, size: 12, color: colors.textMuted),
              const SizedBox(width: 4),
              Flexible(
                child: chatCopyableText(
                  context,
                  '已更改 $path',
                  style: lineStyle,
                  maxLines: 1,
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                open
                    ? Icons.keyboard_arrow_down_rounded
                    : Icons.keyboard_arrow_right_rounded,
                size: 13,
                // 只读入口：图标旁给一句说明，避免用户以为能像编辑器那样改。
                color: colors.textMuted,
                semanticLabel: open ? '收起差异（只读）' : '展开差异（只读）',
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _diffPane(BuildContext context, IdeColors colors, String path) {
    final loading = _loading.contains(path);
    final error = _errors[path];
    final diff = _diffs[path];
    Widget body;
    if (loading) {
      body = const SizedBox(
        height: 32,
        child: Center(
          child: SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    } else if (error != null) {
      body = Padding(
        padding: const EdgeInsets.all(8),
        child: Text(
          error,
          style: TextStyle(color: colors.textMuted, fontSize: 11),
        ),
      );
    } else if (diff == null || diff.isEmpty) {
      body = Padding(
        padding: const EdgeInsets.all(8),
        child: Text(
          '（该文件无文本差异：可能是新建/删除、二进制内容，或本轮快照还没采集完）',
          style: TextStyle(color: colors.textMuted, fontSize: 11),
        ),
      );
    } else {
      // 只读：不给 showRevertBubble/onRevertHunk，DiffView 只渲染带行号的
      // 增删行；高度封顶，内容多时面板内竖向滚动，不把对话流顶长。
      body = ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 240),
        child: DiffView(diff: diff, dense: true),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 2, 0, 6),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.panelElevated,
          border: Border.all(color: colors.border),
          borderRadius: BorderRadius.circular(6),
        ),
        child: ClipRRect(borderRadius: BorderRadius.circular(6), child: body),
      ),
    );
  }
}
