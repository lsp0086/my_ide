part 'agent_tool_schemas_core.dart';
part 'agent_tool_schemas_write.dart';
part 'agent_tool_schemas_exec.dart';
part 'agent_tool_schemas_browser.dart';
part 'agent_tool_schemas_browser_interact.dart';
part 'agent_tool_schemas_computer.dart';
part 'agent_tool_schemas_search.dart';

/// Agent 工具 schema 单一来源。
/// 项目内所有工具定义只在这里维护，禁止在 Runner / Client / 子 Agent 里再手写第二份。
/// - 主循环用 [base] + MCP 工具
/// - 子 Agent 用 [readOnly]（只读子集）
/// - AgentClient 已无 buildTools，真源唯一在 AgentToolSchemas.base()
class AgentToolSchemas {
  /// 子 Agent 允许的只读工具名。
  /// R13R2：browser_screenshot 回退——截图落盘 tmp 无写语义但占磁盘/需 Chrome，
  /// 此前只读集含 screenshot，子 Agent 并行截图可撑爆 myide-shots（20张轮转但
  /// 高频并发仍抖动）。回退为仅主循环可用，子 Agent 经 blockedTools 拒绝。
  static const readOnlyNames = <String>{
    'read_file',
    'list_files',
    'search_text',
    'read_media',
    'get_diagnostics',
    'load_skill',
    // B5：本地 skill 评测（只读档：读 .my_ide/evals 用例离线打分，落盘仅
    // .last_results.json 有界存档，同 storage_export artifacts 先例）。
    'run_evals',
    'git_status',
    'git_diff',
    'git_preflight',
    'git_blame',
    'fetch_url',
    'browser_read',
    'browser_snapshot',
    // C1：元素 computed 样式摘要（纯读侧，Runtime.evaluate 只读脚本）。
    'browser_css',
    'browser_wait',
    'browser_wait_network_idle',
    'browser_pdf',
    'browser_console',
    'browser_network',
    'browser_status',
    'browser_targets',
    'browser_frames',
    // B6/B10：性能指标 / mhtml 存档（纯读侧排查）。
    // B7 browser_trace 不在此表：起采集/落盘有副作用（走审批/串行），
    // 子 Agent 只读预算内不得触发写入通道。
    'browser_metrics',
    'browser_mhtml',
    // F1：测试断言（visible/text/value/exists 探针，纯读侧无页面写入，
    // 断言失败也只读）。
    'browser_assert',
    // G1/G3/G4：覆盖率采集/堆快照对比/登录态导出——只读观测口径
    // （无页面状态写入；采集有性能开销，export 仅落 .my_ide/artifacts
    // 有界产物，同 pdf/mhtml 落盘先例）。browser_storage_import 不在此表：
    // 整体改写 cookie/storage 归写通道人审。
    'browser_coverage',
    'browser_heap_diff',
    'browser_storage_export',
    'mcp_list_resources',
    'mcp_read_resource',
    'mcp_list_prompts',
    'mcp_get_prompt',
    'repo_map',
    'semantic_search',
    'lsp_definition',
    'lsp_references',
  };

  /// 主循环全量基础 schema（不含 MCP，MCP 由 Runner 动态追加）。
  /// 主循环工具 schema：按域分组委派到 agent_tool_schemas_* part。
  /// I6：web_search 仅在设置配置 searxngUrl（[webSearchEnabled] 置位）后
  /// 注册；未配置不注入 schema，模型不可见。
  static bool webSearchEnabled = false;

  /// 子 Agent 总开关（设置 → Agent → 「启用子 Agent」，默认开）。
  /// 关掉后主循环 schema 里不再有 spawn_subagent：模型看不见就不会去派，
  /// 也就不会每轮浪费一步去撞"已禁用"的拒绝结果。执行侧仍留同一判据兜底
  /// （旧会话/直接调 registry 的路径）。
  static bool subagentEnabled = true;

  static List<Map<String, dynamic>> base() {
    final all = <Map<String, dynamic>>[
      ..._schemaGroupCore(),
      ..._schemaGroupWrite(),
      ..._schemaGroupExec(),
      ..._schemaGroupBrowser(),
      ..._schemaGroupBrowserInteract(),
      ..._schemaGroupComputer(),
      if (webSearchEnabled) ..._schemaGroupSearch(),
    ];
    if (subagentEnabled) return all;
    return all
        .where((t) {
          final fn = t['function'] as Map<String, dynamic>?;
          return '${fn?['name'] ?? ''}' != 'spawn_subagent';
        })
        .toList(growable: false);
  }

  /// 只读子集，供子 Agent 使用。从 [base] 按名过滤，保证参数与主循环一致。
  static List<Map<String, dynamic>> readOnly() {
    final all = base();
    return all
        .where((t) {
          final fn = t['function'] as Map<String, dynamic>?;
          final name = '${fn?['name'] ?? ''}';
          return readOnlyNames.contains(name);
        })
        .toList(growable: false);
  }

  static bool isReadOnly(String name) => readOnlyNames.contains(name);

  /// B1：写档子 Agent 允许的文件写工具集（mode='write'）。
  /// 不含 run_command/terminal/browser 写/computer——写面最小化；
  /// 每笔写经父循环注册表守卫链执行（八档审批 + 写串行锁 + 档位
  /// 白名单/fileRegex 照常生效），不旁路。
  static const writeSubagentNames = <String>{
    'write_file',
    'edit_file',
    'apply_patch',
    'delete_file',
    'move_file',
    'copy_file',
    'make_dir',
  };

  /// B1：写档子 Agent 的写工具 schema（从 [base] 按名过滤，参数与主循环一致）。
  static List<Map<String, dynamic>> writeSubagent() {
    final all = base();
    return all
        .where((t) {
          final fn = t['function'] as Map<String, dynamic>?;
          final name = '${fn?['name'] ?? ''}';
          return writeSubagentNames.contains(name);
        })
        .toList(growable: false);
  }
}
