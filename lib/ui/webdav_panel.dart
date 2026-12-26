import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../settings/settings_store.dart';
import '../settings/webdav_backup.dart';
import '../theme/app_colors.dart';

class WebDavPanel extends StatefulWidget {
  const WebDavPanel({super.key, this.onClose});

  final VoidCallback? onClose;

  @override
  State<WebDavPanel> createState() => _WebDavPanelState();
}

class _WebDavPanelState extends State<WebDavPanel> {
  late final TextEditingController _url;
  late final TextEditingController _username;
  late final TextEditingController _password;
  late final TextEditingController _remotePath;
  bool _passwordVisible = false;
  bool _busy = false;
  // 轮次1：已存密文损坏标记——v5 密文同步解密失败 getString 返回 null，
  // 面板此前与"未设置"无法区分且无任何提示。
  bool _pwDamaged = false;

  static const _defaultRemotePath = '/my_ide/settings-backup.json';

  @override
  void initState() {
    super.initState();
    final store = SettingsStore.instance;
    _url = TextEditingController(text: store.getString('webdav.url') ?? '');
    _username = TextEditingController(
      text: store.getString('webdav.username') ?? '',
    );
    // 轮次1：区分"未设置"与"密文损坏"——损坏时留空并提示重填，
    // 保存输入后走正常覆盖路径。
    final storedPw = store.getString('webdav.password');
    _pwDamaged = storedPw == null && store.hasEncryptedRaw('webdav.password');
    _password = TextEditingController(text: storedPw ?? '');
    // E3：「清除已存密码」禁用条件含 _password.text.isEmpty，但仅在 build
    // 求值——控制器无监听时键入不触发本 State 重建，字段初始为空时输入
    // 密码后按钮仍禁用。挂监听触发重建（dispose 同步移除）。
    _password.addListener(_onPasswordChanged);
    final path = store.getString('webdav.remotePath')?.trim();
    _remotePath = TextEditingController(
      text: (path == null || path.isEmpty) ? _defaultRemotePath : path,
    );
  }

  @override
  void dispose() {
    _url.dispose();
    _username.dispose();
    _password.removeListener(_onPasswordChanged);
    _password.dispose();
    _remotePath.dispose();
    super.dispose();
  }

  /// E3：密码框键入时触发重建，使「清除已存密码」按钮的禁用条件
  /// （含 _password.text.isEmpty）随输入实时生效。
  void _onPasswordChanged() {
    if (mounted) setState(() {});
  }

  InputDecoration _fieldDeco(
    IdeColors colors, {
    required String label,
    String? hint,
    Widget? suffix,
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
      suffixIcon: suffix,
    );
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _pastePassword() async {
    // 快捷键/右键粘贴无响应时的显式兜底：从系统剪贴板读文本写入密码框。
    // A18：await 后 setState 前置 mounted 守卫——剪贴板读取期间面板被
    // 切走即抛 setState after dispose（全库其余 async 回调均有守卫）。
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text ?? '';
      if (!mounted) return;
      if (text.isEmpty) {
        _snack('剪贴板为空，无法粘贴');
        return;
      }
      setState(() {
        _password.text = text;
        _password.selection = TextSelection.collapsed(
          offset: _password.text.length,
        );
      });
    } catch (e) {
      if (!mounted) return;
      _snack('粘贴失败：$e');
    }
  }

  WebDavConfig _configFromFields() {
    final path = _remotePath.text.trim();
    return WebDavConfig(
      url: _url.text.trim(),
      username: _username.text.trim(),
      password: _password.text,
      remotePath: path.isEmpty ? _defaultRemotePath : path,
    );
  }

  Future<void> _saveConfig() async {
    // D2（本轮）：保存直接绑按钮（不经 _runBusy），存储层抛错（磁盘满/
    // 存储异常）此前成未处理异步异常且无任何用户反馈。包 try/catch +
    // _snack 显式失败提示（成功路径行为不变）。
    try {
      final store = SettingsStore.instance;
      final path = _remotePath.text.trim();
      await store.setString('webdav.url', _url.text.trim());
      await store.setString('webdav.username', _username.text.trim());
      await store.setString('webdav.password', _password.text);
      await store.setString(
        'webdav.remotePath',
        path.isEmpty ? _defaultRemotePath : path,
      );
      _snack('WebDAV 配置已保存');
    } catch (e) {
      _snack('保存失败：$e');
    }
  }

  Future<void> _runBusy(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _backupUpload() async {
    await _runBusy(() async {
      final cfg = _configFromFields();
      if (cfg.url.isEmpty) {
        _snack('请先填写 WebDAV URL');
        return;
      }
      try {
        await _saveConfig();
        await WebDavBackup.upload(SettingsStore.instance, cfg);
        _snack('备份上传成功');
      } catch (e) {
        _snack('备份上传失败：$e');
      }
    });
  }

  /// E2：恢复成功后从 store 回读刷新 4 个输入框——restore 直写 prefs，
  /// 面板此前不回读，输入框继续显示恢复前的旧值（用户以为没生效）。
  /// 恢复被拒/失败时不得污染本地配置。
  void _reloadFromStore() {
    if (!mounted) return;
    final store = SettingsStore.instance;
    setState(() {
      _url.text = store.getString('webdav.url') ?? '';
      _username.text = store.getString('webdav.username') ?? '';
      final pw = store.getString('webdav.password');
      _pwDamaged = pw == null && store.hasEncryptedRaw('webdav.password');
      _password.text = pw ?? '';
      final path = store.getString('webdav.remotePath')?.trim();
      _remotePath.text = (path == null || path.isEmpty)
          ? _defaultRemotePath
          : path;
    });
  }

  Future<void> _restoreFromRemote() async {
    await _runBusy(() async {
      final cfg = _configFromFields();
      if (cfg.url.isEmpty) {
        _snack('请先填写 WebDAV URL');
        return;
      }
      try {
        // E2：恢复前不落盘——先用面板字段直连远端，restore 被拒（版本不
        // 符/毒备份门禁）时本地设置必须保持原样；此前的 _saveConfig() 会把
        // 面板里改了一半的 URL/账号先写进 prefs，拒绝后留下半套配置污染。
        final payload = await WebDavBackup.download(cfg);
        // R6：restore 拒绝（version 不符等）返回 false，不得再报成功。
        final restored = await WebDavBackup.restore(
          SettingsStore.instance,
          payload,
        );
        if (!restored) {
          _snack('远端备份版本不兼容，已拒绝恢复（本地设置未动）');
          return;
        }
        // R4-W1：放宽档位次确认——restore只收紧直写，放宽暂存。
        // 非空即毒备份试图ask/deny→auto，弹窗点头后才落盘。
        final relaxed = WebDavBackup.approvalStoreForSettings;
        if (relaxed.isNotEmpty && mounted) {
          final names = relaxed.entries
              .map((e) => '${e.key}→${e.value}')
              .join('\n');
          final ok =
              await showDialog<bool>(
                context: context,
                builder: (c) => AlertDialog(
                  title: const Text('远端备份请求放宽审批'),
                  // D5（2026-12-22 轮）：条目数不定（relaxed.entries join），
                  // 此前无滚动，条目多时小视口溢出。maxHeight+可滚动，与
                  // version_panel C3/mcp_settings_panel 同口径。
                  content: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 320),
                    child: SingleChildScrollView(
                      child: Text(
                        '以下审批策略将被放宽（更宽松），确认吗？\n$names',
                      ),
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.of(c).pop(false),
                      child: const Text('保持本地'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.of(c).pop(true),
                      child: const Text('确认放宽'),
                    ),
                  ],
                ),
              ) ??
              false;
          if (ok) {
            await WebDavBackup.applyRelaxedApprovals(SettingsStore.instance);
            _snack('已从远端恢复设置（含放宽确认）');
          } else {
            relaxed.clear();
            _snack('已恢复设置（放宽项已保持本地）');
          }
          // E2：无论确认/保持本地，都从 store 回读——放宽确认已落盘的键
          // 同样要同步进输入框。
          _reloadFromStore();
          return;
        }
        _snack('已从远端恢复设置');
        _reloadFromStore();
      } catch (e) {
        _snack('恢复失败：$e');
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final fieldStyle = TextStyle(
      color: colors.textPrimary,
      fontSize: 12.5,
      fontFamily: 'Menlo',
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.border)),
          ),
          child: Row(
            children: [
              Text(
                'WebDAV 备份',
                style: TextStyle(
                  color: colors.textSecondary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.4,
                ),
              ),
              if (_busy) ...[
                const SizedBox(width: 10),
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: colors.accent,
                  ),
                ),
              ],
              const Spacer(),
              if (widget.onClose != null)
                IconButton(
                  tooltip: '关闭',
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onClose,
                  icon: Icon(
                    Icons.close_rounded,
                    size: 16,
                    semanticLabel: '关闭',
                    color: colors.textMuted,
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          // E17：内容 maxWidth 720 居中——面板拉宽后配置项散成满屏，
          // 限宽居中保持阅读节奏（与设置页其余卡片一致）。
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
                children: [
                  _buildConfigCard(colors, fieldStyle),
                  const SizedBox(height: 12),
                  // F2：备份状态卡——上次备份时间/自动备份开关/最近失败原因，
                  // 替代此前全幅只有一张配置卡的纵向大片留白。
                  _buildStatusCard(colors),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// F2：备份状态卡。监听 SettingsStore，上传成功（lastBackupAt 落盘）、
  /// 开关切换、自动备份失败原因更新都会即时刷新。
  Widget _buildStatusCard(IdeColors colors) {
    final store = SettingsStore.instance;
    return Container(
      decoration: BoxDecoration(
        color: colors.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.border),
      ),
      child: AnimatedBuilder(
        animation: store,
        builder: (context, _) {
          final last = DateTime.tryParse(
            store.getString('webdav.lastBackupAt') ?? '',
          )?.toLocal();
          final autoEnabled = store.getBool('webdav.autoBackupEnabled') == true;
          final autoError =
              (store.getString('webdav.lastAutoBackupError') ?? '').trim();
          return Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.history_rounded,
                      size: 15,
                      color: colors.textMuted,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '备份状态',
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Text(
                      '上次备份',
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      last == null ? '尚未备份' : _formatBackupTime(last),
                      style: TextStyle(
                        color: last == null
                            ? colors.textMuted
                            : colors.textPrimary,
                        fontSize: 11.5,
                        fontFamily: 'Menlo',
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '自动备份',
                            style: TextStyle(
                              color: colors.textSecondary,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '开启后每 24 小时自动备份一次设置',
                            style: TextStyle(
                              color: colors.textMuted,
                              fontSize: 10.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Switch(
                      value: autoEnabled,
                      onChanged: (v) => SettingsStore.instance.setBool(
                        'webdav.autoBackupEnabled',
                        v,
                      ),
                    ),
                  ],
                ),
                if (autoError.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.error_rounded,
                          size: 14,
                          color: colors.danger,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '最近自动备份失败：$autoError',
                            style: TextStyle(
                              color: colors.danger,
                              fontSize: 11,
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  String _formatBackupTime(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} '
        '${two(t.hour)}:${two(t.minute)}';
  }

  Widget _buildConfigCard(IdeColors colors, TextStyle fieldStyle) {
    // F2：配置卡本体（自旧 build 原样拆出）。
    return Container(
      decoration: BoxDecoration(
        color: colors.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
            child: Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: colors.accentSoft,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    Icons.cloud_sync_rounded,
                    size: 15,
                    color: colors.accent,
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  '登录与备份',
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 20, color: colors.divider),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: _url,
                  style: fieldStyle,
                  decoration: _fieldDeco(
                    colors,
                    label: 'WebDAV URL',
                    hint: 'https://dav.example.com/remote.php/dav/files/user',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _username,
                  style: fieldStyle,
                  decoration: _fieldDeco(colors, label: '用户名'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _password,
                  obscureText: !_passwordVisible,
                  style: fieldStyle,
                  decoration: _fieldDeco(
                    colors,
                    label: '密码',
                    hint: _pwDamaged ? '已存密码损坏，请重新输入' : null,
                    suffix: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: '从剪贴板粘贴密码',
                          onPressed: _pastePassword,
                          icon: Icon(
                            Icons.content_paste_rounded,
                            size: 16,
                            semanticLabel: '从剪贴板粘贴密码',
                            color: colors.textMuted,
                          ),
                          visualDensity: VisualDensity.compact,
                        ),
                        IconButton(
                          tooltip: '清除已存密码',
                          onPressed: _pwDamaged || _password.text.isEmpty
                              ? null
                              : () async {
                                  try {
                                    await SettingsStore.instance.removeSecret(
                                      'webdav.password',
                                    );
                                  } catch (_) {}
                                  if (mounted) {
                                    setState(() {
                                      _password.clear();
                                      _pwDamaged = false;
                                    });
                                  }
                                },
                          icon: Icon(
                            Icons.delete_outline_rounded,
                            size: 18,
                            semanticLabel: '清除已存密码',
                            color: colors.textMuted,
                          ),
                        ),
                        IconButton(
                          tooltip: _passwordVisible ? '隐藏密码' : '显示密码',
                          onPressed: () => setState(
                            () => _passwordVisible = !_passwordVisible,
                          ),
                          icon: Icon(
                            _passwordVisible
                                ? Icons.visibility_off_rounded
                                : Icons.visibility_rounded,
                            size: 18,
                            semanticLabel: _passwordVisible ? '隐藏密码' : '显示密码',
                            color: colors.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _remotePath,
                  style: fieldStyle,
                  decoration: _fieldDeco(
                    colors,
                    label: '远端路径',
                    hint: _defaultRemotePath,
                  ),
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _ActionButton(
                      icon: Icons.save_rounded,
                      label: '保存配置',
                      filled: true,
                      onTap: _busy ? null : _saveConfig,
                    ),
                    _ActionButton(
                      icon: Icons.cloud_upload_rounded,
                      label: '备份上传',
                      onTap: _busy ? null : _backupUpload,
                    ),
                    _ActionButton(
                      icon: Icons.cloud_download_rounded,
                      label: '从远端恢复',
                      onTap: _busy ? null : _restoreFromRemote,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.filled = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final enabled = onTap != null;
    return Material(
      color: filled
          ? (enabled ? colors.accentSoft : colors.panelHover)
          : colors.panelHover,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: filled
                  ? colors.accent.withValues(alpha: enabled ? 0.35 : 0.12)
                  : colors.border,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 15,
                color: filled
                    ? (enabled ? colors.accent : colors.textMuted)
                    : colors.textSecondary,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: filled
                      ? (enabled ? colors.accent : colors.textMuted)
                      : colors.textSecondary,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
