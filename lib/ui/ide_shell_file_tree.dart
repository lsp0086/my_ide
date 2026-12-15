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
  /// 展开态解析（与重构前逐节点 `_expanded` 语义等价）：
  /// 显式切换记录（_manualExpansion）> 批量折叠（_batchExpanded）
  /// > 默认前两层展开（depth < 2）。
  final Map<String, bool> _manualExpansion = <String, bool>{};

  /// H18(a)：批量折叠广播值（null=尚无批量动作）。批量折叠清除全部
  /// 显式记录，此后单节点切换走 _manualExpansion。
  bool? _batchExpanded;

  /// 目录是否处于展开态（含默认前两层规则）。
  bool _isExpanded(WorkspaceFile node, int depth) =>
      _manualExpansion[node.path] ?? _batchExpanded ?? depth < 2;

  void _batchCollapseAll() {
    setState(() {
      _manualExpansion.clear();
      _batchExpanded = false;
    });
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

  /// D1：目录行点击展开/折叠（面板中央状态）。懒占位目录从收拢态点击时
  /// 先置展开并经 workspace.expandDir 按需加载（加载完成 notify 后子行
  /// 随重建出现），与重构前 `_toggleDirectory` 语义一致。
  void _toggleDirectory(WorkspaceFile node, int depth) {
    final expanded = _isExpanded(node, depth);
    setState(() => _manualExpansion[node.path] = !expanded);
    if (!node.childrenLoaded && !expanded) {
      unawaited(widget.workspace.expandDir(node.path));
    }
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
        icon: Icon(icon, size: 16, color: colors.textMuted),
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
        // 占位目录（未懒加载）子行为空，展开后经 expandDir 加载再重建。
        if (node.isDirectory &&
            node.childrenLoaded &&
            _isExpanded(node, depth)) {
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
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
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
          expanded: node.isDirectory && _isExpanded(node, row.depth),
          selectedPath: workspace.selectedPath,
          onSelect: workspace.selectInTree,
          onToggle: () => _toggleDirectory(node, row.depth),
          onReveal: (target) => workspace.revealInFileManager(target.path),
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
    this.onRemoveRoot,
    // H18：git 状态着色数据源（null=无 git/未启用）。
    this.gitStatusOf,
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

  /// F7：非空时（仅附加根顶级节点）右键菜单提供"移除附加根"。
  /// 不下传子节点，附加根内部子项不展示该动作。
  final Future<void> Function(WorkspaceFile node)? onRemoveRoot;

  /// H18：git 状态查询（绝对路径 → 状态；null=不着色）。
  final GitTreeStatus? Function(String path)? gitStatusOf;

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

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: () {
          if (node.isDirectory) {
            widget.onToggle();
          }
          widget.onSelect(node.path, isDirectory: node.isDirectory);
        },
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
          } else if (action == _FileTreeAction.newFile) {
            await widget.onCreate(node, isFolder: false);
          } else if (action == _FileTreeAction.newFolder) {
            await widget.onCreate(node, isFolder: true);
          } else if (action == _FileTreeAction.removeRoot) {
            await widget.onRemoveRoot?.call(node);
          }
        },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          height: 30,
          margin: const EdgeInsets.symmetric(vertical: 1),
          padding: EdgeInsets.only(left: 8.0 + widget.depth * 14, right: 8),
          decoration: BoxDecoration(
            color: selected
                ? colors.accentSoft
                : _hover
                ? colors.panelHover
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            border: selected
                ? Border(left: BorderSide(color: colors.accent, width: 2))
                : null,
          ),
          child: Row(
            children: [
              if (node.isDirectory)
                Icon(
                  widget.expanded
                      ? Icons.keyboard_arrow_down_rounded
                      : Icons.keyboard_arrow_right_rounded,
                  size: 16,
                  color: colors.textMuted,
                )
              else
                const SizedBox(width: 16),
              const SizedBox(width: 4),
              Icon(
                node.isDirectory
                    // F7：附加根顶级节点（onRemoveRoot 仅其非空）用特殊
                    // 文件夹图标与主根视觉区分；子节点/主根不变。
                    ? (widget.onRemoveRoot != null
                          ? Icons.folder_special_rounded
                          : (widget.expanded
                                ? Icons.folder_open_rounded
                                : Icons.folder_rounded))
                    : _fileIcon(node.name),
                size: 15,
                color: node.isDirectory
                    ? colors.accentMuted
                    : colors.textSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  node.name,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    // H18：git 状态着色落地——modified/untracked/deleted
                    // 按语义色显示文件名（selected 仍高亮优先）。
                    color: nameColor,
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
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

enum _FileTreeAction { delete, reveal, newFile, newFolder, rename, removeRoot }
