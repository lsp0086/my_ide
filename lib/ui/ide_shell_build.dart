part of 'ide_shell.dart';

/// 外壳构建域：原 _IdeShellState.build() 内联块抽取——
/// 主工作区布局、活动栏叠层业务面板、设置/命令面板顶层叠层。
extension _IdeShellBuildExt on _IdeShellState {
  Widget _shellWorkArea() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final total = constraints.maxWidth;
        final sideVisible = _sidePanelVisible;
        // 2026-12-04：中间编辑器列最小宽按比例钳制——绝对 280px 底线在宽屏
        // 上仅占约 10%，拖宽文件浏览器/AI 面板后编辑器仍被挤成 280px 细条；
        // 下限改为 max(_minEditor, _minEditorRatio×工作区宽)，窄窗仍以绝对
        // 下限为准，两侧上界同步让位。
        final double minEditor = math.max(
          _IdeShellState._minEditor,
          total * _IdeShellState._minEditorRatio,
        );
        // F1：拖拽钳制必须与布局钳制一致，且把编辑器最小宽计入总约束——
        // 此前拖拽允许 explorer 到 0.45T / ai 到 0.5T，双栏拖满时 Row 总宽
        // 超过 total（编辑器被 clamp 到最小宽仍溢出黄黑条）。
        // 拖宽本栏时对栏按当前值让位：本栏上限 = T - 对栏宽 - 间隙 - 编辑器最小宽。
        final double dragMaxExplorer = sideVisible
            ? (total * 0.4).clamp(
                _IdeShellState._minExplorer,
                (total -
                        _aiWidth.clamp(_IdeShellState._minAi, total * 0.45) -
                        2 * _IdeShellState._gap -
                        8 -
                        minEditor)
                    .clamp(_IdeShellState._minExplorer, double.infinity),
              )
            : 0.0;
        final double dragMaxAi = (total * 0.45).clamp(
          _IdeShellState._minAi,
          (total -
                  (sideVisible
                      ? _explorerWidth.clamp(
                          _IdeShellState._minExplorer,
                          total * 0.4,
                        )
                      : 0.0) -
                  2 * _IdeShellState._gap -
                  8 -
                  minEditor)
              .clamp(_IdeShellState._minAi, double.infinity),
        );
        // 布局钳制与拖拽钳制同源：直接用拖拽上界作布局上界——缩窗后中间列
        // 同样保住比例下限（此前布局只钳 0.4T/0.45T 比值上限）。
        final explorerW = sideVisible
            ? _explorerWidth.clamp(_IdeShellState._minExplorer, dragMaxExplorer)
            : 0.0;
        final aiW = _aiWidth.clamp(_IdeShellState._minAi, dragMaxAi);
        // 第6轮-D6：中间列最小宽硬约束——Row 的 Expanded 没有 minWidth，
        // 总宽≈700px 时两侧各自钳到最小后仍可占死中间列（≈156px 编辑
        // 器不可用；拖拽钳制只覆盖拖拽过程，不覆盖初始/缩窗后的静态布局）。
        // 按 minEditor 反推让位：先收 AI（保文件浏览），再收资源管理器
        // （保对话）；仍不足的极端窄窗自动收起 AI 面板，再不足收起
        // 资源管理器。eff 值为局部布局量，不改持久宽度（展开后恢复）。
        var explorerEff = explorerW;
        var aiEff = aiW;
        const chromeW = 2 * _IdeShellState._gap + 8;
        var middleAvail = total - explorerEff - aiEff - chromeW;
        if (middleAvail < minEditor) {
          final deficit = minEditor - middleAvail;
          final shrinkAi = math.min(deficit, aiEff - _IdeShellState._minAi);
          aiEff -= shrinkAi;
          var remain = deficit - shrinkAi;
          if (remain > 0) {
            final shrinkEx = math.min(
              remain,
              explorerEff - _IdeShellState._minExplorer,
            );
            explorerEff -= shrinkEx;
            remain -= shrinkEx;
          }
          middleAvail = total - explorerEff - aiEff - chromeW;
          if (middleAvail < minEditor && aiEff > 0) {
            aiEff = 0;
            middleAvail = total - explorerEff - chromeW;
          }
          if (middleAvail < minEditor && explorerEff > 0) {
            explorerEff = 0;
          }
        }
        final aiPanelEffVisible = aiEff > 0;
        // 侧栏在 search/problems 时仍切换内容；explorer 才显示文件树。
        final sideChild = _active == ActivityItem.search
            ? SearchPanel(workspace: _workspace)
            : _active == ActivityItem.problems
            ? ProblemsPanel(
                diagnostics: DiagnosticsScope.of(context),
                workspace: _workspace,
                onAiFix: _requestAiFix,
              )
            : FileExplorerPanel(workspace: _workspace);

        // E2：主工作区布局——活动栏右侧：资源管理器（全高）| 中间列
        // （编辑器 + 底部停靠面板：终端/浏览器控制台）| AI 面板（全高）。
        // T-DOCK：底部停靠面板只占中间列的下部（资源编辑器右侧），不再
        // 占满工作区底部全宽把三栏整体顶上去；资源管理器与 AI 保持全高，
        // 仅编辑器让出下部空间（对齐 VS Code/Trae 底部面板布局口径）。
        return Row(
          children: [
            if (sideVisible && explorerEff > 0) ...[
              SizedBox(
                width: explorerEff,
                child: _Panel(child: sideChild),
              ),
              _ResizeHandle(
                onDrag: (dx) {
                  shellSetState(() {
                    _explorerWidth = (_explorerWidth + dx).clamp(
                      _IdeShellState._minExplorer,
                      dragMaxExplorer,
                    );
                  });
                },
              ),
            ],
            Expanded(
              child: Column(
                children: [
                  Expanded(
                    child: _Panel(
                      child: _DropImportHost(
                        workspace: _workspace,
                        child: _EditorPanel(
                          workspace: _workspace,
                          editorKey: _editorKey,
                        ),
                      ),
                    ),
                  ),
                  if (_showBottomPanel) ...[
                    SizedBox(height: _IdeShellState._gap),
                    SizedBox(
                      height: _bottomPanelHeight,
                      child: _BottomDockPanel(
                        terminalModel: _ensureTerminalModel,
                        browserService: _browserService,
                        diagnostics: DiagnosticsScope.of(context),
                        workspace: _workspace,
                        activeTab: _bottomPanelTab,
                        onTabChanged: (tab) =>
                            shellSetState(() => _bottomPanelTab = tab),
                        onClose: _toggleBottomPanel,
                        onResize: (dy) => shellSetState(() {
                          _bottomPanelHeight = (_bottomPanelHeight - dy).clamp(
                            120.0,
                            400.0,
                          );
                        }),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            // 第6轮-D6：极端窄窗 AI 面板自动收起（aiEff=0 时不渲染把手与面板）
            if (aiPanelEffVisible) ...[
              _ResizeHandle(
                onDrag: (dx) {
                  shellSetState(() {
                    _aiWidth = (_aiWidth - dx).clamp(
                      _IdeShellState._minAi,
                      dragMaxAi,
                    );
                  });
                },
              ),
              SizedBox(
                width: aiEff,
                child: _Panel(
                  child: _AiPanel(
                    onOpenSettings: ([section]) => unawaited(
                      _runPaletteAction(section ?? 'settings:agent'),
                    ),
                    aiFixPrompt: _aiFixPrompt,
                    aiFixNonce: _aiFixNonce,
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  List<Widget> _shellOverlayPanels() {
    return [
      if (_active == ActivityItem.git)
        Positioned.fill(
          child: _Panel(
            child: Column(
              children: [
                // B3-10：版本面板首次出现的一次性定位说明。
                if (!_versionNoticeShown) _buildVersionPanelNotice(),
                Expanded(child: VersionPanel(onClose: _closeOverlayPanel)),
              ],
            ),
          ),
        ),
      if (_active == ActivityItem.stats)
        Positioned.fill(
          child: _Panel(child: StatsPanel(onClose: _closeOverlayPanel)),
        ),
      if (_active == ActivityItem.webdav)
        Positioned.fill(
          child: _Panel(child: WebDavPanel(onClose: _closeOverlayPanel)),
        ),
      if (_active == ActivityItem.computer)
        Positioned.fill(
          child: _Panel(child: _ComputerPanel(onClose: _closeOverlayPanel)),
        ),
      if (_active == ActivityItem.remoteDevices)
        Positioned.fill(
          child: _Panel(
            child: _RemoteDevicesPanel(onClose: _closeOverlayPanel),
          ),
        ),
      if (_active == ActivityItem.mcp)
        Positioned.fill(
          child: _Panel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _PanelHeader(
                  title: 'MCP',
                  trailing: IconButton(
                    tooltip: '关闭',
                    visualDensity: VisualDensity.compact,
                    onPressed: _closeOverlayPanel,
                    // U5.10：关闭钮补 textMuted 前景（对齐其他面板头部按钮）。
                    icon: Icon(
                      Icons.close_rounded,
                      size: 16,
                      semanticLabel: '关闭',
                      color: IdeColors.of(context).textMuted,
                    ),
                  ),
                ),
                const Expanded(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(24, 20, 24, 24),
                    child: SingleChildScrollView(child: McpSettingsPanel()),
                  ),
                ),
              ],
            ),
          ),
        ),
    ];
  }

  List<Widget> _shellTopOverlays() {
    return [
      if (_active == ActivityItem.settings)
        Positioned.fill(
          child: _Panel(
            child: _SettingsPanel(
              onClose: _closeOverlayPanel,
              initialSection: _settingsInitialSection,
            ),
          ),
        ),
      // B3-7：命令面板叠层（最顶层，Ctrl/Cmd+K 唤起）。
      if (_paletteOpen)
        Positioned.fill(
          child: CommandPalette(
            onRun: (id) => unawaited(_runPaletteAction(id)),
            onClose: _closePalette,
          ),
        ),
      // ⌘P 快速打开：与命令面板同为顶层叠层，二者互斥由调用点保证
      // （_openQuickOpen 不关面板；⌘P 只在面板未开时进入，见 _onNativeShortcut）。
      if (_quickOpenOpen)
        Positioned.fill(
          child: QuickOpenDialog(
            files: _quickOpenFiles,
            recent: _quickOpenRecent(),
            loading: _quickOpenFiles.isEmpty && _quickOpenPending != null,
            onPick: _acceptQuickOpen,
            onClose: _closeQuickOpen,
          ),
        ),
    ];
  }
}
