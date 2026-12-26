import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_colors.dart';
import '../workspace/quick_open_index.dart';

/// 快速打开弹层（⌘P）：按文件名/路径模糊搜索，Enter 打开，Esc 关闭。
///
/// 与 CommandPalette 分离而不复用：命令面板的条目是常量命令表，这里的结果
/// 来自文件枚举 + 异步刷新，渲染要多一行"目录灰字"，复用会把两套语义搅在
/// 一起。视觉规格保持一致（14px 圆角 / borderStrong / 同样的遮罩与提示条）。
class QuickOpenDialog extends StatefulWidget {
  const QuickOpenDialog({
    super.key,
    required this.files,
    this.recent = const [],
    required this.onPick,
    required this.onClose,
    this.loading = false,
  });

  /// 可打开的相对路径全集（root 内 posix 路径）。
  final List<String> files;

  /// 最近打开（空查询时优先展示，按最近顺序）。
  final List<String> recent;

  final ValueChanged<String> onPick;
  final VoidCallback onClose;

  /// 索引尚未就绪（首帧）：提示"正在建立索引…"而不是空列表。
  final bool loading;

  @override
  State<QuickOpenDialog> createState() => _QuickOpenDialogState();
}

class _QuickOpenDialogState extends State<QuickOpenDialog> {
  final TextEditingController _controller = TextEditingController();
  final FocusNode _focus = FocusNode();
  final ScrollController _listScroll = ScrollController();
  final List<GlobalKey> _itemKeys = [];
  late List<QuickOpenHit> _matches = _filter('');
  int _selected = 0;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_refilter);
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void didUpdateWidget(covariant QuickOpenDialog old) {
    super.didUpdateWidget(old);
    // 索引异步就绪后刷新结果；query 保持不变。
    if (!identical(old.files, widget.files)) {
      setState(() {
        _matches = _filter(_controller.text);
        _selected = 0;
      });
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_refilter);
    _controller.dispose();
    _focus.dispose();
    _listScroll.dispose();
    super.dispose();
  }

  List<QuickOpenHit> _filter(String text) => matchQuickOpenFiles(
    widget.files,
    text,
    recent: widget.recent,
    limit: 60,
  );

  void _refilter() {
    setState(() {
      _matches = _filter(_controller.text);
      if (_itemKeys.length > _matches.length) {
        _itemKeys.removeRange(_matches.length, _itemKeys.length);
      }
      _selected = 0;
    });
  }

  void _ensureSelectedVisible() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_listScroll.hasClients) return;
      final item = _selected < _itemKeys.length ? _itemKeys[_selected] : null;
      final ctx = item?.currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        alignment: _selected == 0 ? 0.0 : 0.5,
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOutCubic,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  void _move(int delta) {
    if (_matches.isEmpty) return;
    setState(() {
      _selected = (_selected + delta) % _matches.length;
      if (_selected < 0) _selected += _matches.length;
    });
    _ensureSelectedVisible();
  }

  void _accept() {
    if (_matches.isEmpty) return;
    widget.onPick(_matches[_selected].path);
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.escape:
        widget.onClose();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
        _accept();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        _move(1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        _move(-1);
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return GestureDetector(
      onTap: widget.onClose,
      child: ColoredBox(
        color: Color.lerp(colors.shadow, Colors.black, 0.5)!,
        child: SafeArea(
          child: Center(
            child: GestureDetector(
              onTap: () {},
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 560,
                  maxHeight: 460,
                ),
                child: Material(
                  color: colors.panelElevated,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                    side: BorderSide(color: colors.borderStrong),
                  ),
                  elevation: 0,
                  shadowColor: Colors.transparent,
                  child: Focus(
                    focusNode: _focus,
                    onKeyEvent: _onKey,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                          child: TextField(
                            controller: _controller,
                            autofocus: true,
                            style: TextStyle(
                              color: colors.textPrimary,
                              fontSize: 14,
                            ),
                            cursorColor: colors.accent,
                            decoration: InputDecoration(
                              isDense: true,
                              hintText: '按文件名搜索（⌘P 快速打开）…',
                              hintStyle: TextStyle(
                                color: colors.textMuted,
                                fontSize: 13,
                              ),
                              prefixIcon: Icon(
                                Icons.description_outlined,
                                size: 17,
                                color: colors.textMuted,
                              ),
                              filled: true,
                              fillColor: colors.inputFill,
                              contentPadding: const EdgeInsets.symmetric(
                                vertical: 10,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                                borderSide: BorderSide(color: colors.border),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                                borderSide: BorderSide(color: colors.border),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                                borderSide: BorderSide(color: colors.accent),
                              ),
                            ),
                          ),
                        ),
                        Divider(height: 1, color: colors.border),
                        Flexible(
                          child: _matches.isEmpty
                              ? Padding(
                                  padding: const EdgeInsets.all(16),
                                  child: Text(
                                    widget.loading
                                        ? '正在建立文件索引…'
                                        : _controller.text.trim().isEmpty
                                        ? '工作区暂无可打开文件'
                                        : '无匹配文件',
                                    style: TextStyle(
                                      color: colors.textMuted,
                                      fontSize: 12,
                                    ),
                                  ),
                                )
                              : ListView.builder(
                                  controller: _listScroll,
                                  itemCount: _matches.length,
                                  itemBuilder: (context, i) {
                                    final hit = _matches[i];
                                    final active = i == _selected;
                                    while (_itemKeys.length <= i) {
                                      _itemKeys.add(GlobalKey());
                                    }
                                    final path = hit.path;
                                    final slash = path.lastIndexOf('/');
                                    final name = slash < 0
                                        ? path
                                        : path.substring(slash + 1);
                                    final dir = slash < 0
                                        ? ''
                                        : path.substring(0, slash);
                                    return Container(
                                      key: _itemKeys[i],
                                      decoration: active
                                          ? BoxDecoration(
                                              border: Border(
                                                left: BorderSide(
                                                  color: colors.accent,
                                                  width: 3,
                                                ),
                                              ),
                                            )
                                          : null,
                                      child: ListTile(
                                        dense: true,
                                        selected: active,
                                        selectedTileColor: colors.accentSoft,
                                        hoverColor: colors.panelHover,
                                        title: Text(
                                          name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: colors.textPrimary,
                                          ),
                                        ),
                                        subtitle: dir.isEmpty
                                            ? null
                                            : Text(
                                                dir,
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  color: colors.textMuted,
                                                ),
                                              ),
                                        onTap: () =>
                                            widget.onPick(hit.path),
                                      ),
                                    );
                                  },
                                ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                          child: Text(
                            '↑↓ 选择 · Enter 打开 · Esc 关闭（Ctrl/Cmd+P 唤起）',
                            style: TextStyle(
                              fontSize: 11,
                              color: colors.textMuted,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
