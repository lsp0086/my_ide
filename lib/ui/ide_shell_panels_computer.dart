part of 'ide_shell.dart';

/// computer-use 面板域：工具说明表/档位文案/面板与远程供应商解析
const Map<String, String> _computerToolDesc = {
  'computer_screenshot': '截图屏幕（只读观测）',
  'computer_click': '鼠标点击（单击/双击/三击）',
  'computer_move': '移动光标',
  'computer_drag': '按住拖拽',
  'computer_scroll': '滚轮滚动',
  'computer_press': '按键（Enter/Escape/F5…）',
  'computer_type': '键入文本（macOS 经剪贴板中转）',
  'computer_open': '打开路径或 http(s) URL',
  'computer_key': '组合键（ctrl+shift+a、长按）',
  'computer_wait': '等待页面渲染落定再观测',
  'computer_batch': '批量动作（结尾一张截图）',
};

/// F1：授权档位的状态说明（当前档位与后果一眼可读）。
String _computerTierLabel(String tier) => switch (tier) {
  'auto' => '自动审核：computer_* 工具调用不再逐次确认',
  'deny' => '已禁用：Agent 无法调用任何电脑操控工具',
  _ => '逐次确认：每次操控本机前弹出审批',
};

class _ComputerPanel extends StatelessWidget {
  const _ComputerPanel({this.onClose});

  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return AnimatedBuilder(
      animation: SettingsScope.of(context),
      builder: (context, _) {
        final settings = SettingsScope.of(context);
        final tier = settings.getString('approveComputer') ?? 'ask';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _PanelHeader(
              title: '电脑操控',
              trailing: onClose == null
                  ? null
                  : IconButton(
                      tooltip: '关闭',
                      visualDensity: VisualDensity.compact,
                      onPressed: onClose,
                      icon: Icon(
                        Icons.close_rounded,
                        size: 16,
                        semanticLabel: '关闭',
                        color: colors.textMuted,
                      ),
                    ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // F1：当前授权状态区——档位与后果一眼可读，
                    // 不再只有孤零零的三枚 chip。
                    Text(
                      '当前授权',
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.4,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          tier == 'deny'
                              ? Icons.block_rounded
                              : tier == 'auto'
                              ? Icons.bolt_rounded
                              : Icons.verified_user_rounded,
                          size: 15,
                          color: tier == 'deny' ? colors.danger : colors.accent,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _computerTierLabel(tier),
                            style: TextStyle(
                              color: colors.textPrimary,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '允许 Agent 操作本机（截图/键鼠/打开），默认逐次确认；'
                      '系统级动作误点风险自负。',
                      style: TextStyle(
                        color: colors.textMuted,
                        fontSize: 11.5,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      children: [
                        for (final (id, label) in const [
                          ('auto', '自动审核'),
                          ('ask', '提问'),
                          ('deny', '拒绝'),
                        ])
                          _ComputerTierChip(
                            label: label,
                            selected: tier == id,
                            onTap: () => SettingsStore.instance.setString(
                              'approveComputer',
                              id,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    // 第8轮-C2：电脑控制执行参数分组（自动截图/稳定等待/
                    // 截图边长/禁用应用），保存后下一步操作即生效。
                    const _ComputerControlSection(),
                    const SizedBox(height: 16),
                    const _ComputerSpecialCapabilitySection(),
                    const SizedBox(height: 16),
                    // F1：工具清单区——computer_* 工具与用途列表，
                    // 替代此前一行塞不下的工具名长串。
                    // FD2：改双列表格化布局——宽屏右半不再大量留白。
                    Text(
                      '工具清单（${AgentComputerTools.toolNames.length}）',
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.4,
                      ),
                    ),
                    const SizedBox(height: 6),
                    for (
                      var i = 0;
                      i < AgentComputerTools.toolNames.length;
                      i += 2
                    )
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: _computerToolCell(
                                AgentComputerTools.toolNames[i],
                                colors,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: i + 1 < AgentComputerTools.toolNames.length
                                  ? _computerToolCell(
                                      AgentComputerTools.toolNames[i + 1],
                                      colors,
                                    )
                                  : const SizedBox(),
                            ),
                          ],
                        ),
                      ),
                    const SizedBox(height: 16),
                    Text(
                      '系统要求',
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.4,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'macOS 需在系统设置授予辅助功能权限；键入经剪贴板中转，'
                      '粘贴前备份原文本、粘贴后尽力恢复（仅文本）。'
                      '截图缩放后回传给视觉模型；输入类动作会检查前台应用禁用名单。',
                      style: TextStyle(
                        color: colors.textMuted,
                        fontSize: 11.5,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 14),
                    // FD2：页尾主操作入口——档位调整引导直达 Agent 设置。
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        // U4.12：显式接 IdeColors——前景 accent、边框 border；
                        // 10px 圆角与内边距走 U1 全局 OutlinedButton 主题。
                        style: OutlinedButton.styleFrom(
                          foregroundColor: colors.accent,
                          side: BorderSide(color: colors.border),
                        ),
                        onPressed: () => SettingsStore.instance.setString(
                          'approveComputer',
                          tier == 'auto' ? 'ask' : 'auto',
                        ),
                        icon: Icon(
                          tier == 'auto'
                              ? Icons.shield_rounded
                              : Icons.bolt_rounded,
                          size: 15,
                        ),
                        label: Text(
                          tier == 'auto' ? '切换为逐次确认（更稳妥）' : '切换为自动审核（更顺手）',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// FD2：单个工具条目（名称+描述），双列布局用。
  Widget _computerToolCell(String name, IdeColors colors) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // E17：名列 Flexible——固定 150 在窄面板把描述挤到换行/溢出。
        Flexible(
          child: Text(
            name,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: colors.textSecondary,
              fontSize: 10.5,
              fontFamily: 'Menlo',
            ),
          ),
        ),
        Expanded(
          child: Text(
            _computerToolDesc[name] ?? '',
            // U4.12：10.5→11.5 并加行高 1.35，描述可读性对齐面板副文案档位。
            style: TextStyle(
              color: colors.textMuted,
              fontSize: 11.5,
              height: 1.35,
            ),
          ),
        ),
      ],
    );
  }
}

/// 第8轮-C2：电脑控制执行参数分组——动作后自动截图开关、稳定等待毫秒、
/// 截图最长边、禁用应用列表。数值回车保存（越界自动钳制），禁用列表
/// 逗号/换行分隔、清空保存即恢复默认（本 IDE 自身+常见密码管理器）。
class _ComputerControlSection extends StatefulWidget {
  const _ComputerControlSection();

  @override
  State<_ComputerControlSection> createState() =>
      _ComputerControlSectionState();
}

class _ComputerControlSectionState extends State<_ComputerControlSection> {
  late final TextEditingController _settleCtrl;
  late final TextEditingController _edgeCtrl;
  late final TextEditingController _blockedCtrl;

  @override
  void initState() {
    super.initState();
    final settings = SettingsStore.instance;
    _settleCtrl = TextEditingController(
      text:
          '${settings.getInt('computerShotSettleMs') ?? AgentComputerTools.defaultShotSettleMs}',
    );
    _edgeCtrl = TextEditingController(
      text:
          '${settings.getInt('computerShotMaxEdge') ?? AgentComputerTools.defaultShotMaxEdge}',
    );
    _blockedCtrl = TextEditingController(
      text: settings.getString('computerBlockedApps') ?? '',
    );
  }

  @override
  void dispose() {
    _settleCtrl.dispose();
    _edgeCtrl.dispose();
    _blockedCtrl.dispose();
    super.dispose();
  }

  void _saveInt(String key, TextEditingController ctrl, int min, int max) {
    final v = int.tryParse(ctrl.text.trim());
    if (v == null) return;
    SettingsStore.instance.setInt(key, v.clamp(min, max));
    setState(() => ctrl.text = '${v.clamp(min, max)}');
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final autoShot =
        SettingsScope.of(context).getBool('computerAutoScreenshot') ?? true;
    final labelStyle = TextStyle(color: colors.textMuted, fontSize: 11.5);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '电脑控制',
          style: TextStyle(
            color: colors.textSecondary,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.4,
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(child: Text('动作后自动回传截图（等画面稳定）', style: labelStyle)),
            SizedBox(
              height: 24,
              child: Switch(
                value: autoShot,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onChanged: (v) =>
                    SettingsStore.instance.setBool('computerAutoScreenshot', v),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(child: Text('稳定等待（100~2500ms）', style: labelStyle)),
            SizedBox(
              width: 72,
              height: 30,
              child: TextField(
                controller: _settleCtrl,
                keyboardType: TextInputType.number,
                style: TextStyle(color: colors.textPrimary, fontSize: 12),
                decoration: const InputDecoration(
                  isDense: true,
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                ),
                onSubmitted: (_) =>
                    _saveInt('computerShotSettleMs', _settleCtrl, 100, 2500),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(child: Text('截图最长边（640~2560px）', style: labelStyle)),
            SizedBox(
              width: 72,
              height: 30,
              child: TextField(
                controller: _edgeCtrl,
                keyboardType: TextInputType.number,
                style: TextStyle(color: colors.textPrimary, fontSize: 12),
                decoration: const InputDecoration(
                  isDense: true,
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                ),
                onSubmitted: (_) =>
                    _saveInt('computerShotMaxEdge', _edgeCtrl, 640, 2560),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text('禁止操控的前台应用（逗号/换行分隔，回车保存）', style: labelStyle),
        const SizedBox(height: 4),
        TextField(
          controller: _blockedCtrl,
          maxLines: 3,
          minLines: 2,
          style: TextStyle(color: colors.textPrimary, fontSize: 12),
          decoration: InputDecoration(
            isDense: true,
            hintText:
                '默认：本 IDE 自身 + 1Password/Bitwarden/KeePassXC 等密码管理器；清空恢复默认',
            hintStyle: TextStyle(color: colors.textMuted, fontSize: 11),
            contentPadding: const EdgeInsets.all(8),
          ),
          onSubmitted: (v) =>
              SettingsStore.instance.setString('computerBlockedApps', v.trim()),
        ),
        const SizedBox(height: 4),
        Text(
          '命中名单时输入类动作（点击/键入/按键/滚动）将被拒绝；数值项回车保存，越界自动钳制。',
          style: TextStyle(
            color: colors.textMuted,
            fontSize: 10.5,
            height: 1.4,
          ),
        ),
      ],
    );
  }
}

// 特殊电脑能力（ui_elements / target）：默认关闭的独立授权开关 + 书面授权门。
// 2026-12-14 反转原永久不做：开启须输入授权短语并确认，授权记录持久化；
// 策略门默认拒绝，也作为 MCP/后续暴露同名能力时的统一授权判定。
const String kComputerCapAxElements = 'ui_elements';
const String kComputerCapTargetClick = 'target';

const String _kSettingsAxElements = 'computerAxElements';
const String _kSettingsTargetClick = 'computerTargetClick';
const String _kGrantsKey = 'computerCapabilityGrants';
const String kComputerGrantConsentVersion = '1';
const String kComputerGrantTypedPhrase = '我书面授权';

Map<String, dynamic> decodeComputerGrants(String? raw) {
  if (raw == null || raw.trim().isEmpty) return <String, dynamic>{};
  try {
    final j = jsonDecode(raw);
    if (j is Map) return Map<String, dynamic>.from(j);
  } catch (_) {}
  return <String, dynamic>{};
}

/// 仅当「独立开关打开」且存在完整书面授权记录（时间+同意文本）才放行；默认拒绝。
bool isComputerCapabilityAuthorized({
  required bool enabled,
  required String? grantsRaw,
  required String capability,
}) {
  if (!enabled) return false;
  final g = decodeComputerGrants(grantsRaw)[capability];
  if (g is! Map) return false;
  final at = g['grantedAt'];
  final consent = g['consent'];
  return at is String &&
      at.isNotEmpty &&
      consent is String &&
      consent.isNotEmpty;
}

/// 追加/更新一条授权记录，返回新的 grants JSON（调用方 setString 落盘）。
String computerGrantsWithGrant({
  required String? raw,
  required String capability,
  required String consent,
  required DateTime at,
}) {
  final map = decodeComputerGrants(raw);
  map[capability] = <String, dynamic>{
    'grantedAt': at.toIso8601String(),
    'consent': consent,
    'version': kComputerGrantConsentVersion,
  };
  return jsonEncode(map);
}

String? computerGrantedAt({
  required String? grantsRaw,
  required String capability,
}) {
  final g = decodeComputerGrants(grantsRaw)[capability];
  if (g is Map && g['grantedAt'] is String) return g['grantedAt'] as String;
  return null;
}

class _ComputerSpecialCapabilitySection extends StatefulWidget {
  const _ComputerSpecialCapabilitySection();

  @override
  State<_ComputerSpecialCapabilitySection> createState() =>
      _ComputerSpecialCapabilitySectionState();
}

class _ComputerSpecialCapabilitySectionState
    extends State<_ComputerSpecialCapabilitySection> {
  bool _ax = false;
  bool _target = false;
  String? _grantsRaw;

  @override
  void initState() {
    super.initState();
    final s = SettingsStore.instance;
    _ax = s.getBool(_kSettingsAxElements) ?? false;
    _target = s.getBool(_kSettingsTargetClick) ?? false;
    _grantsRaw = s.getString(_kGrantsKey);
  }

  Future<void> _toggle({
    required String capability,
    required String settingKey,
    required bool value,
    required String title,
    required String risk,
    required void Function(bool v) applyState,
  }) async {
    final s = SettingsStore.instance;
    if (!value) {
      s.setBool(settingKey, false);
      if (!mounted) return;
      setState(() => applyState(false));
      return;
    }
    final consent = await _ComputerAuthDialog.show(
      context,
      capability: capability,
      title: title,
      risk: risk,
    );
    if (consent == null) {
      if (mounted) setState(() {}); // 取消：受控 Switch 回弹为关
      return;
    }
    final newGrants = computerGrantsWithGrant(
      raw: _grantsRaw,
      capability: capability,
      consent: consent,
      at: DateTime.now(),
    );
    s.setString(_kGrantsKey, newGrants);
    s.setBool(settingKey, true);
    if (!mounted) return;
    setState(() {
      _grantsRaw = newGrants;
      applyState(true);
    });
  }

  Widget _row({
    required IdeColors colors,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    final label = TextStyle(
      color: colors.textMuted,
      fontSize: 11.5,
      height: 1.35,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(subtitle, style: label),
              ],
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            height: 24,
            child: Switch(
              value: value,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final axOn = isComputerCapabilityAuthorized(
      enabled: _ax,
      grantsRaw: _grantsRaw,
      capability: kComputerCapAxElements,
    );
    final tgOn = isComputerCapabilityAuthorized(
      enabled: _target,
      grantsRaw: _grantsRaw,
      capability: kComputerCapTargetClick,
    );
    final axAt = computerGrantedAt(
      grantsRaw: _grantsRaw,
      capability: kComputerCapAxElements,
    );
    final tgAt = computerGrantedAt(
      grantsRaw: _grantsRaw,
      capability: kComputerCapTargetClick,
    );
    String two(int n) => n.toString().padLeft(2, '0');
    String when(String? iso) {
      if (iso == null) return '';
      final d = DateTime.tryParse(iso);
      if (d == null) return '';
      return ' · 授权 ${d.year}-${two(d.month)}-${two(d.day)} '
          '${two(d.hour)}:${two(d.minute)}';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '高级辅助能力（默认关闭，开启须书面授权）',
          style: TextStyle(
            color: colors.textSecondary,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.4,
          ),
        ),
        const SizedBox(height: 4),
        _row(
          colors: colors,
          title: 'UIA/AX 元素树（ui_elements）',
          subtitle:
              '读取界面无障碍树以定位控件，需 macOS 辅助功能权限。'
              '${axOn ? "已书面授权${when(axAt)}" : "未授权 / 关闭"}',
          value: _ax,
          onChanged: (v) => _toggle(
            capability: kComputerCapAxElements,
            settingKey: _kSettingsAxElements,
            value: v,
            title: 'UIA/AX 元素树',
            risk:
                '开启后 Agent 可读取本机应用的无障碍元素树（控件名称/层级/状态）。'
                '该能力可暴露界面内全部文本与控件信息，需辅助功能权限；请仅在信任当前任务时书面授权。',
            applyState: (x) => _ax = x,
          ),
        ),
        _row(
          colors: colors,
          title: '按名称点控件（target）',
          subtitle:
              '不经坐标、按元素名称/ID 点击控件。'
              '${tgOn ? "已书面授权${when(tgAt)}" : "未授权 / 关闭"}',
          value: _target,
          onChanged: (v) => _toggle(
            capability: kComputerCapTargetClick,
            settingKey: _kSettingsTargetClick,
            value: v,
            title: '按名称点控件',
            risk:
                '开启后 Agent 可按控件名称/元素 ID 直接触发点击，可能作用于非预期目标。'
                '请确认前台无敏感/支付/密码窗口，并书面授权后再启用。',
            applyState: (x) => _target = x,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '两项独立开关；开启须输入授权短语并确认，授权记录写入本机设置。关闭开关即停用；'
          '视觉坐标 + 截图回传仍是默认运行方式，AX 原生遍历/按名执行引擎未内置时授权仅作策略门。',
          style: TextStyle(
            color: colors.textMuted,
            fontSize: 10.5,
            height: 1.4,
          ),
        ),
      ],
    );
  }
}

class _ComputerAuthDialog extends StatefulWidget {
  const _ComputerAuthDialog({
    required this.capability,
    required this.title,
    required this.risk,
  });
  final String capability;
  final String title;
  final String risk;

  static Future<String?> show(
    BuildContext context, {
    required String capability,
    required String title,
    required String risk,
  }) {
    return showDialog<String>(
      context: context,
      builder: (_) =>
          _ComputerAuthDialog(capability: capability, title: title, risk: risk),
    );
  }

  @override
  State<_ComputerAuthDialog> createState() => _ComputerAuthDialogState();
}

class _ComputerAuthDialogState extends State<_ComputerAuthDialog> {
  final TextEditingController _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final phraseOk = _ctrl.text.trim() == kComputerGrantTypedPhrase;
    return AlertDialog(
      backgroundColor: colors.panelElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: colors.borderStrong),
      ),
      title: Row(
        children: [
          Icon(Icons.verified_user_rounded, size: 18, color: colors.statusWarn),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '书面授权：${widget.title}',
              style: TextStyle(
                color: colors.textPrimary,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.risk,
            style: TextStyle(
              color: colors.textSecondary,
              fontSize: 12,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '如确认开启，请输入「$kComputerGrantTypedPhrase」后点击授权：',
            style: TextStyle(
              color: colors.textPrimary,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _ctrl,
            autofocus: true,
            onChanged: (_) => setState(() {}),
            style: TextStyle(color: colors.textPrimary, fontSize: 12),
            decoration: const InputDecoration(
              isDense: true,
              contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: phraseOk
              ? () {
                  final consent =
                      'capability=${widget.capability}; phrase=$kComputerGrantTypedPhrase; '
                      'at=${DateTime.now().toIso8601String()}; terms=${widget.risk}';
                  Navigator.of(context).pop(consent);
                }
              : null,
          child: const Text('我已阅读并书面授权开启'),
        ),
      ],
    );
  }
}

/// 电脑操控档位芯片：与 MCP _McpSegChip 同规格——选中 accentSoft 底
/// + accent 边，未选中 panelHover 底 + border 边。
class _ComputerTierChip extends StatelessWidget {
  const _ComputerTierChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Material(
      color: selected ? colors.accentSoft : colors.panelHover,
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: selected
                  ? colors.accent.withValues(alpha: 0.35)
                  : colors.border,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? colors.accent : colors.textSecondary,
              fontSize: 12,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

/// 远控/主聊天共用的模型解析（原主聊天 State 私有方法提为顶层复用）：
/// 仅在「明确选中该供应商下已启用模型」时返回，不默认落到第一个。
AiProviderConfig? _resolveRemoteProvider(SettingsStore settings) {
  final providers = settings.providersRaw
      .map((e) => AiProviderConfig.fromJson(e))
      .toList();
  final activeId = settings.activeProviderId;
  final activeModelId = settings.activeModelId;
  if (providers.isEmpty || activeId == null) return null;
  for (final p in providers) {
    if (p.id != activeId) continue;
    if (activeModelId != null &&
        p.models.any((m) => m.id == activeModelId && m.enabled)) {
      return p;
    }
    return null;
  }
  return null;
}

AiModelOption? _resolveRemoteModel(
  SettingsStore settings,
  AiProviderConfig provider,
) {
  final activeId = settings.activeModelId;
  if (activeId == null) return null;
  for (final m in provider.models) {
    if (m.id == activeId && m.enabled) return m;
  }
  return null;
}

/// 远程设备面板（CodingTo 面板对标，来源
/// https://github.com/ShimmerTo/CodingTo ）：IM 只做指令/审批/回传面。
