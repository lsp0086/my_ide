/// 安全审批预设（对齐 DeepSeek Harness permission-presets 三档：
/// read-only / workspace-write / danger-full-access）。
///
/// 预设只做九类审批档位的打包映射；实际判定仍走既有 approval gate /
/// 自动审批规则表 / deny 硬封 / 网络出口策略，预设本身不旁路任何纵深闸门。
library;

/// 三档安全预设。
enum ApprovalPreset {
  /// 只读：除区外只读外，写/删/命令/浏览器/抓取/MCP 一律人工确认，
  /// 电脑操控拒绝。
  readOnly,

  /// 工作区写（默认现状）：工作区内写自动放行，区外写/删除/电脑操控确认，
  /// 命令/浏览器/抓取/MCP/区外读取自动放行。
  workspaceWrite,

  /// 全放开：除不可逆删除外全部自动放行；高危命令/敏感路径/外联仍由
  /// 既有 deny 硬封与出口策略拦截。
  fullAccess,
}

/// 九类审批档位的 prefs 键（与设置页 `_actionRow` 一一对应）。
const kApprovalActionKeys = <String>[
  'approveCreateInside',
  'approveCreateOutside',
  'approveDelete',
  'approveCommand',
  'approveMcp',
  'approveBrowser',
  'approveComputer',
  'approveFetch',
  'approveReadOutside',
];

extension ApprovalPresetX on ApprovalPreset {
  /// 持久化/展示用的档位 id（DSH 同词汇）。
  String get id => switch (this) {
    ApprovalPreset.readOnly => 'read-only',
    ApprovalPreset.workspaceWrite => 'workspace-write',
    ApprovalPreset.fullAccess => 'full-access',
  };

  /// 本预设下九类档位的审批动作（`auto` / `ask` / `deny`）。
  Map<String, String> get actions => switch (this) {
    ApprovalPreset.readOnly => const {
      'approveCreateInside': 'ask',
      'approveCreateOutside': 'deny',
      'approveDelete': 'deny',
      'approveCommand': 'ask',
      'approveMcp': 'ask',
      'approveBrowser': 'ask',
      'approveComputer': 'deny',
      'approveFetch': 'ask',
      'approveReadOutside': 'auto',
    },
    ApprovalPreset.workspaceWrite => const {
      'approveCreateInside': 'auto',
      'approveCreateOutside': 'ask',
      'approveDelete': 'ask',
      'approveCommand': 'auto',
      'approveMcp': 'auto',
      'approveBrowser': 'auto',
      'approveComputer': 'ask',
      'approveFetch': 'auto',
      'approveReadOutside': 'auto',
    },
    ApprovalPreset.fullAccess => const {
      'approveCreateInside': 'auto',
      'approveCreateOutside': 'auto',
      'approveDelete': 'ask', // 不可逆删除仍逐次确认，不随全放开自动放行
      'approveCommand': 'auto',
      'approveMcp': 'auto',
      'approveBrowser': 'auto',
      'approveComputer': 'auto',
      'approveFetch': 'auto',
      'approveReadOutside': 'auto',
    },
  };
}

/// 按当前九档组合反推预设；组合不完整匹配任一档返回 null（=自定义）。
ApprovalPreset? approvalPresetForActions(Map<String, String> current) {
  for (final preset in ApprovalPreset.values) {
    var match = true;
    for (final entry in preset.actions.entries) {
      if (current[entry.key] != entry.value) {
        match = false;
        break;
      }
    }
    if (match) return preset;
  }
  return null;
}

/// 按 id 解析预设；未知/空串返回 null。
ApprovalPreset? approvalPresetById(String? id) {
  for (final preset in ApprovalPreset.values) {
    if (preset.id == id) return preset;
  }
  return null;
}
