import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../ai/agent_client.dart';
import '../ai/agent_tools.dart';
import '../ai/chat_store.dart';
import '../ai/provider_config.dart';
import '../settings/settings_store.dart';
import '../theme/app_colors.dart';
import '../version/checkpoint_store.dart';
import '../version/git_staging.dart';
import '../workspace/workspace_controller.dart';
import 'diff_view.dart';
import 'empty_state.dart';
import 'git_staging_panel.dart';

/// B3-5 恢复三选项（Cline 式显式解耦；Restore Files / Restore Task Only /
/// Restore Files&Task，https://docs.cline.bot/core-workflows/checkpoints ）。
/// 与 B1-7 的 truncateConversation 共用对话数据层，与既有
/// restoreWorkspaceTo 共用文件数据层。
enum RestoreScopeOption {
  /// 仅恢复文件（原恢复语义：工作区写回节点内容，当前现场自动入 Redo）。
  files,

  /// 仅恢复对话（截断到该节点对应的助手消息，不碰工作区文件）。
  task,

  /// 两者同退（先恢复文件，再截断对话）。
  both;

  String get label {
    switch (this) {
      case RestoreScopeOption.files:
        return '仅恢复文件';
      case RestoreScopeOption.task:
        return '仅恢复对话';
      case RestoreScopeOption.both:
        return '恢复文件 + 对话';
    }
  }

  String get desc {
    switch (this) {
      case RestoreScopeOption.files:
        return '工作区写回该版本内容；对话历史不动。当前现场自动入 Redo 栈。';
      case RestoreScopeOption.task:
        return '只把对话截断到该版本对应的消息；工作区文件不动。';
      case RestoreScopeOption.both:
        return '先恢复文件，再把对话截断到该版本对应的消息。';
    }
  }
}

/// B3-5：节点 → 对话截断锚点（测试可见）：取会话中 afterVersionId 等于
/// 该节点 id 的最后一条消息。AI 轮末 checkpoint 与助手消息经
/// afterVersionId 双向绑定（agent_runner 轮末落节点时写入消息字段），
/// 因此"恢复对话"精确截到该版本对应的时点；无绑定（轮间自动备份/
/// 手动节点）返回 null，调用方禁用对话类选项。
String? chatAnchorForVersionForTest(
  List<ChatMessage> messages,
  String versionId,
) {
  for (var i = messages.length - 1; i >= 0; i--) {
    if (messages[i].afterVersionId == versionId) return messages[i].id;
  }
  return null;
}

/// H19（Zed 1.27.0 同类能力）：AI 拟名 prompt 构造（测试可见）——
/// 携带最近提交消息样例（[commitSubjects]，新→旧，最多取 3 条）供模型
/// 学习用户的提交风格（type 前缀/措辞粒度/语言），样例仅作风格参考，
/// 不参与节点内容描述。
String nodeNamingPromptForTest(
  CheckpointInfo info,
  List<String> commitSubjects,
) {
  final buf = StringBuffer(
    '你是版本节点命名助手。请为一次工作区快照生成简短的变更消息，'
    'Conventional Commits 风格（type: subject），只输出消息本身。\n'
    '规则：\n'
    '- type 限 feat/fix/refactor/perf/test/docs/chore/revert\n'
    '- subject 用中文、动词开头，≤40 字，不加句号\n'
    '- 只输出一行消息，不要解释、不要围栏\n\n',
  );
  final subjects = commitSubjects
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .take(3)
      .toList(growable: false);
  if (subjects.isNotEmpty) {
    buf.write('最近提交风格样例（学习 type 前缀与措辞粒度，仅供参考）：\n');
    for (final s in subjects) {
      buf.writeln('- $s');
    }
    buf.write('\n');
  }
  buf.write('节点类型：${info.kind}\n');
  buf.write('原消息（可能为机械拼接，仅参考）：${info.message}\n');
  buf.write('涉及文件（${info.files.length} 个）：\n');
  buf.write(info.files.take(20).map((e) => '- $e').join('\n'));
  return buf.toString();
}

/// H11（VS Code 1.143 Working Set 同类能力）：逐文件 Undo 前复检
/// （A5-10 复核：ide_shell_chat_revert.dart 生产链在用，保留公开 API；
/// 仅 workingSetPendingFilesForTest 为测试装配入口）。口径：目标文件盘上
/// 当前内容必须仍等于该轮版本节点（[versionId]）记录的内容——本轮之后
/// 的人工/外部再改都会造成内容漂移，此时拒绝 Undo 防覆盖人工改动（内容
/// 比对比 mtime 更强的 hash 复检）。返回 null=放行；否则返回拒绝原因。
/// >2MB 大文件对齐版本库直通口径放行（restore/回退本就跳过其覆写）；
/// 版本内容缺失（二进制/数据缺失）与文件消失按漂移拒绝，fail-closed。
Future<String?> workingSetUndoGuardForTest({
  required CheckpointStore store,
  required String versionId,
  required String relativePath,
}) async {
  final root = store.rootPath;
  if (root == null) return '未打开项目，无法回退';
  String? versionText;
  try {
    versionText = await store.fileContentAt(versionId, relativePath);
  } catch (_) {}
  if (versionText == null) {
    return '该版本无可比对文本（二进制或数据缺失），已拒绝回退以防覆盖：$relativePath';
  }
  final f = File(p.join(root, relativePath));
  if (!await f.exists()) {
    return '文件已不存在（可能被人工删除），已拒绝回退：$relativePath';
  }
  try {
    // 有界读（单 openRead 句柄内判大+读）消除预检后裸 readAsString 的
    // TOCTOU 窗口；null（超 2MB/读失败）保持现"超限 return null"口径。
    final bytes = await CheckpointStore.readFileBounded(f, 2 * 1024 * 1024);
    if (bytes == null) return null;
    final disk = utf8.decode(bytes);
    if (disk == versionText) return null;
    return '文件在本轮之后又被修改（人工改动？），已拒绝回退以防覆盖：$relativePath';
  } catch (e) {
    return '读取文件失败，已拒绝回退：$relativePath（$e）';
  }
}

/// H11：Working Set 待审清单装配（A5-10：仅供测试，标 @visibleForTesting）。
/// [files] 为本轮改动文件，[keptFiles] 为已 Keep 标记，[contentDrifted]
/// 复检该文件盘上内容是否已相对该轮版本节点漂移（人工/AI 再改）。口径：
/// - 未 Keep → 待审；
/// - 已 Keep 且无漂移 → 不再列出（Keep 后不再列出）；
/// - 已 Keep 但漂移（文件被再改）→ 重新进入待审（reopened=true）。
@visibleForTesting
Future<List<({String path, bool reopened})>> workingSetPendingFilesForTest({
  required List<String> files,
  required List<String> keptFiles,
  required Future<bool> Function(String relativePath) contentDrifted,
}) async {
  final out = <({String path, bool reopened})>[];
  for (final f in files) {
    if (f.endsWith('.DS_Store')) continue;
    if (!keptFiles.contains(f)) {
      out.add((path: f, reopened: false));
      continue;
    }
    if (await contentDrifted(f)) {
      out.add((path: f, reopened: true));
    }
  }
  return out;
}

/// 版本页：节点浏览 + 单节点 Restore + Redo。
/// Restore 前当前现场自动入 Redo 栈（store 内最多 20 条），误恢复可一键回去。
class VersionPanel extends StatefulWidget {
  const VersionPanel({super.key, this.onClose});

  final VoidCallback? onClose;

  @override
  State<VersionPanel> createState() => _VersionPanelState();
}

class _VersionPanelState extends State<VersionPanel> {
  CheckpointStore? _store;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = CheckpointScope.of(context);
    if (identical(store, _store)) return;
    _store?.setPendingEnabled(false);
    _store = store;
    // 未记录变更只在面板可见时扫描：不可见时 watch burst 只置脏标，
    // 不白跑全量扫描（工作区上千文件时这是纯浪费）。
    store.setPendingEnabled(true);
    unawaited(store.refreshPendingChanges(force: true));
  }

  @override
  void dispose() {
    _store?.setPendingEnabled(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final store = CheckpointScope.of(context);
    return AnimatedBuilder(
      animation: store,
      builder: (context, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Row(
                children: [
                  Text(
                    '版本管理',
                    style: TextStyle(
                      color: colors.textSecondary,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.4,
                    ),
                  ),
                  const Spacer(),
                  if (store.canRedo)
                    // U5.1：Redo 对齐面板小按钮档位（zero 最小尺寸 + h8/v4 +
                    // compact + shrinkWrap），与同面板「恢复」小按钮同规格。
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        minimumSize: Size.zero,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: store.busy
                          ? null
                          : () => _redo(context, store),
                      icon: const Icon(Icons.redo_rounded, size: 14),
                      label: Text(
                        'Redo${store.redoLabels.isNotEmpty ? '（${store.redoLabels.length}）' : ''}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  // A23：回收站入口——列出 AgentTools 回收站条目，支持原相对路径恢复。
                  _VersionHeaderButton(
                    tooltip: '回收站',
                    onPressed: store.rootPath == null
                        ? null
                        : () => _showTrash(context, store),
                    icon: Icons.delete_outline_rounded,
                  ),
                  // H10：Git hunk 级暂存视图入口——未暂存/已暂存 diff 按
                  // hunk stage/unstage/restore（复用既有 git 工具层）。
                  _VersionHeaderButton(
                    tooltip: 'Git 暂存',
                    onPressed: store.rootPath == null
                        ? null
                        : () => showGitStagingDialog(
                            context,
                            rootPath: store.rootPath!,
                          ),
                    icon: Icons.call_split_rounded,
                  ),
                  _VersionHeaderButton(
                    tooltip: '刷新',
                    onPressed: store.rootPath == null
                        ? null
                        : () => store.refresh(),
                    icon: Icons.refresh_rounded,
                  ),
                  if (widget.onClose != null)
                    _VersionHeaderButton(
                      tooltip: '关闭',
                      onPressed: widget.onClose,
                      icon: Icons.close_rounded,
                    ),
                ],
              ),
            ),
            Expanded(child: _buildBody(context, store)),
          ],
        );
      },
    );
  }

  Future<void> _redo(BuildContext context, CheckpointStore store) async {
    try {
      final label = await store.redoLastRestore();
      if (!context.mounted) return;
      try {
        await WorkspaceScope.maybeOf(context)?.notifyExternalChanges();
      } catch (_) {}
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(label == null ? '无可 Redo 的现场' : '已 Redo 回到：$label'),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Redo 失败：$e')));
    }
  }

  /// A23 回收站：列出 `<root>/.my_ide/trash/` 条目，支持恢复到原相对路径。
  /// 仅读 AgentTools 公开接口（trashList/trashRestore），工具内部已有
  /// 敏感路径与链出区外复检。
  Future<void> _showTrash(BuildContext context, CheckpointStore store) async {
    final root = store.rootPath;
    if (root == null || !context.mounted) return;
    final tools = AgentTools(rootPath: root);
    List<String> entries;
    try {
      entries = await tools.trashList();
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('读取回收站失败：$e')));
      return;
    }
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogCtx) {
        // 恢复成功后从列表移除条目：StatefulBuilder 局部刷新，不重弹对话框。
        var pending = List<String>.from(entries);
        return AlertDialog(
          title: const Text('回收站'),
          // E17：ConstrainedBox 兜底——小窗口下固定 SizedBox 会被裁切，
          // 上限内收缩保证弹窗永远完整可见。
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520, maxHeight: 380),
            child: SizedBox(
              width: 480,
              height: 340,
              child: StatefulBuilder(
                builder: (ctx, setLocal) {
                  if (pending.isEmpty) {
                    return const EmptyState(
                      icon: Icons.delete_outline_rounded,
                      title: '回收站为空',
                      detail: 'Agent 删除的文件会先移入回收站，可在此一键恢复到原路径',
                    );
                  }
                  return ListView.separated(
                    itemCount: pending.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 4),
                    itemBuilder: (ctx, index) {
                      final name = pending[index];
                      return Row(
                        children: [
                          Expanded(
                            child: Text(
                              name,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                fontFamily: 'Menlo',
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: () async {
                              try {
                                // 不传 to：trashRestore 默认剥离回收站前缀，
                                // 按原相对路径恢复。
                                final r = await tools.trashRestore(name);
                                if (!ctx.mounted) return;
                                ScaffoldMessenger.of(ctx).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      r.ok
                                          ? '已恢复：${r.output}'
                                          : '恢复失败：${r.output}',
                                    ),
                                  ),
                                );
                                if (r.ok) setLocal(() => pending.remove(name));
                              } catch (e) {
                                if (!ctx.mounted) return;
                                ScaffoldMessenger.of(ctx).showSnackBar(
                                  SnackBar(content: Text('恢复失败：$e')),
                                );
                              }
                            },
                            child: const Text('恢复'),
                          ),
                        ],
                      );
                    },
                  );
                },
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
  }

  Widget _buildBody(BuildContext context, CheckpointStore store) {
    if (store.rootPath == null) {
      // UI-3：收敛到统一 EmptyState 组件（D13 规格），手写空态删除。
      return const EmptyState(
        icon: Icons.folder_open_rounded,
        title: '先打开项目后启用节点查看',
        detail: '打开本地文件夹后，这里会列出每次编辑产生的版本节点',
      );
    }
    if (store.busy &&
        store.checkpoints.isEmpty &&
        store.pendingCount == 0 &&
        !store.pendingScanning) {
      return const Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    // 未记录变更卡常驻第一项（git status 的等价物）：面板不再是"只有历史
    // 节点"，任何外部改动/拖入/删除都会先落在这张卡里，点「记录」才成节点。
    final nodes = store.checkpoints;
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 12),
      itemCount: nodes.length + 1,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, index) {
        if (index == 0) return const _PendingChangesCard();
        final cp = nodes[index - 1];
        // 按 id 加 key：refresh 后列表项复用时展开态/已加载 _changes 不会错挂节点。
        return _VersionNodeCard(key: ValueKey(cp.id), info: cp);
      },
    );
  }
}

/// 「未记录变更」卡：工作区 ↔ 最新节点的净差异（git status 口径）。
///
/// * 拖入文件、外部编辑、命令行删除都会自动出现在这里；
/// * 同一文件反复变化只留一条，改回原样自动消失；
/// * 点「记录」才落节点，等价 `git commit -a`。
class _PendingChangesCard extends StatefulWidget {
  const _PendingChangesCard();

  @override
  State<_PendingChangesCard> createState() => _PendingChangesCardState();
}

class _PendingChangesCardState extends State<_PendingChangesCard> {
  bool _expanded = false;
  bool _recording = false;

  Future<void> _record(CheckpointStore store) async {
    if (_recording) return;
    setState(() => _recording = true);
    try {
      final info = await store.recordPendingChanges();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            info == null ? '没有可记录的改动' : '已记录：${info.message}',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('记录失败：$e')));
    } finally {
      if (mounted) setState(() => _recording = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final store = CheckpointScope.of(context);
    final changes = store.pendingChanges;
    final hasBase = store.pendingBaseId != null;
    final count = changes.length;
    final scanning = store.pendingScanning;
    final String summary;
    if (!hasBase) {
      // 打开项目时基线 checkpoint 还在写盘、清单尚未扫完：别把"正在算"说成
      // "没有基线"，否则用户会以为版本库是空的。
      summary = scanning
          ? '扫描中 · 基线加载完成后开始比对'
          : '尚未建立基线 · 记录一次后开始比对';
    } else if (count == 0) {
      summary = '与最新版本一致';
    } else {
      summary = '$count 个文件未记录';
    }
    final canRecord = hasBase ? count > 0 : store.checkpoints.isEmpty;
    return Container(
      decoration: BoxDecoration(
        color: colors.panelHover.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: count > 0 ? colors.accent.withValues(alpha: 0.5) : colors.border,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: count == 0
                ? null
                : () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
              child: Row(
                children: [
                  Icon(
                    Icons.unpublished_rounded,
                    size: 14,
                    color: count > 0 ? colors.accent : colors.textMuted,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '未记录变更',
                    style: TextStyle(
                      color: colors.textSecondary,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      summary,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: colors.textMuted, fontSize: 11),
                    ),
                  ),
                  if (scanning)
                    const Padding(
                      padding: EdgeInsets.only(right: 6),
                      child: SizedBox(
                        width: 10,
                        height: 10,
                        child: CircularProgressIndicator(strokeWidth: 1.5),
                      ),
                    ),
                  if (count > 0)
                    Icon(
                      _expanded
                          ? Icons.keyboard_arrow_down_rounded
                          : Icons.keyboard_arrow_right_rounded,
                      size: 16,
                      color: colors.textMuted,
                    ),
                  const SizedBox(width: 4),
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: Size.zero,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: canRecord && !_recording && !store.busy
                        ? () => _record(store)
                        : null,
                    child: Text(
                      !hasBase ? '建立基线' : '记录',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_expanded && count > 0)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: ListView.builder(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
                itemCount: count,
                itemBuilder: (context, i) =>
                    _PendingFileRow(key: ValueKey(changes[i].path), change: changes[i]),
              ),
            ),
        ],
      ),
    );
  }
}

/// 未记录变更的单个文件行：点开按需算行级 diff（扫描期不算，避免逐文件
/// 建 diff 拖慢面板）。
class _PendingFileRow extends StatelessWidget {
  const _PendingFileRow({super.key, required this.change});

  final FileChange change;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final icon = change.type == 'added'
        ? Icons.add_rounded
        : change.type == 'deleted'
        ? Icons.remove_rounded
        : Icons.edit_rounded;
    return InkWell(
      onTap: () => _showPendingDiff(context),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 4),
        child: Row(
          children: [
            Icon(icon, size: 13, color: colors.textMuted),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                change.path,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: colors.textSecondary,
                  fontSize: 12,
                  fontFamily: 'Menlo',
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              change.type,
              style: TextStyle(color: colors.textMuted, fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showPendingDiff(BuildContext context) async {
    String diff;
    try {
      diff = await CheckpointScope.of(context).pendingDiffOf(change);
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('计算差异失败：$e')));
      return;
    }
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => DiffDialog(
        title: '${change.path} · 未记录变更',
        diff: diff.isEmpty ? '（无可显示的差异）' : diff,
      ),
    );
  }
}

class _VersionNodeCard extends StatefulWidget {
  const _VersionNodeCard({super.key, required this.info});

  final CheckpointInfo info;

  @override
  State<_VersionNodeCard> createState() => _VersionNodeCardState();
}

class _VersionNodeCardState extends State<_VersionNodeCard> {
  bool _expanded = false;
  List<FileChange>? _changes;
  bool _loadingChanges = false;
  bool _restoring = false;
  // R20-F3：AI 拟名在途态。
  bool _naming = false;

  /// R20-F3：AI 拟名——按节点元信息（kind/文件清单/原消息）经当前模型
  /// 单发非工具请求生成 Conventional Commits 风格消息（Void/Zed 同类
  /// 功能口径），生成成功即 renameCheckpoint 落 manifest；失败仅提示，
  /// 不阻塞面板。生成不携带文件正文（只给路径清单，避免大 diff 进上下文）。
  Future<void> _aiName() async {
    if (_naming) return;
    final store = CheckpointScope.of(context);
    if (store.busy) return;
    final settings = SettingsStore.instance;
    final providers = settings.providersRaw
        .map((e) => AiProviderConfig.fromJson(e))
        .toList();
    final pid = settings.activeProviderId;
    final mid = settings.activeModelId;
    AiProviderConfig? provider;
    AiModelOption? model;
    for (final p in providers) {
      if (p.id != pid) continue;
      for (final m in p.models) {
        if (m.id == mid && m.enabled) {
          provider = p;
          model = m;
        }
      }
    }
    if (provider == null || model == null) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('未配置可用模型，无法 AI 拟名')));
      return;
    }
    setState(() => _naming = true);
    try {
      final info = widget.info;
      // H19：取最近 3 条提交主题学习风格；非仓库/无提交/失败均回落空样例。
      var subjects = const <String>[];
      final root = store.rootPath;
      if (root != null) {
        try {
          subjects = await GitStaging.recentCommitSubjects(root, n: 3);
        } catch (_) {}
      }
      final prompt = nodeNamingPromptForTest(info, subjects);
      final reply = StringBuffer();
      final client = AgentClient();
      try {
        await for (final event in client.streamChat(
          provider: provider,
          model: model,
          messages: [
            {'role': 'user', 'content': prompt},
          ],
          tools: null,
          toolChoiceAuto: false,
        )) {
          // B5（2026-12-22）：面板卸载即断流——VersionPanel 为叠层面板，
          // 生成中切走活动项即 dispose；此前循环无 mounted 守卫，请求空转
          // 到服务端结束（对照 float_chat 逐事件 gen+mounted 守卫口径）。
          // finally 的 client.dispose 仍会收口连接。
          if (!mounted) break;
          if (event.content != null) reply.write(event.content);
          if (event.done) break;
        }
      } finally {
        try {
          client.dispose();
        } catch (_) {}
      }
      var out = reply.toString().trim();
      if (out.startsWith('```')) {
        final firstNl = out.indexOf('\n');
        if (firstNl > 0) out = out.substring(firstNl + 1);
        final lastFence = out.lastIndexOf('```');
        if (lastFence > 0) out = out.substring(0, lastFence);
        out = out.trim();
      }
      out = out.split('\n').first.trim();
      if (out.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('AI 拟名返回为空，已保留原消息')));
        return;
      }
      await store.renameCheckpoint(info.id, out);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('AI 拟名失败：$e')));
    } finally {
      if (mounted) setState(() => _naming = false);
    }
  }

  Future<void> _toggle() async {
    setState(() => _expanded = !_expanded);
    if (_expanded && _changes == null && !_loadingChanges) {
      setState(() => _loadingChanges = true);
      try {
        final store = CheckpointScope.of(context);
        final changes = await store.changesOf(widget.info.id);
        if (!mounted) return;
        setState(() {
          _changes = changes;
          _loadingChanges = false;
        });
      } catch (e) {
        // F8：加载失败给状态提示；_loadingChanges 在 finally 复位，
        // 否则异常后永远转圈、重试也被 !_loadingChanges 挡住。
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('加载变更列表失败：$e')));
      } finally {
        if (mounted && _loadingChanges) {
          setState(() => _loadingChanges = false);
        }
      }
    }
  }

  Future<void> _restore() async {
    if (_restoring) return;
    final store = CheckpointScope.of(context);
    if (store.busy) return;
    // B3-5：对话锚点解析——无锚点（轮间备份/手动节点）时对话类选项禁用。
    ChatStore? chats;
    try {
      chats = ChatScope.of(context);
    } catch (_) {
      chats = null;
    }
    final session = chats?.active;
    final anchor = session == null
        ? null
        : chatAnchorForVersionForTest(session.messages, widget.info.id);
    var picked = RestoreScopeOption.files;
    final chosen = await showDialog<RestoreScopeOption>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialog) {
            final colors = IdeColors.of(ctx);
            return AlertDialog(
              title: const Text('恢复到该版本'),
              // C3（2026-12-22）：E17 同口径钳制——小窗口下固定 SizedBox
              // 被裁切（回收站弹窗 :317 先例），上限内收缩 + 高度不足可滚动。
              content: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 460,
                  maxHeight: 420,
                ),
                child: SingleChildScrollView(
                  child: SizedBox(
                    width: 420,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '节点 ${widget.info.id}：${widget.info.message}',
                          style: TextStyle(
                            fontSize: 11,
                            color: colors.textMuted,
                          ),
                        ),
                        const SizedBox(height: 10),
                        // D5-L1：RadioListTile 的 groupValue/onChanged 弃用
                        // （v3.32 起）——改用 RadioGroup 祖先统一管理选中态，
                        // 无锚点选项用 enabled 禁用。
                        RadioGroup<RestoreScopeOption>(
                          groupValue: picked,
                          onChanged: (v) =>
                              setDialog(() => picked = v ?? picked),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final opt in RestoreScopeOption.values)
                                RadioListTile<RestoreScopeOption>(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  value: opt,
                                  // 无锚点：对话类选项禁用（仅文件可选）。
                                  enabled:
                                      opt == RestoreScopeOption.files ||
                                      anchor != null,
                                  title: Text(opt.label),
                                  subtitle: Text(
                                    opt == RestoreScopeOption.files
                                        ? opt.desc
                                        : anchor == null
                                        ? '该版本无对话锚点（非 AI 轮末节点），不可选'
                                        : opt.desc,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      // E8：此前禁用分支与可用分支同色（恒等三元
                                      // 死条件）——禁用项淡一档以示不可选。
                                      color:
                                          opt == RestoreScopeOption.files ||
                                              anchor != null
                                          ? colors.textMuted
                                          : colors.textMuted.withValues(
                                              alpha: 0.6,
                                            ),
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
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(ctx).pop(picked),
                  child: const Text('恢复'),
                ),
              ],
            );
          },
        );
      },
    );
    if (chosen == null || !mounted) return;
    setState(() => _restoring = true);
    try {
      final wantsFiles =
          chosen == RestoreScopeOption.files ||
          chosen == RestoreScopeOption.both;
      final wantsTask =
          chosen == RestoreScopeOption.task ||
          chosen == RestoreScopeOption.both;
      if (wantsFiles) {
        await store.restoreWorkspaceTo(widget.info.id);
        if (!mounted) return;
        try {
          await WorkspaceScope.maybeOf(context)?.notifyExternalChanges();
        } catch (_) {}
      }
      if (wantsTask && anchor != null && chats != null && session != null) {
        final truncated = await chats.truncateConversation(
          sessionId: session.id,
          untilMessageId: anchor,
        );
        if (!truncated && mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('对话截断失败（会话可能已删除）')));
        }
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            wantsFiles
                ? '已恢复到 ${widget.info.id}（文件），可用右上 Redo 回去'
                : '对话已截断到版本 ${widget.info.id} 对应时点',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('恢复失败：$e')));
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final cp = widget.info;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: colors.panelElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: _toggle,
            child: Row(
              children: [
                Icon(
                  _expanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  size: 16,
                  color: colors.textMuted,
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: colors.accentSoft,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    cp.kind,
                    style: TextStyle(
                      color: colors.accent,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    cp.message,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: colors.textPrimary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                // R20-F3：AI 拟名——单发非工具请求生成节点消息并落 manifest。
                IconButton(
                  tooltip: 'AI 拟名',
                  onPressed: _naming ? null : _aiName,
                  icon: _naming
                      ? const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          Icons.auto_awesome_rounded,
                          size: 16,
                          semanticLabel: 'AI 拟名',
                          color: colors.textMuted,
                        ),
                ),
                TextButton(
                  style: TextButton.styleFrom(
                    minimumSize: Size.zero,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: _restoring ? null : _restore,
                  child: _restoring
                      ? const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('恢复', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 22, top: 4),
            // E17：sha 截短 8 位（12 位全贴对用户无意义）+ 相对时间 +
            // kind 分色（auto/manual 一眼可分，不必读全文）。
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text:
                        '${cp.id.length > 8 ? cp.id.substring(0, 8) : cp.id} · ',
                  ),
                  TextSpan(text: _formatTime(cp.createdAt)),
                  const TextSpan(text: ' · '),
                  TextSpan(
                    text: cp.kind,
                    style: TextStyle(
                      color: _kindColor(colors, cp.kind),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  TextSpan(text: ' · ${cp.files.length} 个文件'),
                ],
              ),
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 11,
                fontFamily: 'Menlo',
              ),
            ),
          ),
          if (_expanded) ...[
            const SizedBox(height: 8),
            if (_loadingChanges)
              const Padding(
                padding: EdgeInsets.all(8),
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else if (_changes == null || _changes!.isEmpty)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  '（无文件变化，仅对话节点）',
                  style: TextStyle(color: colors.textMuted, fontSize: 12),
                ),
              )
            else
              for (final c in _changes!.where(
                (e) => !e.path.endsWith('.DS_Store'),
              ))
                _FileChangeRow(change: c, versionId: cp.id),
          ],
        ],
      ),
    );
  }

  // E17：7 天内显示相对时间（刚/N 分钟前/N 小时前/昨天），更老的回落绝对
  // 时间——版本列表里用户关心的是"多久前"，绝对日期只在回顾旧版本时有用。
  String _formatTime(DateTime time) {
    final diff = DateTime.now().difference(time);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24) return '${diff.inHours} 小时前';
    if (diff.inHours < 48) return '昨天';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(time.month)}-${two(time.day)} ${two(time.hour)}:${two(time.minute)}';
  }

  /// E17：kind 分色——手动保存/自动备份/影子恢复一眼可分。
  Color _kindColor(IdeColors colors, String kind) {
    switch (kind) {
      case 'manual':
        return colors.accent;
      case 'shadow':
        return colors.statusWarn;
      // 基线快照（打开项目时的现状）与其它自动节点区分开：它是"起点"，
      // 不是一次改动，后面所有外部改动都相对它算净差异。
      case 'baseline':
        return colors.statusWarn;
      // 外部改动自动记录（谁改的都算，git 口径）：与手动建版区分色。
      case 'auto-external':
        return colors.statusWarn;
      default:
        return colors.textMuted;
    }
  }
}

class _FileChangeRow extends StatelessWidget {
  const _FileChangeRow({required this.change, required this.versionId});

  final FileChange change;
  final String versionId;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final icon = change.type == 'added'
        ? Icons.add_rounded
        : change.type == 'deleted'
        ? Icons.remove_rounded
        : Icons.edit_rounded;
    return InkWell(
      onTap: () => _showDiff(context),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
        child: Row(
          children: [
            Icon(icon, size: 14, color: colors.textMuted),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                change.path,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: colors.textSecondary,
                  fontSize: 12,
                  fontFamily: 'Menlo',
                ),
              ),
            ),
            Text(
              change.type,
              style: TextStyle(color: colors.textMuted, fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showDiff(BuildContext context) async {
    // F8：diff 计算失败同样给状态提示，不静默吞异常炸到全局错误区。
    String diff;
    try {
      final store = CheckpointScope.of(context);
      diff = await store.lineDiff(versionId, change.path);
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('计算差异失败：$e')));
      return;
    }
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => DiffDialog(
        title: '${change.path} @ $versionId',
        diff: diff.isEmpty ? '（无可显示的差异）' : diff,
      ),
    );
  }
}

/// 版本面板头部统一小按钮：28px 真宽 + hover panelHover 背景，
/// 与 AI 面板头部按钮规格一致。
class _VersionHeaderButton extends StatelessWidget {
  const _VersionHeaderButton({
    required this.tooltip,
    required this.icon,
    this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return IconButton(
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
      style: ButtonStyle(
        minimumSize: WidgetStateProperty.all(const Size(28, 28)),
        maximumSize: WidgetStateProperty.all(const Size(28, 28)),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.hovered)) return colors.panelHover;
          return Colors.transparent;
        }),
      ),
      onPressed: onPressed,
      icon: Icon(
        icon,
        size: 16,
        semanticLabel: tooltip,
        color: colors.textMuted,
      ),
    );
  }
}
