part of 'ide_shell.dart';

/// Agent 设置卡片域：_AgentSettingsCard + 状态与开关组
class _AgentSettingsCard extends StatefulWidget {
  const _AgentSettingsCard();

  @override
  State<_AgentSettingsCard> createState() => _AgentSettingsCardState();
}

class _AgentSettingsCardState extends State<_AgentSettingsCard> {
  double _steps = 0;
  // 子 Agent 步数（0 = 不限）：此前 spawn 侧硬编码 6，调研类子任务必挂。
  double _subagentSteps = 0;
  // 子 Agent 权限开关：总开关（默认开）+ 写权限（默认开 = 跟随父级）。
  bool _subagentEnabled = true;
  bool _subagentWriteAllowed = true;
  // 子 Agent token 预算（k；0 = 不限）与时长上限（分钟；0 = 默认 10）：
  // 此前只有常量 20000 与 10 分钟，超预算截断后提示「调高 token 预算」却
  // 无处可调，用户只能拆任务。
  double _subagentBudgetK = 20;
  double _subagentMinutes = 10;
  // 每轮子 Agent 名额 / 电脑操控每轮次数上限（0 = 不限）：此前分别是硬编码
  // 3 与 20，撞上限只能拆轮/改代码。
  double _subagentsPerTurn = 3;
  double _computerOpsPerTurn = 20;
  double _context = 20;
  double _keep = 8;
  double _ratio = 80;
  double _retry = 5;
  double _budget = 0;
  // F4 循环检测阈值（0=关闭）；F5 Lead/Worker 策略 K/M。
  double _loopThreshold = 0;
  double _leadWorkerK = 3;
  double _leadWorkerFailM = 2;
  // 失败熔断阈值（0=关闭，默认不熔断）与模型流超时（秒）。
  double _circuitSameKey = 0;
  double _circuitSameOutput = 0;
  double _circuitGlobal = 0;
  double _idleTimeout = 45;
  // 模型首包（连接+响应头）超时：默认 60s，可调；旧版硬编码 15s。
  double _connectTimeout = 60;

  /// 单次回复输出上限（tokens）：0 = 不设置（按服务端默认，多为 4096）。
  double _maxOutputTokens = 0;
  late String _createInside;
  late String _createOutside;
  late String _delete;
  late String _command;
  late String _mcp;
  late String _browser;
  late String _computer;
  late String _fetch;
  late String _readOutside;
  bool _secondReview = false;
  // F2 动作级 LLM 安全分析器（默认关）+ 可配清单初始值。
  bool _securityAnalyzer = false;
  // B3 LLM 风险评分动态确认（默认关）。
  bool _llmRiskScoring = false;
  // 静态模糊命令 LLM 后台分类兜底（默认关）。
  bool _llmScoringUncertain = false;
  late final String _securityToolsList;
  bool _telemetry = false;
  bool _gitAutoCommit = false;
  bool _gitPushBeforeRisky = false;
  bool _worktreeIsolate = false;
  // D8：AI 编辑自动快照总开关初始值（默认开）。
  bool _checkpointAuto = true;
  // 外部改动自动记录（拖入/删除/外部编辑器/命令行），默认开。
  bool _checkpointAutoExternal = true;
  // D4：自动审批总开关（默认开）。关闭后审批门禁把所有 auto 档写/
  // 副作用操作降回人工确认（ApprovalGate.shouldProceed）。
  bool _autoApprove = true;
  // 全部允许（绕过审批）总闸：开启后 shouldProceed 一律直放，下列档位
  // 与总开关全部变灰禁用（ApprovalGate.bypassAllApproval）。默认关；
  // 开启前弹风险提示（等价完全访问），用户确认后才落盘。
  bool _bypassAll = false;
  // B1：Watch 模式开关初始值（默认关，保存后 _syncWatchMode 即时生效）。
  bool _watchMode = false;
  // T-QUEUE：运行中发送模式（queue=排队发送默认 / interrupt=立即打断）。
  String _queueMode = 'queue';
  double _worktreeThreshold = 10;
  // B9：自定义压缩摘要指令初始值（空=默认要求块）。
  String _compactPrompt = '';
  // I4：本地桌面通知开关初始值（默认关）。
  bool _notifyDesktop = false;
  // I6：SearXNG 地址初始值（空=未配置，不注册 web_search 工具）。
  String _searxngUrl = '';
  // 规则1 #16：Docker 沙箱镜像（设置优先，env/内置默认兜底）。
  String _dockerImage = '';
  // A5-2：压缩摘要指令走 400ms 尾随防抖（对照 provider_settings_card
  // F6 口径）——此前 onChanged 每键直写 setAgentCompactPrompt（串行写
  // 队列落盘 + 全局 notify + 2000 rune 裁剪），连续输入逐键全量副作用。
  // 文本输入无法感知"输入结束"，防抖是此处合适数径；滑杆场景见 _AgentSlider
  // 的 onChangeEnd 注释。dispose 取消挂起 Timer 防离页后写盘。
  final TextEditingController _compactCtrl = TextEditingController();
  Timer? _compactDebounce;

  void _scheduleCompactPersist(String v) {
    _compactPrompt = v;
    _compactDebounce?.cancel();
    _compactDebounce = Timer(const Duration(milliseconds: 400), () {
      SettingsStore.instance.setAgentCompactPrompt(_compactPrompt);
    });
  }

  @override
  void dispose() {
    // A5-2：离页取消挂起写入并回收 controller。
    _compactDebounce?.cancel();
    _compactCtrl.dispose();
    super.dispose();
  }

  static const _actions = <(String, String)>[
    ('auto', '自动审核'),
    ('ask', '提问'),
    ('deny', '拒绝'),
  ];

  @override
  void initState() {
    super.initState();
    final settings = SettingsStore.instance;
    _steps = ((settings.getInt('agentMaxSteps') ?? 0).clamp(0, 100)).toDouble();
    _subagentSteps = ((settings.getInt('agentSubagentMaxSteps') ?? 0).clamp(
      0,
      100,
    )).toDouble();
    _subagentEnabled = settings.getBool('agentSubagentEnabled') ?? true;
    _subagentWriteAllowed =
        settings.getBool('agentSubagentWriteAllowed') ?? true;
    final rawSubBudget =
        settings.getInt('agentSubagentTokenBudget') ??
        SubagentRuntime.defaultTokenBudget;
    _subagentBudgetK =
        (rawSubBudget <= 0 ? 0 : (rawSubBudget / 1000).round().clamp(2, 2000))
            .toDouble();
    _subagentMinutes =
        ((settings.getInt('agentSubagentMaxMinutes') ?? 10).clamp(
          1,
          120,
        )).toDouble();
    final rawPerTurn = settings.getInt('agentSubagentsPerTurn') ?? 3;
    _subagentsPerTurn = (rawPerTurn <= 0 ? 0 : rawPerTurn.clamp(1, 20))
        .toDouble();
    final rawCompOps = settings.getInt('agentComputerOpsPerTurn') ?? 20;
    _computerOpsPerTurn = (rawCompOps <= 0 ? 0 : rawCompOps.clamp(1, 200))
        .toDouble();
    _context = ((settings.getInt('agentContextLimit') ?? 20).clamp(
      4,
      100,
    )).toDouble();
    _keep = ((settings.getInt('agentCompactKeep') ?? 8).clamp(
      2,
      20,
    )).toDouble();
    _ratio = ((settings.getInt('agentCompactRatioPct') ?? 80).clamp(
      50,
      95,
    )).toDouble();
    // B9：自定义压缩摘要指令（空=默认要求块）。
    _compactPrompt = settings.agentCompactPrompt ?? '';
    // I4：本地桌面通知开关（键 notifyDesktopEnabled，默认关）。
    _notifyDesktop = settings.notifyDesktopEnabled;
    // I6：SearXNG 地址（空=未配置）。
    _searxngUrl = settings.searxngUrl ?? '';
    _dockerImage = settings.dockerImage ?? '';
    _retry = ((settings.getInt('agentRetryRounds') ?? 5).clamp(
      0,
      20,
    )).toDouble();
    // 0/负数 = 不限制预算（无限），直通 0 档；否则按 k 折算并夹到 2000k。
    final rawBudget = settings.getInt('agentTurnTokenBudget') ?? 0;
    _budget = (rawBudget <= 0 ? 0 : (rawBudget ~/ 1000).clamp(50, 2000))
        .toDouble();
    // F4 循环检测阈值（0=关闭）；F5 Lead/Worker 策略 K/M。
    _loopThreshold = ((settings.getInt('agentLoopDetectThreshold') ?? 0).clamp(
      0,
      20,
    )).toDouble();
    _leadWorkerK = ((settings.getInt('agentLeadWorkerRouteK') ?? 3).clamp(
      1,
      10,
    )).toDouble();
    _leadWorkerFailM = ((settings.getInt('agentLeadWorkerFailM') ?? 2).clamp(
      1,
      10,
    )).toDouble();
    _circuitSameKey = (settings.getInt('agentCircuitSameKeyLimit') ?? 0)
        .clamp(0, 20)
        .toDouble();
    _circuitSameOutput = (settings.getInt('agentCircuitSameOutputLimit') ?? 0)
        .clamp(0, 20)
        .toDouble();
    _circuitGlobal = (settings.getInt('agentCircuitGlobalLimit') ?? 0)
        .clamp(0, 30)
        .toDouble();
    _idleTimeout = (settings.getInt('agentModelIdleTimeoutSec') ?? 45)
        .clamp(5, 600)
        .toDouble();
    _connectTimeout = (settings.getInt('agentModelConnectTimeoutSec') ?? 60)
        .clamp(5, 600)
        .toDouble();
    _maxOutputTokens = (settings.getInt('agentMaxOutputTokens') ?? 0)
        .clamp(0, 32768)
        .toDouble();
    _createInside = settings.getString('approveCreateInside') ?? 'auto';
    _createOutside = settings.getString('approveCreateOutside') ?? 'auto';
    _delete = settings.getString('approveDelete') ?? 'ask';
    _command = settings.getString('approveCommand') ?? 'auto';
    _mcp = settings.getString('approveMcp') ?? 'auto';
    _browser = settings.getString('approveBrowser') ?? 'auto';
    _computer = settings.getString('approveComputer') ?? 'ask';
    _fetch = settings.getString('approveFetch') ?? 'auto';
    _readOutside = settings.getString('approveReadOutside') ?? 'auto';
    _secondReview = settings.getBool('securitySecondReview') == true;
    // F2 动作级安全分析器（默认关）；清单空串=默认外部数据源清单。
    _securityAnalyzer = settings.getBool('agentToolSecurityAnalyzer') == true;
    _llmRiskScoring = settings.getBool('agentLlmRiskScoring') == true;
    _llmScoringUncertain = settings.getBool('agentLlmScoringUncertain') == true;
    _securityToolsList = settings.getString('agentSecurityAnalyzeTools') ?? '';
    _telemetry = settings.getBool('telemetryEnabled') == true;
    _gitAutoCommit = settings.getBool('gitAnchorAutoCommit') == true;
    _gitPushBeforeRisky = settings.getBool('gitPushBeforeRisky') == true;
    _worktreeIsolate = settings.getBool('agentWorktreeAutoIsolate') == true;
    // D8：AI 编辑自动快照（键 checkpointAutoEnabled，默认开）。
    _checkpointAuto = settings.checkpointAutoEnabled;
    // 外部改动自动记录（键 checkpointAutoRecordExternal，默认开）。
    _checkpointAutoExternal = settings.checkpointAutoRecordExternal;
    // D4：自动审批总开关（键 autoApproveEnabled，默认开）。
    _autoApprove = settings.autoApproveEnabled;
    // 全部允许（键 approvalBypassAll，默认关；开启需风险确认）。
    _bypassAll = settings.approvalBypassAll;
    // B1：Watch 模式开关（键 agent.watchMode，默认关）。
    _watchMode = settings.agentWatchMode;
    // T-QUEUE：运行中发送模式（键 chat.queueMode，默认 queue）。
    _queueMode = settings.getString('chat.queueMode') ?? 'queue';
    _worktreeThreshold =
        ((settings.getInt('agentWorktreeFileThreshold') ?? 10).clamp(
          1,
          100,
        )).toDouble();
  }

  /// 当前九档组合（用于反推匹配的安全预设；不匹配任一档即自定义）。
  Map<String, String> get _currentActions => {
    'approveCreateInside': _createInside,
    'approveCreateOutside': _createOutside,
    'approveDelete': _delete,
    'approveCommand': _command,
    'approveMcp': _mcp,
    'approveBrowser': _browser,
    'approveComputer': _computer,
    'approveFetch': _fetch,
    'approveReadOutside': _readOutside,
  };

  /// 批量套用安全预设：把预设映射的九类档位一次写入 prefs 并刷新本地态。
  /// 仅覆盖审批档位；deny 硬封/规则表/出口策略/总闸不被预设旁路。
  Future<void> _applyPreset(ApprovalPreset preset) async {
    final actions = preset.actions;
    for (final entry in actions.entries) {
      await SettingsStore.instance.setString(entry.key, entry.value);
    }
    if (!mounted) return;
    setState(() {
      _createInside = actions['approveCreateInside']!;
      _createOutside = actions['approveCreateOutside']!;
      _delete = actions['approveDelete']!;
      _command = actions['approveCommand']!;
      _mcp = actions['approveMcp']!;
      _browser = actions['approveBrowser']!;
      _computer = actions['approveComputer']!;
      _fetch = actions['approveFetch']!;
      _readOutside = actions['approveReadOutside']!;
    });
  }

  /// 开启「全部允许」前的风险确认：该档等价完全访问，审批环节整体退出，
  /// 误删/误改拦不下来。必须用户显式点"我已知晓，开启"才落盘；
  /// 取消（含点遮罩/ESC）一律保持关闭态。
  Future<bool> _confirmEnableBypassAll() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final colors = IdeColors.of(ctx);
        return AlertDialog(
          backgroundColor: colors.panel,
          title: Text(
            '开启「全部允许」？风险等同于完全访问',
            style: TextStyle(color: colors.textPrimary, fontSize: 15),
          ),
          content: Text(
            '开启后审批环节整体退出：命令、写文件、删除、外联、MCP／浏览器／'
            '电脑操控都不再询问，破坏性命令也会原样执行；'
            '命令侧的门禁（破坏性 denylist、网络出口策略、.my_ide 保护、'
            '轮内次数上限）一并跳过，Chat/Plan 模式与只读/沙箱档位也不再挡命令，'
            '沙箱能力不可用时直接本地执行。\n\n'
            '误删、误改、误推送都拦不下来，只能靠版本回退兜底。'
            '确认要在这台机器上按完全访问使用吗？',
            style: TextStyle(color: colors.textSecondary, fontSize: 13),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('我已知晓，开启'),
            ),
          ],
        );
      },
    );
    return ok == true;
  }

  Future<void> _setAction(String key, String value) async {
    await SettingsStore.instance.setString(key, value);
    // E10：await 落盘期间面板可能已卸载（快速切走设置页），setState
    // 前判活，防 setState after dispose。
    if (!mounted) return;
    setState(() {
      switch (key) {
        case 'approveCreateInside':
          _createInside = value;
          break;
        case 'approveCreateOutside':
          _createOutside = value;
          break;
        case 'approveDelete':
          _delete = value;
          break;
        case 'approveCommand':
          _command = value;
          break;
        case 'approveMcp':
          _mcp = value;
          break;
        case 'approveBrowser':
          _browser = value;
          break;
        case 'approveComputer':
          _computer = value;
          break;
        case 'approveFetch':
          _fetch = value;
          break;
        case 'approveReadOutside':
          _readOutside = value;
          break;
      }
    });
  }

  Widget _actionRow({
    required IdeColors colors,
    required String title,
    required String desc,
    required String value,
    required String settingsKey,
    bool enabled = true,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              color: enabled ? colors.textPrimary : colors.textMuted,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            desc,
            style: TextStyle(
              color: enabled
                  ? colors.textMuted
                  : colors.textMuted.withValues(alpha: 0.6),
              fontSize: 11.5,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            children: [
              // U4.3：审批档位 chip 统一分段样式（_AgentSegChip），
              // 选中映射 value == id 与 _setAction 回调语义不变。
              for (final (id, label) in _actions)
                _AgentSegChip(
                  label: label,
                  selected: value == id,
                  enabled: enabled,
                  onTap: () => _setAction(settingsKey, id),
                ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final t = AppStrings.of(context);
    return _SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Agent 参数',
            style: TextStyle(
              color: colors.textPrimary,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '最大步数 0 = 不限；上下文条数控制历史长度。压缩：超阈值自动摘要旧消息。',
            style: TextStyle(color: colors.textMuted, fontSize: 12),
          ),
          const SizedBox(height: 10),
          _AgentSlider(
            colors: colors,
            title: '最大步数',
            desc: '0 = 不限步数（默认）',
            value: _steps,
            min: 0,
            max: 100,
            onChanged: (v) {
              setState(() => _steps = v);
              SettingsStore.instance.setInt('agentMaxSteps', v.round());
            },
          ),
          // 子 Agent 权限（与主 Agent 的关系：上限永远取自父级，开关只收紧）。
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(
              '启用子 Agent',
              style: TextStyle(color: colors.textPrimary, fontSize: 13),
            ),
            subtitle: Text(
              '关闭后主循环不再提供 spawn_subagent，模型直接自己做（默认开启）',
              style: TextStyle(color: colors.textSecondary, fontSize: 12),
            ),
            value: _subagentEnabled,
            onChanged: (v) async {
              await SettingsStore.instance.setSubagentEnabled(v);
              if (mounted) setState(() => _subagentEnabled = v);
            },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(
              '子 Agent 写权限（跟随父级）',
              style: TextStyle(color: colors.textPrimary, fontSize: 13),
            ),
            subtitle: Text(
              '开 = 与父级同权：父级写档且每笔写仍走父链审批；关 = 强制只读，'
              '父级写档也不许子 Agent 写（权限只能比父级更严）',
              style: TextStyle(color: colors.textSecondary, fontSize: 12),
            ),
            value: _subagentWriteAllowed,
            onChanged: (v) async {
              await SettingsStore.instance.setSubagentWriteAllowed(v);
              if (mounted) setState(() => _subagentWriteAllowed = v);
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '子 Agent 步数',
            desc: '0 = 不限（默认）；此前固定 6 步，调研类子任务常被判「超步数」失败',
            value: _subagentSteps,
            min: 0,
            max: 100,
            onChanged: (v) {
              setState(() => _subagentSteps = v);
              SettingsStore.instance.setInt('agentSubagentMaxSteps', v.round());
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '子 Agent 预算',
            desc: '单个子 Agent token 上限；超限即截断摘要。0 = 不限制（无限）',
            value: _subagentBudgetK,
            min: 0,
            max: 2000,
            suffix: 'k',
            suffixForValue: (v) => v.round() == 0 ? '无限' : '${v.round()}k',
            onChanged: (v) {
              setState(() => _subagentBudgetK = v);
              final k = v.round();
              SettingsStore.instance.setInt(
                'agentSubagentTokenBudget',
                k == 0 ? 0 : k.clamp(2, 2000) * 1000,
              );
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '子 Agent 时长上限',
            desc: '单次派生最长运行分钟数（同步/异步同源）；默认 10 分钟',
            value: _subagentMinutes,
            min: 1,
            max: 120,
            suffix: '分钟',
            onChanged: (v) {
              setState(() => _subagentMinutes = v);
              SettingsStore.instance.setInt(
                'agentSubagentMaxMinutes',
                v.round(),
              );
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '每轮子 Agent 名额',
            desc: '同一轮最多派生几个子 Agent（默认 3）；0 = 不限',
            value: _subagentsPerTurn,
            min: 0,
            max: 20,
            suffixForValue: (v) => v.round() == 0 ? '不限' : '${v.round()}',
            onChanged: (v) {
              setState(() => _subagentsPerTurn = v);
              SettingsStore.instance.setInt('agentSubagentsPerTurn', v.round());
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '电脑操控每轮上限',
            desc: '单轮最多执行几次鼠标/键盘动作（默认 20）；0 = 不限；「全部允许」不计数',
            value: _computerOpsPerTurn,
            min: 0,
            max: 200,
            onChanged: (v) {
              setState(() => _computerOpsPerTurn = v);
              SettingsStore.instance.setInt(
                'agentComputerOpsPerTurn',
                v.round(),
              );
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '上下文消息数',
            desc: '控制历史长度',
            value: _context,
            min: 4,
            max: 100,
            onChanged: (v) {
              setState(() => _context = v);
              SettingsStore.instance.setInt('agentContextLimit', v.round());
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '压缩保留条数',
            desc: '超阈值自动摘要旧消息',
            value: _keep,
            min: 2,
            max: 20,
            onChanged: (v) {
              setState(() => _keep = v);
              SettingsStore.instance.setInt('agentCompactKeep', v.round());
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '压缩阈值',
            desc: '上下文占用超此比例触发压缩',
            value: _ratio,
            min: 50,
            max: 95,
            suffix: '%',
            onChanged: (v) {
              setState(() => _ratio = v);
              SettingsStore.instance.setInt('agentCompactRatioPct', v.round());
            },
          ),
          // B9：自定义压缩摘要指令——非空时替换默认摘要「要求」块
          //（Roo Code custom condensing prompt 口径），留空=默认。
          Padding(
            padding: const EdgeInsets.only(bottom: 6, left: 2),
            child: TextFormField(
              // A5-2：controller + 400ms 防抖，onChanged 仅调度写入；
              // 2000 rune 裁剪仍由 setAgentCompactPrompt 落盘时保留。
              controller: _compactCtrl,
              maxLines: 3,
              style: const TextStyle(fontSize: 11.5),
              // U4.2：接设置域统一输入装饰（此前裸 OutlineInputBorder 默认样式）。
              decoration: _settingsFieldDeco(
                colors,
                hintText: '自定义压缩摘要指令（留空=默认；逐行替换默认摘要要求）',
              ),
              onChanged: _scheduleCompactPersist,
            ),
          ),
          _AgentSlider(
            colors: colors,
            title: '重试轮数',
            desc: '请求非 2xx 时静默重试，全部失败后再报错',
            value: _retry,
            min: 0,
            max: 20,
            onChanged: (v) {
              setState(() => _retry = v);
              SettingsStore.instance.setInt('agentRetryRounds', v.round());
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '单轮 token 预算',
            desc: '超预算自动停止（含子 Agent 用量）；0 = 不限制（无限）',
            value: _budget,
            min: 0,
            max: 2000,
            suffix: 'k',
            // suffixForValue 返回完整标签（含数值）：0 档显示「无限」，
            // 非 0 档显示「Nk」；此前只返回后缀 'k'，前缀数字被丢弃。
            suffixForValue: (v) => v.round() == 0 ? '无限' : '${v.round()}k',
            onChanged: (v) {
              setState(() => _budget = v);
              final k = v.round();
              SettingsStore.instance.setInt(
                'agentTurnTokenBudget',
                k == 0 ? 0 : k.clamp(50, 2000) * 1000,
              );
            },
          ),
          // F4 LLM 循环检测：同指纹连续 N 次熔断本轮（0=关闭）。
          _AgentSlider(
            colors: colors,
            title: '循环检测阈值',
            desc: '相同工具调用连续 N 次即中止本轮防空转（0=关闭）',
            value: _loopThreshold,
            min: 0,
            max: 20,
            onChanged: (v) {
              setState(() => _loopThreshold = v);
              SettingsStore.instance.setInt(
                'agentLoopDetectThreshold',
                v.round(),
              );
            },
          ),
          // 失败熔断：同一工具连续失败 N 次即中止本轮。
          _AgentSlider(
            colors: colors,
            title: '同工具连败熔断',
            desc: '同一工具/参数连续失败 N 次即中止本轮；0 = 关闭（默认）',
            value: _circuitSameKey,
            min: 0,
            max: 20,
            suffix: ' 次',
            onChanged: (v) {
              setState(() => _circuitSameKey = v);
              SettingsStore.instance.setInt(
                'agentCircuitSameKeyLimit',
                v.round(),
              );
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '同输出连败熔断',
            desc: '返回内容与上一次完全相同连续 N 次即中止本轮；0 = 关闭（默认）',
            value: _circuitSameOutput,
            min: 0,
            max: 20,
            suffix: ' 次',
            onChanged: (v) {
              setState(() => _circuitSameOutput = v);
              SettingsStore.instance.setInt(
                'agentCircuitSameOutputLimit',
                v.round(),
              );
            },
          ),
          _AgentSlider(
            colors: colors,
            title: '全局连败熔断',
            desc: '不分工具连续失败 N 次即中止本轮；0 = 关闭（默认）',
            value: _circuitGlobal,
            min: 0,
            max: 30,
            suffix: ' 次',
            onChanged: (v) {
              setState(() => _circuitGlobal = v);
              SettingsStore.instance.setInt(
                'agentCircuitGlobalLimit',
                v.round(),
              );
            },
          ),
          // 模型首包超时：连接+响应头等待上限。推理模型思考阶段首个字节
          // 常在 15s 之后，旧硬编码 15s 每请求都被本地掐断（表现为对话中断）。
          _AgentSlider(
            colors: colors,
            title: '模型首包超时',
            desc: '等到响应头的上限；推理模型首字慢就调高（默认 60s）',
            value: _connectTimeout,
            min: 5,
            max: 600,
            suffix: 's',
            onChanged: (v) {
              setState(() => _connectTimeout = v);
              SettingsStore.instance.setInt(
                'agentModelConnectTimeoutSec',
                v.round(),
              );
            },
          ),
          // 单次回复输出上限：主对话路径此前一律不发 max_tokens，OpenAI 兼容
          // 网关默认 4096，大文件写入/长回答被 length 截断（表现为"说一半就停"）。
          // 0 = 不设置，保持旧行为；调高后三协议按各自字段名透传。
          _AgentSlider(
            colors: colors,
            title: '模型输出上限',
            desc: '单次回复最多多少 tokens；0 = 不设置（按服务端默认，网关多为 4096，'
                '大文件写入被截断时调高）',
            value: _maxOutputTokens,
            min: 0,
            max: 32768,
            suffix: ' tokens',
            onChanged: (v) {
              setState(() => _maxOutputTokens = v);
              SettingsStore.instance.setInt('agentMaxOutputTokens', v.round());
            },
          ),
          // 模型流空闲超时：两次响应间隔上限（整条流不设总时长上限）。
          _AgentSlider(
            colors: colors,
            title: '模型空闲超时',
            desc: '两次响应间隔超过该秒数判超时（默认 45s）',
            value: _idleTimeout,
            min: 5,
            max: 600,
            suffix: 's',
            onChanged: (v) {
              setState(() => _idleTimeout = v);
              SettingsStore.instance.setInt(
                'agentModelIdleTimeoutSec',
                v.round(),
              );
            },
          ),
          // F5 Lead/Worker 策略：K/M（worker 模型在下方角色绑定卡配置）。
          _AgentSlider(
            colors: colors,
            title: 'Worker 降级轮数',
            desc: '连续 K 轮普通执行步后主链路由 worker 模型',
            value: _leadWorkerK,
            min: 1,
            max: 10,
            onChanged: (v) {
              setState(() => _leadWorkerK = v);
              SettingsStore.instance.setInt('agentLeadWorkerRouteK', v.round());
            },
          ),
          _AgentSlider(
            colors: colors,
            title: 'Worker 失败回切轮数',
            desc: 'worker 连续失败 M 轮后回切 lead 模型',
            value: _leadWorkerFailM,
            min: 1,
            max: 10,
            onChanged: (v) {
              setState(() => _leadWorkerFailM = v);
              SettingsStore.instance.setInt('agentLeadWorkerFailM', v.round());
            },
          ),
          // B1：Watch 模式（Aider watch-files 口径）开关——保存即经
          // didChangeDependencies 的 _syncWatchMode 挂/摘 watcher。
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(
              'Watch 模式',
              style: TextStyle(color: colors.textPrimary, fontSize: 13),
            ),
            subtitle: Text(
              '在任意文件注释里写 “// AI! 任务”（触发执行）或 “// AI? 问题”（仅答疑），保存后自动入会话（默认关闭）',
              style: TextStyle(color: colors.textSecondary, fontSize: 12),
            ),
            value: _watchMode,
            onChanged: (v) async {
              await SettingsStore.instance.setAgentWatchMode(v);
              if (mounted) setState(() => _watchMode = v);
            },
          ),
          // T-QUEUE：排队对话模式（Trae 口径）——对话运行中再发送时：
          // 排队发送（默认，本轮结束自动接着发）/ 立即打断（停当前轮立即发）。
          Padding(
            padding: const EdgeInsets.only(bottom: 6, left: 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '运行中发送',
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '对话在途时再次发送的处理方式：排队发送会等本轮结束自动接着发（可取消）；立即打断会停止当前轮并马上发送本条',
                  style: TextStyle(color: colors.textSecondary, fontSize: 12),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    _AgentSegChip(
                      label: '排队发送',
                      selected: _queueMode != 'interrupt',
                      onTap: () async {
                        await SettingsStore.instance.setString(
                          'chat.queueMode',
                          'queue',
                        );
                        if (mounted) setState(() => _queueMode = 'queue');
                      },
                    ),
                    const SizedBox(width: 8),
                    _AgentSegChip(
                      label: '立即打断',
                      selected: _queueMode == 'interrupt',
                      onTap: () async {
                        await SettingsStore.instance.setString(
                          'chat.queueMode',
                          'interrupt',
                        );
                        if (mounted) setState(() => _queueMode = 'interrupt');
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
          // I4：本地桌面通知开关（cron 完成/审批挂起，纯本地无远程服务）。
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(
              t.notifyDesktop,
              style: TextStyle(color: colors.textPrimary, fontSize: 13),
            ),
            subtitle: Text(
              t.notifyDesktopDesc,
              style: TextStyle(color: colors.textSecondary, fontSize: 12),
            ),
            value: _notifyDesktop,
            onChanged: (v) async {
              await SettingsStore.instance.setNotifyDesktopEnabled(v);
              if (mounted) setState(() => _notifyDesktop = v);
            },
          ),
          // I6：SearXNG 搜索地址（可选本地 web_search；空=不注册工具）。
          Padding(
            padding: const EdgeInsets.only(bottom: 6, left: 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t.searxngUrlLabel,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  t.searxngUrlDesc,
                  style: TextStyle(color: colors.textSecondary, fontSize: 12),
                ),
                const SizedBox(height: 6),
                TextFormField(
                  initialValue: _searxngUrl,
                  maxLines: 1,
                  style: const TextStyle(fontSize: 11.5, fontFamily: 'Menlo'),
                  decoration: _settingsFieldDeco(
                    colors,
                    hintText: t.searxngUrlHint,
                  ),
                  onChanged: (v) async {
                    _searxngUrl = v;
                    await SettingsStore.instance.setSearxngUrl(v);
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Divider(height: 1, color: colors.divider),
          const SizedBox(height: 12),
          // 规则1 #16：Docker 沙箱镜像（命令沙箱 docker 档；此前仅
          // DOCKER_IMAGE 环境变量可配，设置 UI 无入口）。
          Padding(
            padding: const EdgeInsets.only(bottom: 6, left: 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t.dockerImageLabel,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  t.dockerImageDesc,
                  style: TextStyle(color: colors.textSecondary, fontSize: 12),
                ),
                const SizedBox(height: 6),
                TextFormField(
                  initialValue: _dockerImage,
                  maxLines: 1,
                  style: const TextStyle(fontSize: 11.5, fontFamily: 'Menlo'),
                  decoration: _settingsFieldDeco(
                    colors,
                    hintText: t.dockerImageHint,
                  ),
                  onChanged: (v) async {
                    _dockerImage = v;
                    await SettingsStore.instance.setDockerImage(v);
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Divider(height: 1, color: colors.divider),
          const SizedBox(height: 12),
          // G2-A Architect 双模型管线：规划模型绑定区（Plan/Review 请求
          // 路由到绑定模型，主链仍用会话模型）。
          const _PlanModelBindingCard(),
          const SizedBox(height: 16),
          Divider(height: 1, color: colors.divider),
          const SizedBox(height: 12),
          Text(
            '操作审批',
            style: TextStyle(
              color: colors.textPrimary,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '控制 Agent 写文件 / 删文件 / 执行命令 / 浏览器 / 抓取 / MCP 时是否自动审核（免弹窗直接执行）或弹窗确认。默认除删除文件外全部自动审核。',
            style: TextStyle(color: colors.textMuted, fontSize: 12),
          ),
          Builder(
            builder: (context) {
              final currentPreset = approvalPresetForActions(_currentActions);
              return Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  spacing: 6,
                  children: [
                    for (final preset in ApprovalPreset.values)
                      _AgentSegChip(
                        label: switch (preset) {
                          ApprovalPreset.readOnly => '只读',
                          ApprovalPreset.workspaceWrite => '工作区写',
                          ApprovalPreset.fullAccess => '全放开',
                        },
                        selected: currentPreset == preset,
                        enabled: !_bypassAll,
                        onTap: () => _applyPreset(preset),
                      ),
                  ],
                ),
              );
            },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(
              '全部允许（绕过审批）',
              style: TextStyle(color: colors.textPrimary, fontSize: 13),
            ),
            subtitle: Text(
              '开启后所有操作直接执行，不再弹窗确认，风险等同完全访问'
              '（开启时会再确认一次）；下方审批档位与总开关一并禁用。',
              style: TextStyle(color: colors.textSecondary, fontSize: 12),
            ),
            value: _bypassAll,
            onChanged: (v) async {
              // 开启必先过风险确认；取消则保持关闭态，不落盘。
              if (v && !await _confirmEnableBypassAll()) return;
              await SettingsStore.instance.setApprovalBypassAll(v);
              if (mounted) setState(() => _bypassAll = v);
            },
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(
              '自动审批总开关',
              style: TextStyle(
                color: _bypassAll ? colors.textMuted : colors.textPrimary,
                fontSize: 13,
              ),
            ),
            subtitle: Text(
              '关闭后，下列各档位的自动放行全部失效，写操作/命令等一律转人工确认（默认开启）',
              style: TextStyle(
                color: _bypassAll ? colors.textMuted : colors.textSecondary,
                fontSize: 12,
              ),
            ),
            value: _autoApprove,
            onChanged: _bypassAll
                ? null
                : (v) async {
                    await SettingsStore.instance.setAutoApproveEnabled(v);
                    if (mounted) setState(() => _autoApprove = v);
                  },
          ),
          _actionRow(
            colors: colors,
            title: '增加文件 · 本目录',
            desc: '工作区内新建/写入/编辑',
            value: _createInside,
            settingsKey: 'approveCreateInside',
            enabled: !_bypassAll,
          ),
          _actionRow(
            colors: colors,
            title: '增加文件 · 其余',
            desc: '工作区外或敏感路径',
            value: _createOutside,
            settingsKey: 'approveCreateOutside',
            enabled: !_bypassAll,
          ),
          _actionRow(
            colors: colors,
            title: '删除文件',
            desc: 'delete_file 工具',
            value: _delete,
            settingsKey: 'approveDelete',
            enabled: !_bypassAll,
          ),
          _actionRow(
            colors: colors,
            title: '执行命令',
            desc: 'run_command；高危命令仍会直接拒绝',
            value: _command,
            settingsKey: 'approveCommand',
            enabled: !_bypassAll,
          ),
          _actionRow(
            colors: colors,
            title: '浏览器操作',
            desc: 'browser_open/eval/click/fill/reload/switch',
            value: _browser,
            settingsKey: 'approveBrowser',
            enabled: !_bypassAll,
          ),
          _actionRow(
            colors: colors,
            title: '操作电脑',
            desc:
                'computer_screenshot/click/move/drag/scroll/press/type/open；系统级动作默认逐次确认',
            value: _computer,
            settingsKey: 'approveComputer',
            enabled: !_bypassAll,
          ),
          _actionRow(
            colors: colors,
            title: '抓取网页',
            desc: 'fetch_url 外链抓取；私网默认拒',
            value: _fetch,
            settingsKey: 'approveFetch',
            enabled: !_bypassAll,
          ),
          _actionRow(
            colors: colors,
            title: '读取区外文件',
            desc: '工作区外 read_file/list_files；敏感路径仍强制确认',
            value: _readOutside,
            settingsKey: 'approveReadOutside',
            enabled: !_bypassAll,
          ),
          _actionRow(
            colors: colors,
            title: 'MCP 工具',
            desc: 'mcp__*；参数命中区外/敏感路径时直接拒绝',
            value: _mcp,
            settingsKey: 'approveMcp',
            enabled: !_bypassAll,
          ),
          // A8（Cline auto-approve 对齐）：档位全部为自动审核时提示回滚可用。
          // 旁路全部允许时档位被禁用，该提示不适用。
          if (!_bypassAll &&
              agentApprovalAllAuto([
                _createInside,
                _createOutside,
                _delete,
                _command,
                _browser,
                _computer,
                _fetch,
                _readOutside,
                _mcp,
              ]))
            AgentFullAutoHint(colors: colors),
          const SizedBox(height: 12),
          IgnorePointer(
            ignoring: _bypassAll,
            child: Opacity(
              opacity: _bypassAll ? 0.5 : 1,
              child: const _AutoApprovalRulesEditor(),
            ),
          ),
          const SizedBox(height: 12),
          _SwitchToggles(
            colors: colors,
            secondReview: _secondReview,
            securityAnalyzer: _securityAnalyzer,
            llmRiskScoring: _llmRiskScoring,
            llmScoringUncertain: _llmScoringUncertain,
            securityToolsList: _securityToolsList,
            telemetry: _telemetry,
            gitAutoCommit: _gitAutoCommit,
            gitPushBeforeRisky: _gitPushBeforeRisky,
            worktreeIsolate: _worktreeIsolate,
            worktreeThreshold: _worktreeThreshold,
            checkpointAuto: _checkpointAuto,
            checkpointAutoExternal: _checkpointAutoExternal,
            onChanged: (key, value) async {
              switch (key) {
                case 'securitySecondReview':
                  await SettingsStore.instance.setBool(key, value);
                  if (mounted) setState(() => _secondReview = value);
                  break;
                case 'agentToolSecurityAnalyzer':
                  await SettingsStore.instance.setBool(key, value);
                  if (mounted) setState(() => _securityAnalyzer = value);
                  break;
                case 'agentLlmRiskScoring':
                  await SettingsStore.instance.setBool(key, value);
                  if (mounted) setState(() => _llmRiskScoring = value);
                  break;
                case 'agentLlmScoringUncertain':
                  await SettingsStore.instance.setBool(key, value);
                  if (mounted) setState(() => _llmScoringUncertain = value);
                  break;
                case 'telemetryEnabled':
                  await SettingsStore.instance.setBool(key, value);
                  if (mounted) setState(() => _telemetry = value);
                  break;
                case 'gitAnchorAutoCommit':
                  await SettingsStore.instance.setBool(key, value);
                  if (mounted) setState(() => _gitAutoCommit = value);
                  break;
                case 'gitPushBeforeRisky':
                  await SettingsStore.instance.setBool(key, value);
                  if (mounted) {
                    setState(() => _gitPushBeforeRisky = value);
                  }
                  break;
                case 'agentWorktreeAutoIsolate':
                  await SettingsStore.instance.setBool(key, value);
                  if (mounted) setState(() => _worktreeIsolate = value);
                  break;
                case 'checkpointAutoEnabled':
                  // D8：走专用 setter（同键同默认，关闭后 AI 写链不再落
                  // ai-edit-step / 轮末 ai-edit 节点，写盘本身不受影响）。
                  await SettingsStore.instance.setCheckpointAutoEnabled(value);
                  if (mounted) setState(() => _checkpointAuto = value);
                  break;
                case 'checkpointAutoRecordExternal':
                  await SettingsStore.instance.setCheckpointAutoRecordExternal(
                    value,
                  );
                  if (mounted) setState(() => _checkpointAutoExternal = value);
                  break;
              }
            },
            onThresholdChanged: (v) {
              setState(() => _worktreeThreshold = v);
              SettingsStore.instance.setInt(
                'agentWorktreeFileThreshold',
                v.round(),
              );
            },
            onSecurityToolsChanged: (v) {
              // F2：清单空=默认外部数据源清单（fetch/browser/read）。
              SettingsStore.instance.setString('agentSecurityAnalyzeTools', v);
            },
          ),
        ],
      ),
    );
  }
}

/// 新增开关组：高危二次复核 / 本地遥测 / git 锚点 / worktree 隔离。
/// 全部默认关闭（影子仓默认开启、无开关），失败不阻断主流程。
class _SwitchToggles extends StatelessWidget {
  const _SwitchToggles({
    required this.colors,
    required this.secondReview,
    required this.securityAnalyzer,
    required this.llmRiskScoring,
    required this.llmScoringUncertain,
    required this.securityToolsList,
    required this.telemetry,
    required this.gitAutoCommit,
    required this.gitPushBeforeRisky,
    required this.worktreeIsolate,
    required this.worktreeThreshold,
    required this.checkpointAuto,
    required this.checkpointAutoExternal,
    required this.onChanged,
    required this.onThresholdChanged,
    required this.onSecurityToolsChanged,
  });

  final IdeColors colors;
  final bool secondReview;

  /// F2 动作级 LLM 安全分析器（默认关）+ 可配工具清单初始值。
  final bool securityAnalyzer;

  /// B3 LLM 风险评分动态确认（默认关）。
  final bool llmRiskScoring;

  /// 静态模糊命令 LLM 后台分类兜底（默认关）。
  final bool llmScoringUncertain;
  final String securityToolsList;
  final ValueChanged<String> onSecurityToolsChanged;
  final bool telemetry;
  final bool gitAutoCommit;
  final bool gitPushBeforeRisky;
  final bool worktreeIsolate;
  final double worktreeThreshold;

  /// D8：AI 编辑自动快照总开关初始值（默认开）。
  final bool checkpointAuto;

  /// 外部改动自动记录初始值（默认开，键 checkpointAutoRecordExternal）。
  final bool checkpointAutoExternal;
  final Future<void> Function(String key, bool value) onChanged;
  final ValueChanged<double> onThresholdChanged;

  Widget _row(String title, String desc, bool value, String key) {
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      // U4.3：行标题/副标题接主题色（此前裸默认字色随主题漂移）。
      title: Text(
        title,
        style: TextStyle(color: colors.textPrimary, fontSize: 13),
      ),
      subtitle: Text(
        desc,
        style: TextStyle(color: colors.textSecondary, fontSize: 12),
      ),
      value: value,
      onChanged: (v) => onChanged(key, v),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 16),
        Divider(height: 1, color: colors.divider),
        const SizedBox(height: 12),
        Text(
          '安全与备份',
          style: TextStyle(
            color: colors.textPrimary,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        _row(
          '高危二次复核',
          '高危命令强制弹窗确认（默认关闭）',
          secondReview,
          'securitySecondReview',
        ),
        // F2 动作级 LLM 安全分析器：外部数据源工具输出进入下一轮前置险，
        // risky 走既有"高危二次复核"提级链（写/命令转人工确认）。
        _row(
          '工具输出安全分析',
          'LLM 分类外部数据（fetch/browser/read）输出，疑似提示注入即要求人工复核（默认关闭）',
          securityAnalyzer,
          'agentToolSecurityAnalyzer',
        ),
        // B3 LLM 风险评分动态确认：auto 直放前轻量 LLM 风险分析，
        // 高风险/评分不可用（无 Key/超时）fail-closed 转人工。
        _row(
          'LLM 风险评分',
          '自动放行前 LLM 评估操作风险，高风险或评分不可用时转人工确认（默认关闭）',
          llmRiskScoring,
          'agentLlmRiskScoring',
        ),
        // 静态模糊命令兜底：规则层无法定性的命令（非只读白名单、非明确高危）
        // 后台交 LLM 判类型，判为高危/不可用转人工；不影响明确只读命令。
        _row(
          '模糊命令 LLM 分类',
          '规则无法定性的命令自动放行前交 LLM 判类型，高危或不可用时转人工（默认关闭）',
          llmScoringUncertain,
          'agentLlmScoringUncertain',
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 6, left: 2),
          child: TextFormField(
            initialValue: securityToolsList,
            maxLines: 1,
            style: const TextStyle(fontSize: 11.5, fontFamily: 'Menlo'),
            decoration: InputDecoration(
              isDense: true,
              hintText: '分析工具清单（逗号分隔，留空=默认 fetch/browser/read）',
              hintStyle: TextStyle(color: colors.textMuted, fontSize: 11),
              border: const OutlineInputBorder(),
            ),
            onChanged: onSecurityToolsChanged,
          ),
        ),
        _row(
          '本地遥测',
          '仅本地落盘 .my_ide/logs/telemetry.log，不做远端上报（默认关闭）',
          telemetry,
          'telemetryEnabled',
        ),
        // D8：AI 编辑自动快照总开关（与 CheckpointStore.autoCheckpointEnabled
        // 同键 checkpointAutoEnabled）。关闭只停自动节点，写盘照常。
        _row(
          'AI 编辑自动快照',
          '每次 AI 写盘落一条可回退版本节点（默认开启）；关闭后写盘仍正常，只是不再自动记版本',
          checkpointAuto,
          'checkpointAutoEnabled',
        ),
        // 外部改动自动记录（拖入/删除/外部编辑器/命令行）：git 式，谁改的
        // 都记，不需要手动去版本面板点「记录」。
        _row(
          '外部改动自动记录',
          '拖入、删除、新建、外部编辑器或命令行改动在 2 秒静默后自动落一条版本节点（默认开启）；关闭后这类改动只停在「未记录变更」清单里等手动记录',
          checkpointAutoExternal,
          'checkpointAutoRecordExternal',
        ),
        _row(
          'git 锚点自动 commit',
          '版本落盘后顺手 git commit（默认关闭）',
          gitAutoCommit,
          'gitAnchorAutoCommit',
        ),
        _row(
          '高风险前 push',
          '回退/恢复前先 git push（默认关闭）',
          gitPushBeforeRisky,
          'gitPushBeforeRisky',
        ),
        _row(
          'worktree 自动隔离',
          '大改动前建 backup 分支（默认关闭）',
          worktreeIsolate,
          'agentWorktreeAutoIsolate',
        ),
        _AgentSlider(
          colors: colors,
          title: '隔离触发文件数',
          desc: '单轮改动文件数达阈值且开启隔离时建备份分支（1~100）',
          value: worktreeThreshold,
          min: 1,
          max: 100,
          onChanged: onThresholdChanged,
        ),
      ],
    );
  }
}

/// G2-A Architect 双模型管线（Aider architect/editor 双模型、Continue
/// model-roles 口径，https://aider.chat/docs/usage/modes.html 、
/// https://docs.continue.dev/customize/model-roles/00-intro）：
/// 按角色档配置"规划模型"——Plan/Review 阶段请求路由到绑定模型，主链
/// 仍用会话模型。落盘 agentProfileBindings JSON 的 planProviderId/
/// planModelId；下拉留空 = 沿用会话模型（不写键，行为与旧版一致）。
class _PlanModelBindingCard extends StatefulWidget {
  const _PlanModelBindingCard();

  @override
  State<_PlanModelBindingCard> createState() => _PlanModelBindingCardState();
}

class _PlanModelBindingCardState extends State<_PlanModelBindingCard> {
  /// 留空哨兵：'' = 沿用会话模型（真实 id 不可能为空串）。
  static const _followSession = '';

  late String _profileId;
  late String _planProviderId;
  late String _planModelId;
  // F5 Lead/Worker：worker 模型绑定下拉状态（留空 = 不启用 worker）。
  late String _workerProviderId;
  late String _workerModelId;
  // B3：editor 模型绑定下拉状态（留空 = 执行跳沿用会话/主绑定）。
  late String _editorProviderId;
  late String _editorModelId;
  List<({String id, String name})> _providers = const [];
  List<AiModelOption> _providerModels = const [];
  List<AiModelOption> _workerProviderModels = const [];
  List<AiModelOption> _editorProviderModels = const [];

  @override
  void initState() {
    super.initState();
    _profileId = AgentProfiles.builtin.first.id;
    _planProviderId = _followSession;
    _planModelId = _followSession;
    _workerProviderId = _followSession;
    _workerModelId = _followSession;
    _editorProviderId = _followSession;
    _editorModelId = _followSession;
    _reload();
  }

  void _reload() {
    final settings = SettingsStore.instance;
    final bindings = AgentProfiles.parseBindings(
      settings.getString('agentProfileBindings'),
    );
    final binding = bindings[_profileId];
    _planProviderId = (binding?.planProviderId ?? '').isEmpty
        ? _followSession
        : binding!.planProviderId!;
    _planModelId = (binding?.planModelId ?? '').isEmpty
        ? _followSession
        : binding!.planModelId!;
    _workerProviderId = (binding?.workerProviderId ?? '').isEmpty
        ? _followSession
        : binding!.workerProviderId!;
    _workerModelId = (binding?.workerModelId ?? '').isEmpty
        ? _followSession
        : binding!.workerModelId!;
    _editorProviderId = (binding?.editorProviderId ?? '').isEmpty
        ? _followSession
        : binding!.editorProviderId!;
    _editorModelId = (binding?.editorModelId ?? '').isEmpty
        ? _followSession
        : binding!.editorModelId!;
    _refreshProviderModels();
  }

  /// 只刷新供应商/模型下拉数据源（不改已选值）——供应商切换时已选
  /// 值由 onChanged 控制，盘上旧值不得回灌。
  void _refreshProviderModels() {
    try {
      final providers = SettingsStore.instance.providersRaw
          .map((e) => AiProviderConfig.fromJson(e))
          .toList();
      _providers = [for (final p in providers) (id: p.id, name: p.name)];
      _providerModels = providers
          .where((p) => p.id == _planProviderId)
          .expand((p) => p.models.where((m) => m.enabled))
          .toList();
      _workerProviderModels = providers
          .where((p) => p.id == _workerProviderId)
          .expand((p) => p.models.where((m) => m.enabled))
          .toList();
      _editorProviderModels = providers
          .where((p) => p.id == _editorProviderId)
          .expand((p) => p.models.where((m) => m.enabled))
          .toList();
    } catch (_) {
      _providers = const [];
      _providerModels = const [];
      _workerProviderModels = const [];
      _editorProviderModels = const [];
    }
  }

  /// 把当前下拉选择写回 agentProfileBindings JSON：保留该 profile 已有
  /// 的主绑定/fallback/fallbacks 键，覆盖 plan/worker/editor 六键（F5/B3）；
  /// 六键皆空即整体移除键（与"留空=沿用会话模型"语义一致）。
  Future<void> _persist() async {
    final settings = SettingsStore.instance;
    final bindings = AgentProfiles.parseBindings(
      settings.getString('agentProfileBindings'),
    );
    final old = bindings[_profileId];
    final planEmpty =
        _planProviderId == _followSession && _planModelId == _followSession;
    final workerEmpty =
        _workerProviderId == _followSession && _workerModelId == _followSession;
    final editorEmpty =
        _editorProviderId == _followSession && _editorModelId == _followSession;
    if (planEmpty && workerEmpty && editorEmpty) {
      if (old == null) return;
      bindings.remove(_profileId);
    } else {
      bindings[_profileId] = AgentProfileBinding(
        providerId: old?.providerId,
        modelId: old?.modelId,
        fallback: old?.fallback,
        fallbacks: old?.fallbacks ?? const [],
        planProviderId: planEmpty ? null : _planProviderId,
        planModelId: planEmpty ? null : _planModelId,
        workerProviderId: workerEmpty ? null : _workerProviderId,
        workerModelId: workerEmpty ? null : _workerModelId,
        editorProviderId: editorEmpty ? null : _editorProviderId,
        editorModelId: editorEmpty ? null : _editorModelId,
      );
    }
    await settings.setString(
      'agentProfileBindings',
      jsonEncode({for (final e in bindings.entries) e.key: e.value.toJson()}),
    );
  }

  Widget _dropdown({
    required IdeColors colors,
    required String value,
    required List<DropdownMenuItem<String>> items,
    required ValueChanged<String?>? onChanged,
  }) {
    return DropdownButtonHideUnderline(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: colors.panelHover,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: colors.border),
        ),
        child: DropdownButton<String>(
          value: value,
          dropdownColor: colors.panelElevated,
          isDense: true,
          style: TextStyle(color: colors.textPrimary, fontSize: 12),
          icon: Icon(
            Icons.expand_more_rounded,
            size: 16,
            color: colors.textMuted,
          ),
          items: items,
          onChanged: onChanged,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '规划模型绑定',
          style: TextStyle(
            color: colors.textPrimary,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'Plan/Review 阶段请求改用此模型（Architect 双模型管线）；主链仍用会话模型。'
          'Worker 模型启用 Lead/Worker 分工：连续普通执行步后主链路由 worker，失败/关键动作回切 lead。留空 = 沿用会话模型。',
          style: TextStyle(color: colors.textMuted, fontSize: 12),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _dropdown(
              colors: colors,
              value: _profileId,
              items: [
                // B8：自定义档（.my_ide/agents/*.yaml，每轮轮首重载注册）
                // 与内置档同列，可为其绑定模型；档位文件被删时 byId 落空，
                // 绑定配置保留无害。
                for (final p in AgentProfiles.all)
                  DropdownMenuItem(value: p.id, child: Text('角色：${p.label}')),
              ],
              onChanged: (v) {
                if (v == null) return;
                setState(() {
                  _profileId = v;
                  _reload();
                });
              },
            ),
            _dropdown(
              colors: colors,
              value: _providers.any((p) => p.id == _planProviderId)
                  ? _planProviderId
                  : _followSession,
              items: [
                const DropdownMenuItem(
                  value: _followSession,
                  child: Text('规划供应商：沿用会话'),
                ),
                for (final p in _providers)
                  DropdownMenuItem(value: p.id, child: Text('规划供应商：${p.name}')),
              ],
              onChanged: (v) {
                setState(() {
                  _planProviderId = v ?? _followSession;
                  // 换供应商即清模型绑定，回到"沿用会话模型"，避免
                  // 跨供应商残留无效模型 id。
                  _planModelId = _followSession;
                  _refreshProviderModels();
                });
                // ignore: discarded_futures
                _persist();
              },
            ),
            _dropdown(
              colors: colors,
              value: _providerModels.any((m) => m.id == _planModelId)
                  ? _planModelId
                  : _followSession,
              items: [
                const DropdownMenuItem(
                  value: _followSession,
                  child: Text('规划模型：沿用会话'),
                ),
                for (final m in _providerModels)
                  DropdownMenuItem(
                    value: m.id,
                    child: Text('规划模型：${m.displayName ?? m.id}'),
                  ),
              ],
              onChanged: _planProviderId == _followSession
                  ? null
                  : (v) {
                      setState(() => _planModelId = v ?? _followSession);
                      // ignore: discarded_futures
                      _persist();
                    },
            ),
            // F5 Lead/Worker：worker 供应商/模型下拉（留空 = 不启用 worker）。
            _dropdown(
              colors: colors,
              value: _providers.any((p) => p.id == _workerProviderId)
                  ? _workerProviderId
                  : _followSession,
              items: [
                const DropdownMenuItem(
                  value: _followSession,
                  child: Text('Worker 供应商：不启用'),
                ),
                for (final p in _providers)
                  DropdownMenuItem(
                    value: p.id,
                    child: Text('Worker 供应商：${p.name}'),
                  ),
              ],
              onChanged: (v) {
                setState(() {
                  _workerProviderId = v ?? _followSession;
                  // 换供应商即清模型绑定，回到"不启用 worker"，避免
                  // 跨供应商残留无效模型 id。
                  _workerModelId = _followSession;
                  _refreshProviderModels();
                });
                // ignore: discarded_futures
                _persist();
              },
            ),
            _dropdown(
              colors: colors,
              value: _workerProviderModels.any((m) => m.id == _workerModelId)
                  ? _workerModelId
                  : _followSession,
              items: [
                const DropdownMenuItem(
                  value: _followSession,
                  child: Text('Worker 模型：不启用'),
                ),
                for (final m in _workerProviderModels)
                  DropdownMenuItem(
                    value: m.id,
                    child: Text('Worker 模型：${m.displayName ?? m.id}'),
                  ),
              ],
              onChanged: _workerProviderId == _followSession
                  ? null
                  : (v) {
                      setState(() => _workerModelId = v ?? _followSession);
                      // ignore: discarded_futures
                      _persist();
                    },
            ),
            // B3：editor 供应商/模型下拉（留空 = 执行跳沿用会话/主绑定）。
            _dropdown(
              colors: colors,
              value: _providers.any((p) => p.id == _editorProviderId)
                  ? _editorProviderId
                  : _followSession,
              items: [
                const DropdownMenuItem(
                  value: _followSession,
                  child: Text('Editor 供应商：沿用会话'),
                ),
                for (final p in _providers)
                  DropdownMenuItem(
                    value: p.id,
                    child: Text('Editor 供应商：${p.name}'),
                  ),
              ],
              onChanged: (v) {
                setState(() {
                  _editorProviderId = v ?? _followSession;
                  // 换供应商即清模型绑定，回到"沿用会话模型"，避免
                  // 跨供应商残留无效模型 id。
                  _editorModelId = _followSession;
                  _refreshProviderModels();
                });
                // ignore: discarded_futures
                _persist();
              },
            ),
            _dropdown(
              colors: colors,
              value: _editorProviderModels.any((m) => m.id == _editorModelId)
                  ? _editorModelId
                  : _followSession,
              items: [
                const DropdownMenuItem(
                  value: _followSession,
                  child: Text('Editor 模型：沿用会话'),
                ),
                for (final m in _editorProviderModels)
                  DropdownMenuItem(
                    value: m.id,
                    child: Text('Editor 模型：${m.displayName ?? m.id}'),
                  ),
              ],
              onChanged: _editorProviderId == _followSession
                  ? null
                  : (v) {
                      setState(() => _editorModelId = v ?? _followSession);
                      // ignore: discarded_futures
                      _persist();
                    },
            ),
          ],
        ),
      ],
    );
  }
}

/// A8（Cline auto-approve 对齐）：操作审批档位是否全部为自动审核。
/// 任一档位为 ask/deny 即 false；空档位集不算全自动（防空集误判）。
/// 用于设置界面在"全自动档"下提示回滚可用性，纯函数便于回归测试。
