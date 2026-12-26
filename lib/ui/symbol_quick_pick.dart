import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../lsp/lsp_client.dart';
import '../lsp/symbol_index.dart';
import '../lsp/symbol_rules.dart';
import '../theme/app_colors.dart';

/// 全局符号快速跳转（「转到符号」）。
///
/// 为什么要有独立入口：此前只能把光标放在一个符号上再按跳转键——等于
/// "必须先看见它才能找到它"。VS Code 的 ⌘T 解决的是反向需求：记得名字、
/// 甚至只记得首字母，就要跳到定义。这里复用 [SymbolIndex]（已经为跳转
/// 建好全库符号表），不额外扫盘。
Future<LspLocation?> showSymbolQuickPick(
  BuildContext context, {
  String? rootPath,
}) {
  return showDialog<LspLocation>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.28),
    builder: (ctx) => _SymbolQuickPickDialog(rootPath: rootPath),
  );
}

class _SymbolQuickPickDialog extends StatefulWidget {
  const _SymbolQuickPickDialog({this.rootPath});

  final String? rootPath;

  @override
  State<_SymbolQuickPickDialog> createState() => _SymbolQuickPickDialogState();
}

class _SymbolQuickPickDialogState extends State<_SymbolQuickPickDialog> {
  final TextEditingController _controller = TextEditingController();
  final ScrollController _scroll = ScrollController();
  List<IndexedSymbol> _results = const [];
  int _selected = 0;

  @override
  void initState() {
    super.initState();
    _refresh('');
    _controller.addListener(() {
      _refresh(_controller.text);
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _refresh(String query) {
    final hits = SymbolIndex.instance.searchSymbols(query, limit: 120);
    setState(() {
      _results = hits;
      if (_selected >= hits.length) _selected = 0;
    });
  }

  void _pick(int index) {
    if (index < 0 || index >= _results.length) return;
    Navigator.of(context).pop(_results[index].toLocation());
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
        if (_results.isNotEmpty) {
          setState(() => _selected = (_selected + 1) % _results.length);
          _ensureVisible();
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        if (_results.isNotEmpty) {
          setState(
            () => _selected = (_selected - 1 + _results.length) % _results.length,
          );
          _ensureVisible();
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
        _pick(_selected);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.escape:
        Navigator.of(context).pop();
        return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 选中项跟随滚动：键盘走到列表外时把它拉回视野（键盘全流程可达）。
  void _ensureVisible() {
    const itemExtent = 44.0;
    if (!_scroll.hasClients) return;
    final target = _selected * itemExtent;
    final viewport = _scroll.position.viewportDimension;
    final current = _scroll.offset;
    if (target < current) {
      _scroll.jumpTo(target);
    } else if (target + itemExtent > current + viewport) {
      _scroll.jumpTo(target + itemExtent - viewport);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final root = widget.rootPath ?? SymbolIndex.instance.rootPath;
    final indexing = SymbolIndex.instance.indexing;
    return Dialog(
      backgroundColor: colors.panel,
      surfaceTintColor: Colors.transparent,
      alignment: Alignment.topCenter,
      insetPadding: const EdgeInsets.only(top: 90, left: 120, right: 120),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.borderStrong),
      ),
      child: Focus(
        onKeyEvent: _onKey,
        child: SizedBox(
          width: 680,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                child: TextField(
                  controller: _controller,
                  autofocus: true,
                  style: TextStyle(color: colors.textPrimary, fontSize: 13.5),
                  cursorColor: colors.accent,
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    hintText: '转到符号：输入类名 / 方法名 / 变量名，Enter 跳转',
                    hintStyle: TextStyle(
                      color: colors.textMuted,
                      fontSize: 13,
                    ),
                    prefixIcon: Icon(
                      Icons.search,
                      size: 16,
                      color: colors.textMuted,
                    ),
                    prefixIconConstraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 24,
                    ),
                  ),
                ),
              ),
              Divider(height: 1, color: colors.border),
              if (_results.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 22),
                  child: Text(
                    indexing
                        ? '索引建立中…'
                        : (SymbolIndex.instance.symbolCount == 0
                              ? '符号索引为空：打开一个项目后会自动建立'
                              : '没有匹配的符号'),
                    textAlign: TextAlign.center,
                    style: TextStyle(color: colors.textMuted, fontSize: 12.5),
                  ),
                )
              else
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 380),
                  child: ListView.builder(
                    controller: _scroll,
                    shrinkWrap: true,
                    itemExtent: 44,
                    itemCount: _results.length,
                    itemBuilder: (ctx, i) {
                      final sym = _results[i];
                      final selected = i == _selected;
                      final rel = root != null && p.isWithin(root, sym.filePath)
                          ? p.relative(sym.filePath, from: root)
                          : sym.filePath;
                      return InkWell(
                        onTap: () => _pick(i),
                        onHover: (hovering) {
                          if (hovering && _selected != i) {
                            setState(() => _selected = i);
                          }
                        },
                        child: Container(
                          color: selected ? colors.panelHover : null,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          child: Row(
                            children: [
                              Icon(
                                _kindIcon(sym.kind),
                                size: 14,
                                color: _kindColor(sym.kind, colors),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  sym.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: colors.textPrimary,
                                    fontSize: 13,
                                    fontFamily: 'Menlo',
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Text(
                                '$rel:${sym.line + 1}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: colors.textMuted,
                                  fontSize: 11.5,
                                  fontFamily: 'Menlo',
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              Divider(height: 1, color: colors.border),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                child: Row(
                  children: [
                    Text(
                      '${_results.length} 个结果',
                      style: TextStyle(color: colors.textMuted, fontSize: 11),
                    ),
                    const Spacer(),
                    Text(
                      '↑↓ 选择 · Enter 跳转 · Esc 关闭',
                      style: TextStyle(color: colors.textMuted, fontSize: 11),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static IconData _kindIcon(SymbolKind kind) => switch (kind) {
    SymbolKind.clazz => Icons.data_object,
    SymbolKind.interface => Icons.account_tree_outlined,
    SymbolKind.enum_ => Icons.list_alt,
    SymbolKind.type => Icons.text_fields,
    SymbolKind.function => Icons.functions,
    SymbolKind.method => Icons.call_split,
    SymbolKind.constant => Icons.lock_outline,
    SymbolKind.variable || SymbolKind.field => Icons.tag,
    SymbolKind.module => Icons.folder_outlined,
    SymbolKind.other => Icons.circle_outlined,
  };

  static Color _kindColor(SymbolKind kind, IdeColors colors) =>
      switch (kind) {
        SymbolKind.clazz ||
        SymbolKind.interface ||
        SymbolKind.enum_ ||
        SymbolKind.type => colors.accent,
        SymbolKind.function || SymbolKind.method => colors.statusOk,
        _ => colors.textSecondary,
      };
}
