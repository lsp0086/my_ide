part of 'ide_shell.dart';

/// 设置面板：全自动提示/滑块/工具选择

class AgentFullAutoHint extends StatelessWidget {
  const AgentFullAutoHint({super.key, required this.colors});

  final IdeColors colors;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: colors.accentSoft,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          '全自动档已开启：所有 AI 改动均自动落盘，'
          '可随时在版本页单步回退（版本记录恒开）。',
          style: TextStyle(color: colors.textSecondary, fontSize: 11.5),
        ),
      ),
    );
  }
}

/// Agent 数值滑杆：替代裸 TextField 输入框，拖动松手后保存，下轮生效。
/// A5-1：改 StatefulWidget——拖动过程 onChanged 只更新本地显示值，松手
/// onChangeEnd 才回调外部落盘。此前每帧直写 SettingsStore.setInt，串行
/// 写队列逐帧落盘 + notifyListeners，SettingsScope 依赖方（含聊天
/// ListView）整棵每帧重建。选 onChangeEnd 而非 400ms 防抖（对照
/// provider_settings_card 口径）：Slider 的手势边界明确（onChangeEnd 即
/// 用户停止拖动），无需定时器猜"输入停了"；防抖是给 TextFormField 这类
/// 无法感知输入结束的控件用的。外部 onChanged 签名不变，语义收敛为
/// "终值提交"，11 处调用点零改动。
class _AgentSlider extends StatefulWidget {
  const _AgentSlider({
    required this.colors,
    required this.title,
    required this.desc,
    required this.value,
    required this.min,
    required this.max,
    this.suffix = '',
    this.suffixForValue,
    required this.onChanged,
  });

  final IdeColors colors;
  final String title;
  final String desc;
  final double value;
  final double min;
  final double max;
  final String suffix;

  /// 按当前值生成**完整标签**（含数值）；缺省回退「数值 + [suffix]」。
  /// 用于 0 档显示「无限」等数值/单位随值整体变化的场景。
  final String Function(double value)? suffixForValue;

  /// A5-1：拖动结束（onChangeEnd）时回调一次，入参为松手时的终值。
  final ValueChanged<double> onChanged;

  @override
  State<_AgentSlider> createState() => _AgentSliderState();
}

class _AgentSliderState extends State<_AgentSlider> {
  /// 拖动中的本地显示值（不落盘、不通知全局）。
  late double _display = widget.value.clamp(widget.min, widget.max);

  /// 标签是否处于精确输入态。
  bool _editing = false;
  late final TextEditingController _editCtrl = TextEditingController(
    text: _display.round().toString(),
  );

  @override
  void dispose() {
    _editCtrl.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _AgentSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 外部值变化（终值 setState 回灌/外部重置）时同步显示值；拖动中外部
    // 不会写 value（外部只在 onChangeEnd 后更新），不冲突。
    if (widget.value != oldWidget.value) {
      _display = widget.value.clamp(widget.min, widget.max);
      if (!_editing) _editCtrl.text = _display.round().toString();
    }
  }

  /// 当前标签文本（0 档可能为「无限」等完整标签）。
  String get _label =>
      widget.suffixForValue?.call(_display) ??
      '${_display.round()}${widget.suffix}';

  void _startEdit() {
    _editCtrl.text = _display.round().toString();
    setState(() => _editing = true);
  }

  /// 提交精确输入：解析数值并钳到 [min, max]，非法输入回退原值。
  void _commitEdit() {
    final parsed = double.tryParse(_editCtrl.text.trim());
    if (parsed == null) {
      setState(() => _editing = false);
      return;
    }
    final clamped = parsed.clamp(widget.min, widget.max);
    setState(() {
      _editing = false;
      _display = clamped;
    });
    widget.onChanged(clamped);
  }

  @override
  Widget build(BuildContext context) {
    final colors = widget.colors;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.title,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      widget.desc,
                      style: TextStyle(color: colors.textMuted, fontSize: 11),
                    ),
                  ],
                ),
              ),
              if (_editing)
                Container(
                  width: 64,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: colors.panelElevated,
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: colors.accent.withValues(alpha: 0.5),
                    ),
                  ),
                  child: TextField(
                    controller: _editCtrl,
                    autofocus: true,
                    textAlign: TextAlign.center,
                    keyboardType: TextInputType.number,
                    textInputAction: TextInputAction.done,
                    style: TextStyle(
                      color: colors.accent,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      fontFamily: 'Menlo',
                    ),
                    decoration: const InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.zero,
                    ),
                    onSubmitted: (_) => _commitEdit(),
                    onTapOutside: (_) => _commitEdit(),
                  ),
                )
              else
                InkWell(
                  onTap: _startEdit,
                  borderRadius: BorderRadius.circular(7),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: colors.accentSoft,
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: colors.accent.withValues(alpha: 0.3),
                      ),
                    ),
                    child: Text(
                      _label,
                      style: TextStyle(
                        color: colors.accent,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        fontFamily: 'Menlo',
                      ),
                    ),
                  ),
                ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
            ),
            child: Slider(
              value: _display.clamp(widget.min, widget.max),
              min: widget.min,
              max: widget.max,
              divisions: (widget.max - widget.min).round(),
              // A5-1：拖动中仅更新本地显示值（只重建本滑杆），不落盘。
              onChanged: (v) => setState(() => _display = v),
              // A5-1：松手才提交终值（走外部既有 onChanged 语义）。
              onChangeEnd: widget.onChanged,
            ),
          ),
        ],
      ),
    );
  }
}

/// 自动审批规则编辑器：逐工具/逐路径的 allow/ask/deny（prefs agentAutoApprovalRules）。
/// 对齐 Claude Code / Continue / Zed / Roo 的常见做法：
/// 写 `src/**` 自动过、`*.key` 永远拒绝、`npm test` 免审批等，无需把全局切 auto。
/// 工具下拉选：替代裸输入框，避免拼错工具名。
class _AgentRuleToolPicker extends StatelessWidget {
  const _AgentRuleToolPicker({
    required this.colors,
    required this.value,
    required this.onChanged,
  });

  final IdeColors colors;
  final String value;
  final ValueChanged<String> onChanged;

  static const _options = <String>[
    '*',
    'write_file',
    'edit_file',
    'apply_patch',
    'delete_file',
    'move_file',
    'run_command',
    'fetch_url',
    'mcp__server__tool',
  ];

  @override
  Widget build(BuildContext context) {
    final shown = _options.contains(value) ? value : '*';
    return Material(
      color: colors.inputFill,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () async {
          final picked = await showDialog<String>(
            context: context,
            // U4.6：颜色在 builder 内取（弹层挂起期间切主题跟随刷新）。
            builder: (ctx) {
              final dlgColors = IdeColors.of(ctx);
              return SimpleDialog(
                title: Text(
                  '选择工具',
                  style: TextStyle(fontSize: 14, color: dlgColors.textPrimary),
                ),
                children: [
                  for (final o in _options)
                    SimpleDialogOption(
                      onPressed: () => Navigator.of(ctx).pop(o),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              o,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontFamily: 'Menlo',
                                color: dlgColors.textSecondary,
                              ),
                            ),
                          ),
                          if (o == shown)
                            Icon(
                              Icons.check_rounded,
                              size: 15,
                              color: dlgColors.accent,
                            ),
                        ],
                      ),
                    ),
                ],
              );
            },
          );
          if (picked != null) onChanged(picked);
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: colors.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                shown,
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 12,
                  fontFamily: 'Menlo',
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.expand_more_rounded,
                size: 15,
                color: colors.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 动作三段切换 chip（规则行内用，与 provider_settings_card 的 _SegChip 同样式）。
class _AgentSegChip extends StatelessWidget {
  const _AgentSegChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.enabled = true,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final dimmed = !enabled;
    final effectiveSelected = selected && enabled;
    return Material(
      color: effectiveSelected ? colors.accentSoft : colors.panelHover,
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: effectiveSelected
                  ? colors.accent.withValues(alpha: 0.35)
                  : colors.border,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: dimmed
                  ? colors.textMuted
                  : (effectiveSelected ? colors.accent : colors.textSecondary),
              fontSize: 12,
              fontWeight: effectiveSelected
                  ? FontWeight.w600
                  : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}
