import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../theme/app_colors.dart';
import '../version/checkpoint_store.dart';
import '../version/git_staging.dart';

/// H10 Git hunk 级暂存视图（Zed 1.11.0 同类能力）：
/// 未暂存/已暂存两组改动按文件分块、按 hunk 粒度
/// 暂存（stage）/取消暂存（unstage）/放弃工作区改动（restore）。
/// 数据层见 version/git_staging.dart（复用既有 git 有界执行工具层）。

/// 单个 hunk 的操作。
enum _HunkAction { stage, unstage, discard }

/// H17(b)（VS Code 1.143 commit message box 草稿保留同类能力）：
/// 未提交 commit message 草稿按项目落盘
/// `<root>/.my_ide/git_commit_draft.txt`——输入防抖写盘（防抖由面板侧
/// Timer 承担），面板打开即恢复（重启语义），提交成功即清。
/// 静态 IO 入口公开（测试可见）：草稿保存/恢复/清除直接单测。
class GitCommitDraft {
  GitCommitDraft._();

  /// 输入停止后多久落盘。
  static const Duration debounceDelay = Duration(milliseconds: 600);

  /// 草稿上限：防失控粘贴把会话目录塞满（超出截断保存）。
  static const int maxLength = 4000;

  static File _file(String rootPath) =>
      File(p.join(rootPath, '.my_ide', 'git_commit_draft.txt'));

  /// 读取草稿（重启恢复）；缺失/读失败一律返回空串，不抛错。
  static Future<String> load(String rootPath) async {
    try {
      final f = _file(rootPath);
      if (!await f.exists()) return '';
      final text = await f.readAsString();
      return text.length > maxLength ? text.substring(0, maxLength) : text;
    } catch (_) {
      return '';
    }
  }

  /// 写入草稿；空白文本视同清除（空输入不再留陈旧草稿）。
  /// 写失败静默（草稿丢失可接受，不阻断提交流程）。
  static Future<void> save(String rootPath, String text) async {
    final t = text.length > maxLength ? text.substring(0, maxLength) : text;
    if (t.trim().isEmpty) {
      await clear(rootPath);
      return;
    }
    try {
      final f = _file(rootPath);
      await f.parent.create(recursive: true);
      await f.writeAsString(t, flush: true);
    } catch (_) {}
  }

  /// 清除草稿（提交成功后调用；缺失时静默）。
  static Future<void> clear(String rootPath) async {
    try {
      final f = _file(rootPath);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}

/// git 状态标记（A/M/D）：按文件类型着色与图标。
String _statusTag(GitFilePatch f) {
  if (f.isNewFile) return 'A';
  if (f.isDeletedFile) return 'D';
  return 'M';
}

class GitStagingPanel extends StatefulWidget {
  const GitStagingPanel({super.key, required this.rootPath, this.onClose});

  final String rootPath;
  final VoidCallback? onClose;

  @override
  State<GitStagingPanel> createState() => _GitStagingPanelState();
}

class _GitStagingPanelState extends State<GitStagingPanel> {
  bool _showStaged = false;
  GitStagingSnapshot? _snap;
  bool _loading = true;
  String? _error;
  /// 在途 hunk key（`path#index`）：操作期间禁用该 hunk 的按钮防双击。
  String? _busyKey;
  // H17(b)：commit message 草稿——输入框内容防抖落盘，重开面板恢复，
  // 提交成功即清。
  final _commitCtl = TextEditingController();
  Timer? _draftDebounce;
  bool _committing = false;

  @override
  void initState() {
    super.initState();
    _reload();
    _restoreDraft();
  }

  /// H17(b)：重启恢复——打开面板即读回上次未提交的提交信息草稿。
  Future<void> _restoreDraft() async {
    final text = await GitCommitDraft.load(widget.rootPath);
    if (!mounted || text.isEmpty || _commitCtl.text.isNotEmpty) return;
    setState(() => _commitCtl.text = text);
  }

  /// H17(b)：输入防抖落盘；同时刷新提交按钮可用态（依赖非空校验）。
  void _onCommitTextChanged(String text) {
    setState(() {});
    _draftDebounce?.cancel();
    _draftDebounce = Timer(GitCommitDraft.debounceDelay, () {
      unawaited(GitCommitDraft.save(widget.rootPath, text));
    });
  }

  @override
  void dispose() {
    // 关面板（含关窗）时把防抖在途的输入立即落盘，最后几笔不丢。
    _draftDebounce?.cancel();
    final pending = _commitCtl.text;
    if (pending.trim().isNotEmpty) {
      unawaited(GitCommitDraft.save(widget.rootPath, pending));
    }
    _commitCtl.dispose();
    super.dispose();
  }

  /// H17(b)：提交已暂存改动（`git commit -m`，有界执行）。返回
  /// (是否成功, 失败原因)；与 hunk 操作同口径经 SnackBar 透出失败。
  Future<(bool, String)> _commitStaged(String rootPath, String message) async {
    try {
      final res = await GitSnapshot.runProcessBounded(
        'git',
        [
          // 与 GitStaging 同口径的安全基参（commit 无需 diff 解析参数）。
          '-c',
          'safe.directory=*',
          '-c',
          'core.fsmonitor=false',
          '-C',
          rootPath,
          'commit',
          '-m',
          message,
        ],
        timeout: const Duration(seconds: 10),
      );
      if (res == null) return (false, 'git commit 超时或输出超限');
      if (res.exitCode != 0) {
        final err = '${res.stderr}'.trim();
        return (false, err.isEmpty ? 'git commit 失败' : err);
      }
      return (true, '');
    } catch (e) {
      return (false, 'git commit 失败：$e');
    }
  }

  Future<void> _commit() async {
    if (_committing) return;
    final message = _commitCtl.text.trim();
    final snap = _snap;
    if (message.isEmpty || snap == null || snap.staged.isEmpty) return;
    setState(() => _committing = true);
    final messenger = ScaffoldMessenger.of(context);
    final (ok, err) = await _commitStaged(widget.rootPath, message);
    if (!mounted) return;
    setState(() => _committing = false);
    if (!ok) {
      messenger.showSnackBar(SnackBar(content: Text('提交失败：$err')));
      return;
    }
    // 提交成功：输入框与草稿同清，随后刷新暂存视图。
    _draftDebounce?.cancel();
    _commitCtl.clear();
    await GitCommitDraft.clear(widget.rootPath);
    messenger.showSnackBar(const SnackBar(content: Text('已提交已暂存改动')));
    await _reload();
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final snap = await GitStaging.load(widget.rootPath);
    if (!mounted) return;
    setState(() {
      _snap = snap;
      _loading = false;
      _error = snap.error;
    });
  }

  Future<void> _applyHunk(GitFilePatch file, GitHunk hunk, _HunkAction action) async {
    if (_busyKey != null) return;
    final key = '${file.displayPath}#${hunk.header}';
    // 放弃工作区改动不可恢复：二次确认（与删除文件同口径的防误触）。
    if (action == _HunkAction.discard) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: IdeColors.of(ctx).panel,
          title: Text(
            '放弃此块改动？',
            style: TextStyle(color: IdeColors.of(ctx).textPrimary, fontSize: 15),
          ),
          content: Text(
            '将把「${file.displayPath}」中该块的工作区改动还原为已暂存内容，'
            '该操作不可通过本面板恢复。',
            style: TextStyle(
              color: IdeColors.of(ctx).textSecondary,
              fontSize: 13,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('放弃'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    setState(() => _busyKey = key);
    final messenger = ScaffoldMessenger.of(context);
    final (ok, err) = await GitStaging.applyHunk(
      widget.rootPath,
      hunk.patchText(file.fileHeaderText),
      cached: action != _HunkAction.discard,
      reverse: action != _HunkAction.stage,
    );
    if (!mounted) return;
    setState(() => _busyKey = null);
    if (!ok) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            action == _HunkAction.stage
                ? '暂存失败：$err'
                : action == _HunkAction.unstage
                ? '取消暂存失败：$err'
                : '放弃改动失败：$err',
          ),
        ),
      );
      return;
    }
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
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
              Icon(Icons.call_split_rounded, size: 16, color: colors.accent),
              const SizedBox(width: 8),
              Text(
                'Git 暂存',
                style: TextStyle(
                  color: colors.textSecondary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.4,
                ),
              ),
              const Spacer(),
              _StageModeChip(
                label: '未暂存(${_snap?.unstagedHunkCount ?? 0})',
                selected: !_showStaged,
                onTap: _loading ? null : () => setState(() => _showStaged = false),
              ),
              const SizedBox(width: 6),
              _StageModeChip(
                label: '已暂存(${_snap?.stagedHunkCount ?? 0})',
                selected: _showStaged,
                onTap: _loading ? null : () => setState(() => _showStaged = true),
              ),
              IconButton(
                tooltip: '刷新',
                visualDensity: VisualDensity.compact,
                onPressed: _loading ? null : _reload,
                icon: Icon(Icons.refresh_rounded, size: 16, color: colors.textMuted),
              ),
              if (widget.onClose != null)
                IconButton(
                  tooltip: '关闭',
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onClose,
                  icon: Icon(Icons.close_rounded, size: 16, color: colors.textMuted),
                ),
            ],
          ),
        ),
        Expanded(child: _buildBody(colors)),
        // H17(b)：commit message 输入与提交——草稿跨重启保留。
        if (_snap?.repoOk == true) _buildCommitBar(colors),
      ],
    );
  }

  Widget _buildCommitBar(IdeColors colors) {
    final hasStaged = (_snap?.staged.isNotEmpty ?? false);
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: colors.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _commitCtl,
              onChanged: _onCommitTextChanged,
              enabled: !_committing,
              maxLines: 1,
              style: TextStyle(color: colors.textPrimary, fontSize: 12.5),
              decoration: InputDecoration(
                isDense: true,
                hintText: '提交信息（未提交草稿跨重启保留）',
                hintStyle: TextStyle(color: colors.textMuted, fontSize: 12),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide(color: colors.border),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          if (_committing)
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            FilledButton(
              onPressed:
                  hasStaged && _commitCtl.text.trim().isNotEmpty
                      ? _commit
                      : null,
              child: const Text('提交', style: TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  Widget _buildBody(IdeColors colors) {
    if (_loading && _snap == null) {
      return const Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (_error != null && (_snap == null || !_snap!.repoOk)) {
      // U5.4：错误态升级——statusError 图标/标题 + 复用既有刷新回调的重试按钮。
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.error_outline_rounded,
                size: 28,
                color: colors.statusError,
              ),
              const SizedBox(height: 12),
              Text(
                '加载 Git 状态失败',
                style: TextStyle(
                  color: colors.statusError,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.textMuted, fontSize: 12),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _loading ? null : _reload,
                icon: const Icon(Icons.refresh_rounded, size: 14),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    final snap = _snap;
    if (snap == null) {
      return const SizedBox.shrink();
    }
    final files = _showStaged ? snap.staged : snap.unstaged;
    if (files.isEmpty) {
      // U5.4：空态对齐 D5 规格——图标+主/副文案两级层次，padding≥24。
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _showStaged
                    ? Icons.inventory_2_outlined
                    : Icons.edit_note_rounded,
                size: 28,
                color: colors.iconIdle,
              ),
              const SizedBox(height: 12),
              Text(
                _showStaged ? '暂无已暂存改动' : '暂无未暂存改动',
                style: TextStyle(
                  color: colors.textSecondary,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _showStaged
                    ? '从「未暂存」逐块暂存后，改动会汇集到这里等待提交'
                    : '文件改动按块列出，可逐块暂存或放弃',
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.textMuted, fontSize: 12),
              ),
            ],
          ),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 12),
      itemCount: files.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final f = files[index];
        return _GitFileCard(
          key: ValueKey('${_showStaged ? 'staged' : 'unstaged'}:${f.displayPath}'),
          file: f,
          staged: _showStaged,
          busyKey: _busyKey,
          onAction: (hunk, action) => _applyHunk(f, hunk, action),
        );
      },
    );
  }
}

/// 未暂存/已暂存视图切换 chip。
class _StageModeChip extends StatelessWidget {
  const _StageModeChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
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
    );
  }
}

class _GitFileCard extends StatelessWidget {
  const _GitFileCard({
    super.key,
    required this.file,
    required this.staged,
    required this.busyKey,
    required this.onAction,
  });

  final GitFilePatch file;
  final bool staged;
  final String? busyKey;
  final void Function(GitHunk hunk, _HunkAction action) onAction;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final tag = _statusTag(file);
    final tagColor = file.isNewFile
        ? colors.statusOk
        : file.isDeletedFile
        ? colors.statusError
        : colors.accent;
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
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: tagColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  tag,
                  style: TextStyle(
                    color: tagColor,
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    fontFamily: 'Menlo',
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  file.displayPath,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'Menlo',
                  ),
                ),
              ),
              // H10：文件级 ± 行数统计头（各 hunk 加减行合计）。
              if (!file.isBinary) ...[
                Text(
                  '+${file.hunks.fold<int>(0, (n, h) => n + h.addedCount)}',
                  style: TextStyle(
                    color: colors.statusOk,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'Menlo',
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  '-${file.hunks.fold<int>(0, (n, h) => n + h.removedCount)}',
                  style: TextStyle(
                    color: colors.statusError,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'Menlo',
                  ),
                ),
                const SizedBox(width: 2),
              ],
              if (file.isBinary)
                Text(
                  '二进制文件',
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                ),
            ],
          ),
          if (!file.isBinary) ...[
            const SizedBox(height: 4),
            for (var i = 0; i < file.hunks.length; i++)
              _GitHunkCard(
                // A5-8：按 hunk.header 加 key——暂存/放弃后重载按位置复用
                // State，展开态错挂相邻块。
                key: ValueKey('hunk-${file.displayPath}-${file.hunks[i].header}'),
                hunk: file.hunks[i],
                hunkIndex: i,
                staged: staged,
                busy: busyKey == '${file.displayPath}#${file.hunks[i].header}',
                anyBusy: busyKey != null,
                onAction: onAction,
              ),
          ],
        ],
      ),
    );
  }
}

class _GitHunkCard extends StatefulWidget {
  const _GitHunkCard({
    super.key,
    required this.hunk,
    required this.hunkIndex,
    required this.staged,
    required this.busy,
    required this.anyBusy,
    required this.onAction,
  });

  final GitHunk hunk;
  final int hunkIndex;
  final bool staged;
  final bool busy;
  final bool anyBusy;
  final void Function(GitHunk hunk, _HunkAction action) onAction;

  @override
  State<_GitHunkCard> createState() => _GitHunkCardState();
}

class _GitHunkCardState extends State<_GitHunkCard> {
  bool _expanded = false;

  /// U5.4：hunk 行渲染对齐 DiffView（lib/ui/diff_view.dart）口径——
  /// 逐行淡底（addBg/delBg 亮暗对）+ +/- 标记列 + 专色前景，替代此前
  /// 整行语义 statusOk/statusError 染色。配色常量为 diff_view 已声明的
  /// 豁免点（亮暗 diff 底色对），跨库不引用其私有成员，就地复制。
  Widget _hunkDiffLine(BuildContext context, String line) {
    final colors = IdeColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final addBg = (isDark ? const Color(0xFF1B4332) : const Color(0xFFE6FFEC))
        .withValues(alpha: isDark ? 0.55 : 1);
    final delBg = (isDark ? const Color(0xFF4A1C24) : const Color(0xFFFFEBE9))
        .withValues(alpha: isDark ? 0.55 : 1);
    final addFg = isDark ? const Color(0xFF7EE787) : const Color(0xFF116329);
    final delFg = isDark ? const Color(0xFFFF7B72) : const Color(0xFFCF222E);
    final isAdd = line.startsWith('+');
    final isDel = line.startsWith('-');
    final bg = isAdd ? addBg : isDel ? delBg : null;
    final fg = isAdd
        ? addFg
        : isDel
        ? delFg
        : colors.textSecondary;
    final mark = isAdd ? '+' : isDel ? '-' : ' ';
    final text = isAdd || isDel
        ? (line.length > 1 ? line.substring(1) : '')
        : line.startsWith(' ')
        ? line.substring(1)
        : line;
    return Container(
      color: bg,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 12,
            child: Text(
              mark,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: fg,
                fontSize: 10.5,
                height: 1.45,
                fontFamily: 'Menlo',
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          Expanded(
            child: Text(
              text.isEmpty ? ' ' : text,
              style: TextStyle(
                color: fg,
                fontSize: 10.5,
                height: 1.45,
                fontFamily: 'Menlo',
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final hunk = widget.hunk;
    final disabled = widget.anyBusy && !widget.busy;
    return Container(
      margin: const EdgeInsets.only(top: 4),
      decoration: BoxDecoration(
        color: colors.panelHover.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 5, 6, 5),
              child: Row(
                children: [
                  Icon(
                    _expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 14,
                    color: colors.textMuted,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      '块 ${widget.hunkIndex + 1} · ${hunk.header}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.textMuted,
                        fontSize: 10.5,
                        fontFamily: 'Menlo',
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '+${hunk.addedCount}',
                    style: TextStyle(
                      color: colors.statusOk,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      fontFamily: 'Menlo',
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '-${hunk.removedCount}',
                    style: TextStyle(
                      color: colors.statusError,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      fontFamily: 'Menlo',
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 0, 6, 4),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: colors.panel.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // U5.4：整行语义染色改 DiffView 行渲染口径（逐行淡底 +
                    // +/- 标记列 + 专色前景），对齐 lib/ui/diff_view.dart。
                    for (final line in hunk.lines.take(400))
                      _hunkDiffLine(context, line),
                    if (hunk.lines.length > 400)
                      Text(
                        '…（其余 ${hunk.lines.length - 400} 行省略）',
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 10.5,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: 6,
              runSpacing: 4,
              children: [
                if (widget.busy)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    child: SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else ...[
                  if (!widget.staged) ...[
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: Size.zero,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: disabled
                          ? null
                          : () => widget.onAction(hunk, _HunkAction.stage),
                      child: const Text(
                        '暂存',
                        style: TextStyle(fontSize: 11),
                      ),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: Size.zero,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: disabled
                          ? null
                          : () => widget.onAction(hunk, _HunkAction.discard),
                      child: Text(
                        '放弃',
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.statusError,
                        ),
                      ),
                    ),
                  ] else
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: Size.zero,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: disabled
                          ? null
                          : () => widget.onAction(hunk, _HunkAction.unstage),
                      child: const Text(
                        '取消暂存',
                        style: TextStyle(fontSize: 11),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 版本面板入口：以弹层打开 Git 暂存视图。
Future<void> showGitStagingDialog(
  BuildContext context, {
  required String rootPath,
}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) {
      final colors = IdeColors.of(ctx);
      return Dialog(
        backgroundColor: colors.panel,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: SizedBox(
          width: math.min(760.0, MediaQuery.sizeOf(ctx).width * 0.9),
          height: math.min(560.0, MediaQuery.sizeOf(ctx).height * 0.9),
          child: GitStagingPanel(
            rootPath: rootPath,
            onClose: () => Navigator.of(ctx).pop(),
          ),
        ),
      );
    },
  );
}
