part of 'ide_shell.dart';

/// 远程设备主体域：RemoteDevicesBody 及其状态机
class RemoteDevicesBody extends StatefulWidget {
  const RemoteDevicesBody({
    super.key,
    required this.appId,
    required this.appSecret,
    required this.chatId,
    required this.allowedSenders,
    required this.dingClientId,
    required this.dingSecret,
    required this.channel,
    required this.onChannelChanged,
    required this.status,
    required this.onStatus,
  });

  final TextEditingController appId;
  final TextEditingController appSecret;
  final TextEditingController chatId;

  /// R4-2：发送者白名单（逗号分隔 open_id）。
  final TextEditingController allowedSenders;

  /// S3-12：钉钉渠道凭证（Stream 模式 clientId/clientSecret）。
  final TextEditingController dingClientId;
  final TextEditingController dingSecret;

  /// S3-12：当前远程渠道（feishu/dingtalk），默认 feishu。
  final String channel;

  /// S3-12：渠道切换回调（面板负责 setState 与落盘 remote.channel）。
  final ValueChanged<String> onChannelChanged;

  final String? status;
  final ValueChanged<String?> onStatus;

  @override
  State<RemoteDevicesBody> createState() => RemoteDevicesBodyState();
}

class RemoteDevicesBodyState extends State<RemoteDevicesBody> {
  // F17：凭证表单防抖重建——每键 setState 整页重建（含 AnimatedBuilder
  // 子树），长文本输入卡顿；300ms 尾随合并，启停钮状态仍及时刷新。
  Timer? _formRebuildDebounce;

  void _formChanged() {
    _formRebuildDebounce?.cancel();
    _formRebuildDebounce = Timer(const Duration(milliseconds: 300), () {
      _formRebuildDebounce = null;
      if (mounted) setState(() {});
    });
  }

  bool _secretVisible = false;

  /// U4.11：统一输入框装饰（对齐全局规格：inputFill 底、border 边、聚焦
  /// accent 1.2 宽、10 圆角、12/10 内边距、12px hint）。此前飞书/钉钉/
  /// 白名单共 6 个 TextField 裸 OutlineInputBorder 掉 M3 默认装饰，与
  /// 设置域其他面板割裂；库内（webdav/provider）的 _fieldDeco 均为各库
  /// 私有，故本 part 内建同规格 helper。
  InputDecoration _remoteFieldDeco(
    IdeColors colors, {
    String? label,
    String? hint,
    Widget? suffixIcon,
  }) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      isDense: true,
      filled: true,
      fillColor: colors.inputFill,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      labelStyle: TextStyle(color: colors.textMuted, fontSize: 12),
      hintStyle: TextStyle(color: colors.textMuted, fontSize: 12),
      suffixIcon: suffixIcon,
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

  /// U4.11：连接/验证状态行语义色——按文案前缀归类：成功（已保存/
  /// 验证通过/长连接已启动）statusOk；失败（验证失败）statusError；
  /// 进行中（正在验证）与前置提示（请先填写）statusWarn；其余中性
  /// textMuted。文案本体不参与着色判断的内容改动。
  Color _remoteStatusDotColor(String s) {
    final colors = IdeColors.of(context);
    if (s.startsWith('验证失败')) return colors.statusError;
    if (s.startsWith('正在验证') || s.startsWith('请先填写')) {
      return colors.statusWarn;
    }
    if (s.startsWith('已保存') || s.startsWith('验证通过') || s.startsWith('长连接已启动')) {
      return colors.statusOk;
    }
    return colors.textMuted;
  }

  // FD5：长说明展开态。
  bool _descExpanded = false;
  // S3-12：渠道分支后连接器统一收口到 RemoteConnector 接口，
  // 飞书扩展能力（pollOnce/startRealtime）在调用点按类型分支。
  RemoteConnector? _connector;
  // C2：入站两份去重的落盘层实例（与当前 _connector 同生命周期）——
  // _processInbound 失败路径据此撤销落盘登记，否则处理失败的消息在
  // 水位已推进+落盘后被两层去重永久挡在门外。
  RemoteSeenLog? _seenLog;
  Timer? _pollTimer;
  // C6：启停互斥门禁——三条启动链（轮询/实时/回环）在 _prepareConnection
  // /换 token/落盘等多个 await gap 之后才置位 _polling/_realtime/
  // _loopback，快速双点可两路并发进入 steward.start：旧连接器虽被
  // stop 串行化关闭（无 socket 泄漏），但 _connector 后被写覆盖、
  // 定时器与 WS 短窗双通道收发，状态灯口径失真。入口同步置位本标志
  // 阻塞二次进入，全部出口（含早退）finally 清除。
  bool _switching = false;
  bool _polling = false;
  int _pollRound = 0;
  // C14：_pollTick 在途标志——上一轮 pollOnce/回包未完成时跳过本轮，
  // 防周期轮询重入叠加。
  bool _pollBusy = false;
  // 长连接实时模式状态（与轮询互斥）。
  bool _realtime = false;
  String _realtimeState = '';
  // 远控 Agent 回合执行：/send 与普通消息共用。与主聊天共享 ChatStore
  // 与审批门（手机回「确认/拒绝」经 steward 决议同一 gate 实例），
  // Runner 工具状态独立，不干扰主窗口；_prepareConnection 时捕获依赖。
  AgentRunner? _remoteRunner;
  ChatStore? _chats;
  WorkspaceController? _workspace;
  SettingsStore? _settings;
  // R-STEWARD-RESIDUE：持有 steward 引用——dispose 时同步 stop，否则
  // 连接器已关但 steward 单例仍 _enabled/_connected 为 true 且持有
  // 已关闭连接器，状态虚假直到下次 start 才被纠正。
  RemoteSteward? _steward;

  // 规则2 #2：本机回环渠道（WebhookIntake 生产接线）——与轮询/实时
  // 互斥；启停/状态收敛在 _RemoteDevicesBodyConnectionExt 的
  // _startLoopback/_stopLoopback，dispose 统一停（不泄漏端口）。
  LoopbackChannel? _loopbackChannel;
  bool _loopback = false;
  String _loopbackState = '';
  Set<String>? _loopbackPrevAllowed;
  // 端口输入（状态自持：构造点不便透传 TextEditingController）。
  final TextEditingController _loopbackPort = TextEditingController();

  @override
  void dispose() {
    _formRebuildDebounce?.cancel();
    _pollTimer?.cancel();
    // fire-and-forget：面板关闭不断开轮询语义，连接器随 GC 回收。
    // ignore: discarded_futures
    _connector?.close();
    // R-STEWARD-RESIDUE：同步摘除 steward 假状态（stop 内部再 close
    // 一次幂等；steward 单例被其他面板复用时新 start 也会自调 stop）。
    if (_steward != null) {
      // ignore: discarded_futures
      _steward?.stop();
      _steward = null;
    }
    try {
      _remoteRunner?.dispose();
    } catch (_) {}
    _remoteRunner = null;
    // 规则2 #2：回环渠道随面板关闭即停（HttpServer 关端口、steward 摘
    // 假状态、白名单并集回滚；_stopLoopback 幂等）。
    if (_loopbackChannel != null) {
      // ignore: discarded_futures
      _stopLoopback();
    }
    _loopbackPort.dispose();
    super.dispose();
  }

  /// E12：onStatus 统一出口——回调落点在父级 setState，连接/验证/轮询
  /// 挂起期间面板可能已卸载，任何迟到的状态上报不得再触达父级
  /// （防 setState after dispose）。面板 mounted 即隐含父级 mounted。
  void _emitStatus(String? s) {
    if (!mounted) return;
    widget.onStatus(s);
  }

  /// extension 分域拆分桥接：State.setState 标注 @protected，extension
  /// 成员调用会触发 invalid_use_of_protected_member；分域 part 统一经
  /// 此公开入口刷新 UI（与 setState 行为一致）。
  // ignore: invalid_use_of_protected_member
  void remoteBodySetState(VoidCallback fn) => setState(fn);

  /// E6 测试钩子：模拟"轮询在途但 steward 已断连"场景（连接丢失后
  /// 按钮仍须可达"停止轮询"）。
  @visibleForTesting
  void debugSetPollingStateForTest({
    bool? polling,
    RemoteConnector? connector,
  }) {
    _polling = polling ?? _polling;
    _connector = connector ?? _connector;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 说明随渠道切换：飞书/钉钉共用 IM 管家说明，远程用手机端说明
        // （原页尾「第四渠道」区块的文案随选项上移至此）。
        // FD5：长说明默认折叠进可展开行（ⓘ 展开）——600+ 字符裸排让
        // 页面又长又密，字段被迫滚两屏才见。
        Text(
          widget.channel == 'remote' ? '手机端远控' : '飞书远程任务（CodingTo 管家路线）',
          style: TextStyle(
            color: colors.textPrimary,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        InkWell(
          onTap: () => setState(() => _descExpanded = !_descExpanded),
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  _descExpanded
                      ? Icons.expand_less_rounded
                      : Icons.info_outline_rounded,
                  size: 14,
                  color: colors.textMuted,
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: _descExpanded
                      ? Text(
                          widget.channel == 'remote'
                              ? '手机浏览器/PWA 免安装：配对码连接后查看项目/会话/模型，发消息与审批和桌面、IM 同一实例。默认关闭，开启需显式确认；外网访问需另开隧道（cloudflared quick → tailscale funnel）。'
                              : '手机发 IM 即下发任务：斜杠命令免模型（/help//sessions//stop//task），审批经 IM 回确认/拒绝，结果分片回传。来源 https://github.com/ShimmerTo/CodingTo 。IM 只做指令/审批/回传面，不做投屏触控。',
                          style: TextStyle(
                            color: colors.textMuted,
                            fontSize: 12,
                            height: 1.5,
                          ),
                        )
                      : Text(
                          widget.channel == 'remote'
                              ? '手机浏览器免安装，配对码连接；说明'
                              : '手机发 IM 即下发任务；说明',
                          style: TextStyle(
                            color: colors.textMuted,
                            fontSize: 12,
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        // S3-12/B8：远程渠道选择改为顶部气泡切换（默认飞书保持历史行为）；
        // dingtalk 需 Stream 模式凭证，remote 为手机端远控整块作为第三个
        // 选项排在其后。切换即经面板落盘 remote.channel，下方内容区按
        // 选中气泡切换。
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '渠道（远程消息入口）',
              style: TextStyle(color: colors.textSecondary, fontSize: 12),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _ChannelBubble(
                  label: '飞书',
                  selected: widget.channel == 'feishu',
                  onTap: () => widget.onChannelChanged('feishu'),
                ),
                _ChannelBubble(
                  label: '钉钉',
                  selected: widget.channel == 'dingtalk',
                  onTap: () => widget.onChannelChanged('dingtalk'),
                ),
                // B8：第三选项「远程」——整块手机端远控作为并列渠道页。
                _ChannelBubble(
                  label: '远程',
                  selected: widget.channel == 'remote',
                  onTap: () => widget.onChannelChanged('remote'),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (widget.channel == 'feishu') ...[
          // U4.11：以下飞书/钉钉/白名单输入框统一走 _remoteFieldDeco。
          TextField(
            controller: widget.appId,
            enableInteractiveSelection: true,
            decoration: _remoteFieldDeco(
              colors,
              label: '飞书 AppID（长连接联调用，无则留空）',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: widget.appSecret,
            obscureText: !_secretVisible,
            enableInteractiveSelection: true,
            contextMenuBuilder: (context, editableTextState) {
              final actions = editableTextState.contextMenuButtonItems;
              return AdaptiveTextSelectionToolbar.buttonItems(
                anchors: editableTextState.contextMenuAnchors,
                buttonItems: actions.isNotEmpty
                    ? actions
                    : [
                        ContextMenuButtonItem(
                          onPressed: () {
                            editableTextState.selectAll(
                              SelectionChangedCause.toolbar,
                            );
                          },
                          label: '全选',
                        ),
                        ContextMenuButtonItem(
                          onPressed: _pasteSecret,
                          label: '粘贴',
                        ),
                      ],
              );
            },
            decoration: _remoteFieldDeco(
              colors,
              label: '飞书 AppSecret（加密落盘）',
              // U4.11：hint 去裸 emoji（点📋/点👁），改纯文字描述。
              hint: widget.appSecret.text.isEmpty ? '右键粘贴，或点右侧图标粘贴/查看核对' : null,
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.appSecret.text.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(right: 2),
                      child: Text(
                        '●${widget.appSecret.text.length}位',
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 10.5,
                          fontFamily: 'Menlo',
                        ),
                      ),
                    ),
                  IconButton(
                    tooltip: '粘贴 Secret',
                    visualDensity: VisualDensity.compact,
                    onPressed: _pasteSecret,
                    icon: Icon(
                      Icons.content_paste_rounded,
                      size: 17,
                      semanticLabel: '粘贴 Secret',
                      color: colors.textMuted,
                    ),
                  ),
                  IconButton(
                    tooltip: _secretVisible ? '隐藏' : '显示',
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        setState(() => _secretVisible = !_secretVisible),
                    icon: Icon(
                      _secretVisible
                          ? Icons.visibility_off_rounded
                          : Icons.visibility_rounded,
                      size: 17,
                      semanticLabel: _secretVisible ? '隐藏' : '显示',
                      color: colors.textMuted,
                    ),
                  ),
                ],
              ),
            ),
            onChanged: (_) => _formChanged(),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: widget.chatId,
            enableInteractiveSelection: true,
            decoration: _remoteFieldDeco(
              colors,
              label: '监听 chat_id（轮询必填；实时可留空收所有会话）',
              hint: '如 oc_xxx：群聊/单聊发一条消息后从链接或接口取',
            ),
            onChanged: (_) => _formChanged(),
          ),
        ],
        if (widget.channel == 'dingtalk') ...[
          // S3-12：钉钉 Stream 模式必需凭证（即开放应用 AppKey/AppSecret）。
          TextField(
            controller: widget.dingClientId,
            enableInteractiveSelection: true,
            decoration: _remoteFieldDeco(
              colors,
              label: '钉钉 ClientId（Stream 模式 AppKey）',
            ),
            onChanged: (_) => _formChanged(),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: widget.dingSecret,
            obscureText: true,
            enableInteractiveSelection: true,
            decoration: _remoteFieldDeco(
              colors,
              label: '钉钉 ClientSecret（加密落盘）',
            ),
            onChanged: (_) => _formChanged(),
          ),
        ],
        // B8：第三选项「远程」——手机端远控整块作为独立渠道页（排在飞书/
        // 钉钉之后），选中即展开；宿主未装配 MobileBridge（单测宿主）时
        // 面板自展示"未接线"，不自行创建任何读写链路（防误开空服务）。
        if (widget.channel == 'remote') ...[
          // 面板本体自带滚动（ListView），限高防止与外层滚动互相嵌套冲突。
          // R1-D11：改 LayoutBuilder 按剩余视口高取值——有界约束直接用约束
          // 高，滚动容器内退回视口高扣减顶部区约 220；去掉旧 clamp 下限
          // 320 造成的固定高，窗口矮时面板随视口收缩，不再双层滚动。
          LayoutBuilder(
            builder: (context, constraints) {
              final estimated = MediaQuery.sizeOf(context).height - 220;
              final height = constraints.maxHeight.isFinite
                  ? constraints.maxHeight
                  : estimated;
              return SizedBox(
                height: height.clamp(0.0, 560.0),
                child: MobileRemotePanel(
                  bridge: MobileBridgeScope.maybeOf(context),
                ),
              );
            },
          ),
        ],
        // IM 渠道（飞书/钉钉）共用区：发送者白名单、连接状态与启停按钮；
        // 远程渠道走手机端面板，不展示这些 IM 专属项。未打开项目的置灰
        // 蒙版已上移到面板层覆盖整页（见 _RemoteDevicesPanel）。
        if (widget.channel != 'remote') ...[
          const SizedBox(height: 8),
          // R4-2：发送者白名单——空名单拒绝全部 IM 入站（fail-closed），
          // 群内非白名单成员回「确认」不能决议审批、发任务不下发。
          TextField(
            controller: widget.allowedSenders,
            enableInteractiveSelection: true,
            decoration: _remoteFieldDeco(
              colors,
              label: '允许的发送者 open_id（逗号分隔；留空=拒绝全部 IM 消息）',
              hint: '发一条消息被拒后机器人回包其 open_id，粘到此处保存即可',
            ),
            onChanged: (_) => _formChanged(),
          ),
          const SizedBox(height: 8),
          AnimatedBuilder(
            animation: RemoteStewardScope.of(context),
            builder: (context, _) {
              final steward = RemoteStewardScope.of(context);
              // E6：live 只看本地启停状态（启停钮据此切换"停止轮询/停止
              // 实时"）——此前绑定 steward.connected，连接丢失后按钮恒显
              // "启动轮询"，后台 timer 空转且无法直达"停止轮询"。
              final live = (_polling || _realtime) && _connector != null;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          // E14：语义状态色随亮暗主题切换。
                          color: live ? colors.statusOk : colors.textMuted,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _realtime
                              ? (_realtimeState.isEmpty
                                    ? '实时连接中…'
                                    : _realtimeState)
                              : live
                              ? '轮询中 chat=${widget.chatId.text.trim()}（10s/轮）'
                              : (steward.lastError.isEmpty
                                    ? '未连接'
                                    : '异常：${steward.lastError}'),
                          style: TextStyle(
                            color: colors.textMuted,
                            fontSize: 11.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    // U4.11：4 个按钮换 _RemoteSoftButton 软按钮——原 tonal
                    // 两枚走普通视觉，实心两枚走 filled 视觉（accentSoft 底
                    // +accent 边+accent 字）；轮询/实时互斥禁用态经 enabled
                    // 传达（panelHover 底+textMuted 字），回调保持原语义。
                    children: [
                      _RemoteSoftButton(
                        label: '保存凭证',
                        onTap: () => _save(context),
                      ),
                      _RemoteSoftButton(
                        label: '连接验证',
                        onTap: () => _verify(context),
                      ),
                      _RemoteSoftButton(
                        label: live && !_realtime ? '停止轮询' : '启动轮询',
                        filled: true,
                        enabled: !_realtime,
                        onTap: live
                            ? _stopPolling
                            : () => _startPolling(context),
                      ),
                      _RemoteSoftButton(
                        label: _realtime ? '停止实时' : '启动实时',
                        filled: true,
                        enabled: !_polling,
                        onTap: _realtime
                            ? _stopRealtime
                            : () => _startRealtime(context),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  // 规则2 #2：本机回环渠道——WebhookIntake 绑 127.0.0.1
                  // 收包 → LoopbackChannel 造 RemoteInbound → 既有
                  // steward 链路。与轮询/实时互斥（_startLoopback 先停
                  // 二者）；端口非法在 _startLoopback 内回落默认值。
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      SizedBox(
                        width: 116,
                        child: TextField(
                          controller: _loopbackPort,
                          style: TextStyle(
                            color: colors.textPrimary,
                            fontSize: 12,
                          ),
                          decoration: _remoteFieldDeco(
                            colors,
                            label: '回环端口',
                            hint: '$kDefaultLoopbackPort',
                          ),
                        ),
                      ),
                      _RemoteSoftButton(
                        label: _loopback ? '停止回环' : '启动回环',
                        filled: true,
                        enabled: !_polling && !_realtime,
                        onTap: _loopback
                            ? _stopLoopback
                            : () => _startLoopback(context),
                      ),
                    ],
                  ),
                  if (_loopbackState.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      _loopbackState,
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
          Row(
            children: [
              TextButton(
                // E12：经 _emitStatus 统一判活出口（见 RemoteDevicesBodyState）。
                onPressed: () => _emitStatus(
                  '验证口径：飞书换 tenant_access_token、钉钉换 accessToken，'
                  '通过即凭证有效且应用已发布。',
                ),
                child: const Text('验证说明'),
              ),
            ],
          ),
          if (widget.status != null) ...[
            const SizedBox(height: 8),
            // U4.11：连接/验证状态行加 8px 语义色圆点（成功绿/失败红/
            // 进行中黄，见 _remoteStatusDotColor），文字升 textSecondary。
            Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _remoteStatusDotColor(widget.status!),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    widget.status!,
                    style: TextStyle(color: colors.textSecondary, fontSize: 12),
                  ),
                ),
              ],
            ),
          ],
        ],
      ],
    );
  }
}

/// U4.11：远程域软按钮——布局对齐库内 _CodexSoftButton（Material+InkWell、
/// 圆角 10、h12v8、12.5px w600），并扩展两种状态视觉：
/// - filled：accentSoft 底 + accent 0.35 边 + accent 字（原 FilledButton 主操作）；
/// - 禁用：panelHover 底 + border 边 + textMuted 字，onTap 置空。
/// 本组任务限改本文件（_CodexSoftButton 定义在 ide_shell_chat_composer.dart，
/// 不在本组改动范围），故在库内落同规格私有实现。
class _RemoteSoftButton extends StatelessWidget {
  const _RemoteSoftButton({
    required this.label,
    required this.onTap,
    this.filled = false,
    this.enabled = true,
  });

  final String label;
  final VoidCallback onTap;
  final bool filled;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final bg = enabled
        ? (filled ? colors.accentSoft : colors.panelHover)
        : colors.panelHover;
    final borderColor = !enabled
        ? colors.border
        : filled
        ? colors.accent.withValues(alpha: 0.35)
        : colors.borderStrong;
    final fg = !enabled
        ? colors.textMuted
        : filled
        ? colors.accent
        : colors.textSecondary;
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: borderColor),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: fg,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}

/// A1 悬浮对话窗本体：仅对话（不调工具），可清除重来、可关闭。
/// 走同一供应商/模型经 AgentClient.streamChat 直调（tools=null 纯对话），
/// 不进 Runner/版本/落盘；Agent 在编辑文件时可并行查资料，关闭不影响主对话。
