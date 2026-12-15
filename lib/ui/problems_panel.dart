import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../diagnostics/diagnostics_store.dart';
import '../diagnostics/ide_diagnostic.dart';
import '../theme/app_colors.dart';
import 'empty_state.dart';
import '../workspace/workspace_controller.dart';

class ProblemsPanel extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return AnimatedBuilder(
      animation: diagnostics,
      builder: (context, _) {
        final items = diagnostics.allDiagnostics;
        // D8：单次复用 items 派生计数——errorCount/warningCount getter
        // 各自全量 _dedupKeepFirst 遍历，同一次 build 此前重复计算三遍。
        var errorCount = 0;
        var warningCount = 0;
        for (final d in items) {
          if (d.severity == DiagnosticSeverity.error) {
            errorCount++;
          } else if (d.severity == DiagnosticSeverity.warning) {
            warningCount++;
          }
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // A22：对齐 _PanelHeader 规格（44 高 / h:14 / 标题 Expanded
            // 省略 / 12·w600·0.4）——窄宽长统计文案不再溢出。嵌入底部坞时
            // 由坞统一标题栏承担 tab/关闭，showHeader=false 去掉重复头部。
            if (showHeader)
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
                  if (onAiFix != null && items.isNotEmpty)
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: Size.zero,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () => onAiFix!(items),
                      child: const Text(
                        'AI 修复全部',
                        style: TextStyle(fontSize: 11),
                      ),
                    ),
                  if (onClose != null)
                    IconButton(
                      tooltip: '关闭',
                      onPressed: onClose,
                      icon: Icon(
                        Icons.close_rounded,
                        size: 16,
                        color: colors.textMuted,
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                ],
              ),
            ),
            Expanded(
              child: items.isEmpty
                  // F16：收敛到 D13 统一 EmptyState——原手写空态（图标 32
                  // + 两行 12/11 文案）未走统一规格。E17 语义保留：
                  // 图标+标题讲清诊断来源与消除条件。
                  ? const EmptyState(
                      icon: Icons.check_circle_rounded,
                      title: '暂无问题',
                      detail: '本地检查与 LSP 诊断通过；保存文件后自动重新检查',
                    )
                  : ListView.separated(
                      itemCount: items.length,
                      separatorBuilder: (_, _) =>
                          Divider(height: 1, color: colors.border),
                      itemBuilder: (context, index) {
                        final d = items[index];
                        return _ProblemTile(
                          diagnostic: d,
                          rootPath: workspace.rootPath,
                          onTap: () {
                            workspace.openFileAt(
                              d.filePath,
                              line: d.startLine,
                              character: d.startChar,
                            );
                          },
                          onAiFix: onAiFix == null ? null : () => onAiFix!([d]),
                        );
                      },
                    ),
            ),
          ],
        );
      },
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
