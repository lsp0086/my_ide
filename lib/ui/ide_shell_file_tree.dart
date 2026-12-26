part of 'ide_shell.dart';

/// 文件树/资源管理器

/// H18 文件树交互包（来源：Zed 1.10/1.27、VS Code 1.145、Lapce CHANGELOG）：
/// 批量折叠 + 懒展开接线 + git 状态着色 + 移动重名冲突明确报错。
/// （全部展开入口已按"不做项"移除，见 任务清单.md「不做项」分区。）
class FileExplorerPanel extends StatefulWidget {
  const FileExplorerPanel({super.key, required this.workspace});

  final WorkspaceController workspace;

  @override
  State<FileExplorerPanel> createState() => _FileExplorerPanelState();
}

class _FileExplorerPanelState extends State<FileExplorerPanel> {
  /// T-EXPLORER-MENU：头部 "..." 溢出菜单锚点键（菜单贴按钮下方弹出）。
  final GlobalKey _explorerOverflowKey = GlobalKey();

  /// D1 虚拟化：树不再递归挂载 `_FileTreeItem`（node_modules 级目录数百
  /// 节点全量进 Element 树卡顿），改为"扁平可见行列表 + ListView.builder"：
  /// 展开态收敛到面板中央状态（行 = 节点 + 深度），只有视口内行会构建。
  ///
  /// T-EXPLORER-STATE：展开态只有一个真源——**已展开目录的绝对路径集合**，
  /// 且整份落盘（按工作区根分键）。此前是「显式切换记录 > 批量广播 > 默认
  /// 前两层」三层合并，且占位目录（childrenLoaded=false）一律按折叠渲染：
  /// 刷新走 loadTree 后所有子目录都变回占位，"点刷新 = 全部收起"，用户手
  /// 动展开的层级也一起丢。现在展开态是纯数据，渲染不看 childrenLoaded，
  /// 加载变成"展开态的副作用"——刷新/重启后按集合把该展开的层级逐个补
  /// 加载，看到的就是刷新前的样子。
  final Set<String> _expandedPaths = <String>{};

  /// 已读回展开态的工作区根（切项目时重读；同根不重复读，避免覆盖用户
  /// 刚做的切换）。
  String? _loadedRoot;

  /// 该根在磁盘上是否已有展开记忆（false = 首次打开，build 期满载一次默认）。
  /// 用字段而非 build 内每次读盘：避免设置不可用时（widget 测试/只读环境）
  /// 每帧重复播种，把用户刚折叠的目录又撑开。
  bool _hasStoredRecord = false;

  /// 已在途的懒加载请求（防同一目录每帧重复 expandDir）。
  final Set<String> _pendingExpand = <String>{};

  /// 上次已把哪些层级的活动文件祖先补开（防每帧重复 reveal）。
  String? _revealedFor;

  /// 展开记忆键带版本：默认形态从"根+一层"改为"只展开根"后旧键作废，
  /// 避免历史记录里那一长串"全展开"继续生效（用户口径：不要默认展开）。
  String _expansionKey(String rootPath) => 'explorer.expanded2:$rootPath';

  @override
  void initState() {
    super.initState();
    _loadExpansion(widget.workspace.rootPath);
  }

  @override
  void didUpdateWidget(covariant FileExplorerPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换工作区（开新项目/关闭项目）时重读该根的展开记忆。
    _loadExpansion(widget.workspace.rootPath);
  }

  /// 读回该工作区的展开记忆；无记录（首次打开该项目）时只展开根下一层。
  /// 记录存在但为空列表 = 用户曾"全部折叠"，保持全折叠，不再套默认。
  void _loadExpansion(String? root) {
    if (root == _loadedRoot) return;
    _loadedRoot = root;
    _expandedPaths.clear();
    _pendingExpand.clear();
    _revealedFor = null;
    _hasStoredRecord = false;
    if (root == null) return;
    String? raw;
    try {
      raw = SettingsStore.maybeInstance?.getString(_expansionKey(root));
    } catch (_) {
      raw = null; // 设置不可用：退化为默认，不影响可用性。
    }
    _hasStoredRecord = true;
    if (raw == null) {
      _hasStoredRecord = false; // 首次：默认展开交给 _seedDefaultExpansion
      return;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is String && item.isNotEmpty) _expandedPaths.add(item);
        }
      }
    } catch (_) {
      // JSON 损坏：同上退化默认。
    }
  }

  /// 首次打开项目（无落盘记录）时的可见形态：只展开项目根，
  /// 子目录一律收起（用户口径：文件列表不要默认展开，VSCode 打开文件夹
  /// 也只有根是展开的）。之后用户自己的展开选择照常落盘还原。
  void _seedDefaultExpansion(List<WorkspaceFile> roots) {
    if (_loadedRoot == null) return;
    var changed = false;
    for (final node in roots) {
      if (!node.isDirectory) continue;
      if (_expandedPaths.add(node.path)) changed = true;
    }
    if (changed) _persistExpansion();
  }

  /// 展开态写盘（fire-and-forget；失败只影响下次启动的还原，不影响本次）。
  void _persistExpansion() {
    final root = _loadedRoot;
    if (root == null) return;
    final store = SettingsStore.maybeInstance;
    if (store == null) return; // 未初始化（widget 测试/早期启动）：只留内存态
    try {
      unawaited(
        store.setString(
          _expansionKey(root),
          jsonEncode(_expandedPaths.toList()),
        ),
      );
    } catch (_) {
      // 设置store不可写（只读环境/磁盘故障）：内存态照常生效。
    }
  }

  /// 展开态的加载侧：展开但尚未懒加载的目录补开（逐层级联——本层加载完
  /// 通知重建，下一层再补），使刷新后各层级原样回来。build 期不直接发起
  /// 加载（expandDir 会同步 notify → setState during build），顺延帧末。
  void _syncExpandedLoads(List<WorkspaceFile> roots) {
    if (_loadedRoot == null || _expandedPaths.isEmpty) return;
    final want = <String>[];
    void walk(List<WorkspaceFile> nodes) {
      for (final node in nodes) {
        if (!node.isDirectory) continue;
        if (!_expandedPaths.contains(node.path)) continue;
        if (!node.childrenLoaded) {
          if (!_pendingExpand.contains(node.path)) want.add(node.path);
          continue;
        }
        walk(node.children);
      }
    }

    walk(roots);
    if (want.isEmpty) return;
    _pendingExpand.addAll(want);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      for (final path in want) {
        unawaited(
          widget.workspace.expandDir(path).whenComplete(() {
            _pendingExpand.remove(path);
          }),
        );
      }
    });
  }

  /// 活动文件可见性：当前打开文件（含从标签页/预览/搜索跳转）的祖先目录
  /// 自动展开，保证"当前文件在树里看得见且高亮"。用户显式折叠祖先后
  /// 同一文件不再反复撑开（按 selectedPath 去重）。
  void _revealActiveInTree(String root) {
    final selected = widget.workspace.selectedPath;
    if (selected == null || _revealedFor == selected) return;
    _revealedFor = selected;
    final dirs = <String>[];
    var parent = p.dirname(selected);
    while (parent != root &&
        p.isWithin(root, parent) &&
        parent != p.dirname(parent)) {
      dirs.add(parent);
      parent = p.dirname(parent);
    }
    var changed = false;
    for (final dir in dirs) {
      if (_expandedPaths.add(dir)) changed = true;
    }
    if (changed) _persistExpansion();
  }

  /// 目录是否展开：只看展开集合（与是否已懒加载无关），未加载的展开目录
  /// 由 _syncExpandedLoads 负责补内容。绘制即刻是展开态，无展开动画。
  bool _isExpanded(WorkspaceFile node) =>
      node.isDirectory && _expandedPaths.contains(node.path);

  void _batchCollapseAll() {
    setState(() {
      _expandedPaths.clear();
      _pendingExpand.clear();
    });
    _persistExpansion();
  }

  /// T-EXPLORER-MENU：头部 "..." 溢出菜单（低频操作 + 后续新增入口）——
  /// 折叠全部/关闭项目从头部图标迁入此处；新操作一律加进本菜单，
  /// 不再增加头部图标（避免挤压标题文字）。
  Future<void> _showExplorerOverflowMenu(BuildContext context) async {
    // await 前取宿主 State 引用（State 生命周期长于 context 跨异步安全）。
    final shell = context.findAncestorStateOfType<_IdeShellState>();
    final action = await _showCodexContextMenu<_ExplorerHeaderAction>(
      context: context,
      globalPosition: _explorerMenuAnchor(),
      items: const [
        _CodexContextMenuItem(
          value: _ExplorerHeaderAction.collapseAll,
          icon: Icons.unfold_less_rounded,
          title: '全部折叠',
          subtitle: '折叠文件树全部展开目录',
        ),
        _CodexContextMenuItem(
          value: _ExplorerHeaderAction.closeProject,
          icon: Icons.close_rounded,
          title: '关闭项目',
          subtitle: '关闭当前工作区（可重新打开）',
        ),
      ],
    );
    switch (action) {
      case _ExplorerHeaderAction.collapseAll:
        _batchCollapseAll();
      case _ExplorerHeaderAction.closeProject:
        shell?._closeWorkspaceGuarded();
      case null:
        break;
    }
  }

  /// "..." 菜单锚点："..." 按钮左下角（菜单贴按钮下方展开）。
  Offset _explorerMenuAnchor() {
    final box =
        _explorerOverflowKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return Offset.zero;
    final topLeft = box.localToGlobal(Offset.zero);
    // 菜单左侧对齐按钮左边、顶部贴按钮下缘（_showCodexContextMenu 内部
    /// 自行做边缘夹取）。
    return Offset(topLeft.dx, topLeft.dy + box.size.height);
  }

  /// D1：目录行点击展开/折叠——只改展开集合（单一真源），未加载的目录
  /// 由 _syncExpandedLoads 在帧末补开。绘制即刻切换，无展开动画。
  void _toggleDirectory(WorkspaceFile node) {
    final wasExpanded = _expandedPaths.contains(node.path);
    setState(() {
      if (wasExpanded) {
        _expandedPaths.remove(node.path);
        // 折叠该目录下的后代记录：再展开时按用户当时的层级形态恢复，
        // 不会把很久以前展开过的深层目录一起弹出来。
        final prefix = '${node.path}${p.separator}';
        _expandedPaths.removeWhere((path) => path.startsWith(prefix));
      } else {
        _expandedPaths.add(node.path);
      }
    });
    // 展开即补加载：expandDir 幂等（重读目录后替换子树），不做
    // "_pendingExpand 里有就跳过"的前置判断——那个判断在"上一轮加载
    // 卡住/已排队"时会让本次点击永久等不到子行。
    if (!wasExpanded && !node.childrenLoaded) {
      _pendingExpand.add(node.path);
      unawaited(
        widget.workspace.expandDir(node.path).whenComplete(() {
          _pendingExpand.remove(node.path);
        }),
      );
    }
    _persistExpansion();
  }

  @override
  Widget build(BuildContext context) {
    // H18：面板自持监听——loadTree/expandDir/_refreshGitStatus 完成后的
    // notify 即时重绘（懒展开子树、git 着色）。生产本经外壳 AnimatedBuilder
    // 重建覆盖；独立挂载（widget 测试/嵌入式复用）此前收不到通知，树永远
    // 停留在首帧快照。
    return AnimatedBuilder(
      animation: widget.workspace,
      builder: (context, _) => _buildPanel(context),
    );
  }

  Widget _buildPanel(BuildContext context) {
    final workspace = widget.workspace;
    final colors = IdeColors.of(context);
    final t = AppStrings.of(context);
    // 头部图标按钮统一 28px 真宽：M3 语义下 IconButton.constraints 只是
    // 下限（48 - compact 密度 8 = 40 实宽），5 个按钮 × 28px = 140px，在
    // 240px 最窄面板（_minExplorer）仍留标题空间不溢出。shrinkWrap +
    // minimumSize 才能得到真 28px。
    Widget headerAction({
      required String tooltip,
      required IconData icon,
      required VoidCallback? onPressed,
      Key? key,
    }) {
      return IconButton(
        key: key,
        tooltip: tooltip,
        visualDensity: VisualDensity.compact,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 28, height: 28),
        style: IconButton.styleFrom(
          minimumSize: const Size(28, 28),
          maximumSize: const Size(28, 28),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: onPressed,
        icon: Icon(
          icon,
          size: 16,
          color: colors.textMuted,
          semanticLabel: tooltip,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PanelHeader(
          title: t.explorer,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (workspace.hasWorkspace) ...[
                // T-EXPLORER-MENU：头部主操作只保留最高频三个（新建文件/
                // 新建文件夹/刷新）——此前 5 个 28px 按钮在 240px 最窄
                // 面板把标题挤到 ~85px（"设计不好的 UI"之一）。其余操作
                // 与后续新增一律收进 "..." 弹出菜单，不再挤压文字显示。
                headerAction(
                  tooltip: t.newFile,
                  icon: Icons.note_add_rounded,
                  onPressed: () => _promptCreateInExplorer(
                    context,
                    workspace,
                    isFolder: false,
                  ),
                ),
                headerAction(
                  tooltip: t.newFolder,
                  icon: Icons.create_new_folder_rounded,
                  onPressed: () => _promptCreateInExplorer(
                    context,
                    workspace,
                    isFolder: true,
                  ),
                ),
                headerAction(
                  tooltip: t.refresh,
                  icon: Icons.refresh_rounded,
                  onPressed: workspace.loadTree,
                ),
                headerAction(
                  key: _explorerOverflowKey,
                  tooltip: '更多操作',
                  icon: Icons.more_horiz_rounded,
                  onPressed: () => _showExplorerOverflowMenu(context),
                ),
              ],
            ],
          ),
        ),
        Expanded(child: _buildBody(context, colors)),
      ],
    );
  }

  Widget _buildBody(BuildContext context, IdeColors colors) {
    final workspace = widget.workspace;
    if (workspace.pickingFolder || workspace.loadingTree) {
      return const Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }

    if (!workspace.hasWorkspace) {
      // D13：统一空态组件（原 _OpenFolderEmptyState 手写规格收敛）。
      return EmptyState(
        icon: Icons.folder_off_rounded,
        title: AppStrings.of(context).noProjectYet,
        detail: AppStrings.of(context).pickFolderHint,
        action: FilledButton.icon(
          onPressed: () {
            context
                .findAncestorStateOfType<_IdeShellState>()
                ?._pickAndOpenFolderGuarded();
          },
          icon: const Icon(Icons.folder_open_rounded, size: 16),
          label: Text(AppStrings.of(context).openProject),
        ),
      );
    }

    if (workspace.treeError != null) {
      // U5.14：树错误态文案 textMuted → statusError，重选入口对齐库内
      // _CodexSoftButton 软按钮规格（Material+InkWell、圆角 10、h12/v8）。
      // 第6轮-D14：项目锁命中补持久解释——此前锁冲突只有一条转瞬即逝
      // 的 SnackBar，资源管理器错误态看不出"为什么打不开/下一步能做
      // 什么"（锁是防两个窗口同时编辑同一项目的既定保护，可用新窗口
      // 打开）。错误文案含锁语义时追加常驻说明行。
      final lockHit =
          workspace.treeError!.contains('锁') ||
          workspace.treeError!.contains('已经打开');
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                workspace.treeError!,
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.statusError, fontSize: 12.5),
              ),
              if (lockHit) ...[
                const SizedBox(height: 8),
                Text(
                  '项目锁用于防止两个窗口同时编辑同一项目造成改动互相覆盖；'
                  '如需并行查看，可在文件菜单选择「在新窗口打开」。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: colors.textMuted, fontSize: 11.5),
                ),
              ],
              const SizedBox(height: 12),
              _CodexSoftButton(
                label: AppStrings.of(context).chooseFolderAgain,
                onTap: () {
                  context
                      .findAncestorStateOfType<_IdeShellState>()
                      ?._pickAndOpenFolderGuarded();
                },
              ),
            ],
          ),
        ),
      );
    }

    // D1：扁平可见行列表——主根在前，附加根带分组表头随后（F7 多根口径
    // 不变）；仅"展开态目录的已加载子树"展开为行，行内只含视口内才会
    // 构建的节点数据。
    final extraRoots = workspace.additionalRoots.toSet();
    final mainNodes = workspace.tree
        .where((node) => !extraRoots.contains(node.path))
        .toList();
    final extraNodes = workspace.tree
        .where((node) => extraRoots.contains(node.path))
        .toList();
    // 展开态真源在 initState/didUpdateWidget 已读回；首次打开项目时按
    // "展开根下一层"播种并落盘，之后一律按记忆还原。
    if (!_hasStoredRecord) {
      _seedDefaultExpansion(mainNodes);
      _hasStoredRecord = true;
    }
    _revealActiveInTree(workspace.rootPath!);
    _syncExpandedLoads([...mainNodes, ...extraNodes]);
    final rows = <_FileTreeRowData>[];
    void walk(
      List<WorkspaceFile> nodes,
      int depth, {
      bool removableRoot = false,
    }) {
      for (final node in nodes) {
        rows.add(
          _FileTreeRowData(
            node: node,
            depth: depth,
            removableRoot: removableRoot,
          ),
        );
        // 占位目录（未懒加载）子行为空，展开后经 _syncExpandedLoads
        // 补开加载，加载完成通知重建即出现子行。
        if (node.isDirectory && node.childrenLoaded && _isExpanded(node)) {
          walk(node.children, depth + 1);
        }
      }
    }

    walk(mainNodes, 0);
    if (extraNodes.isNotEmpty) {
      rows.add(const _FileTreeRowData.header(_kExtraRootsHeader));
      walk(extraNodes, 0, removableRoot: true);
    }

    final t = AppStrings.of(context);
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 10),
      // D1：虚拟化——itemBuilder 只构建视口（+cacheExtent）内的行；
      // 展开/折叠状态由面板中央维护，滚动卸载不丢状态。
      itemCount: rows.length,
      itemBuilder: (context, index) {
        final row = rows[index];
        final header = row.headerTitle;
        if (header != null) {
          return Padding(
            padding: const EdgeInsets.only(left: 8, top: 8, bottom: 4),
            child: Text(
              t.extraRoots,
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.5,
              ),
            ),
          );
        }
        final node = row.node!;
        return _FileTreeRow(
          key: ValueKey(node.path),
          node: node,
          depth: row.depth,
          expanded: _isExpanded(node),
          selectedPath: workspace.selectedPath,
          onSelect: workspace.selectInTree,
          onToggle: () => _toggleDirectory(node),
          relativeRoot: workspace.rootPath,
          onReveal: (target) => workspace.revealInFileManager(target.path),
          onOpenInTerminal: (target) async {
            final shell = context
                .findAncestorStateOfType<_IdeShellState>();
            // 无外壳（异常挂载）时不做任何事：终端面板由外壳持有。
            if (shell == null) return;
            await shell.openTerminalAtDirectory(target.path);
          },
          onCreate: (parent, {required bool isFolder}) =>
              _promptCreateInExplorer(
                context,
                workspace,
                isFolder: isFolder,
                parentPath: parent.isDirectory
                    ? parent.path
                    : p.dirname(parent.path),
              ),
          onDelete: (target) async {
            final messenger = ScaffoldMessenger.of(context);
            final checkpoints = CheckpointScope.of(context);
            final deleted = await workspace.deletePaths([target.path]);
            if (deleted.isEmpty) {
              messenger.showSnackBar(
                const SnackBar(content: Text('删除失败或目标不存在')),
              );
              return;
            }
            try {
              await checkpoints.checkpoint(
                message:
                    '删除 ${deleted.take(3).join(', ')}${deleted.length > 3 ? ' 等' : ''}',
                kind: 'user-edit',
              );
            } catch (_) {}
            messenger.showSnackBar(
              SnackBar(content: Text('已删除 ${deleted.length} 项并记录版本')),
            );
          },
          onRename: (target) =>
              _promptRenameInExplorer(context, workspace, target: target),
          // F7：仅附加根顶级节点提供"移除附加根"（不删磁盘内容）。
          onRemoveRoot: row.removableRoot
              ? (target) async {
                  await workspace.removeAdditionalRoot(target.path);
                }
              : null,
          gitStatusOf: workspace.gitStatusOf,
        );
      },
    );
  }
}

/// D1：附加根分组表头用哨兵标题（真实渲染文案经 AppStrings 解析，
/// 哨兵仅用于区分表头行与节点行）。
const String _kExtraRootsHeader = '__extra_roots_header__';

/// T-EXPLORER-MENU：头部 "..." 溢出菜单动作集（低频操作 + 后续新增）。
enum _ExplorerHeaderAction { collapseAll, closeProject }

/// D1：扁平可见行数据——节点行（node+depth+是否附加根顶级）或表头行。
class _FileTreeRowData {
  const _FileTreeRowData({
    required this.node,
    required this.depth,
    this.removableRoot = false,
  }) : headerTitle = null;

  const _FileTreeRowData.header(this.headerTitle)
    : node = null,
      depth = 0,
      removableRoot = false;

  final String? headerTitle;
  final WorkspaceFile? node;
  final int depth;

  /// F7：附加根顶级节点（右键菜单提供"移除附加根"，不删磁盘内容）。
  final bool removableRoot;
}

Future<void> _promptCreateInExplorer(
  BuildContext context,
  WorkspaceController workspace, {
  required bool isFolder,
  String? parentPath,
}) async {
  final root = workspace.rootPath;
  if (root == null) return;
  // F14：selectedPath 目录判定改异步 stat——UI 线程同步 stat 在网络盘/
  // 外置盘上新建对话框弹出前卡帧。主题色先取（await 后不再触 context）。
  final colors = IdeColors.of(context);
  final selected = workspace.selectedPath;
  var parent = root;
  if (selected != null) {
    try {
      final type = await FileSystemEntity.type(selected, followLinks: true);
      parent = type == FileSystemEntityType.directory
          ? selected
          : p.dirname(selected);
    } catch (_) {
      parent = p.dirname(selected);
    }
  }
  if (!context.mounted) return;
  final controller = TextEditingController();
  // E4：控制器全路径释放——对话框关闭（取消/确认/校验失败/早退）后
  // dispose，try/finally 保证任何退出路径都不泄漏。
  try {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.panel,
        title: Text(
          isFolder ? '新建文件夹' : '新建文件',
          style: TextStyle(color: colors.textPrimary),
        ),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            hintText: isFolder ? '文件夹名称' : '文件名，例如 main.dart',
            helperText: '不能为空',
          ),
          onSubmitted: (_) => Navigator.pop(ctx, true),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final name = controller.text.trim();
    if (name.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('名称不能为空')));
      }
      return;
    }
    final created = isFolder
        ? await workspace.createFolder(parent, name)
        : await workspace.createFile(parent, name);
    if (!context.mounted) return;
    if (created == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('创建失败：名称无效或已存在')));
      return;
    }
    try {
      await CheckpointScope.of(context).checkpoint(
        message: '${isFolder ? '新建文件夹' : '新建文件'} ${p.basename(created)}',
        kind: 'user-edit',
      );
    } catch (_) {}
  } finally {
    controller.dispose();
  }
}

Future<void> _promptRenameInExplorer(
  BuildContext context,
  WorkspaceController workspace, {
  required WorkspaceFile target,
}) async {
  final colors = IdeColors.of(context);
  final controller = TextEditingController(text: target.name);
  // E4：控制器全路径释放（同 _promptNewInExplorer 口径）。
  try {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.panel,
        title: Text(
          target.isDirectory ? '重命名文件夹' : '重命名文件',
          style: TextStyle(color: colors.textPrimary),
        ),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: '新名称，同目录同名会拒绝'),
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
      ),
    );
    if (ok != true) return;
    final name = controller.text.trim();
    if (name.isEmpty || name == target.name) return;
    // H18：移动重名冲突明确报错——失败原因显式分类，重名带目标名，
    // 不再与"名称无效"混为一句。
    final result = await workspace.renamePathDetailed(target.path, name);
    if (!context.mounted) return;
    if (result.path == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('重命名失败：${result.error ?? '名称无效或目标已存在'}')),
      );
      return;
    }
    try {
      await CheckpointScope.of(
        context,
      ).checkpoint(message: '重命名 ${target.name} → $name', kind: 'user-edit');
    } catch (_) {}
  } finally {
    controller.dispose();
  }
}

/// D1：文件树单行（原递归 `_FileTreeItem` 改扁平行）——只渲染自身一行，
/// 子行由面板的扁平行列表负责；展开箭头/名称着色/右键菜单交互保持不变。
class _FileTreeRow extends StatefulWidget {
  const _FileTreeRow({
    super.key,
    required this.node,
    required this.depth,
    required this.expanded,
    required this.selectedPath,
    required this.onSelect,
    required this.onToggle,
    required this.onDelete,
    required this.onReveal,
    required this.onCreate,
    required this.onRename,
    required this.onOpenInTerminal,
    this.onRemoveRoot,
    // H18：git 状态着色数据源（null=无 git/未启用）。
    this.gitStatusOf,
    // 右键「复制相对路径」的基准目录（项目主根；null=直接用绝对路径）。
    this.relativeRoot,
  });

  final WorkspaceFile node;
  final int depth;

  /// D1：展开态由面板计算下发（行自身不再持有展开状态，滚动卸载不丢）。
  final bool expanded;
  final String? selectedPath;
  final void Function(String path, {required bool isDirectory}) onSelect;
  final VoidCallback onToggle;
  final Future<void> Function(WorkspaceFile node) onDelete;
  final Future<void> Function(WorkspaceFile node) onReveal;
  final Future<void> Function(WorkspaceFile node, {required bool isFolder})
  onCreate;
  final Future<void> Function(WorkspaceFile node) onRename;

  /// 右键「在终端中打开」：打开底部终端并定位/新建会话 cd 到该目录。
  /// 仅目录行展示该动作（文件行由调用方按 node.isDirectory 决定是否用）。
  final Future<void> Function(WorkspaceFile node) onOpenInTerminal;

  /// F7：非空时（仅附加根顶级节点）右键菜单提供"移除附加根"。
  /// 不下传子节点，附加根内部子项不展示该动作。
  final Future<void> Function(WorkspaceFile node)? onRemoveRoot;

  /// H18：git 状态查询（绝对路径 → 状态；null=不着色）。
  final GitTreeStatus? Function(String path)? gitStatusOf;

  /// 右键「复制相对路径」基准（项目主根）。
  final String? relativeRoot;

  @override
  State<_FileTreeRow> createState() => _FileTreeRowState();
}

class _FileTreeRowState extends State<_FileTreeRow> {
  bool _hover = false;

  Future<void> _confirmAndDelete() async {
    final node = widget.node;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final colors = IdeColors.of(ctx);
        return AlertDialog(
          backgroundColor: colors.panel,
          title: Text(
            '删除${node.isDirectory ? '文件夹' : '文件'}？',
            style: TextStyle(color: colors.textPrimary),
          ),
          content: Text(
            node.isDirectory
                ? '将删除「${node.name}」及其全部内容，并记入版本变更。'
                : '将删除「${node.name}」，并记入版本变更。',
            style: TextStyle(color: colors.textMuted, fontSize: 13),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('删除'),
            ),
          ],
        );
      },
    );
    if (ok == true) {
      await widget.onDelete(node);
    }
  }

  /// 行点击：目录先切展开再选中；文件直接打开。指针与 AX 共用本入口。
  void _handleTap() {
    final node = widget.node;
    if (node.isDirectory) widget.onToggle();
    widget.onSelect(node.path, isDirectory: node.isDirectory);
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final node = widget.node;
    final selected = widget.selectedPath == node.path;
    // H18：git 状态着色——modified=statusWarn、untracked=statusOk
    // （VS Code/Zed 文件树口径；deleted 文件不会出现在树上，保留枚举）。
    final gitStatus = widget.gitStatusOf?.call(node.path);
    final nameColor = selected
        ? colors.textPrimary
        : switch (gitStatus) {
            GitTreeStatus.modified => colors.statusWarn,
            GitTreeStatus.untracked => colors.statusOk,
            GitTreeStatus.deleted => colors.statusError,
            null => colors.textSecondary,
          };

    return Draggable<String>(
      data: node.path,
      feedback: _buildDragFeedback(colors, node),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: Semantics(
          // AX/自动化可操作（此前行内无 button 语义，点名称只落到 Text 上，
          // 目录点不动——2026-12-25 真机核对）：目录=可展开按钮，文件=可打开
          // 按钮，选中/展开态一并暴露，读屏与 gcu 都能直接点。
          button: true,
          selected: selected,
          expanded: node.isDirectory ? widget.expanded : null,
          label: node.name,
          onTap: _handleTap,
          child: GestureDetector(
            // 指针走 GestureDetector、AX 走外层 Semantics.onTap：同一入口，
            // 且不让 GestureDetector 再生成一份重复语义。
            excludeFromSemantics: true,
            onTap: _handleTap,
            onSecondaryTapDown: (details) async {
              final action = await _showCodexContextMenu<_FileTreeAction>(
                context: context,
                globalPosition: details.globalPosition,
                items: [
                  _CodexContextMenuItem(
                    value: _FileTreeAction.newFile,
                    icon: Icons.note_add_rounded,
                    title: '新建文件',
                    subtitle: '在此目录创建文件',
                  ),
                  _CodexContextMenuItem(
                    value: _FileTreeAction.newFolder,
                    icon: Icons.create_new_folder_rounded,
                    title: '新建文件夹',
                    subtitle: '在此目录创建文件夹',
                  ),
                  _CodexContextMenuItem(
                    value: _FileTreeAction.reveal,
                    icon: Icons.folder_open_rounded,
                    title: AppStrings.of(context).revealInFileManager,
                    subtitle: '打开系统文件管理器并定位',
                  ),
                  // 在终端中打开：仅目录行提供（VS Code 文件树同口径）。
                  // 打开底部终端并定位/新建会话 cd 到该目录，复用同目录会话。
                  if (node.isDirectory)
                    _CodexContextMenuItem(
                      value: _FileTreeAction.openInTerminal,
                      icon: Icons.terminal_rounded,
                      title: '在终端中打开',
                      subtitle: '打开底部终端并切换/进入此目录',
                    ),
                  // 复制路径 / 相对路径：VS Code / Trae 文件树高频动作，
                  // 此前只能在标题栏看到路径、无法复制。
                  _CodexContextMenuItem(
                    value: _FileTreeAction.copyPath,
                    icon: Icons.content_copy_rounded,
                    title: '复制路径',
                    subtitle: '绝对路径写入剪贴板',
                  ),
                  _CodexContextMenuItem(
                    value: _FileTreeAction.copyRelativePath,
                    icon: Icons.content_paste_go_rounded,
                    title: '复制相对路径',
                    subtitle: '相对项目根目录',
                  ),
                  _CodexContextMenuItem(
                    value: _FileTreeAction.rename,
                    icon: Icons.drive_file_rename_outline_rounded,
                    title: node.isDirectory ? '重命名文件夹' : '重命名文件',
                    subtitle: '同名目标会拒绝',
                  ),
                  _CodexContextMenuItem(
                    value: _FileTreeAction.delete,
                    icon: Icons.delete_outline_rounded,
                    title: node.isDirectory ? '删除文件夹' : '删除文件',
                    subtitle: '删除后记入版本变更',
                  ),
                  // F7：附加根顶级节点可从工作区移除（不删磁盘内容）。
                  if (widget.onRemoveRoot != null)
                    _CodexContextMenuItem(
                      value: _FileTreeAction.removeRoot,
                      icon: Icons.folder_off_rounded,
                      title: '移除附加根',
                      subtitle: '仅从工作区移除，不删除磁盘内容',
                    ),
                ],
              );
              if (action == _FileTreeAction.delete) {
                await _confirmAndDelete();
              } else if (action == _FileTreeAction.rename) {
                await widget.onRename(node);
              } else if (action == _FileTreeAction.reveal) {
                await widget.onReveal(node);
              } else if (action == _FileTreeAction.openInTerminal) {
                await widget.onOpenInTerminal(node);
              } else if (action == _FileTreeAction.newFile) {
                await widget.onCreate(node, isFolder: false);
              } else if (action == _FileTreeAction.newFolder) {
                await widget.onCreate(node, isFolder: true);
              } else if (action == _FileTreeAction.removeRoot) {
                await widget.onRemoveRoot?.call(node);
              } else if (action == _FileTreeAction.copyPath) {
                await Clipboard.setData(ClipboardData(text: node.path));
                if (!context.mounted) return;
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                  SnackBar(content: Text('已复制路径：${node.name}')),
                );
              } else if (action == _FileTreeAction.copyRelativePath) {
                // 相对路径相对项目根（附加根下的条目同样按主根算）。
                final base = widget.relativeRoot;
                final text = base == null
                    ? node.path
                    : p.relative(node.path, from: base);
                await Clipboard.setData(ClipboardData(text: text));
                if (!context.mounted) return;
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                  SnackBar(content: Text('已复制相对路径：$text')),
                );
              }
            },
            child: Stack(
              children: [
                // 选中竖条叠画，不参与布局：此前用 Container.border(left:2)
                // 实现，会把该行 chevron/图标/文件名整体右移 2px（用户口径：
                // 高亮的文件不要缩进显示，与普通行保持同一列）。
                if (selected)
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: 2,
                    child: ColoredBox(color: colors.accent),
                  ),
                // 无展开动画：展开/折叠一帧到位（用户口径：绘制时就是展开的，
                // 不要 AnimatedContainer 的过渡绘制）。
                // 不再画每级缩进参考竖线：VSCode 的 explorer 默认没有引导线，
                // 用户对照后要求去掉（浅灰竖线在窄栏里很脏）。
                Container(
                  height: 22,
                  padding: EdgeInsets.only(
                    left: 4.0 + widget.depth * 8,
                    right: 4,
                  ),
                  decoration: BoxDecoration(
                    // Trae 口径：选中/悬停都是整行中性灰填充（list.activeSelection
                    // #E8E8E8 / list.hover #F2F2F2），无主题色、无圆角、不加粗。
                    color: selected
                        ? colors.panelHover
                        : _hover
                        ? colors.panelHover.withValues(alpha: 0.55)
                        : Colors.transparent,
                    borderRadius: BorderRadius.zero,
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        // Trae：twistie 16px 宽、箭头 10~12px，translate 3px 对齐。
                        width: 16,
                        child: node.isDirectory
                            ? Icon(
                                widget.expanded
                                    ? Icons.keyboard_arrow_down_rounded
                                    : Icons.keyboard_arrow_right_rounded,
                                size: 12,
                                color: colors.textMuted,
                              )
                            : null,
                      ),
                      SizedBox(
                        width: 16,
                        // 文件用 Seti 字形（与 Trae / VS Code 同款图标字体），目录
                        // 仍用 Material 文件夹图标（Trae 的目录图标也是 codicon
                        // 的 folder，形状与 Material 圆角文件夹接近）。
                        child: node.isDirectory
                            ? Icon(
                                // F7：附加根顶级节点（onRemoveRoot 仅其非空）用特殊
                                // 文件夹图标与主根视觉区分；子节点/主根不变。
                                widget.onRemoveRoot != null
                                    ? Icons.folder_special_rounded
                                    : (widget.expanded
                                          ? Icons.folder_open_outlined
                                          : Icons.folder_outlined),
                                size: 16,
                                color: colors.accentMuted,
                              )
                            : _SetiFileIcon(
                                name: node.name,
                                size: 16,
                                fallbackIcon: _fileIcon(node.name),
                                fallbackColor: _fileIconColor(
                                  node.name,
                                  colors,
                                ),
                              ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          node.name,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            // H18：git 状态着色落地——modified/untracked/deleted
                            // 按语义色显示文件名（selected 仍高亮优先）。
                            color: nameColor,
                            fontSize: 13,
                            fontWeight: selected
                                ? FontWeight.w500
                                : FontWeight.w400,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDragFeedback(IdeColors colors, WorkspaceFile node) {
    return Material(
      color: Colors.transparent,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 220),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: colors.panelElevated,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: colors.accent),
          boxShadow: [
            BoxShadow(
              color: colors.shadow,
              blurRadius: 12,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              node.isDirectory ? Icons.folder_rounded : _fileIcon(node.name),
              size: 14,
              color: colors.accentMuted,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                node.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: colors.textPrimary, fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 文件类型着色（Trae / Seti 口径）：同族文件用同一个品牌色，未识别
  /// 类型用次级文字色——比整列同色更容易按类型扫读，也不喧宾夺主。
  Color _fileIconColor(String name, IdeColors colors) {
    final lower = name.toLowerCase();
    String ext = '';
    final dot = lower.lastIndexOf('.');
    if (dot > 0 && dot < lower.length - 1) ext = lower.substring(dot + 1);
    if (lower == '.gitignore' ||
        lower == '.metadata' ||
        lower.startsWith('.git')) {
      return colors.statusWarn;
    }
    switch (ext) {
      case 'dart':
        return const Color(0xFF01A9B4);
      case 'md':
      case 'markdown':
        return const Color(0xFF519ABA);
      case 'json':
      case 'lock':
      case 'yml':
      case 'yaml':
        return const Color(0xFFC09A3E);
      case 'html':
      case 'htm':
        return const Color(0xFFE34C26);
      case 'css':
      case 'scss':
        return const Color(0xFF563D7C);
      case 'svg':
      case 'png':
      case 'jpg':
      case 'jpeg':
      case 'webp':
      case 'ico':
        return const Color(0xFFA074C4);
      case 'py':
      case 'sh':
      case 'command':
        return const Color(0xFF4B8BBE);
      case 'swift':
        return const Color(0xFFF05138);
      case 'cc':
      case 'cpp':
      case 'c':
      case 'h':
        return const Color(0xFF599EFF);
      case 'kt':
      case 'java':
        return const Color(0xFFCC7832);
      case 'rs':
        return const Color(0xFFDEA584);
      default:
        return colors.textSecondary;
    }
  }

  IconData _fileIcon(String name) {
    final kind = WorkspaceController.detectFileKind(name);
    switch (kind) {
      case FileKind.text:
        if (name.endsWith('.dart')) return Icons.data_object_rounded;
        if (name.endsWith('.md')) return Icons.description_rounded;
        return Icons.article_rounded;
      case FileKind.image:
      case FileKind.svg:
        return Icons.image_rounded;
      case FileKind.document:
        return Icons.description_rounded;
      case FileKind.unsupported:
        return Icons.insert_drive_file_rounded;
      case FileKind.browser:
        return Icons.public_rounded;
    }
  }
}

/// 文件类型图标（Seti 口径）：字形与配色都来自 VS Code / Trae 的 Seti 图标
/// 主题，查不到映射时回落到调用方给的 Material 图标与自维护配色。
class _SetiFileIcon extends StatelessWidget {
  const _SetiFileIcon({
    required this.name,
    required this.size,
    required this.fallbackIcon,
    required this.fallbackColor,
  });

  final String name;
  final double size;
  final IconData fallbackIcon;
  final Color fallbackColor;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final glyph = setiGlyphFor(name);
    if (glyph == null) {
      return Icon(fallbackIcon, size: size, color: fallbackColor);
    }
    final dark = colors.canvas.computeLuminance() < 0.4;
    final color = Color(dark ? glyph.darkColor : glyph.lightColor);
    return SizedBox(
      width: size,
      height: size,
      child: Center(
        child: Text(
          String.fromCharCode(glyph.code),
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: 'Seti',
            fontSize: size,
            height: 1.0,
            color: color,
          ),
        ),
      ),
    );
  }
}

enum _FileTreeAction {
  delete,
  reveal,
  newFile,
  newFolder,
  openInTerminal,
  rename,
  removeRoot,
  copyPath,
  copyRelativePath,
}
