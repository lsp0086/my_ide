import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../ai/command_process_manager.dart';
import '../ai/terminal_session.dart';
import '../fs/workspace_fs.dart';
import 'terminal_escapes.dart';

/// E2：常驻终端面板状态域（对照 Cline/Zed/Cursor 内置可见终端）。
///
/// 链路复用口径（不旁路）：面板不另起执行通道——会话创建/写入/中断全部
/// 走 terminal_* 工具同一后端（TerminalSessionStore + CommandProcessManager），
/// 天然继承全局 8 会话配额、进程组追踪与整树终止、输出限速与环形缓冲；
/// 写入侧复用与 agent terminal_write 同口径的策略门（.my_ide 永拒 +
/// CommandPolicy deny/isDangerous 高危拒）与状态逃逸跟踪（noteInputState）。
/// 本文件只做只读适配，不修改 terminal_session 的任何安全语义。

/// 终端行提示符前缀（UI 装饰，对齐 Trae/VSCode 的 `user@host 目录名`）。
///
/// 后端是 /bin/sh 非常驻 PTY（非交互管道不产生 PS1 与输入回显），故提示符由
/// UI 输入行与本地命令回显统一经此函数生成，而非 shell 真实输出。[cwdName]
/// 为工作区目录名（初始项目根，不随 cd 跟踪），为空时省略目录段；结尾保留
/// sh 族 `$ ` 分隔符（后端非 zsh 登录 shell，不用 zsh 专有的 `%`）。
String terminalPromptPrefix({String? cwdName}) {
  final user =
      Platform.environment['USER'] ?? Platform.environment['LOGNAME'] ?? 'user';
  var host = Platform.localHostname;
  final dot = host.indexOf('.');
  if (dot > 0) host = host.substring(0, dot);
  final cwd = (cwdName != null && cwdName.trim().isNotEmpty)
      ? ' ${cwdName.trim()}'
      : '';
  return '$user@$host$cwd \$ ';
}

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

  /// 会话当前工作目录（绝对路径）：优先 shell 状态跟踪到的 cd 目标，
  /// 无目录逃逸时回退会话创建目录（工作区根）；无法判定返回 null。
  /// 供文件树「在终端中打开」定位已停在该目录的会话。
  String? cwdOf(String id);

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

  // 面板专用进程管理器：跳过启动时阻塞的首轮 pgrep 后代扫描（交互 shell
  // 刚起还没有子进程），新建终端少一次 Process.run 往返；进程树终止安全由
  // kill 时 SIGSTOP 冻结 + 新鲜后代扫描与 1s 周期追踪兜底。与 agent 侧
  // CommandProcessManager 是不同实例，互不影响。
  final CommandProcessManager _manager = CommandProcessManager(
    awaitInitialDescendantScan: false,
  );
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
  String? cwdOf(String id) {
    final s = _get(id);
    if (s == null) return null;
    // cd 逃逸目标优先（可能是相对路径，按会话创建目录解析）。
    final hint = (s.cwdHint ?? '').trim();
    if (hint.isNotEmpty) {
      if (p.isAbsolute(hint)) return p.normalize(hint);
      final base = _rootBySession[id] ?? s.rootPath;
      if (base.isNotEmpty) return p.normalize(p.join(base, hint));
    }
    if (s.rootPath.isNotEmpty) return p.normalize(s.rootPath);
    return _rootBySession[id];
  }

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
    this.cwdName,
    this.maxLines = 1000,
    this.maxSessions = 4,
  });

  final TerminalPanelBackend backend;

  /// 工作区目录名（提示符展示用，如 `Test2`）；无打开项目时为 null。
  final String? cwdName;

  /// 视图缓冲上限：ListView 只保留最近 N 行防内存膨胀。
  final int maxLines;

  /// 有界多会话：最多同时 4 个。
  final int maxSessions;

  final List<TerminalPanelTab> tabs = <TerminalPanelTab>[];
  int activeIndex = 0;
  bool creating = false;
  int _titleSeq = 0;

  /// 待预填到输入行的命令（「在终端打开」入口）：终端视图消费一次即清空。
  /// 只预填不自动执行——回车仍走 [sendCommand] 同一策略门与审批口径。
  String? pendingInput;

  /// 预填命令并通知（终端已打开时立即回填，未打开时随下次挂载消费）。
  void prefillInput(String text) {
    if (text.trim().isEmpty) return;
    pendingInput = text;
    _notify();
  }

  /// 文件树「在终端中打开」：定位到已停在 [dirPath] 的非结束会话并切为活动
  /// （不重复 cd）；没有则新建会话并自动写入 `cd <dirPath>`。命令仍过
  /// [TerminalPanelBackend.writeGate] 同一策略门，被拒时不写、置错误条。
  ///
  /// 返回 true 表示复用了现有会话；false 表示新建/自动 cd（或未执行）。
  /// 面板展开由调用方（外壳）负责，模型不碰 UI 开关。
  Future<bool> openAtDirectory(String dirPath) async {
    final target = p.normalize(dirPath.trim());
    if (target.isEmpty) return false;

    bool sameDir(String? cwd) {
      if (cwd == null || cwd.trim().isEmpty) return false;
      final a = p.normalize(cwd);
      if (a == target) return true;
      try {
        return WorkspaceFs.realpathOf(a) == WorkspaceFs.realpathOf(target);
      } catch (_) {
        return false;
      }
    }

    // 1) 已有未结束会话停在该目录：直接切过去，不新建、不重复 cd。
    for (var i = 0; i < tabs.length; i++) {
      final tab = tabs[i];
      if (tab.finished) continue;
      if (sameDir(backend.cwdOf(tab.id))) {
        setActive(i);
        return true;
      }
    }

    // 2) 否则新建会话。createSession 成功后 active 指向新 tab；
    //    达上限/创建失败时 errorKind 已置、tabs 不增，直接停手。
    final beforeCount = tabs.length;
    await createSession();
    if (tabs.length == beforeCount) return false;
    final tab = active;
    if (tab == null || tab.finished) return false;

    // 新会话默认工作目录就是目标目录（如右键的是工作区根本身）：无需 cd。
    if (sameDir(backend.cwdOf(tab.id))) return false;

    final command = 'cd ${shellQuotePath(target)}';
    final gate = backend.writeGate(command);
    if (gate != null) {
      errorKind = TerminalPanelErrorKind.gateRejected;
      errorDetail = gate;
      _notify();
      return false;
    }
    try {
      await backend.write(tab.id, command);
      _appendLines(tab, <String>[
        terminalPromptPrefix(cwdName: cwdName) + command,
      ]);
      // 生产后端 write 内部已 noteInputState 跟踪 cwdHint（与手动输入同口径）。
      errorKind = null;
      errorDetail = null;
    } catch (e) {
      errorKind = TerminalPanelErrorKind.writeFailed;
      errorDetail = '$e';
    }
    _notify();
    return false;
  }

  /// 用单引号包裹路径供 /bin/sh `cd` 使用；安全字符集（字母数字/_-./）
  /// 不包裹，路径内单引号按 `'\''` 转义。
  static String shellQuotePath(String s) {
    if (RegExp(r'^[A-Za-z0-9_./-]+$').hasMatch(s)) return s;
    return "'${s.replaceAll("'", "'\\''")}'";
  }

  /// 终端视图已回填：静默清空（不再通知，避免在 _notify 回调里递归）。
  void consumePendingInput() {
    pendingInput = null;
  }

  /// 当前错误（一次一条，后发覆盖先发；Widget 层映射文案并展示）。
  TerminalPanelErrorKind? errorKind;
  String? errorDetail;

  final List<void Function()> _listeners = <void Function()>[];

  /// 订阅状态变化。坞统一标题栏（会话列表/忙碌/活动态）与 TerminalPanel
  /// 内容区可同时订阅（此前单 onChanged 回调只能被 TerminalPanel 占用）。
  void addListener(void Function() listener) => _listeners.add(listener);
  void removeListener(void Function() listener) => _listeners.remove(listener);

  void _notify() {
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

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
      _appendLines(tab, <String>[
        terminalPromptPrefix(cwdName: cwdName) + text,
      ]);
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

  /// 关闭并立即摘除 tab：不同步进程序列化终止链（SIGTERM→等待→SIGKILL 最长
  /// 数秒），同步从列表删除、钳制活动索引并通知；未结束的进程转后台尽力 kill
  /// （[_detachedKill]），结果不回灌 UI——不保留 tab、不弹终止失败提示。最后
  /// 一个会话由底部坞据此直接收起面板。
  ///
  /// 并发安全（旧 E63）：旧实现「await killSession 结束后再按 index 删除」在
  /// await 期间让出事件循环，并发关闭另一 tab 会使列表漂移，恢复后按旧 index
  /// removeAt 会删错（"关 A 却删了 B"）。现在删除在任何 await 之前同步完成，
  /// 后台 kill 只持有 tab 对象、不再回删列表，从根上消除该窗口。
  void closeSession(int index) {
    if (index < 0 || index >= tabs.length) return;
    final tab = tabs[index];
    tabs.removeAt(index);
    // B13：删除活动页签之前的页签时索引减一（仍指向原活动页）。
    if (index < activeIndex) activeIndex--;
    if (activeIndex >= tabs.length) activeIndex = tabs.length - 1;
    if (activeIndex < 0) activeIndex = 0;
    _notify();
    _detachedKill(tab);
  }

  /// 后台终止已摘除会话的进程树：仅尽力而为，不置 errorKind、不二次通知、不
  /// 回删 tabs（tab 已由 [closeSession] 同步移除）。后端 kill 内部有 SIGKILL
  /// 与进程组追踪兜底，不依赖 UI 等待；用户主动关闭，终止失败也不再上屏错误条。
  void _detachedKill(TerminalPanelTab tab) {
    if (tab.finished || tab.killing) return;
    tab.killing = true;
    unawaited(_runDetachedKill(tab));
  }

  Future<void> _runDetachedKill(TerminalPanelTab tab) async {
    try {
      final ok = await backend.kill(tab.id);
      if (ok) {
        tab.finished = true;
        tab.exitCode = null;
      }
    } catch (_) {
      // 会话已从 UI 摘除：终止异常不再上屏（无对应 tab，错误条只会造成困惑）。
    } finally {
      tab.killing = false;
    }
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
    // 先剥终端转义序列再截断：否则色码既显示成乱码，又占掉 500 字符配额。
    for (final line in stripTerminalEscapes(chunk).split('\n')) {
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
