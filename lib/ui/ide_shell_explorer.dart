part of 'ide_shell.dart';

/// 搜索面板

/// H12 记忆查询（来源：Zed 1.10/1.11 查找面板重开带回上次查询）：
/// 面板重开（切侧栏/重建 widget）时恢复上次查询与大小写/全词/正则开关，
/// 非空查询自动重搜。进程内有效（重启归零，与 Zed find 会话口径一致）。
class SearchPanel extends StatefulWidget {
  const SearchPanel({super.key, required this.workspace});

  final WorkspaceController workspace;

  /// 上次查询（含三个匹配开关），重开时恢复。
  static String _memoryQuery = '';
  static bool _memoryCaseSensitive = false;
  static bool _memoryWholeWord = false;
  static bool _memoryUseRegex = false;

  /// 测试钩子：清空记忆查询（用例间隔离）。
  @visibleForTesting
  static void resetMemoryForTest() {
    _memoryQuery = '';
    _memoryCaseSensitive = false;
    _memoryWholeWord = false;
    _memoryUseRegex = false;
  }

  @override
  State<SearchPanel> createState() => _SearchPanelState();
}

class _SearchPanelState extends State<SearchPanel> {
  final TextEditingController _query = TextEditingController();
  final FocusNode _focus = FocusNode();
  Timer? _debounce;
  bool _searching = false;
  bool _caseSensitive = false;
  bool _wholeWord = false;
  bool _useRegex = false;
  String? _error;
  List<SearchFileGroup> _groups = const [];
  int _hitCount = 0;
  // 在途搜索的取消令牌：新搜索/面板关闭即取消并杀底层 isolate，
  // 旧回调按令牌失配丢弃，不再 setState。
  SearchCancellationToken? _searchToken;

  @override
  void initState() {
    super.initState();
    // H12：重开带入上次查询（含开关）；有工作区且查询非空即自动重搜。
    _query.text = SearchPanel._memoryQuery;
    _caseSensitive = SearchPanel._memoryCaseSensitive;
    _wholeWord = SearchPanel._memoryWholeWord;
    _useRegex = SearchPanel._memoryUseRegex;
    if (_query.text.trim().isNotEmpty && widget.workspace.hasWorkspace) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _runSearch();
      });
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchToken?.cancel();
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// H12：记忆查询同步（输入/开关变化即更新，重开时恢复最后状态）。
  void _rememberQuery() {
    SearchPanel._memoryQuery = _query.text;
    SearchPanel._memoryCaseSensitive = _caseSensitive;
    SearchPanel._memoryWholeWord = _wholeWord;
    SearchPanel._memoryUseRegex = _useRegex;
  }

  void _scheduleSearch() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 280), _runSearch);
  }

  Future<void> _runSearch() async {
    final root = widget.workspace.rootPath;
    final q = _query.text.trim();
    _rememberQuery();
    if (root == null || q.isEmpty) {
      setState(() {
        _groups = const [];
        _hitCount = 0;
        _error = null;
        _searching = false;
      });
      return;
    }
    setState(() {
      _searching = true;
      _error = null;
    });
    // 新搜索开始即取消在途搜索（杀底层 isolate），避免孤儿继续扫盘。
    _searchToken?.cancel();
    final token = SearchCancellationToken();
    _searchToken = token;
    try {
      final groups = await WorkspaceSearch.search(
        rootPath: root,
        query: q,
        caseSensitive: _caseSensitive,
        wholeWord: _wholeWord,
        useRegex: _useRegex,
        cancellationToken: token,
      );
      // 已被更新的搜索/关闭取代或面板已卸载：丢弃结果不 setState。
      if (!mounted || !identical(token, _searchToken)) return;
      var hits = 0;
      for (final g in groups) {
        hits += g.hits.length;
      }
      setState(() {
        _groups = groups;
        _hitCount = hits;
        _searching = false;
      });
    } catch (e) {
      if (!mounted || !identical(token, _searchToken)) return;
      setState(() {
        _searching = false;
        _error = '$e';
        _groups = const [];
        _hitCount = 0;
      });
    }
  }

  void _openHit(SearchHit hit) {
    widget.workspace.openFileAt(
      hit.absolutePath,
      line: hit.line,
      character: hit.column,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final t = AppStrings.of(context);
    final hasWorkspace = widget.workspace.hasWorkspace;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PanelHeader(
          title: AppStrings.of(context).search,
          trailing: _searching
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(
                  _hitCount == 0 ? '' : '$_hitCount',
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
          child: TextField(
            controller: _query,
            focusNode: _focus,
            enabled: hasWorkspace,
            onChanged: (_) => _scheduleSearch(),
            onSubmitted: (_) => _runSearch(),
            style: TextStyle(color: colors.textPrimary, fontSize: 13),
            decoration: InputDecoration(
              isDense: true,
              hintText: hasWorkspace
                  ? AppStrings.of(context).searchHint
                  : AppStrings.of(context).openProjectFirst,
              hintStyle: TextStyle(color: colors.textMuted, fontSize: 12.5),
              prefixIcon: Icon(
                Icons.search_rounded,
                size: 16,
                color: colors.textMuted,
              ),
              prefixIconConstraints: const BoxConstraints(
                minWidth: 32,
                minHeight: 32,
              ),
              filled: true,
              fillColor: colors.panelHover.withValues(alpha: 0.55),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 8,
                vertical: 8,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: colors.border),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: colors.border),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: colors.accent),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
          child: Wrap(
            spacing: 4,
            children: [
              _SearchToggle(
                label: 'Aa',
                tooltip: t.matchCase,
                selected: _caseSensitive,
                onTap: hasWorkspace
                    ? () {
                        setState(() => _caseSensitive = !_caseSensitive);
                        _rememberQuery();
                        _runSearch();
                      }
                    : null,
              ),
              _SearchToggle(
                label: 'W',
                tooltip: t.wholeWord,
                selected: _wholeWord,
                onTap: hasWorkspace
                    ? () {
                        setState(() => _wholeWord = !_wholeWord);
                        _rememberQuery();
                        _runSearch();
                      }
                    : null,
              ),
              _SearchToggle(
                label: '.*',
                tooltip: t.regexToggle,
                selected: _useRegex,
                onTap: hasWorkspace
                    ? () {
                        setState(() => _useRegex = !_useRegex);
                        _rememberQuery();
                        _runSearch();
                      }
                    : null,
              ),
            ],
          ),
        ),
        Expanded(child: _buildResults(colors, hasWorkspace)),
      ],
    );
  }

  Widget _buildResults(IdeColors colors, bool hasWorkspace) {
    final t = AppStrings.of(context);
    if (!hasWorkspace) {
      // U5.13/D13：空态统一 EmptyState 组件（原 _SearchEmptyState 收敛）。
      return EmptyState(
        icon: Icons.folder_open_rounded,
        title: t.searchNeedsProject,
        detail: t.searchNeedsProjectDetail,
      );
    }
    if (_error != null) {
      // U5.13：出错态——statusError 图标/标题 + 复用既有搜索回调的重试按钮。
      return EmptyState(
        icon: Icons.error_outline_rounded,
        iconColor: colors.statusError,
        title: t.searchFailed,
        titleColor: colors.statusError,
        detail: _error!,
        action: OutlinedButton.icon(
          onPressed: _searching ? null : _runSearch,
          icon: const Icon(Icons.refresh_rounded, size: 14),
          label: Text(t.retry),
        ),
      );
    }
    if (_query.text.trim().isEmpty) {
      return EmptyState(
        icon: Icons.manage_search_rounded,
        title: t.searchPromptTitle,
        detail: t.searchPromptDetail,
      );
    }
    if (!_searching && _groups.isEmpty) {
      return EmptyState(
        icon: Icons.search_off_rounded,
        title: t.noResults,
        detail: t.noResultsDetail,
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 12),
      itemCount: _groups.length,
      itemBuilder: (context, index) {
        final group = _groups[index];
        // R1-D2：按文件路径加 key，重搜后折叠态不错挂到别的文件。
        return _SearchFileTile(
          key: ValueKey(group.relativePath),
          group: group,
          onOpenHit: _openHit,
        );
      },
    );
  }
}

class _SearchToggle extends StatelessWidget {
  const _SearchToggle({
    required this.label,
    required this.tooltip,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final String tooltip;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        // U5.13：补 hoverColor，对齐文件树 MouseRegion+panelHover 规范。
        hoverColor: colors.panelHover,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: selected
                ? colors.accent.withValues(alpha: 0.18)
                : colors.panelHover.withValues(alpha: 0.4),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: selected ? colors.accent : colors.border),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? colors.accent : colors.textMuted,
              fontSize: 11,
              fontWeight: FontWeight.w700,
              fontFamily: 'Menlo',
            ),
          ),
        ),
      ),
    );
  }
}

class _SearchFileTile extends StatefulWidget {
  // R1-D2：开放 super.key，供搜索结果列表按文件路径传 ValueKey。
  const _SearchFileTile({
    super.key,
    required this.group,
    required this.onOpenHit,
  });

  final SearchFileGroup group;
  final ValueChanged<SearchHit> onOpenHit;

  @override
  State<_SearchFileTile> createState() => _SearchFileTileState();
}

class _SearchFileTileState extends State<_SearchFileTile> {
  bool _expanded = true;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final group = widget.group;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // U5.13：文件分组行补 hoverColor，对齐文件树 panelHover 规范。
        InkWell(
          onTap: () => setState(() => _expanded = !_expanded),
          borderRadius: BorderRadius.circular(6),
          hoverColor: colors.panelHover,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            child: Row(
              children: [
                Icon(
                  _expanded
                      ? Icons.expand_more_rounded
                      : Icons.chevron_right_rounded,
                  size: 16,
                  color: colors.textMuted,
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.description_rounded,
                  size: 14,
                  color: colors.textSecondary,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    group.relativePath,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: colors.textPrimary,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  '${group.hits.length}',
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                ),
              ],
            ),
          ),
        ),
        if (_expanded)
          for (final hit in group.hits)
            // U5.13：命中行补 hoverColor，对齐文件树 panelHover 规范。
            InkWell(
              onTap: () => widget.onOpenHit(hit),
              borderRadius: BorderRadius.circular(6),
              hoverColor: colors.panelHover,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(28, 4, 8, 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 36,
                      child: Text(
                        '${hit.line + 1}',
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          color: colors.accentMuted,
                          fontSize: 11,
                          fontFamily: 'Menlo',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        hit.lineText.trimLeft(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.textSecondary,
                          fontSize: 11.5,
                          fontFamily: 'Menlo',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
      ],
    );
  }
}

/// U5.13/D13：搜索面板空态/错误态已收敛至 lib/ui/empty_state.dart 的
/// 统一 [EmptyState] 组件（图标+主/副文案+可选动作，规格与文件树/聊天一致）。
