part of 'provider_settings_card.dart';

/// R1-D5：从 provider_settings_card_editor.dart 拆出——供应商卡片编辑器
/// 的模型搜索面板（R4-01）独立成 part 文件；主文件只留卡片编辑本体。
extension _ProviderEditorSearchExt on _ProviderEditorState {
  /// 模型搜索面板：与外部模型列表其它功能一致（展开/启用/删除走原行），
  /// 面板内只做关键字过滤，不改动模型数据本身。
  Future<void> _openModelSearch(
    BuildContext context,
    AiProviderConfig p,
  ) async {
    final queryCtrl = TextEditingController(text: _modelFilter);
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) {
        // R1-D10：颜色改在 builder 内取，对话框挂起期间切主题也能跟随刷新。
        final colors = IdeColors.of(ctx);
        return StatefulBuilder(
          builder: (ctx, setPanel) {
            final q = queryCtrl.text.trim().toLowerCase();
            final matched = q.isEmpty
                ? p.models
                : p.models.where((m) {
                    final id = m.id.toLowerCase();
                    final disp = (m.displayName ?? '').toLowerCase();
                    return id.contains(q) || disp.contains(q);
                  }).toList();
            return Dialog(
              backgroundColor: colors.panelElevated,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
                side: BorderSide(color: colors.borderStrong),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 420,
                  maxHeight: 520,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '搜索模型（${p.name}）',
                              style: TextStyle(
                                color: colors.textPrimary,
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: '关闭',
                            visualDensity: VisualDensity.compact,
                            onPressed: () => Navigator.of(ctx).pop(),
                            icon: Icon(
                              Icons.close_rounded,
                              size: 18,
                              semanticLabel: '关闭',
                              color: colors.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: TextField(
                        controller: queryCtrl,
                        autofocus: true,
                        style: TextStyle(
                          color: colors.textPrimary,
                          fontSize: 12.5,
                          fontFamily: 'Menlo',
                        ),
                        decoration: InputDecoration(
                          hintText: '输入 id / 显示名称过滤',
                          prefixIcon: Icon(
                            Icons.search_rounded,
                            size: 17,
                            color: colors.textMuted,
                          ),
                          isDense: true,
                          filled: true,
                          fillColor: colors.inputFill,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        onChanged: (_) => setPanel(() {}),
                      ),
                    ),
                    Divider(height: 1, color: colors.divider),
                    Flexible(
                      child: matched.isEmpty
                          ? Padding(
                              padding: const EdgeInsets.all(20),
                              child: Text(
                                '无匹配模型',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: colors.textMuted,
                                  fontSize: 12,
                                ),
                              ),
                            )
                          : ListView.builder(
                              shrinkWrap: true,
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              itemCount: matched.length,
                              itemBuilder: (context, index) {
                                final m = matched[index];
                                return _SettingsSoftItem(
                                  title: m.displayName?.isNotEmpty == true
                                      ? '${m.displayName} · ${m.id}'
                                      : m.id,
                                  selected: m.enabled,
                                  onTap: () {
                                    // 面板内点选=外部勾选启用同语义，其余功能走外部行。
                                    providerEditorSetState(
                                      () => m.enabled = !m.enabled,
                                    );
                                    widget.onChanged(p);
                                    setPanel(() {});
                                  },
                                );
                              },
                            ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          // U4.10：裸 TextButton 换库内 _SoftActionButton
                          // （统一软按钮布局与 hover/禁用反馈）。
                          _SoftActionButton(
                            icon: Icons.filter_alt_off_rounded,
                            label: '清除过滤',
                            onTap: () {
                              providerEditorSetState(() => _modelFilter = '');
                              Navigator.of(ctx).pop();
                            },
                          ),
                          const SizedBox(width: 8),
                          _SoftActionButton(
                            icon: Icons.check_rounded,
                            label: '应用到列表',
                            onTap: () {
                              // 应用面板关键字到外部列表过滤。
                              providerEditorSetState(() {
                                _modelFilter = queryCtrl.text;
                                if (_modelFilter.trim().isNotEmpty) {
                                  _modelsExpanded = true;
                                }
                              });
                              Navigator.of(ctx).pop();
                            },
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    queryCtrl.dispose();
  }
}
