import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../diagnostics/diagnostics_store.dart';
import '../diagnostics/ide_diagnostic.dart';
import '../theme/app_colors.dart';
import 'empty_state.dart';
import '../workspace/workspace_controller.dart';

/// 问题面板：按文件分组 + 严重级过滤（对标 VS Code Problems 面板）。
/// 此前为跨文件扁平列表——多文件报错时须逐条对照路径定位；现按文件
/// 聚合（可折叠），头部提供 error/warning/info/hint 四档过滤开关。
class ProblemsPanel extends StatefulWidget {
  const ProblemsPanel({
    super.key,
    required this.diagnostics,
    required this.workspace,
    this.onClose,
    this.onAiFix,
    this.showHeader = true,
  });

  final DiagnosticsStore diagnostics;
  final WorkspaceController workspace;
  final VoidCallback? onClose;

  /// AI 修复入口：UI 侧注入，参数为要修复的诊断列表（空表示全部）。
  final void Function(List<IdeDiagnostic> diagnostics)? onAiFix;

  /// 是否显示自带 44 高头部。侧栏独立使用为 true；嵌入底部面板时由坞
  /// 统一标题栏承担面板 tab 与关闭，置 false 避免双头部/重复关闭。
  final bool showHeader;

  @override
  State<ProblemsPanel> createState() => _ProblemsPanelState();
}

class _ProblemsPanelState extends State<ProblemsPanel> {
  /// 被过滤隐藏的严重级集合（空=全部显示）。
  final Set<DiagnosticSeverity> _hidden = <DiagnosticSeverity>{};

  /// 折叠的文件分组（key=filePath）。
  final Set<String> _collapsedFiles = <String>{};

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return AnimatedBuilder(
      animation: widget.diagnostics,
      builder: (context, _) {
        final all = widget.diagnostics.allDiagnostics;
        // 全量计数（过滤 chip 用，不受隐藏影响）。
        final counts = <DiagnosticSeverity, int>{};
        for (final d in all) {
          counts[d.severity] = (counts[d.severity] ?? 0) + 1;
        }
        final items = _hidden.isEmpty
            ? all
            : all.where((d) => !_hidden.contains(d.severity)).toList();
        // 按文件分组（组内按行·列·严重级排序，对标 VS Code 文档序）。
        final groups = <String, List<IdeDiagnostic>>{};
        for (final d in items) {
          (groups[d.filePath] ??= <IdeDiagnostic>[]).add(d);
        }
        final orderedPaths = groups.keys.toList()
          ..sort((a, b) {
            final relA = _rel(a), relB = _rel(b);
            return relA.compareTo(relB);
          });
        for (final list in groups.values) {
          list.sort((a, b) {
            final byLine = a.startLine.compareTo(b.startLine);
            if (byLine != 0) return byLine;
            final byChar = a.startChar.compareTo(b.startChar);
            if (byChar != 0) return byChar;
            return _severityRank(a.severity).compareTo(
              _severityRank(b.severity),
            );
          });
        }
        final errorCount = counts[DiagnosticSeverity.error] ?? 0;
        final warningCount = counts[DiagnosticSeverity.warning] ?? 0;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // A22：对齐 _PanelHeader 规格（44 高 / h:14 / 标题 Expanded
            // 省略 / 12·w600·0.4）——窄宽长统计文案不再溢出。嵌入底部坞时
            // 由坞统一标题栏承担 tab/关闭，showHeader=false 去掉重复头部。
            if (widget.showHeader)
              Container(
                height: 44,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: colors.border)),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.error_rounded,
                      size: 16,
                      color: colors.textSecondary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '问题 · $errorCount 错误 · $warningCount 警告',
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.textSecondary,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.4,
                        ),
                      ),
                    ),
                    if (widget.onAiFix != null && items.isNotEmpty)
                      TextButton(
                        style: TextButton.styleFrom(
                          minimumSize: Size.zero,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: () => widget.onAiFix!(items),
                        child: const Text(
                          'AI 修复全部',
                          style: TextStyle(fontSize: 11),
                        ),
                      ),
                    if (widget.onClose != null)
                      IconButton(
                        tooltip: '关闭',
                        onPressed: widget.onClose,
                        icon: Icon(
                          Icons.close_rounded,
                          size: 16,
                          semanticLabel: '关闭',
                          color: colors.textMuted,
                        ),
                        visualDensity: VisualDensity.compact,
                      ),
                  ],
                ),
              ),
            // 严重级过滤 chip 行（计数为全量口径，隐藏不影响计数显示）。
            _SeverityFilterRow(
              counts: counts,
              hidden: _hidden,
              onToggle: (severity) {
                setState(() {
                  if (!_hidden.remove(severity)) _hidden.add(severity);
                });
              },
            ),
            Expanded(
              child: all.isEmpty
                  ? const EmptyState(
                      icon: Icons.check_circle_rounded,
                      title: '暂无问题',
                      detail: '本地检查与 LSP 诊断通过；保存文件后自动重新检查',
                    )
                  : items.isEmpty
                  ? const EmptyState(
                      icon: Icons.filter_alt_off_rounded,
                      title: '无匹配问题',
                      detail: '当前过滤条件下没有诊断；点击上方严重级开关恢复',
                    )
                  : ListView.builder(
                      itemCount: _listItemCount(
                        orderedPaths,
                        groups,
                        _collapsedFiles,
                      ),
                      itemBuilder: (context, index) {
                        // 扁平化：分组头 + 展开组内条目交替。
                        final (path, tileIndex) =
                            _flattenIndex(orderedPaths, groups, index);
                        if (tileIndex < 0) {
                          // 分组头。
                          final list = groups[path]!;
                          final collapsed = _collapsedFiles.contains(path);
                          return _FileGroupHeader(
                            relativePath: _rel(path),
                            diagnostics: list,
                            collapsed: collapsed,
                            onToggle: () {
                              setState(() {
                                if (!collapsed) {
                                  _collapsedFiles.add(path);
                                } else {
                                  _collapsedFiles.remove(path);
                                }
                              });
                            },
                          );
                        }
                        final d = groups[path]![tileIndex];
                        return _ProblemTile(
                          diagnostic: d,
                          rootPath: widget.workspace.rootPath,
                          onTap: () {
                            widget.workspace.openFileAt(
                              d.filePath,
                              line: d.startLine,
                              character: d.startChar,
                            );
                          },
                          onAiFix: widget.onAiFix == null
                              ? null
                              : () => widget.onAiFix!([d]),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  String _rel(String path) {
    final root = widget.workspace.rootPath;
    if (root != null && p.isWithin(root, path)) {
      return p.relative(path, from: root);
    }
    return p.basename(path);
  }

  static int _listItemCount(
    List<String> orderedPaths,
    Map<String, List<IdeDiagnostic>> groups,
    Set<String> collapsedFiles,
  ) {
    var n = 0;
    for (final path in orderedPaths) {
      n += 1; // 分组头。
      // 折叠态不计数组内条目（与 _flattenIndex 同口径）。
      if (!collapsedFiles.contains(path)) {
        n += groups[path]!.length;
      }
    }
    return n;
  }

  /// 扁平索引 → (文件路径, 组内条目下标)；tileIndex<0 表示分组头。
  /// 折叠的组只占 1 个索引（仅分组头）。
  (String, int) _flattenIndex(
    List<String> orderedPaths,
    Map<String, List<IdeDiagnostic>> groups,
    int index,
  ) {
    var rest = index;
    for (final path in orderedPaths) {
      final list = groups[path]!;
      if (rest == 0) return (path, -1);
      rest--;
      if (_collapsedFiles.contains(path)) continue;
      if (rest < list.length) return (path, rest);
      rest -= list.length;
    }
    return (orderedPaths.first, -1);
  }

  static int _severityRank(DiagnosticSeverity s) {
    switch (s) {
      case DiagnosticSeverity.error:
        return 0;
      case DiagnosticSeverity.warning:
        return 1;
      case DiagnosticSeverity.info:
        return 2;
      case DiagnosticSeverity.hint:
        return 3;
    }
  }
}

/// 严重级过滤 chip 行：error/warning/info/hint 四档开关（计数=全量）。
class _SeverityFilterRow extends StatelessWidget {
  const _SeverityFilterRow({
    required this.counts,
    required this.hidden,
    required this.onToggle,
  });

  final Map<DiagnosticSeverity, int> counts;
  final Set<DiagnosticSeverity> hidden;
  final ValueChanged<DiagnosticSeverity> onToggle;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    Widget chip(DiagnosticSeverity severity, String label, Color color) {
      final isHidden = hidden.contains(severity);
      final count = counts[severity] ?? 0;
      return Tooltip(
        message: isHidden ? '显示$label' : '隐藏$label',
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => onToggle(severity),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 7,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: isHidden ? colors.border : color,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      isHidden
                          ? Icons.visibility_off_rounded
                          : Icons.circle,
                      size: 9,
                      color: isHidden ? colors.textMuted : color,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '$label $count',
                      style: TextStyle(
                        fontSize: 10.5,
                        color: isHidden ? colors.textMuted : colors.textSecondary,
                        decoration: isHidden
                            ? TextDecoration.lineThrough
                            : null,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.border)),
      ),
      // 240px 最窄侧栏下 4 个 chip 固有宽约 270px，旧 Row+Spacer 必溢出；
      // 改横向滚动（宽屏视觉不变，窄屏可滑动查看全部过滤开关）。
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            chip(DiagnosticSeverity.error, '错误', colors.statusError),
            chip(DiagnosticSeverity.warning, '警告', colors.statusWarn),
            chip(DiagnosticSeverity.info, '信息', colors.statusInfo),
            chip(DiagnosticSeverity.hint, '提示', colors.textMuted),
          ],
        ),
      ),
    );
  }
}

/// 文件分组头：相对路径 + 错误/警告计数 + 折叠开关。
class _FileGroupHeader extends StatelessWidget {
  const _FileGroupHeader({
    required this.relativePath,
    required this.diagnostics,
    required this.collapsed,
    required this.onToggle,
  });

  final String relativePath;
  final List<IdeDiagnostic> diagnostics;
  final bool collapsed;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    var errors = 0;
    var warnings = 0;
    var infos = 0;
    var hints = 0;
    for (final d in diagnostics) {
      if (d.severity == DiagnosticSeverity.error) {
        errors++;
      } else if (d.severity == DiagnosticSeverity.warning) {
        warnings++;
      } else if (d.severity == DiagnosticSeverity.info) {
        infos++;
      } else if (d.severity == DiagnosticSeverity.hint) {
        hints++;
      }
    }
    // E2（2026-12-22 轮）：计数口径与顶部过滤 chips 对齐——此前只统计
    // error/warning，仅含 info/hint 的文件分组头零计数（右侧留白无信息
    // 支撑，chips「信息 N/提示 N」无法对应到文件）。info/hint 用更淡色档。
    final countParts = <({String label, Color color})>[
      if (errors > 0) (label: '$errors 错误', color: colors.statusError),
      if (warnings > 0)
        (label: '$warnings 警告', color: colors.statusWarn),
      if (infos > 0) (label: '$infos 信息', color: colors.statusInfo),
      if (hints > 0) (label: '$hints 提示', color: colors.textMuted),
    ];
    return InkWell(
      onTap: onToggle,
      hoverColor: colors.panelHover,
      child: Container(
        color: colors.panel.withValues(alpha: 0.5),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Row(
          children: [
            Icon(
              collapsed
                  ? Icons.chevron_right_rounded
                  : Icons.expand_more_rounded,
              size: 16,
              color: colors.textMuted,
            ),
            const SizedBox(width: 4),
            Icon(
              Icons.description_rounded,
              size: 13,
              color: colors.textSecondary,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                relativePath,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'Menlo',
                ),
              ),
            ),
            for (var i = 0; i < countParts.length; i++) ...[
              if (i > 0) const SizedBox(width: 8),
              Text(
                countParts[i].label,
                style: TextStyle(
                  color: countParts[i].color,
                  fontSize: 10.5,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ProblemTile extends StatelessWidget {
  const _ProblemTile({
    required this.diagnostic,
    required this.rootPath,
    required this.onTap,
    this.onAiFix,
  });

  final IdeDiagnostic diagnostic;
  final String? rootPath;
  final VoidCallback onTap;
  final VoidCallback? onAiFix;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final rel = rootPath != null && p.isWithin(rootPath!, diagnostic.filePath)
        ? p.relative(diagnostic.filePath, from: rootPath!)
        : p.basename(diagnostic.filePath);
    final color = _severityColor(diagnostic.severity, colors);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        hoverColor: colors.panelHover,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Icon(
                  _severityIcon(diagnostic.severity),
                  size: 14,
                  color: color,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      diagnostic.message,
                      style: TextStyle(color: colors.textPrimary, fontSize: 12),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$rel:${diagnostic.displayLine}:${diagnostic.displayColumn} · ${diagnostic.source}',
                      style: TextStyle(
                        color: colors.textMuted,
                        fontSize: 11,
                        fontFamily: 'Menlo',
                      ),
                    ),
                  ],
                ),
              ),
              if (onAiFix != null)
                TextButton(
                  style: TextButton.styleFrom(
                    minimumSize: Size.zero,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: onAiFix,
                  child: const Text('AI 修复', style: TextStyle(fontSize: 11)),
                ),
            ],
          ),
        ),
      ),
    );
  }

  static IconData _severityIcon(DiagnosticSeverity s) {
    switch (s) {
      case DiagnosticSeverity.error:
        return Icons.error_rounded;
      case DiagnosticSeverity.warning:
        return Icons.warning_amber_rounded;
      case DiagnosticSeverity.info:
        return Icons.info_rounded;
      case DiagnosticSeverity.hint:
        return Icons.lightbulb_rounded;
    }
  }

  static Color _severityColor(DiagnosticSeverity s, IdeColors colors) {
    switch (s) {
      case DiagnosticSeverity.error:
        // E14：语义状态色随亮暗主题切换。
        return colors.statusError;
      case DiagnosticSeverity.warning:
        return colors.statusWarn;
      case DiagnosticSeverity.info:
        // U5.3：info 用语义信息色（对齐 code_editor_widgets.dart:193
        // gutter 用色），不再占用品牌 accent。
        return colors.statusInfo;
      case DiagnosticSeverity.hint:
        return colors.textMuted;
    }
  }
}