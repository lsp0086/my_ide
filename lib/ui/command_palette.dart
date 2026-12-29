import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_colors.dart';

/// B3-7 命令面板动作（Zed/Void 基线 https://zed.dev/ ）：id 全局唯一，
/// ide_shell 侧 `_runPaletteAction` 分发到既有面板/命令处理器——不新建
/// 平行机制，命令面板只是既有入口的键盘化聚合。
class PaletteAction {
  const PaletteAction({
    required this.id,
    required this.title,
    this.section = '',
    this.keywords = const [],
  });

  final String id;
  final String title;
  final String section;

  /// 检索关键词（别名/拼音首字母/英文），命中即返回。
  final List<String> keywords;
}

/// 主要命令注册表（测试可见）：断言"动作清单与注册表一致"时以本表为准。
/// 覆盖：侧栏面板（资源/搜索/问题/版本/统计/WebDAV/MCP/电脑/远程）、
/// 设置各分区、编辑器保存、对话新建。
const List<PaletteAction> kCommandPaletteActions = [
  PaletteAction(
    id: 'panel:explorer',
    title: '资源管理器',
    section: '面板',
    keywords: ['files', 'explorer', 'wenjian'],
  ),
  PaletteAction(
    id: 'panel:search',
    title: '全局搜索',
    section: '面板',
    keywords: ['search', 'sousuo', 'find'],
  ),
  PaletteAction(
    id: 'panel:problems',
    title: '问题面板',
    section: '面板',
    keywords: ['problems', 'wenti', 'diagnostics'],
  ),
  PaletteAction(
    id: 'panel:git',
    title: '版本与恢复',
    section: '面板',
    keywords: ['version', 'banben', 'restore', 'checkpoint'],
  ),
  PaletteAction(
    id: 'panel:stats',
    title: '统计热力图',
    section: '面板',
    keywords: ['stats', 'tongji', 'heatmap'],
  ),
  PaletteAction(
    id: 'panel:webdav',
    title: 'WebDAV 备份',
    section: '面板',
    keywords: ['webdav', 'beifen', 'backup'],
  ),
  PaletteAction(
    id: 'panel:mcp',
    title: 'MCP 服务器',
    section: '面板',
    keywords: ['mcp', 'fuwuqi'],
  ),
  PaletteAction(
    id: 'panel:computer',
    title: '电脑操控',
    section: '面板',
    keywords: ['computer', 'diannao'],
  ),
  PaletteAction(
    id: 'panel:remote',
    title: '远程设备',
    section: '面板',
    keywords: ['remote', 'yuancheng', 'feishu', 'dingtalk'],
  ),
  PaletteAction(
    id: 'settings:open',
    title: '设置',
    section: '设置',
    keywords: ['settings', 'shezhi', 'preferences'],
  ),
  PaletteAction(
    id: 'settings:providers',
    title: '设置：模型供应商',
    section: '设置',
    keywords: ['provider', 'gongyingshang', 'model'],
  ),
  PaletteAction(
    id: 'settings:agent',
    title: '设置：Agent',
    section: '设置',
    keywords: ['agent', 'zhineng'],
  ),
  PaletteAction(
    id: 'settings:skills',
    title: '设置：Skills',
    section: '设置',
    keywords: ['skills', 'jineng'],
  ),
  PaletteAction(
    id: 'settings:memory',
    title: '设置：长期记忆',
    section: '设置',
    keywords: ['memory', 'jiyi'],
  ),
  PaletteAction(
    id: 'settings:lsp',
    title: '设置：语言服务器',
    section: '设置',
    keywords: ['lsp', 'yuyan', 'language'],
  ),
  PaletteAction(
    id: 'settings:shortcuts',
    title: '设置：快捷键',
    section: '设置',
    keywords: ['shortcut', 'kuaijiejian', 'keybindings'],
  ),
  PaletteAction(
    id: 'settings:clean',
    title: '设置：清理项目',
    section: '设置',
    keywords: ['clean', 'qingli', 'clear'],
  ),
  PaletteAction(
    id: 'editor:save',
    title: '保存当前文件',
    section: '编辑器',
    keywords: ['save', 'baocun'],
  ),
  PaletteAction(
    id: 'editor:saveAll',
    title: '保存全部脏标签',
    section: '编辑器',
    keywords: ['saveAll', 'quanbu', 'all'],
  ),
  // 快速打开（⌘P）：Trae / VS Code / Codex 的文件直达入口，命令面板里
  // 也留一条，方便只用 ⌘K 的用户发现它。
  PaletteAction(
    id: 'file:quickOpen',
    title: '快速打开文件…',
    section: '文件',
    keywords: [
      'quick',
      'open',
      'file',
      'go',
      'p',
      'kuaisu',
      'dakai',
      'wenjian',
    ],
  ),
  PaletteAction(
    id: 'editor:gotoSymbol',
    title: '转到符号…',
    section: '编辑器',
    keywords: [
      'symbol',
      'goto',
      'definition',
      'fuhao',
      'tiaozhuan',
      'zhuandao',
    ],
  ),
  PaletteAction(
    id: 'editor:deleteLine',
    title: '删除当前行',
    section: '编辑器',
    keywords: ['delete', 'line', 'shanchu', 'hang', 'k'],
  ),
  PaletteAction(
    id: 'editor:selectLine',
    title: '选中当前行',
    section: '编辑器',
    keywords: ['select', 'line', 'xuanzhong', 'hang', 'l'],
  ),
  PaletteAction(
    id: 'editor:triggerCompletion',
    title: '触发 AI 补全',
    section: '编辑器',
    keywords: ['completion', 'suggest', 'ghost', 'buchong', 'i'],
  ),
  PaletteAction(
    id: 'editor:closeTab',
    title: '关闭当前标签',
    section: '编辑器',
    keywords: ['close', 'tab', 'guanbi', 'biaoqian', 'w'],
  ),
  PaletteAction(
    id: 'editor:reopenClosed',
    title: '重新打开已关闭的标签',
    section: '编辑器',
    keywords: ['reopen', 'closed', 'restore', 'chongkai', 'huifu', 't'],
  ),
  PaletteAction(
    id: 'view:toggleExplorer',
    title: '切换侧栏（资源管理器）',
    section: '视图',
    keywords: ['sidebar', 'explorer', 'cebian', 'celan', 'show', 'hide', 'b'],
  ),
  PaletteAction(
    id: 'terminal:toggle',
    title: '切换终端面板',
    section: '面板',
    keywords: ['terminal', 'zhongduan', 'console'],
  ),
  PaletteAction(
    id: 'console:toggle',
    title: '浏览器控制台',
    section: '面板',
    keywords: ['console', 'kongzhitai', 'browser', 'liulanqi'],
  ),
  PaletteAction(
    id: 'chat:new',
    title: '新建对话',
    section: '对话',
    keywords: ['new', 'chat', 'xinzeng', 'duihua'],
  ),
];

/// 检索纯函数（测试可见）：标题/分区/关键词做大小写不敏感子串匹配，
/// 保持注册表原顺序（稳定排序，不跳动）；空 query 返回全量。
List<PaletteAction> filterPaletteActionsForTest(
  List<PaletteAction> actions,
  String query,
) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return List<PaletteAction>.from(actions);
  return actions
      .where(
        (a) =>
            a.title.toLowerCase().contains(q) ||
            a.section.toLowerCase().contains(q) ||
            a.keywords.any((k) => k.toLowerCase().contains(q)),
      )
      .toList();
}

/// 命令面板控件：搜索框（autofocus）+ 结果列表 + 键盘全流程可达
/// （↑/↓ 选择、Enter 执行、Esc 关闭）。
class CommandPalette extends StatefulWidget {
  const CommandPalette({super.key, required this.onRun, required this.onClose});

  /// 执行命令：回调 id 由 ide_shell 分发。
  final ValueChanged<String> onRun;
  final VoidCallback onClose;

  @override
  State<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<CommandPalette> {
  final TextEditingController _controller = TextEditingController();
  final FocusNode _focus = FocusNode();
  // F10：结果列表滚动跟随——↑↓ 选中项滚出视野后键盘全流程可达性断档。
  final ScrollController _listScroll = ScrollController();

  /// F10：条目 GlobalKey 表（ensureVisible 定位用，长度随 _matches 伸缩）。
  final List<GlobalKey> _itemKeys = [];
  List<PaletteAction> _matches = kCommandPaletteActions;
  int _selected = 0;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_refilter);
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _controller.removeListener(_refilter);
    _controller.dispose();
    _focus.dispose();
    _listScroll.dispose();
    super.dispose();
  }

  void _refilter() {
    setState(() {
      _matches = filterPaletteActionsForTest(
        kCommandPaletteActions,
        _controller.text,
      );
      if (_itemKeys.length > _matches.length) {
        _itemKeys.removeRange(_matches.length, _itemKeys.length);
      }
      _selected = 0;
    });
  }

  /// F10：把选中项滚入视野（重建后下一帧执行，此时 itemContext 才可用）。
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

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.escape:
        widget.onClose();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
        if (_matches.isNotEmpty) widget.onRun(_matches[_selected].id);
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
        // U5.12：遮罩走 shadow 令牌——shadow 本体偏浅（亮色仅 8% 黑），与
        // 黑色对半混合加深到模态遮罩档位（约等于原 black54，但基值随主题
        // shadow 联动，不再裸字面量）。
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
                // FD1：统一弹层语言——14px 圆角 + borderStrong 描边 + 阴影，
                // 与全 app 弹层（_showCodexConfirmDialog 等）规格一致；
                // 此前直角 ColoredBox 观感像临时组件。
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
                              hintText: '输入命令（支持别名/英文/拼音）…',
                              hintStyle: TextStyle(
                                color: colors.textMuted,
                                fontSize: 13,
                              ),
                              prefixIcon: Icon(
                                Icons.search_rounded,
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
                                    '无匹配命令',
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
                                    final a = _matches[i];
                                    final active = i == _selected;
                                    // F10：key 表与当前匹配集对齐（ensureVisible 定位）。
                                    while (_itemKeys.length <= i) {
                                      _itemKeys.add(GlobalKey());
                                    }
                                    // U5.12：hover 接 panelHover，标题显式
                                    // textPrimary（不再依赖主题默认档位）。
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
                                          a.title,
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: colors.textPrimary,
                                          ),
                                        ),
                                        trailing: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              a.section,
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: colors.textMuted,
                                              ),
                                            ),
                                          ],
                                        ),
                                        onTap: () => widget.onRun(a.id),
                                      ),
                                    );
                                  },
                                ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                          child: Text(
                            '↑↓ 选择 · Enter 执行 · Esc 关闭（Ctrl/Cmd+K 唤起）',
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
