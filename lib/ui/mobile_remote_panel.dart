import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../ai/mobile_bridge/mobile_bridge_api.dart';
import '../ai/mobile_bridge/mobile_bridge_host.dart';
import '../ai/mobile_bridge/mobile_bridge_server.dart';
import '../theme/app_colors.dart';
import 'empty_state.dart';

/// B8：远程面板第三选项「远程」（手机端）——开关、配对码/URL、二维码、
/// 隧道状态、token 管理。默认关闭（安全红线 4.7）；开启需本面板显式确认。
///
/// 宿主接线：传入已装配的 [bridge]（ChatStore/providers 只读聚合 +
/// dispatch/gate 写出口）。未注入时面板展示"未接线"提示，不自行
/// 创建任何真实读写链路（防误开空服务）。
/// 未打开项目的置灰蒙版由外层 [_RemoteDevicesPanel] 统一覆盖整页，
/// 本面板不再自带蒙层（避免与整页蒙版重复）。
class MobileRemotePanel extends StatefulWidget {
  const MobileRemotePanel({super.key, this.bridge});

  /// 宿主装配的 MobileBridge（中央集成点）。
  final MobileBridge? bridge;

  @override
  State<MobileRemotePanel> createState() => _MobileRemotePanelState();
}

class _MobileRemotePanelState extends State<MobileRemotePanel> {
  bool _running = false;
  bool _tunnelStarting = false;
  int _port = 0;
  String? _pairingCode;

  /// E7：配对码过期时刻——倒计时与"已过期"置灰的数据源。
  DateTime? _pairingExpiresAt;

  /// E7：上次刷新时的剩余秒数快照（秒变化才重建，空转不重绘）。
  int _pairingRemainingSec = -1;
  String? _tunnelUrl;
  String? _tunnelVersion;
  String? _tunnelError;

  /// E2：开启失败文案（端口 bind 失败等 rethrow）——开关副标题透出。
  String? _startError;
  int _tokenCount = 0;
  // LAN 直融（同 Wi-Fi 免隧道）：默认关；显式勾选后 start 绑 0.0.0.0。
  // 不落盘——每次开启都要重新勾选（安全红线：默认关闭）。
  bool _lanAccess = false;
  String? _lanIp;
  Timer? _refresh;

  MobileBridge? get _bridge => widget.bridge;

  @override
  void initState() {
    super.initState();
    // D5-L8：postFrameCallback 判活后再操作，防快速切走抛错。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncFromBridge();
      _maybeStartRefresh();
    });
  }

  /// F3：bridge 可用时武装 1Hz 刷新（initState postFrame 与 didUpdateWidget
  /// 共用）——原实现只在 initState 按「当前 bridge 非空」建一次，宿主改
  /// 为异步装配（widget.bridge 由 null 变非 null）时倒计时/token 数/隧道
  /// 状态永不刷新，面板假死。
  void _maybeStartRefresh() {
    if (_bridge == null) return;
    _refresh ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) _syncFromBridge();
    });
  }

  @override
  void didUpdateWidget(covariant MobileRemotePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bridge, widget.bridge)) {
      _syncFromBridge();
      _maybeStartRefresh();
    }
  }

  @override
  void dispose() {
    _refresh?.cancel();
    _refresh = null;
    super.dispose();
  }

  void _syncFromBridge() {
    final bridge = _bridge;
    if (bridge == null) return;
    if (!mounted) return;
    // E15：先取快照比对，字段无变化不 setState——1Hz 定时器此前无条件
    // setState（含 QR 重绘整树重建），空转时白白整帧重建。
    final running = bridge.isRunning;
    final tokenCount = bridge.auth.activeSessionCount;
    final tunnelUrl = bridge.tunnel?.publicUrl;
    // E7：配对码与过期时间从 auth 当前挑战直读——旋转/过期/消费后
    // 面板 1Hz 自动跟上，不再只认开启那一刻的快照。
    final pairing = bridge.auth.currentPairingCode;
    final pairingCode = pairing?.code;
    final pairingExpiresAt = pairing?.expiresAt;
    // E7：倒计时秒数也进快照比对——否则过期时刻不变时 1Hz 不重建，
    // "剩余 N 秒"永不跳动（只在数字变化的那一秒重建，成本可忽略）。
    final remainingSec = pairingExpiresAt == null
        ? -1
        : (pairingExpiresAt.difference(DateTime.now()).inMilliseconds / 1000)
              .ceil();
    if (running == _running &&
        tokenCount == _tokenCount &&
        tunnelUrl == _tunnelUrl &&
        pairingCode == _pairingCode &&
        pairingExpiresAt == _pairingExpiresAt &&
        remainingSec == _pairingRemainingSec) {
      return;
    }
    setState(() {
      _running = running;
      _tokenCount = tokenCount;
      _tunnelUrl = tunnelUrl;
      _pairingCode = pairingCode;
      _pairingExpiresAt = pairingExpiresAt;
      _pairingRemainingSec = remainingSec;
    });
  }

  Future<void> _toggle() async {
    final bridge = _bridge;
    if (bridge == null) return;
    if (bridge.isRunning) {
      // 关闭即停服务与隧道、撤销全部 token（退出无残留）。
      await bridge.stop();
      if (!mounted) return;
      setState(() {
        _lanIp = null;
        _tunnelUrl = null;
        _tunnelVersion = null;
        _tunnelError = null;
        _startError = null;
      });
    } else {
      // 开启需显式确认（安全红线：默认关闭）。
      final lan = _lanAccess;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('开启手机端远控？'),
          content: Text(
            lan
                ? '将绑定 0.0.0.0（同 Wi-Fi 局域网可达，免隧道）并生成一次性'
                      '配对码；外网访问仍需另开隧道（cloudflared/tailscale）。'
                      '关闭即停服务并撤销全部配对。'
                : '将在本机回环端口启动服务并生成一次性配对码；'
                      '外网访问需另行开启隧道（cloudflared/tailscale）。'
                      '关闭即停服务并撤销全部配对。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('开启'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
      try {
        final started = await bridge.start(0, lanAccess: lan);
        if (!mounted) return;
        setState(() {
          _port = started.port;
          _pairingCode = started.code;
          _running = true;
          _startError = null;
        });
        if (lan) {
          // LAN 入口 URL 解析（多网卡取首个非回环 IPv4；失败留空走回环提示）。
          final ip = await resolveLanIPv4();
          if (mounted) setState(() => _lanIp = ip);
        }
      } catch (e) {
        // E2：bind 失败（端口占用/权限不足）会 rethrow——经 unawaited
        // (_toggle()) 变未处理异步异常且开关无反馈。捕获后透出错误文案。
        if (!mounted) return;
        setState(() {
          _running = false;
          _startError = '开启失败：$e';
        });
      }
    }
    _syncFromBridge();
  }

  Future<void> _startTunnel() async {
    final bridge = _bridge;
    if (bridge == null || !bridge.isRunning) return;
    setState(() {
      _tunnelStarting = true;
      _tunnelError = null;
    });
    try {
      final started = await bridge.startTunnel(localPort: _port);
      if (!mounted) return;
      setState(() {
        _tunnelUrl = started?.publicUrl;
        _tunnelVersion = started?.version;
        // 失败透出逐通道诊断（如 "cloudflared: 未取得公网地址…"），
        // 不再只显示笼统文案——外网出口/PATH 问题一眼可辨。
        _tunnelError = started == null
            ? (bridge.lastTunnelError.isEmpty
                  ? '全部隧道通道失败，请引导页重试'
                  : '全部通道失败：${bridge.lastTunnelError}')
            : null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _tunnelError = '$e');
    } finally {
      if (mounted) setState(() => _tunnelStarting = false);
    }
  }

  Future<void> _rotatePairing() async {
    final bridge = _bridge;
    if (bridge == null || !bridge.isRunning) return;
    final code = bridge.rotatePairing();
    if (!mounted) return;
    setState(() => _pairingCode = code);
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final bridge = _bridge;
    if (bridge == null) {
      // F15：收敛到 D13 统一 EmptyState——原手写三段文案（图标 28、
      // 字号 13/12）与 empty_state.dart 规格（图标 30、13.5/12.5、24
      // padding）不一致。文案保持 U4.13 用户向口径。
      return const EmptyState(
        icon: Icons.smartphone_rounded,
        title: '远程控制未就绪',
        detail: '请检查设置中的设备连接；若仍未恢复，尝试重启应用后再开启。',
      );
    }
    // 入口优先级：隧道域名 > LAN 直连（勾选且解析到 IP）> 回环（仅本机）。
    final lanEntry = _running && _lanIp != null
        ? 'http://$_lanIp:$_port/'
        : null;
    final entry =
        _tunnelUrl ??
        lanEntry ??
        (_running ? 'http://127.0.0.1:$_port/' : null);
    // 局部副本：可变字段不做空提升，collection-if 里用局部量。
    final tunnelVersion = _tunnelVersion;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // U4.13：开关行显式接色（title textPrimary 13 / subtitle
        // textSecondary 12），Switch 激活色接 accent，替代裸默认排版。
        SwitchListTile(
          title: Text(
            '手机端远控',
            style: TextStyle(color: colors.textPrimary, fontSize: 13),
          ),
          subtitle: Text(
            _running
                ? '运行中 · 端口 $_port${_lanAccess ? ' · 0.0.0.0 局域网可达' : ''}'
                // E2：开启失败（bind 失败等）在此透出错误文案，不再无反馈。
                : (_startError ?? '默认关闭'),
            style: TextStyle(color: colors.textSecondary, fontSize: 12),
          ),
          activeThumbColor: colors.sendIcon,
          activeTrackColor: colors.accent,
          inactiveThumbColor: colors.textMuted,
          inactiveTrackColor: colors.panelHover,
          value: _running,
          onChanged: (_) => unawaited(_toggle()),
        ),
        // LAN 直融开关：运行中禁用（改绑定需重启远控生效）。
        SwitchListTile(
          title: Text(
            '局域网直连',
            style: TextStyle(color: colors.textPrimary, fontSize: 13),
          ),
          subtitle: Text(
            _running
                ? '关闭再开启后生效'
                : '同 Wi-Fi 免隧道；绑定 0.0.0.0 后同网段设备可直访，'
                      '仅靠配对码鉴权；不勾选则只绑回环，手机必须走隧道',
            style: TextStyle(color: colors.textSecondary, fontSize: 12),
          ),
          activeThumbColor: colors.sendIcon,
          activeTrackColor: colors.accent,
          inactiveThumbColor: colors.textMuted,
          inactiveTrackColor: colors.panelHover,
          value: _lanAccess,
          onChanged: _running ? null : (v) => setState(() => _lanAccess = v),
        ),
        const SizedBox(height: 8),
        // E17：未开启远控时的空态三步引导卡——此前面板只有两个开关，
        // 用户不知道开启后能得到什么、接下来做什么。
        if (!_running) ...[
          // FD8：引导卡改自绘扁平规格（与全 app 卡风格一致，替代 M3
          // Card 默认阴影/圆角），底色用低饱和 accentSoft。
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: colors.accentSoft,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: colors.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '手机远控三步走',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: colors.textPrimary,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 8),
                _guideStep(colors, '1', '打开上方「手机端远控」开关，自动生成配对码与访问地址'),
                _guideStep(colors, '2', '手机浏览器打开该地址，输入一次性配对码换取会话'),
                _guideStep(colors, '3', '外网访问点「一键外网」；对话只读可用，写操作仍走审批'),
              ],
            ),
          ),
        ],
        if (_running) ...[
          // U4.13：运行态信息行显式接色（title textPrimary 13、subtitle 主
          // 文案 textSecondary 12），替代裸 ListTile 默认排版。
          ListTile(
            title: Text(
              '配对码',
              style: TextStyle(color: colors.textPrimary, fontSize: 13),
            ),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // E7：过期置灰+倒计时剩余秒——过期后旧配对码不可用，
                // 此前只显示静态"60 秒一次性"，用户不知道还能不能用。
                Text(
                  _pairingCode ?? '—',
                  style: TextStyle(
                    fontSize: 24,
                    letterSpacing: 8,
                    color: _pairingRemainingSec <= 0
                        ? colors.textMuted
                        : colors.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  _pairingRemainingSec > 0
                      ? '剩余 $_pairingRemainingSec 秒（一次性，用后即废）'
                      : (_pairingCode == null
                            ? '60 秒一次性，过期点「重置」'
                            : '已过期，点「重置」换新码'),
                  style: TextStyle(
                    color: _pairingRemainingSec > 0
                        ? colors.textMuted
                        : colors.statusWarn,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
            trailing: TextButton(
              onPressed: _rotatePairing,
              child: const Text('重置'),
            ),
          ),
          ListTile(
            title: Text(
              '访问地址',
              style: TextStyle(color: colors.textPrimary, fontSize: 13),
            ),
            // U4.13：subtitle 显式接色（原裸 SelectableText 掉默认排版）。
            subtitle: SelectableText(
              entry ?? '—',
              style: TextStyle(color: colors.textSecondary, fontSize: 12),
            ),
          ),
          // 远程地址二维码：手机相机扫码直达（内容与上方地址一致）。
          if (entry != null) ...[
            const SizedBox(height: 4),
            Center(
              child: Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  // U4.13：扫码对比度刚需，白底豁免 IdeColors。
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: QrImageView(
                  data: entry,
                  size: 132,
                  // U4.13：扫码对比度刚需，白底豁免 IdeColors。
                  backgroundColor: Colors.white,
                ),
              ),
            ),
            const SizedBox(height: 4),
            Center(
              child: Text(
                '手机扫码打开',
                style: TextStyle(color: colors.textMuted, fontSize: 12),
              ),
            ),
          ],
          if (_lanAccess && _lanIp == null)
            ListTile(
              title: Text(
                '局域网地址',
                style: TextStyle(color: colors.textPrimary, fontSize: 13),
              ),
              subtitle: Text(
                '未解析到本机局域网 IP（未联网？），手机请走隧道地址',
                style: TextStyle(color: colors.textSecondary, fontSize: 12),
              ),
            ),
          ListTile(
            title: Text(
              '外网隧道',
              style: TextStyle(color: colors.textPrimary, fontSize: 13),
            ),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // U4.13：subtitle 主文案显式接色（原裸 Text 掉默认排版）。
                Text(
                  _tunnelUrl ??
                      _tunnelError ??
                      '未开启（一键外网：cloudflared quick → tailscale）',
                  style: TextStyle(color: colors.textSecondary, fontSize: 12),
                ),
                // 启动成功即显示实际二进制版本（排查"装的/装的哪个"）。
                if (_tunnelUrl != null && tunnelVersion != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    tunnelVersion,
                    style: TextStyle(
                      color: colors.textMuted,
                      fontSize: 11,
                      fontFamily: 'Menlo',
                    ),
                  ),
                ],
              ],
            ),
            trailing: _tunnelStarting
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : TextButton(
                    onPressed: _tunnelUrl == null ? _startTunnel : null,
                    child: const Text('一键外网'),
                  ),
          ),
          ListTile(
            title: Text(
              '会话 token',
              style: TextStyle(color: colors.textPrimary, fontSize: 13),
            ),
            // U4.13：subtitle 显式接色（原裸 Text 掉默认排版）。
            subtitle: Text(
              '在途 $_tokenCount 个（默认 7 天，关闭即全部失效）',
              style: TextStyle(color: colors.textSecondary, fontSize: 12),
            ),
            trailing: TextButton(
              onPressed: () {
                // revokeAll 为同步方法：全部撤销即时生效。
                bridge.auth.revokeAll();
                _syncFromBridge();
              },
              child: const Text('全部撤销'),
            ),
          ),
        ],
      ],
    );
  }

  /// E17：引导卡单步——序号圆点 + 说明文字。
  Widget _guideStep(IdeColors colors, String step, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 18,
            height: 18,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: colors.accent,
              shape: BoxShape.circle,
            ),
            child: Text(
              step,
              // U4.13：序号白字改走主题白字令牌 sendIcon——accent 实心底上
              // 的 onAccent 语义（sendIcon 即应用内 accent 底白字令牌，
              // 调色时随主题同步，不再裸 Colors.white）。
              style: TextStyle(
                color: colors.sendIcon,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: colors.textMuted, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}

/// 组合便捷：构造一个仅读桩 bridge（未接线宿主的面板自测用）。
/// E14：生产零调用——标注 @visibleForTesting 明示用途，防误当生产 API 引。
@visibleForTesting
MobileBridge stubBridgeForPanel() =>
    MobileBridge(read: _StubRead(), write: _StubWrite());

class _StubRead implements MobileReadSource {
  @override
  Future<Map<String, dynamic>> bootstrap(String sessionToken) async => {
    'projects': [],
    'models': [],
  };

  @override
  Future<Map<String, dynamic>?> session(String id) async => null;

  @override
  Future<Map<String, dynamic>> models() async => {'models': []};
}

class _StubWrite implements MobileWriteSink {
  @override
  Future<void> send(
    String sessionId,
    String text, {
    List<Map<String, dynamic>> attachments = const [],
  }) async {}

  @override
  Future<String> newChat(
    String projectRoot, {
    String? model,
    String? text,
  }) async => '';

  @override
  Future<void> resolveApproval(String approvalId, bool approve) async {}

  @override
  Future<void> stop(String sessionId) async {}
}
