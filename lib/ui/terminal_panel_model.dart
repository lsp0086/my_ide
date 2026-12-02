import 'dart:io';

import 'package:path/path.dart' as p;

import '../ai/command_process_manager.dart';
import '../ai/terminal_session.dart';
import '../fs/workspace_fs.dart';

/// E2：常驻终端面板状态域（对照 Cline/Zed/Cursor 内置可见终端）。
///
/// 链路复用口径（不旁路）：面板不另起执行通道——会话创建/写入/中断全部
/// 走 terminal_* 工具同一后端（TerminalSessionStore + CommandProcessManager），
/// 天然继承全局 8 会话配额、进程组追踪与整树终止、输出限速与环形缓冲；
/// 写入侧复用与 agent terminal_write 同口径的策略门（.my_ide 永拒 +
/// CommandPolicy deny/isDangerous 高危拒）与状态逃逸跟踪（noteInputState）。
/// 本文件只做只读适配，不修改 terminal_session 的任何安全语义。

/// 面板错误种类：模型层不落文案（i18n 由 Widget 层映射 AppStrings）。
enum TerminalPanelErrorKind {
  /// 会话数达面板上限。
  limitReached,

  /// 创建会话失败（后端异常/全局配额满）。
  createFailed,

  /// 命令被写入策略门拒绝（.my_ide / 高危命令）。
  gateRejected,

  /// 向已结束会话写入。
  sessionFinished,

  /// 写入失败（stdin 断开等）。
  writeFailed,

  /// 中断失败（terminate 超时，会话保留可重试）。
  killFailed,
}

/// 面板会话条目：视图缓冲只保留最近 [TerminalPanelModel.maxLines] 行，
/// 权威输出仍在 TerminalSession 环形缓冲（2000 行）。
class TerminalPanelTab {
  TerminalPanelTab({required this.id, required this.title});

  final String id;

  /// 序号标题（展示时由 Widget 拼接 AppStrings.terminal 前缀）。
  final String title;
  final List<String> lines = <String>[];
  bool finished = false;
  int? exitCode;

  /// 中断在途（防双击重复 kill）。
  bool killing = false;

  /// shell 状态逃逸 hint（cd/export/... 后由后端跟踪）。
  String? stateHint;

  /// 头部是否被截断过（>maxLines 丢弃最旧行）。
  bool truncated = false;

  /// F29：截断提示文案（tick 翻 stateHint 上屏，见 tick()）。
  static const truncatedHint = '历史行已截断（仅保留最近输出）';
}

/// F29：常量别名（模型内 tick 引用用，避免与测试里的字面量漂移）。
const _truncatedHint = TerminalPanelTab.truncatedHint;

/// 会话后端抽象：生产实现包 terminal_* 同一后端；测试注入 fake。
abstract class TerminalPanelBackend {
  /// 新建会话，返回 id。失败抛异常（配额满/进程启动失败）。
  Future<String> create();

  /// 增量拉取输出（消费内部游标）；无新输出返回空串。
  String poll(String id);

  /// 写入命令（实现负责补换行）。
  Future<void> write(String id, String input);

  bool isFinished(String id);

  int? exitCodeOf(String id);

  /// 会话状态逃逸 hint；无则 null。
  String? stateHintOf(String id);

  /// 写入策略门（与 agent terminal_write 同口径）。命中返回拒绝理由，放行 null。
  String? writeGate(String input);

  /// 中断：终止进程树。返回是否确认终止（false=超时未终止，会话保留可重试）。
  Future<bool> kill(String id);

  /// 面板生命周期终结：关闭本面板创建的全部会话。
  Future<void> disposeAll();
}

/// 生产后端：TerminalSessionStore（terminal_* 工具同一后端实例级封装）。
class TerminalSessionPanelBackend implements TerminalPanelBackend {
  TerminalSessionPanelBackend({this.rootPathResolver});

  /// 工作区根解析（每次创建会话取当前值；空回落进程 cwd）。
  final String Function()? rootPathResolver;

  final CommandProcessManager _manager = CommandProcessManager();
  late final TerminalSessionStore _store = TerminalSessionStore(_manager);

  /// 面板独立 ownerSessionId：本面板会话与 Agent 会话互不可见（Store 校验）。
  static const String _owner = 'ui-terminal-panel';

  /// 会话创建时的 rootPath：get/kill 按创建值校验（跨项目切换后老会话仍可管理）。
  final Map<String, String> _rootBySession = <String, String>{};

  TerminalSession? _get(String id) =>
      _store.get(id, rootPath: _rootBySession[id], ownerSessionId: _owner);

  @override
  Future<String> create() async {
    final raw = (rootPathResolver?.call() ?? '').trim();
    final rootPath = raw.isEmpty ? Directory.current.path : raw;
    final s = await _store.create(rootPath: rootPath, ownerSessionId: _owner);
    _rootBySession[s.id] = rootPath;
    return s.id;
  }

  @override
  String poll(String id) {
    final s = _get(id);
    if (s == null) return '';
    return s.poll(tail: 200);
  }

  @override
  Future<void> write(String id, String input) async {
    final s = _get(id);
    if (s == null) throw StateError('终端不存在');
    if (s.finished) throw StateError('终端已结束');
    await s.writeStdin(input);
    // 与 agent terminal_write 同口径：状态逃逸跟踪 + 回根复位（只读适配，
    // 不改安全语义；ToolRegistry 审批层对 Agent 通道读同一标记强制审批）。
    s.noteInputState(input);
    _resetCwdIfBackToRoot(s);
  }

  /// 回根复位 cwdHint（与 AgentTools._terminalWrite 同口径，仅目录 hint，
  /// export/alias/source 的环境脏标记保留）。
  void _resetCwdIfBackToRoot(TerminalSession s) {
    try {
      final hint = (s.cwdHint ?? '').trim();
      final root = _rootBySession[s.id] ?? '';
      if (hint.isEmpty || root.isEmpty) return;
      final absHint = p.isAbsolute(hint)
          ? p.normalize(hint)
          : p.normalize(p.join(root, hint));
      if (WorkspaceFs.realpathOf(absHint) ==
          WorkspaceFs.realpathOf(p.normalize(root))) {
        s.resetCwdHint();
      }
    } catch (_) {}
  }

  @override
  bool isFinished(String id) => _get(id)?.finished ?? true;

  @override
  int? exitCodeOf(String id) => _get(id)?.exitCode;

  @override
  String? stateHintOf(String id) => _get(id)?.stateHint;

  @override
  String? writeGate(String input) {
    // shell 旁路封 .my_ide：与 agent terminal_write 同口径永拒（防删版本库）。
    if (CommandPolicy.hitsIdeStateDir(input)) {
      return '拒绝执行：命中 IDE 状态目录 .my_ide（防删版本库），请改走版本面板';
    }
    // 高危 deny 与 agent 通道同源判定：judge==deny 或 isDangerous 直接拒。
    if (CommandPolicy.judge(input, rootPath: rootPathResolver?.call()) ==
            CommandVerdict.deny ||
        CommandPolicy.isDangerous(input)) {
      return '拒绝执行高危命令';
    }
    return null;
  }

  @override
  Future<bool> kill(String id) async {
    final ok = await _store.kill(
      id,
      rootPath: _rootBySession[id],
      ownerSessionId: _owner,
    );
    if (ok) _rootBySession.remove(id);
    return ok;
  }

  @override
  Future<void> disposeAll() async {
    await _store.disposeAll();
    await _manager.dispose();
  }
}

/// 终端面板状态机（纯 Dart，无 BuildContext 依赖，可脱离 Widget 单测）。
///
/// 生命周期：由宿主窗口 State 持有（面板折叠/展开不销毁会话），宿主
/// dispose 时调 [disposeAll]。轮询节拍由挂载的 Widget 定时驱动——面板
/// 隐藏 = Widget 卸载 = 轮询暂停；隐藏期间输出由后端环形缓冲兜住不丢。
/// 所有通知走 [onChanged]（Widget 侧 mounted 检查后 setState）。
class TerminalPanelModel {
  TerminalPanelModel({
    required this.backend,
    this.maxLines = 1000,
    this.maxSessions = 4,
  });

  final TerminalPanelBackend backend;

  /// 视图缓冲上限：ListView 只保留最近 N 行防内存膨胀。
  final int maxLines;

  /// 有界多会话：最多同时 4 个。
  final int maxSessions;

  final List<TerminalPanelTab> tabs = <TerminalPanelTab>[];
  int activeIndex = 0;
  bool creating = false;
  int _titleSeq = 0;

  /// 当前错误（一次一条，后发覆盖先发；Widget 层映射文案并展示）。
  TerminalPanelErrorKind? errorKind;
  String? errorDetail;

  /// 状态变化通知（Widget 侧 setState）。
  void Function()? onChanged;
  void _notify() => onChanged?.call();

  bool get hasActive => activeIndex >= 0 && activeIndex < tabs.length;
  TerminalPanelTab? get active => hasActive ? tabs[activeIndex] : null;

  void setActive(int index) {
    if (index < 0 || index >= tabs.length || index == activeIndex) return;
    activeIndex = index;
    _notify();
  }

  void clearError() {
    if (errorKind == null && errorDetail == null) return;
    errorKind = null;
    errorDetail = null;
    _notify();
  }

  /// 新建会话。达上限/失败置错误并 notify；成功自动切为活动 tab。
  Future<void> createSession() async {
    if (creating) return;
    if (tabs.length >= maxSessions) {
      errorKind = TerminalPanelErrorKind.limitReached;
      errorDetail = null;
      _notify();
      return;
    }
    creating = true;
    _notify(); // 按钮进 busy 态
    try {
      final id = await backend.create();
      final tab = TerminalPanelTab(id: id, title: '${++_titleSeq}');
      tabs.add(tab);
      activeIndex = tabs.length - 1;
      errorKind = null;
      errorDetail = null;
      _pollTab(tab); // 立即拉一次 banner 输出
    } catch (e) {
      errorKind = TerminalPanelErrorKind.createFailed;
      errorDetail = '$e';
    } finally {
      creating = false;
      _notify();
    }
  }

  /// 发送命令：先过后端策略门（与 agent terminal_write 同口径），成功即
  /// 回显命令行（无真 PTY，shell 不回显输入）。
  Future<void> sendCommand(String input) async {
    final tab = active;
    final text = input.trim();
    if (tab == null || text.isEmpty) return;
    if (tab.finished) {
      errorKind = TerminalPanelErrorKind.sessionFinished;
      errorDetail = null;
      _notify();
      return;
    }
    final gate = backend.writeGate(text);
    if (gate != null) {
      errorKind = TerminalPanelErrorKind.gateRejected;
      errorDetail = gate;
      _notify();
      return;
    }
    try {
      await backend.write(tab.id, text);
      _appendLines(tab, <String>['\$ $text']);
      errorKind = null;
      errorDetail = null;
    } catch (e) {
      errorKind = TerminalPanelErrorKind.writeFailed;
      errorDetail = '$e';
    }
    _notify();
  }

  /// 中断指定会话（终止进程树）。失败保留会话可重试。
  Future<void> killSession(int index) async {
    if (index < 0 || index >= tabs.length) return;
    final tab = tabs[index];
    if (tab.killing || tab.finished) return;
    tab.killing = true;
    _notify();
    try {
      final ok = await backend.kill(tab.id);
      tab.killing = false;
      if (ok) {
        tab.finished = true;
        tab.exitCode = null;
      } else {
        errorKind = TerminalPanelErrorKind.killFailed;
        errorDetail = null;
      }
    } catch (e) {
      tab.killing = false;
      errorKind = TerminalPanelErrorKind.killFailed;
      errorDetail = '$e';
    }
    _notify();
  }

  /// 中断活动会话（头部中断按钮）。
  Future<void> killActive() => killSession(activeIndex);

  /// 关闭并移除 tab：未结束的先终止；终止超时保留 tab 供重试。
  /// E63：按对象删除——killSession 的 kill 链最长数秒（SIGTERM→等 3s→
  /// SIGKILL），await 期间并发关闭另一 tab 会先完成 removeAt，此前恢复后
  /// 仍按旧 index removeAt 删错元素（"关 A 却关掉了 B"）。恢复后校验
  /// 位置身份（identical），错位即已不存在（被并发删除），不再删。
  Future<void> closeSession(int index) async {
    if (index < 0 || index >= tabs.length) return;
    final tab = tabs[index];
    if (!tab.finished) {
      if (tab.killing) return; // 中断在途：等本轮结果，不叠加操作
      await killSession(index);
      if (!tab.finished) return;
      // 终止等待期间并发改动过列表：不再按旧 index 删（此时 tab 若仍在
      // 原 index 由下方 identical 校验兜底）。
    }
    final idx = tabs.indexOf(tab);
    if (idx < 0) return; // 已被并发路径移除。
    tabs.removeAt(idx);
    if (activeIndex >= tabs.length) activeIndex = tabs.length - 1;
    if (activeIndex < 0) activeIndex = 0;
    _notify();
  }

  /// 轮询节拍：由 Widget 定时驱动；面板隐藏（Widget 卸载）即暂停。
  /// 逐会话同步结束态/状态逃逸 hint，并消费增量输出。
  void tick() {
    var changed = false;
    for (final tab in tabs) {
      if (!tab.finished && backend.isFinished(tab.id)) {
        tab.finished = true;
        tab.exitCode = backend.exitCodeOf(tab.id);
        changed = true;
      }
      final hint = backend.stateHintOf(tab.id);
      if (hint != tab.stateHint) {
        tab.stateHint = hint;
        changed = true;
      }
      // F29：历史截断标记上屏——tab.truncated 此前只写不读，环形缓冲
      // 丢弃的历史行对用户完全不可见（"最早输出去哪了"）。tick 时把
      // 截断态翻成 hint（stateHint 展示链路透出）。已有 hint（进程态
      // 提示优先）时不覆盖；同值不重复置 changed 防通知抖动。
      if (tab.truncated && hint == null && tab.stateHint != _truncatedHint) {
        tab.stateHint = _truncatedHint;
        changed = true;
      }
      final out = backend.poll(tab.id);
      if (out.isNotEmpty) {
        _appendOutput(tab, out);
        changed = true;
      }
    }
    if (changed) _notify();
  }

  void _pollTab(TerminalPanelTab tab) {
    final out = backend.poll(tab.id);
    if (out.isNotEmpty) _appendOutput(tab, out);
  }

  void _appendOutput(TerminalPanelTab tab, String chunk) {
    final out = <String>[];
    for (final line in chunk.split('\n')) {
      final t = line.trimRight();
      if (t.isEmpty) continue;
      out.add(t.length > 500 ? '${t.substring(0, 500)}…' : t);
    }
    if (out.isNotEmpty) _appendLines(tab, out);
  }

  void _appendLines(TerminalPanelTab tab, List<String> lines) {
    tab.lines.addAll(lines);
    if (tab.lines.length > maxLines) {
      tab.lines.removeRange(0, tab.lines.length - maxLines);
      tab.truncated = true;
    }
  }

  /// 宿主窗口销毁：关闭全部会话（进程组终止）并释放后端资源。
  Future<void> disposeAll() async {
    await backend.disposeAll();
    tabs.clear();
    activeIndex = 0;
  }
}
