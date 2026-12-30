import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ai/agent_client.dart';
import '../ai/provider_config.dart';
import '../i18n/app_strings.dart';
import '../settings/settings_store.dart';
import '../theme/app_colors.dart';
import 'empty_state.dart';

part 'provider_settings_card_editor.dart';
part 'provider_settings_card_editor_search.dart';
part 'provider_settings_card_models.dart';
part 'provider_settings_card_params.dart';
part 'provider_settings_card_widgets.dart';

class ProviderSettingsCard extends StatefulWidget {
  const ProviderSettingsCard({super.key});

  @override
  State<ProviderSettingsCard> createState() => _ProviderSettingsCardState();
}

class _ProviderSettingsCardState extends State<ProviderSettingsCard> {
  List<AiProviderConfig> _providers = [];
  String? _error;

  /// 本页主动删除的供应商 id：交给 saveProviders 的守卫当「有意删除」放行。
  /// 不清它就会撞「供应商配置疑似损坏，拒绝覆写」——删一个就删不掉。
  final Set<String> _removedProviderIds = <String>{};

  /// 盘上列表是否已经真正读回过一次（区分"还没加载"与"用户删光了"——
  /// 后者不能重新读盘，否则删掉的条目会复活）。
  bool _providersLoaded = false;

  @override
  void dispose() {
    _persistDebounce?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // R17-02（A4-2）：initState 是同步上下文不能 await——加载改异步方法，
    // 走 providersResolved 异步解密（v5 密文同步 providersRaw 必降级空串，
    // 进设置页 Token 框恒空、误判用户没填）。
    _loadProviders();
  }

  Future<void> _loadProviders() async {
    final raw = await SettingsStore.instance.providersResolved();
    // 异步间隙用户可能已离开设置页。
    if (!mounted) return;
    setState(() {
      _providers = raw.map((e) => AiProviderConfig.fromJson(e)).toList();
      _providersLoaded = true;
      // 重新加载后列表已与盘对齐，旧的「主动删除」记录作废。
      _removedProviderIds.clear();
    });
  }

  // F6：编辑类变更 400ms 尾随防抖——每键全量解密读回+全量写盘既卡顿又
  // 磨损 prefs；结构变更（增删供应商）仍走立即 _persist。
  Timer? _persistDebounce;

  void _schedulePersist() {
    _persistDebounce?.cancel();
    _persistDebounce = Timer(const Duration(milliseconds: 400), () {
      _persistDebounce = null;
      _persist();
    });
  }

  Future<void> _persist() async {
    // R-PROVIDERS-CORRUPT-GUARD：saveProviders 可能拒绝覆写（盘上配置
    // 损坏/新表丢失既有 id）——此处 catch 并显示，否则既成未处理异步
    // 错误，用户也看不到"保存为什么没生效"。
    try {
      // R17-02（A4-2）：_persist 前异步读回真值——v5 密文在 providersRaw
      // 同步路径降级空串，内存条目 token='' 直接 toJson 落盘即把盘上密文
      // 覆写成空（坏 key 与可解条目都中招）。修复口径同 updateModelOption：
      // 可解条目回填解密真值；坏 key 条目标 _secretUnreadable 让落盘沿用
      // 盘上原密文（_saveProvidersLocked 的 R5-P1 回填分支）。
      final resolved = await SettingsStore.instance.providersResolved();
      final resolvedById = <String, Map<String, dynamic>>{
        for (final m in resolved) '${m['id'] ?? ''}': m,
      };
      final payload = _providers.map((p) {
        final j = p.toJson();
        final real = resolvedById[p.id];
        final realToken = real == null ? '' : '${real['token'] ?? ''}';
        if ('${j['token'] ?? ''}'.isEmpty && realToken.isNotEmpty) {
          j['token'] = realToken;
        }
        if (real?['_secretUnreadable'] == true) {
          j['_secretUnreadable'] = true;
        }
        return j;
      }).toList();
      await SettingsStore.instance.saveProviders(
        payload,
        // 主动删除的条目要显式告知守卫，否则它按「疑似损坏丢条」拒绝覆写。
        removedIds: Set<String>.of(_removedProviderIds),
      );
      _removedProviderIds.clear();
      if (mounted && _error != null) setState(() => _error = null);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  // R1-D12：新增供应商的入口收成方法，空态卡与常规按钮共用同一逻辑。
  Future<void> _addProvider() async {
    // 进设置页的读盘是异步的：加载还没回就点「添加服务器」，内存列表是空的，
    // 落盘新表只有这一条 → 会被守卫判成"盘上其余 id 全丢"。先补齐再改表。
    if (!_providersLoaded) await _loadProviders();
    if (!mounted) return;
    _providers.add(
      AiProviderConfig(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
        name: 'OpenAI 兼容',
        baseUrl: 'https://api.openai.com',
        fullUrl: false,
      ),
    );
    await _persist();
    if (mounted) setState(() {});
  }

  /// 按 provider 对象删除（分组/单组共用，避免 removeAt 索引漂移）。
  ///
  /// 删除会连带移除其下全部模型配置且删除图标紧邻收起按钮，先二次确认；
  /// 确认后才登记 removedIds 并落盘。active 悬空由 SettingsStore 写后收敛
  /// （_reconcileActiveSelectionAfterProvidersWrite）统一清空，UI 无需手改。
  Future<void> _deleteProvider(AiProviderConfig p) async {
    final displayName = p.name.trim().isEmpty ? p.id : p.name.trim();
    final confirmed = await showProviderDeleteConfirm(
      context: context,
      name: displayName,
      modelCount: p.models.length,
    );
    // 弹窗挂起期间设置页可能被关闭/换项目：卸载即放弃本次删除。
    if (!mounted || confirmed != true) return;
    _providers.removeWhere((e) => e.id == p.id);
    _removedProviderIds.add(p.id);
    await _persist();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Column(
      children: [
        // R1-D12：空列表补与其他面板一致的空态卡（图标+标题+说明+添加
        // 按钮，panelHover 卡片风格对齐 mcp_settings_panel），
        // 此前页面只剩一个孤立按钮、无任何引导。
        if (_providers.isEmpty)
          EmptyState(
            icon: Icons.dns_rounded,
            title: '还没有供应商',
            detail: '添加 OpenAI 兼容供应商并填入 Base URL 与 Token，配置好的模型会出现在对话设置与内联补全里。',
            action: _SoftActionButton(
              icon: Icons.add_rounded,
              label: '添加供应商',
              onTap: _addProvider,
            ),
          ),
        for (final group in _groupedProviders(_providers))
          _ProviderGroup(
            providers: group,
            onChanged: (_) => _schedulePersist(),
            onDelete: _deleteProvider,
          ),
        const SizedBox(height: 4),
        // R1-D12：空态卡已含添加按钮，列表非空时才显示常规入口，避免双按钮。
        if (_providers.isNotEmpty)
          Align(
            alignment: Alignment.centerLeft,
            child: _SoftActionButton(
              icon: Icons.add_rounded,
              label: '添加供应商',
              onTap: _addProvider,
            ),
          ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          // U4.10：保存失败错误文案走语义色 statusError（原 accent 属
          // 品牌强调色，误用于错误提示）。
          Text(
            _error!,
            style: TextStyle(color: colors.statusError, fontSize: 12),
          ),
        ],
        // T38：chat 式行内补全主开关（此前无 UI 入口，默认关只能改
        // prefs 才能开启）。
        const _InlineCompletionToggleSection(),
        // E1：inline 补全独立小模型（provider 下拉含"跟随主模型"空选项 +
        // 模型名输入框）；未配置时补全走会话主模型，行为同现状。
        _InlineCompletionModelSection(providers: _providers),
        // B2：FIM 行内补全（本地 FIM 端点）——开关+端点+模型名，默认关。
        const _FimAutocompleteSection(),
      ],
    );
  }
}

/// E1：inline 补全独立小模型设置（对标 Continue Autocomplete 的独立
/// autocomplete 模型）——provider 下拉（含「跟随主模型」空选项）+ 模型名
/// 输入框。读写 SettingsStore 的 inlineCompletion* 串行写口径；未配置
/// （空）时补全服务回退当前会话主模型，行为与未引入该配置前一致。
class _InlineCompletionModelSection extends StatefulWidget {
  const _InlineCompletionModelSection({required this.providers});

  /// 当前已配置的供应商列表（父级 providersResolved 异步加载后传入）。
  final List<AiProviderConfig> providers;

  @override
  State<_InlineCompletionModelSection> createState() =>
      _InlineCompletionModelSectionState();
}

class _InlineCompletionModelSectionState
    extends State<_InlineCompletionModelSection> {
  late final TextEditingController _model;
  late String? _providerId;
  // F6 同口径：模型名逐键输入 400ms 尾随防抖后落盘（写体轻，但避免每键
  // notifyListeners 触发 SettingsScope 依赖方重建）；卸载时冲刷未落盘值。
  Timer? _modelDebounce;

  @override
  void initState() {
    super.initState();
    final store = SettingsStore.maybeInstance;
    _providerId = store?.inlineCompletionProviderId;
    _model = TextEditingController(text: store?.inlineCompletionModelId ?? '');
  }

  @override
  void dispose() {
    _modelDebounce?.cancel();
    // 冲刷防抖中未落盘的模型名（直接同步读控制器当前值写回）。
    final store = SettingsStore.maybeInstance;
    final pending = _model.text.trim();
    if (store != null &&
        store.inlineCompletionModelId != (pending.isEmpty ? null : pending)) {
      unawaited(store.setInlineCompletionModelId(pending));
    }
    _model.dispose();
    super.dispose();
  }

  void _onProviderChanged(String? value) {
    setState(() => _providerId = value);
    final store = SettingsStore.maybeInstance;
    if (store == null) return;
    unawaited(store.setInlineCompletionProviderId(value));
  }

  void _onModelChanged(String value) {
    _modelDebounce?.cancel();
    _modelDebounce = Timer(const Duration(milliseconds: 400), () {
      _modelDebounce = null;
      final store = SettingsStore.maybeInstance;
      if (store == null) return;
      unawaited(store.setInlineCompletionModelId(value));
    });
  }

  InputDecoration _deco(
    IdeColors colors, {
    required String label,
    String? hint,
  }) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      isDense: true,
      filled: true,
      fillColor: colors.inputFill,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      labelStyle: TextStyle(color: colors.textMuted, fontSize: 12),
      hintStyle: TextStyle(
        color: colors.textMuted.withValues(alpha: 0.7),
        fontSize: 12,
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
        borderSide: BorderSide(color: colors.accent, width: 1.2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final t = AppStrings.of(context);
    // 下拉项：''=跟随主模型（DropdownButton 的 value 语义 null=无选择，
    // 故用空串哨兵，写 store 时折回 null）+ 各供应商（名称空缺回退 id）；
    // store 里存的 id 已被删除时补一个原始 id 项，value 恒在 items 内，
    // 用户可见并可改选。
    final items = <DropdownMenuItem<String>>[
      DropdownMenuItem<String>(
        value: '',
        child: Text(t.inlineCompletionFollowMain),
      ),
      for (final p in widget.providers)
        DropdownMenuItem<String>(
          value: p.id,
          child: Text(
            p.name.trim().isEmpty ? p.id : p.name,
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ];
    final knownIds = {for (final p in widget.providers) p.id};
    if (_providerId != null && !knownIds.contains(_providerId)) {
      items.add(
        DropdownMenuItem<String>(
          value: _providerId,
          child: Text(_providerId!, overflow: TextOverflow.ellipsis),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.panelHover.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.auto_awesome_rounded,
                size: 15,
                color: colors.textMuted,
              ),
              const SizedBox(width: 6),
              Text(
                t.inlineCompletionModel,
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            t.inlineCompletionModelDesc,
            style: TextStyle(
              color: colors.textMuted,
              fontSize: 11.5,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: InputDecorator(
                  decoration: _deco(
                    colors,
                    label: t.inlineCompletionProviderLabel,
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _providerId ?? '',
                      isDense: true,
                      isExpanded: true,
                      dropdownColor: colors.panelElevated,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 12.5,
                      ),
                      icon: Icon(
                        Icons.expand_more_rounded,
                        size: 16,
                        color: colors.textMuted,
                      ),
                      items: items,
                      onChanged: (v) => _onProviderChanged(
                        (v == null || v.isEmpty) ? null : v,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _model,
                  enabled: _providerId != null,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12.5,
                    fontFamily: 'Menlo',
                  ),
                  decoration: _deco(
                    colors,
                    label: t.inlineCompletionModelIdLabel,
                    hint: t.inlineCompletionModelIdHint,
                  ),
                  onChanged: _onModelChanged,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// B2：FIM 行内补全设置（本地 FIM 端点，OpenAI 兼容 /v1/completions）——
/// 开关 + 端点/模型名文本框（+ 可选 apiKey 密文框）。默认关；端点/模型
/// 未配置时编辑器完全静默（不发请求、不报错）。
class _FimAutocompleteSection extends StatefulWidget {
  const _FimAutocompleteSection();

  @override
  State<_FimAutocompleteSection> createState() =>
      _FimAutocompleteSectionState();
}

class _FimAutocompleteSectionState extends State<_FimAutocompleteSection> {
  late final TextEditingController _endpoint;
  late final TextEditingController _model;
  late final TextEditingController _apiKey;
  // F6 同口径：文本框逐键输入 400ms 尾随防抖后落盘；卸载时冲刷未落盘值。
  Timer? _debounce;
  bool _enabled = false;
  // B2：FIM 模板选择（'qwen'|'codestarp'|'none'，默认 qwen）。
  String _template = 'qwen';
  // apiKey 异步解密回填守卫：用户已手动输入不覆盖；冲刷时仅用户改动过
  // （或显式清空已存 key）才写库，未触碰不重复写。
  bool _apiKeyTouched = false;

  @override
  void initState() {
    super.initState();
    final store = SettingsStore.maybeInstance;
    _enabled = store?.fimAutocompleteEnabled ?? false;
    _template = store?.fimAutocompleteTemplate ?? 'qwen';
    _endpoint = TextEditingController(
      text: store?.fimAutocompleteEndpoint ?? '',
    );
    _model = TextEditingController(text: store?.fimAutocompleteModel ?? '');
    _apiKey = TextEditingController();
    unawaited(_loadApiKey());
  }

  Future<void> _loadApiKey() async {
    final store = SettingsStore.maybeInstance;
    final v = await store?.fimAutocompleteApiKey();
    if (!mounted || _apiKeyTouched) return;
    if (v != null && v.isNotEmpty) {
      setState(() {
        _apiKey.text = v;
      });
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _flush();
    _endpoint.dispose();
    _model.dispose();
    _apiKey.dispose();
    super.dispose();
  }

  /// 冲刷未落盘输入（dispose 与防抖到期共用；setter 内部对未变化值短路）。
  void _flush() {
    final store = SettingsStore.maybeInstance;
    if (store == null) return;
    unawaited(store.setFimAutocompleteEndpoint(_endpoint.text));
    unawaited(store.setFimAutocompleteModel(_model.text));
    if (_apiKeyTouched) {
      unawaited(store.setFimAutocompleteApiKey(_apiKey.text));
    }
  }

  void _onEdited(String _) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), _flush);
  }

  void _onToggle(bool value) {
    setState(() => _enabled = value);
    final store = SettingsStore.maybeInstance;
    if (store == null) return;
    unawaited(store.setFimAutocompleteEnabled(value));
  }

  InputDecoration _deco(
    IdeColors colors, {
    required String label,
    String? hint,
  }) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      isDense: true,
      filled: true,
      fillColor: colors.inputFill,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      labelStyle: TextStyle(color: colors.textMuted, fontSize: 12),
      hintStyle: TextStyle(
        color: colors.textMuted.withValues(alpha: 0.7),
        fontSize: 12,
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
        borderSide: BorderSide(color: colors.accent, width: 1.2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final t = AppStrings.of(context);
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.panelHover.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.auto_fix_high_rounded,
                size: 15,
                color: colors.textMuted,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  t.fimAutocompleteTitle,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Switch.adaptive(value: _enabled, onChanged: _onToggle),
            ],
          ),
          Text(
            t.fimAutocompleteDesc,
            style: TextStyle(
              color: colors.textMuted,
              fontSize: 11.5,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextField(
                  controller: _endpoint,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12.5,
                    fontFamily: 'Menlo',
                  ),
                  decoration: _deco(
                    colors,
                    label: t.fimAutocompleteEndpointLabel,
                    hint: t.fimAutocompleteEndpointHint,
                  ),
                  onChanged: _onEdited,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _model,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12.5,
                    fontFamily: 'Menlo',
                  ),
                  decoration: _deco(
                    colors,
                    label: t.fimAutocompleteModelLabel,
                    hint: t.fimAutocompleteModelHint,
                  ),
                  onChanged: _onEdited,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // B2：FIM 模板选择（保存到 ai.autocomplete.fimTemplate）。
          Row(
            children: [
              Text(
                t.fimAutocompleteTemplateLabel,
                style: TextStyle(color: colors.textMuted, fontSize: 12),
              ),
              const SizedBox(width: 12),
              DropdownButton<String>(
                value: _template,
                underline: const SizedBox.shrink(),
                isDense: true,
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 12,
                  fontFamily: 'Menlo',
                ),
                dropdownColor: colors.panelElevated,
                items: [
                  DropdownMenuItem<String>(
                    value: 'qwen',
                    child: Text(t.fimTemplateQwen),
                  ),
                  DropdownMenuItem<String>(
                    value: 'codestarp',
                    child: Text(t.fimTemplateCodestarp),
                  ),
                  DropdownMenuItem<String>(
                    value: 'none',
                    child: Text(t.fimTemplateNone),
                  ),
                ],
                onChanged: (v) {
                  if (v == null || v == _template) return;
                  setState(() => _template = v);
                  final store = SettingsStore.maybeInstance;
                  if (store == null) return;
                  unawaited(store.setFimAutocompleteTemplate(v));
                },
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _apiKey,
            obscureText: true,
            style: TextStyle(
              color: colors.textPrimary,
              fontSize: 12.5,
              fontFamily: 'Menlo',
            ),
            decoration: _deco(colors, label: t.fimAutocompleteApiKeyLabel),
            onChanged: (v) {
              _apiKeyTouched = true;
              _onEdited(v);
            },
          ),
        ],
      ),
    );
  }
}

/// T38：chat 式行内补全主开关（editorInlineCompletion）——跟随会话主
/// 模型或下方独立补全模型。与 FIM 本地端点开关相互独立（任一开启即走
/// ghost text 链路，FIM 配置齐备时优先 FIM 分流）。
class _InlineCompletionToggleSection extends StatefulWidget {
  const _InlineCompletionToggleSection();

  @override
  State<_InlineCompletionToggleSection> createState() =>
      _InlineCompletionToggleSectionState();
}

class _InlineCompletionToggleSectionState
    extends State<_InlineCompletionToggleSection> {
  bool _enabled = false;

  @override
  void initState() {
    super.initState();
    _enabled = SettingsStore.maybeInstance?.inlineCompletionEnabled ?? false;
  }

  void _onToggle(bool value) {
    setState(() => _enabled = value);
    final store = SettingsStore.maybeInstance;
    if (store == null) return;
    unawaited(store.setInlineCompletionEnabled(value));
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final t = AppStrings.of(context);
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.panelHover.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.text_snippet_rounded,
                size: 15,
                color: colors.textMuted,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  t.inlineCompletionTitle,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Switch.adaptive(value: _enabled, onChanged: _onToggle),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            t.inlineCompletionDesc,
            style: TextStyle(
              color: colors.textMuted,
              fontSize: 11.5,
              height: 1.45,
            ),
          ),
        ],
      ),
    );
  }
}

/// 规范化供应商地址作为分组键：去首尾空白、小写、去尾斜杠。
String _normalizeProviderUrl(String url) {
  var s = url.trim().toLowerCase();
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/// 按 baseUrl 分组，保持首次出现顺序；每组是同地址的多个供应商（不同密钥）。
List<List<AiProviderConfig>> _groupedProviders(List<AiProviderConfig> list) {
  final order = <String>[];
  final map = <String, List<AiProviderConfig>>{};
  for (final p in list) {
    final key = _normalizeProviderUrl(p.baseUrl);
    if (!map.containsKey(key)) {
      order.add(key);
      map[key] = <AiProviderConfig>[];
    }
    map[key]!.add(p);
  }
  return [for (final k in order) map[k]!];
}

/// 供应商分组：每组顶部都显示地址作为分割标题；同地址多供应商时
/// 额外按名称 chip 切换，主体渲染选中的供应商编辑器。
class _ProviderGroup extends StatefulWidget {
  const _ProviderGroup({
    required this.providers,
    required this.onChanged,
    required this.onDelete,
  });

  final List<AiProviderConfig> providers;
  final ValueChanged<AiProviderConfig> onChanged;
  final void Function(AiProviderConfig) onDelete;

  @override
  State<_ProviderGroup> createState() => _ProviderGroupState();
}

class _ProviderGroupState extends State<_ProviderGroup> {
  String? _selectedId;

  @override
  void initState() {
    super.initState();
    _selectedId = widget.providers.first.id;
  }

  /// 组内 chip 标签：重名时追加序号区分（默认名"OpenAI 兼容"多密钥场景）；
  /// 空名回退 id。
  String _groupChipLabel(List<AiProviderConfig> list, int index) {
    final p = list[index];
    final base = p.name.trim();
    final display = base.isEmpty ? p.id : base;
    final dup = list.where((e) => e.name.trim() == base).length > 1;
    return dup ? '$display ${index + 1}' : display;
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final providers = widget.providers;
    final selected = providers.firstWhere(
      (e) => e.id == _selectedId,
      orElse: () => providers.first,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
          child: Row(
            children: [
              Icon(Icons.dns_rounded, size: 13, color: colors.textMuted),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _normalizeProviderUrl(selected.baseUrl),
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (providers.length > 1)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text(
                    '${providers.length} 个密钥',
                    style: TextStyle(color: colors.textMuted, fontSize: 11),
                  ),
                ),
            ],
          ),
        ),
        if (providers.length > 1)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (var i = 0; i < providers.length; i++)
                  _SegChip(
                    label: _groupChipLabel(providers, i),
                    selected: providers[i].id == selected.id,
                    onTap: () => setState(() => _selectedId = providers[i].id),
                  ),
              ],
            ),
          ),
        _ProviderEditor(
          key: ValueKey(selected.id),
          provider: selected,
          onChanged: (p) {
            setState(() {});
            widget.onChanged(p);
          },
          onDelete: () => widget.onDelete(selected),
        ),
      ],
    );
  }
}
