part of 'ide_shell.dart';

/// 设置面板：导航/快捷方式/语言服务器/清理项目

/// 设置页左侧导航项；新增设置区块时在 [_SettingsPanelState._navItems] 追加即可。
class _SettingsNavItem {
  const _SettingsNavItem({
    required this.id,
    required this.label,
    required this.icon,
  });

  final String id;
  final String label;
  final IconData icon;
}

class _SettingsPanel extends StatefulWidget {
  const _SettingsPanel({this.onClose, this.initialSection});

  final VoidCallback? onClose;

  /// B3-7：命令面板跳转设置时携带的目标分区 id（一次性，首次构建消费）。
  final String? initialSection;

  @override
  State<_SettingsPanel> createState() => _SettingsPanelState();
}

class _SettingsPanelState extends State<_SettingsPanel> {
  String _activeSectionId = 'appearance';

  @override
  void initState() {
    super.initState();
    // B3-7：命令面板携带的目标分区（一次性消费：打开即定位，
    // 之后用户可在导航里自由切换）。
    final initial = widget.initialSection;
    if (initial != null && initial.isNotEmpty) {
      _activeSectionId = initial;
    }
  }

  @override
  void didUpdateWidget(covariant _SettingsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 设置页已挂载时命令面板再次"设置：xxx"跳转：State 复用、initState
    // 不再执行，跳转会静默失效。这里比对并消费新 initialSection（一次性
    // 语义保持：仅在本轮传入非空目标时切换，之后仍由导航自由接管）。
    final initial = widget.initialSection;
    if (initial != null &&
        initial.isNotEmpty &&
        initial != oldWidget.initialSection) {
      _activeSectionId = initial;
    }
  }

  List<_SettingsNavItem> _navItems(AppStrings t) => [
    // FD4：语言并入通用页，不再单列导航项。
    _SettingsNavItem(
      id: 'appearance',
      label: t.appearance,
      icon: Icons.palette_rounded,
    ),
    _SettingsNavItem(
      id: 'highlight',
      label: t.codeHighlight,
      icon: Icons.code_rounded,
    ),
    _SettingsNavItem(
      id: 'providers',
      label: t.providers,
      icon: Icons.cloud_rounded,
    ),
    const _SettingsNavItem(
      id: 'agent',
      label: 'Agent',
      icon: Icons.smart_toy_rounded,
    ),
    const _SettingsNavItem(
      id: 'mcp',
      label: 'MCP',
      icon: Icons.extension_rounded,
    ),
    const _SettingsNavItem(
      id: 'skills',
      label: 'Skills',
      icon: Icons.auto_awesome_rounded,
    ),
    _SettingsNavItem(
      id: 'memory',
      label: t.memoryNav,
      icon: Icons.psychology_rounded,
    ),
    _SettingsNavItem(id: 'lsp', label: t.lspNav, icon: Icons.hub_rounded),
    _SettingsNavItem(
      id: 'shortcuts',
      label: t.shortcutsTitle,
      icon: Icons.keyboard_rounded,
    ),
    _SettingsNavItem(
      id: 'clean',
      label: t.cleanProject,
      icon: Icons.cleaning_services_rounded,
    ),
  ];

  void _selectSection(String id) {
    if (_activeSectionId == id) return;
    setState(() => _activeSectionId = id);
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final t = AppStrings.of(context);
    final navItems = _navItems(t);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PanelHeader(
          title: t.settings,
          trailing: widget.onClose == null
              ? null
              : IconButton(
                  tooltip: t.close,
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onClose,
                  icon: Icon(
                    Icons.close_rounded,
                    size: 16,
                    semanticLabel: t.close,
                    color: colors.textMuted,
                  ),
                ),
        ),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _SettingsNavRail(
                items: navItems,
                activeId: _activeSectionId,
                onSelect: _selectSection,
              ),
              VerticalDivider(width: 1, color: colors.border),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
                  child: SingleChildScrollView(
                    // 仅当前分区内容过长时在页内滚动，不再整页长列表滚动
                    child: _buildActivePage(context),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildActivePage(BuildContext context) {
    final colors = IdeColors.of(context);
    final t = AppStrings.of(context);
    final settings = SettingsScope.of(context);
    final themeController = ThemeScope.of(context);

    switch (_activeSectionId) {
      // FD4：'language' 并入 appearance（通用页）。
      case 'appearance':
        return AnimatedBuilder(
          animation: Listenable.merge([settings, themeController]),
          builder: (context, _) {
            final dark = themeController.isDark;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsSectionTitle(
                  title: t.appearance,
                  desc: t.appearanceDesc,
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: colors.panelElevated,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: colors.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t.uiStyle,
                        style: TextStyle(
                          color: colors.textPrimary,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Expanded(
                            child: _ThemeChoiceCard(
                              title: t.themeLight,
                              subtitle: 'Trae Light',
                              selected: !dark,
                              preview: const _ThemePreview(dark: false),
                              onTap: () =>
                                  themeController.setMode(ThemeMode.light),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: _ThemeChoiceCard(
                              title: t.themeDark,
                              subtitle: 'Trae Dark',
                              selected: dark,
                              preview: const _ThemePreview(dark: true),
                              onTap: () =>
                                  themeController.setMode(ThemeMode.dark),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                // FD4：语言并入"通用"（外观+语言）页——此前语言页仅两张
                // 大按钮+一行注记，垂直留白巨大、信息密度过低。
                const SizedBox(height: 18),
                _SettingsSectionTitle(title: t.language, desc: t.languageDesc),
                const SizedBox(height: 12),
                _SettingsCard(
                  child: Row(
                    children: [
                      Expanded(
                        child: _LanguageChoice(
                          label: '中文',
                          selected: settings.localeCode == 'zh',
                          onTap: () => settings.setLocaleCode('zh'),
                          onApply: () async {
                            await settings.setLocaleCode('zh');
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(t.localeSwitchedZh)),
                              );
                            }
                          },
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _LanguageChoice(
                          label: 'English',
                          selected: settings.localeCode == 'en',
                          onTap: () => settings.setLocaleCode('en'),
                          onApply: () async {
                            await settings.setLocaleCode('en');
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(t.localeSwitchedEn)),
                              );
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                ),
                // E18：i18n 现状标注——app_strings 覆盖面有限，切 English
                // 后仍有大量界面文案为中文。不明示会让用户以为"切换失效"。
                Padding(
                  padding: const EdgeInsets.only(top: 10, left: 4),
                  child: Text(
                    t.i18nCoverageNote,
                    // F20：统一 IdeColors.of 口径（裸断言在未注册时即崩）。
                    style: TextStyle(color: colors.textMuted, fontSize: 11),
                  ),
                ),
                // 「默认全屏打开」：冷启动撑满屏幕可视区域。放在通用页
                // （外观+语言）尾巴上——它和主题一样属于"打开时什么样"。
                const SizedBox(height: 18),
                _SettingsSectionTitle(
                  title: t.settingsWindowSection,
                  desc: t.settingsWindowSectionDesc,
                ),
                const SizedBox(height: 12),
                _SettingsCard(
                  child: SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(
                      t.settingsMaximizeTitle,
                      style: TextStyle(color: colors.textPrimary, fontSize: 13),
                    ),
                    subtitle: Text(
                      t.settingsMaximizeDesc,
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    value: settings.windowStartMaximized,
                    onChanged: (v) => settings.setWindowStartMaximized(v),
                  ),
                ),
                const SizedBox(height: 12),
                // 编辑器缩放：⌘+ / ⌘- / ⌘0 的落盘值，也在这里下拉选（用户口径：
                // 多选项一律用下拉菜单，不做一排按钮）。
                _SettingsCard(
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              t.editorZoom,
                              style: TextStyle(
                                color: colors.textPrimary,
                                fontSize: 13,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              t.editorZoomDesc,
                              style: TextStyle(
                                color: colors.textSecondary,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<int>(
                          value: settings.editorZoomPercent,
                          dropdownColor: colors.panelElevated,
                          style: TextStyle(
                            color: colors.textPrimary,
                            fontSize: 13,
                          ),
                          items: [
                            for (var p = 80; p <= 200; p += 10)
                              DropdownMenuItem<int>(
                                value: p,
                                child: Text('$p%'),
                              ),
                          ],
                          onChanged: (v) {
                            if (v == null) return;
                            unawaited(settings.setEditorZoomPercent(v));
                          },
                        ),
                      ),
                    ],
                  ),
                ),
                // 网络：模型请求默认直连（不吃系统代理）。与豆包/Trae 一致——
                // 系统代理下 SSE 长连接常被中途切断，表现为对话转圈/半路断流。
                const SizedBox(height: 18),
                _SettingsSectionTitle(
                  title: t.settingsNetworkSection,
                  desc: t.settingsNetworkSectionDesc,
                ),
                const SizedBox(height: 12),
                _SettingsCard(
                  child: SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(
                      t.settingsProxyTitle,
                      style: TextStyle(color: colors.textPrimary, fontSize: 13),
                    ),
                    subtitle: Text(
                      t.settingsProxyDesc,
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    value: settings.aiUseSystemProxy,
                    onChanged: (v) => settings.setAiUseSystemProxy(v),
                  ),
                ),
                // Markdown 风格：装饰皮肤（标题配色/表格斑马纹/引用块/分隔线/
                // 行内码），与预览页的排版档位（紧凑/标准/阅读）正交。
                const SizedBox(height: 18),
                _SettingsSectionTitle(
                  title: t.settingsMarkdownSkinSection,
                  desc: t.settingsMarkdownSkinSectionDesc,
                ),
                const SizedBox(height: 12),
                _SettingsCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _MarkdownSkinDropdown(
                        selected: MarkdownSkin.fromName(
                          settings.markdownSkinName,
                        ),
                        onSelected: (skin) =>
                            settings.setMarkdownSkinName(skin.name),
                      ),
                      const SizedBox(height: 12),
                      // 实时预览：固定示例，用当前选中皮肤渲染，选中即见效果。
                      Container(
                        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                        decoration: BoxDecoration(
                          color: colors.canvas,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: colors.border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              t.settingsMarkdownSkinPreview,
                              style: TextStyle(
                                color: colors.textMuted,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 8),
                            MarkdownBody(
                              data: _kMarkdownSkinSample,
                              selectable: false,
                              styleSheet: appMarkdownStyleSheet(
                                context,
                                colors,
                                skin: MarkdownSkin.fromName(
                                  settings.markdownSkinName,
                                ),
                              ),
                              builders: chatCodeBlockBuilders(),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        );
      case 'highlight':
        return AnimatedBuilder(
          animation: themeController,
          builder: (context, _) {
            final currentStyles = ThemeController.preferredStyles
                .where((item) => item.isDark == themeController.isDark)
                .toList(growable: false);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  t.codeHighlight,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  t.highlightDesc,
                  style: TextStyle(color: colors.textMuted, fontSize: 13),
                ),
                const SizedBox(height: 18),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: colors.panelElevated,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: colors.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t.highlightStyle,
                        style: TextStyle(
                          color: colors.textPrimary,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          for (final style in currentStyles)
                            _HighlightStyleChip(
                              label: style.label,
                              selected:
                                  themeController.highlightStyleId == style.id,
                              onTap: () =>
                                  themeController.setHighlightStyle(style.id),
                            ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      _HighlightPreviewCard(
                        theme: themeController.highlightTheme,
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        );
      case 'providers':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SettingsSectionTitle(title: t.providers, desc: t.providersDesc),
            const SizedBox(height: 12),
            const _SettingsCard(child: ProviderSettingsCard()),
          ],
        );
      case 'agent':
        return const _AgentSettingsCard();
      case 'mcp':
        // FD6：与 Agent 等页统一 _SettingsCard 卡片底，双入口同 chrome。
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SettingsSectionTitle(title: 'MCP', desc: t.mcpDesc),
            const SizedBox(height: 12),
            const _SettingsCard(child: McpSettingsPanel()),
          ],
        );
      case 'skills':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SettingsSectionTitle(title: 'Skills', desc: t.skillsDesc),
            const SizedBox(height: 12),
            const _SettingsCard(child: SkillsSettingsPanel()),
          ],
        );
      // B3-4：长期记忆管理（增删改查 + 注入优先级说明）。
      case 'memory':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SettingsSectionTitle(title: t.memoryNav, desc: kMemorySectionDesc),
            const SizedBox(height: 12),
            const _SettingsCard(child: MemorySettingsPanel()),
          ],
        );
      case 'lsp':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SettingsSectionTitle(
              title: t.lspSectionTitle,
              desc: t.lspSectionDesc,
            ),
            const SizedBox(height: 12),
            const _SettingsCard(child: _LanguageServerSettingsCard()),
          ],
        );
      case 'shortcuts':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SettingsSectionTitle(
              title: t.shortcutsTitle,
              desc: t.shortcutsDesc,
            ),
            const SizedBox(height: 12),
            const _SettingsCard(child: _ShortcutSettingsCard()),
          ],
        );
      case 'clean':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SettingsSectionTitle(
              title: t.cleanProject,
              desc: t.cleanProjectDesc,
            ),
            const SizedBox(height: 12),
            _SettingsCard(
              child: Column(
                children: [
                  _CleanProjectActionRow(
                    title: t.clearChats,
                    subtitle: t.clearChatsDesc,
                    buttonLabel: t.clearChats,
                    onPressed: () => _confirmClearChats(context),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Divider(height: 1, color: colors.border),
                  ),
                  _CleanProjectActionRow(
                    title: t.clearProjectMemory,
                    subtitle: t.clearProjectMemoryDesc,
                    buttonLabel: t.clearProjectMemory,
                    destructive: true,
                    onPressed: () => _confirmClearProjectMemory(context),
                  ),
                ],
              ),
            ),
          ],
        );
      default:
        return const SizedBox.shrink();
    }
  }

  /// R-AIFLAG-PERWINDOW：设置面板无宿主 Shell 直接可达，经 maybeOf
  /// 定位所在窗口的运行标记。
  bool _aiBusy(BuildContext context, String message) =>
      _IdeShellState.maybeOf(
        context,
      )?.guardAiRunning(context, message: message) ??
      false;

  Future<void> _confirmClearChats(BuildContext context) async {
    final t = AppStrings.of(context);
    if (_aiBusy(context, t.guardChatsBusy)) {
      return;
    }
    final ok = await _showCodexConfirmDialog(
      context: context,
      title: t.clearChats,
      message: t.confirmClearChats,
      confirmLabel: t.clearChats,
    );
    if (ok != true || !context.mounted) return;
    if (_aiBusy(context, t.guardChatsBusy)) {
      return;
    }
    await ChatScope.of(context).clearChats();
  }

  Future<void> _confirmClearProjectMemory(BuildContext context) async {
    final t = AppStrings.of(context);
    if (_aiBusy(context, t.guardMemoryBusy)) {
      return;
    }
    final ok = await _showCodexConfirmDialog(
      context: context,
      title: t.clearProjectMemory,
      message: t.confirmClearProjectMemory,
      confirmLabel: t.clearProjectMemory,
      destructive: true,
    );
    if (ok != true || !context.mounted) return;
    if (_aiBusy(context, t.guardMemoryBusy)) {
      return;
    }
    await ChatScope.of(context).clearAll(includeMemory: true);
    if (!context.mounted) return;
    await CheckpointScope.of(context).clearAll();
  }
}

/// 快捷键设置卡片：录入经 beginCapture，按键事件由 IdeShell 全局
/// Focus.onKeyEvent → captureKeyEvent 接线；自定义绑定经 main 持久化。
class _ShortcutSettingsCard extends StatelessWidget {
  const _ShortcutSettingsCard();

  static (String, String) _labelsOf(ShortcutAction action, AppStrings t) {
    switch (action) {
      case ShortcutAction.saveFile:
        return (t.saveFileAction, t.saveFileDesc);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final t = AppStrings.of(context);
    // ShortcutScope 是 InheritedNotifier：controller 通知时这里自动重建。
    final shortcuts = ShortcutScope.of(context);
    final capturing = shortcuts.capturingAction;
    return Column(
      children: [
        for (final action in ShortcutAction.values) ...[
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _labelsOf(action, t).$1,
                        style: TextStyle(
                          color: colors.textPrimary,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _labelsOf(action, t).$2,
                        style: TextStyle(color: colors.textMuted, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: capturing == action
                        ? colors.accentSoft
                        : colors.panel,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: capturing == action
                          ? colors.accent
                          : colors.border,
                    ),
                  ),
                  child: Text(
                    capturing == action
                        ? t.capturingShortcut
                        : shortcuts.bindingOf(action).displayLabel,
                    style: TextStyle(
                      color: capturing == action
                          ? colors.accent
                          : colors.textPrimary,
                      fontSize: 12,
                      fontFamily: 'Menlo',
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                // U4.5：快捷键行裸 TextButton 改小号软按钮（padding h10 v5）。
                _SettingsSoftButton(
                  compact: true,
                  label: capturing == action ? t.cancel : t.modify,
                  onTap: capturing == action
                      ? shortcuts.cancelCapture
                      : () => shortcuts.beginCapture(action),
                ),
                const SizedBox(width: 6),
                _SettingsSoftButton(
                  compact: true,
                  label: t.restoreDefault,
                  onTap: capturing == action
                      ? null
                      : () => shortcuts.resetToDefault(action),
                ),
              ],
            ),
          ),
          if (action != ShortcutAction.values.last)
            Divider(height: 1, color: colors.border),
        ],
        const SizedBox(height: 8),
        _ShortcutCheatSheet(t: t, colors: colors),
      ],
    );
  }
}

/// 常用 ⌘ 键位只读速查（不可重绑的那些）：应用级快捷键多数是固定键位，
/// 此前设置页只列可重绑的「保存」，用户看不到 ⌘J/⌘I/⇧⌘K 这类新入口。
/// 数据与 `IdeShellState._onNativeShortcut` 的分发一一对应，改键时同步。
class _ShortcutCheatSheet extends StatelessWidget {
  const _ShortcutCheatSheet({required this.t, required this.colors});

  final AppStrings t;
  final IdeColors colors;

  static const List<(String, String, String)> _rows = [
    ('⌘K', '命令面板', 'Command palette'),
    ('⌘P', '快速打开文件', 'Quick open file'),
    ('⇧⌘P', '命令面板（别名）', 'Command palette (alias)'),
    ('⌘S', '保存当前文件', 'Save current file'),
    ('⇧⌘S', '保存全部', 'Save all'),
    ('⌘W', '关闭当前标签', 'Close tab'),
    ('⇧⌘T', '重开已关闭标签', 'Reopen closed tab'),
    ('⌃Tab / ⇧⌃Tab', '切换标签', 'Cycle tabs'),
    ('⌘1…⌘9', '跳到第 N 个标签', 'Go to tab N'),
    ('⌘B / ⇧⌘E', '切换侧栏', 'Toggle sidebar'),
    ('⌘J', '切换底部面板', 'Toggle bottom panel'),
    ('⌘F', '查找', 'Find'),
    ('⌥⌘F', '查找并替换', 'Find & replace'),
    ('⌘G / ⇧⌘G', '下一个 / 上一个匹配', 'Next / previous match'),
    ('⌘D', '加下一个匹配光标', 'Add next occurrence'),
    ('⇧⌘L', '选中当前行', 'Select current line'),
    ('⇧⌘K', '删除当前行', 'Delete current line'),
    ('⌘I', '触发 AI 补全', 'Trigger AI completion'),
    ('Tab', '接受 AI 补全建议', 'Accept AI suggestion'),
    ('Esc', '丢弃 AI 补全建议', 'Dismiss AI suggestion'),
    ('⌘O', '打开文件夹', 'Open folder'),
    ('⌘T / ⇧⌘O', '转到符号', 'Go to symbol'),
    ('⌘,', '打开设置', 'Open settings'),
    ('⌃`', '切换底部面板 / 终端', 'Toggle bottom panel / terminal'),
    ('⌘+ / ⌘- / ⌘0', '编辑器缩放 / 复位', 'Editor zoom / reset'),
    ('⇧⌘F', '全局搜索', 'Search in files'),
    ('F8 / ⇧F8', '下一个 / 上一个问题', 'Next / previous problem'),
    ('⌘.', '快速修复', 'Quick fix'),
  ];

  @override
  Widget build(BuildContext context) {
    final zh = t.isZh;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      decoration: BoxDecoration(
        color: colors.panel,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            zh ? '常用快捷键（固定键位）' : 'Common shortcuts (fixed keys)',
            style: TextStyle(
              color: colors.textPrimary,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          for (final row in _rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2.5),
              child: Row(
                children: [
                  SizedBox(
                    width: 132,
                    child: Text(
                      row.$1,
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 11.5,
                        fontFamily: 'Menlo',
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      zh ? row.$2 : row.$3,
                      style: TextStyle(color: colors.textMuted, fontSize: 11.5),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _SettingsNavRail extends StatefulWidget {
  const _SettingsNavRail({
    required this.items,
    required this.activeId,
    required this.onSelect,
  });

  final List<_SettingsNavItem> items;
  final String activeId;
  final ValueChanged<String> onSelect;

  @override
  State<_SettingsNavRail> createState() => _SettingsNavRailState();
}

class _SettingsNavRailState extends State<_SettingsNavRail> {
  final ScrollController _scroll = ScrollController();
  final Map<String, GlobalKey> _tileKeys = <String, GlobalKey>{};

  GlobalKey _tileKeyOf(String id) => _tileKeys.putIfAbsent(id, GlobalKey.new);

  @override
  void initState() {
    super.initState();
    // F10：命令面板带 initialSection 首次打开时，选中分区可能在导航
    // 视口下方（11 项超过 rail 可视高度）——首帧布局后滚入可视区。
    _scheduleEnsureVisible();
  }

  @override
  void didUpdateWidget(covariant _SettingsNavRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    // F10：命令面板跳转/用户切换分区后，选中条目滚动进入可视区，
    // 高亮不再落在视口外。
    if (oldWidget.activeId != widget.activeId) {
      _scheduleEnsureVisible();
    }
  }

  void _scheduleEnsureVisible() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _tileKeyOf(widget.activeId).currentContext;
      if (ctx == null || !ctx.mounted) return;
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        alignment: 0.2,
      );
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      width: 148,
      color: colors.panel,
      child: ListView(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(8, 12, 8, 12),
        children: [
          for (final item in widget.items)
            _SettingsNavTile(
              key: _tileKeyOf(item.id),
              item: item,
              selected: item.id == widget.activeId,
              onTap: () => widget.onSelect(item.id),
            ),
        ],
      ),
    );
  }
}

class _SettingsNavTile extends StatefulWidget {
  const _SettingsNavTile({
    super.key,
    required this.item,
    required this.selected,
    required this.onTap,
  });

  final _SettingsNavItem item;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_SettingsNavTile> createState() => _SettingsNavTileState();
}

class _SettingsNavTileState extends State<_SettingsNavTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final selected = widget.selected;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: Material(
          color: selected
              ? colors.accentSoft
              : (_hover ? colors.panelHover : Colors.transparent),
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            onTap: widget.onTap,
            borderRadius: BorderRadius.circular(10),
            child: Container(
              decoration: selected
                  ? BoxDecoration(
                      border: Border(
                        left: BorderSide(color: colors.accent, width: 3),
                      ),
                      borderRadius: BorderRadius.circular(10),
                    )
                  : null,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              child: Row(
                children: [
                  Icon(
                    widget.item.icon,
                    size: 15,
                    color: selected ? colors.accent : colors.textMuted,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.item.label,
                      key: ValueKey('settingsNav-${widget.item.id}'),
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: selected
                            ? colors.textPrimary
                            : colors.textSecondary,
                        fontSize: 12.5,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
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
}

class _CleanProjectActionRow extends StatelessWidget {
  const _CleanProjectActionRow({
    required this.title,
    required this.subtitle,
    required this.buttonLabel,
    required this.onPressed,
    this.destructive = false,
  });

  final String title;
  final String subtitle;
  final String buttonLabel;
  final VoidCallback onPressed;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: TextStyle(
                  color: colors.textMuted,
                  fontSize: 12,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        _CodexSoftButton(
          label: buttonLabel,
          onTap: onPressed,
          destructive: destructive,
        ),
      ],
    );
  }
}

/// Markdown 风格预览用的固定示例：一次覆盖标题、强调、行内码、引用、
/// 列表、表格、分隔线——皮肤之间的差别全在这几个元素上体现。
const String _kMarkdownSkinSample = '''
## 标题二级

正文里有 **加粗**、*斜体*、`inline_code` 和 [链接](https://example.com)。

> 引用段落：皮肤决定是左侧色条还是圆角色块。

- 列表项一
- 列表项二

| 语言 | 用途 |
| --- | --- |
| Dart | 客户端 |
| Dart | 服务端 |

---
''';

/// Markdown 皮肤下拉选择器。
///
/// 为什么是下拉：皮肤数量上去以后竖排单选会占掉整屏，且用户只需"选一个"；
/// 下拉收起后一行高，展开时列出全部皮肤 + 一句说明，选中行下方再回显当前
/// 皮肤的说明（收起态也能知道选了什么）。
class _MarkdownSkinDropdown extends StatelessWidget {
  const _MarkdownSkinDropdown({
    required this.selected,
    required this.onSelected,
  });

  final MarkdownSkin selected;
  final ValueChanged<MarkdownSkin> onSelected;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: colors.inputFill,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: colors.border),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<MarkdownSkin>(
              value: selected,
              isExpanded: true,
              isDense: true,
              padding: const EdgeInsets.symmetric(vertical: 10),
              borderRadius: BorderRadius.circular(10),
              dropdownColor: colors.panelElevated,
              icon: Icon(
                Icons.keyboard_arrow_down,
                size: 18,
                color: colors.textSecondary,
              ),
              style: TextStyle(color: colors.textPrimary, fontSize: 13),
              items: [
                for (final skin in MarkdownSkin.values)
                  DropdownMenuItem<MarkdownSkin>(
                    value: skin,
                    // 菜单项：左侧名称固定宽度，右侧灰色一句说明。
                    child: Row(
                      children: [
                        SizedBox(
                          width: 64,
                          child: Text(
                            skin.label,
                            style: TextStyle(
                              color: colors.textPrimary,
                              fontSize: 13,
                              fontWeight: skin == selected
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            skin.description,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: colors.textSecondary,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
              onChanged: (skin) {
                if (skin != null) onSelected(skin);
              },
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          selected.description,
          style: TextStyle(color: colors.textSecondary, fontSize: 12),
        ),
      ],
    );
  }
}
