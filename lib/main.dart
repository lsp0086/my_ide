import 'dart:async' show runZonedGuarded, unawaited;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsBinding, SemanticsHandle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'ai/acp/acp_bridge_runner.dart';
import 'ai/agent_runner.dart' show PendingApproval;
import 'ai/approval_gate.dart';
import 'ai/chat_store.dart';
import 'ai/mobile_bridge/mobile_bridge_host.dart';
import 'ai/orphan_guard.dart';
import 'ai/mobile_bridge/mobile_bridge_server.dart';
import 'ai/remote_steward.dart';
import 'diagnostics/app_logger.dart';
import 'diagnostics/diagnostics_store.dart';
import 'i18n/app_strings.dart';
import 'mcp/mcp_manager.dart';
import 'mcp/mcp_sampling.dart';
import 'settings/settings_store.dart';
import 'skills/skill_manager.dart';
import 'theme/app_colors.dart';
import 'theme/shortcut_controller.dart';
import 'theme/theme_controller.dart';
import 'ui/ide_shell.dart';
import 'version/checkpoint_store.dart';
import 'workspace/single_instance.dart';
import 'workspace/window_launcher.dart';

/// 长期持有的语义句柄：不 dispose，保证语义树始终收集（AX 桥接前提）。
// ignore: unused_element
SemanticsHandle? _semanticsHandle;

void main(List<String> args) {
  runZonedGuarded(() {
    unawaited(_runApp(args));
  }, _recordUncaughtZoneError);
}

Future<void> _runApp(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // macOS 下框架默认仅在系统辅助功能/增强 UI 开启时才收集语义并建 AX 桥接，
  // 普通自动化/读屏遍历看不到 Flutter 内部控件。长期持有语义句柄强制语义树
  // 收集，使 AccessibilityBridge 把自带语义的控件上报到系统 AX 树。
  _semanticsHandle = SemanticsBinding.instance.ensureSemantics();
  _installGlobalErrorHandlers();
  // 孤儿子进程兜底：先初始化登记表，再扫一遍上次运行留下的 pidfile——
  // IDE 崩掉/被 SIGKILL 时退出钩子跑不到，agent 起的 dev server、构建进程
  // 会留在后台（用户实测：IDE 闪退后 agent 还在跑）。这里按 owner 存活
  // 判定清掉陈旧条目，不误杀其他仍活着的 my_ide 实例。
  OrphanGuard.init();
  try {
    final reaped = OrphanGuard.cleanupStaleSync();
    if (reaped > 0) {
      stderr.writeln('启动清理：杀掉上次残留的 $reaped 个进程组');
    }
  } catch (_) {}
  final crashLog = await _CrashLogFile.initialize();
  crashLog?.mark('启动开始：release=$kReleaseMode');
  await SettingsStore.init();
  crashLog?.mark('设置初始化完成');
  // R20-B4：ACP agent 端生产接线——`--acp` 以 stdio JSON-RPC 模式运行
  // （Zed/JetBrains 等 ACP 客户端以子进程拉起：`my_ide --acp`），不进 GUI。
  if (args.contains('--acp')) {
    crashLog?.mark('进入 ACP stdio 模式');
    await runAcpStdioServer();
    return;
  }
  // 屏幕小于最小窗口尺寸（1000×600）→ 判定不支持：只显示“不支持”页，
  // 不启动 MCP / Skills / 工作区等任何功能（见 UnsupportedScreenApp）。
  crashLog?.mark('检查屏幕支持');
  final screenSupported = await WindowLauncher.isScreenSupported();
  crashLog?.mark('屏幕支持检查完成：$screenSupported');
  // 新窗口直达项目：`--open=<path>`（见 WindowLauncher）。
  // 落盘，供 IdeShell 首帧打开，并参与项目锁互斥。
  final argOpen = WindowLauncher.extractOpenPath(args);
  final envOpen = const String.fromEnvironment('MY_IDE_OPEN', defaultValue: '');
  final initialOpen = argOpen ?? (envOpen.isEmpty ? null : envOpen);
  // 单实例闸门（放在 ACP 分支之后：`--acp` 是 ACP 客户端拉起的 stdio 子进程，
  // 不该被 GUI 实例锁挡下）。同一个启动目标只留一个窗口——此前两次点图标/
  // `open -a` 与冷启动叠加会同时弹出两个 my_ide（崩溃日志里两次「启动开始」
  // 相隔 6 秒），第二个实例还会与第一个抢同一份设置/会话文件。
  final soloInstance = await SingleInstanceGuard.acquire(initialOpen);
  if (!soloInstance) {
    crashLog?.mark('已有同目标实例在跑：激活它并退出本进程');
    await SingleInstanceGuard.activateExisting();
    exit(0);
  }
  InitialOpenPath.value = initialOpen;
  // 取消默认打开最近目录：启动一律空白，由用户手动打开项目或点最近列表。
  // 原先无显式路径时自动恢复 recent.first，會让关闭窗口后重启又“复活”，
  // 且 macOS 关最后一个窗口即退出、重开仍直达旧项目，不符合预期。
  if (screenSupported) {
    _preloadBackgroundServices();
  }
  crashLog?.mark('首帧 runApp');
  runApp(ScreenGateApp(initialScreenSupported: screenSupported));
  // 「默认全屏打开」：首帧后再撑满（通道在 engine.run 后注册，窗口里的
  // 有限重试会等到它）。屏幕不支持时不撑满——那时只显示不支持页。
  if (screenSupported && SettingsStore.instance.windowStartMaximized) {
    unawaited(WindowLauncher.maximizeToScreen());
  }
}

void _installGlobalErrorHandlers() {
  final previousFlutterOnError = FlutterError.onError;
  FlutterError.onError = (details) {
    try {
      _CrashLogFile.current?.writeSync(
        'flutter-error',
        details.exception,
        details.stack,
      );
    } catch (_) {}
    try {
      AppLogger.instance.error(
        'flutter',
        '未捕获框架错误：${details.exceptionAsString()}\n'
            '${details.stack ?? ''}',
      );
    } catch (_) {}
    if (previousFlutterOnError != null) {
      previousFlutterOnError(details);
    } else {
      FlutterError.dumpErrorToConsole(details);
    }
  };

  final platformDispatcher = WidgetsBinding.instance.platformDispatcher;
  final previousPlatformOnError = platformDispatcher.onError;
  platformDispatcher.onError = (error, stackTrace) {
    try {
      _CrashLogFile.current?.writeSync('platform-error', error, stackTrace);
    } catch (_) {}
    try {
      AppLogger.instance.error('platform', '未捕获异步错误：$error\n$stackTrace');
    } catch (_) {}
    if (previousPlatformOnError != null) {
      return previousPlatformOnError(error, stackTrace);
    }
    return true;
  };
}

void _recordUncaughtZoneError(Object error, StackTrace stackTrace) {
  try {
    final crashLog = _CrashLogFile.current;
    if (crashLog != null) {
      crashLog.writeSync('zone-error', error, stackTrace);
    } else {
      stderr.writeln('zone-error: $error\n$stackTrace');
    }
  } catch (_) {}
  try {
    AppLogger.instance.error('zone', '未捕获区域错误：$error\n$stackTrace');
  } catch (_) {}
}

class _CrashLogFile {
  _CrashLogFile(this.file);

  final File file;
  static _CrashLogFile? current;

  static Future<_CrashLogFile?> initialize() async {
    File target;
    try {
      final support = await getApplicationSupportDirectory();
      final logDir = Directory(p.join(support.path, 'logs'));
      await logDir.create(recursive: true);
      target = File(p.join(logDir.path, 'crash.log'));
    } catch (e) {
      try {
        target = File(p.join(Directory.systemTemp.path, 'my_ide_crash.log'));
        stderr.writeln('应用支持目录不可用，崩溃日志回退临时目录：$e');
      } catch (e2) {
        try {
          stderr.writeln('崩溃日志初始化失败：$e / $e2');
        } catch (_) {}
        return null;
      }
    }

    try {
      if (await target.exists() && await target.length() > 512 * 1024) {
        final backup = File('${target.path}.1');
        try {
          if (await backup.exists()) await backup.delete();
          await target.rename(backup.path);
        } catch (_) {}
      }
    } catch (_) {}

    final log = _CrashLogFile(target);
    try {
      log.writeSync(
        'startup',
        '崩溃日志已初始化：${target.path}；release=$kReleaseMode；'
            'exe=${Platform.resolvedExecutable}',
      );
      current = log;
      return log;
    } catch (e, stackTrace) {
      try {
        stderr.writeln('崩溃日志写入失败：$e\n$stackTrace');
      } catch (_) {}
      return null;
    }
  }

  void mark(String phase) => writeSync('phase', phase);

  void writeSync(String type, Object error, [StackTrace? stackTrace]) {
    final buffer = StringBuffer()
      ..write(DateTime.now().toIso8601String())
      ..write(' [')
      ..write(type)
      ..write('] ')
      ..writeln(AppLogger.redactSensitiveText('$error'));
    if (stackTrace != null) {
      buffer.writeln(AppLogger.redactSensitiveText('$stackTrace'));
    }
    file.writeAsStringSync(
      buffer.toString(),
      mode: FileMode.append,
      flush: true,
    );
  }
}

/// 启动即先加载的后台能力（不阻塞首帧）：MCP 配置与全局 Skills。
/// 屏幕门禁不支持时不调用——不支持页不启动任何功能（见 UnsupportedScreenApp）。
void _preloadBackgroundServices() {
  // 后台加载 MCP 配置并尝试连接已启用服务器
  // ignore: unawaited_futures
  McpManager.instance.ensureLoaded();
  // 预加载全局 Skills（工作区打开后会再扫项目目录）
  // ignore: unawaited_futures
  SkillManager.instance.ensureLoaded();
}

/// 屏幕门禁（动态）：启动判一次；不支持时挂原生 screenChanged 监听，
/// 屏幕一变（窗口挪到更大的外接屏 / 插拔显示器 / 改显示缩放）即刻重判，
/// 达标就补跑后台加载并切回完整 IDE——不再需要用户手动重启（见 WindowLauncher）。
class ScreenGateApp extends StatefulWidget {
  const ScreenGateApp({super.key, required this.initialScreenSupported});

  /// 启动时的门禁结果（见 WindowLauncher.isScreenSupported）。
  final bool initialScreenSupported;

  @override
  State<ScreenGateApp> createState() => _ScreenGateAppState();
}

class _ScreenGateAppState extends State<ScreenGateApp> {
  late bool _supported;

  /// 最新检测到的可用屏幕尺寸，不支持页上展示（null=通道不可用/未取到）。
  Size? _screen;
  VoidCallback? _cancelScreenChanges;

  @override
  void initState() {
    super.initState();
    _supported = widget.initialScreenSupported;
    if (_supported) return;
    _cancelScreenChanges = WindowLauncher.onScreenChanged(_onScreenChanged);
    unawaited(
      WindowLauncher.screenVisibleFrame().then((size) {
        if (!mounted) return;
        setState(() => _screen = size);
      }),
    );
  }

  /// 原生推送屏幕变化：重判门禁，达标即补加载后台能力并切换到完整 IDE。
  void _onScreenChanged(Size screen) {
    if (!mounted) return;
    setState(() => _screen = screen);
    if (_supported || !WindowLauncher.isScreenSizeSupported(screen)) return;
    _supported = true;
    _cancelScreenChanges?.call();
    _cancelScreenChanges = null;
    _preloadBackgroundServices();
  }

  @override
  void dispose() {
    _cancelScreenChanges?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _supported ? const MyIdeApp() : UnsupportedScreenApp(screen: _screen);
}

class MyIdeApp extends StatefulWidget {
  const MyIdeApp({super.key});

  @override
  State<MyIdeApp> createState() => _MyIdeAppState();
}

class _MyIdeAppState extends State<MyIdeApp> {
  late final ThemeController _themeController;
  late final ShortcutController _shortcutController;
  late final ChatStore _chatStore;
  late final CheckpointStore _checkpointStore;
  late final DiagnosticsStore _diagnosticsStore;
  // F1 常驻管家：飞书 /help 等斜杠命令免模型路由，全局单例随 App 生命周期。
  late final ApprovalGate _approvalGate;
  late final RemoteSteward _remoteSteward;
  // B8：手机端远控宿主装配——读面 ChatStore/providers 聚合、写面独立
  // Runner + 同一 ApprovalGate；经 MobileBridgeScope 供远程面板第四渠道。
  late final MobileBridge _mobileBridge;
  late final MobileWriteToRunner _mobileWrite;
  // F6：MCP sampling 有界补全桥（single 实例复用模型通道连接）。
  final McpSamplingBridge _samplingBridge = McpSamplingBridge();
  // 隧道二进制缓存目录（ApplicationSupport/mobile/tunnel，异步解析；
  // 解析完成前回落系统临时目录，仅影响二进制重启缓存，不影响功能）。
  String _mobileTunnelDir = mobileTunnelFallbackDir();
  // S5-11：上次消费的主题键快照（themeMode + highlightStyleId）。
  ({ThemeMode themeMode, String highlightStyleId})? _lastConsumedSettings;

  @override
  void initState() {
    super.initState();
    final settings = SettingsStore.instance;
    _themeController = ThemeController(
      mode: settings.themeMode,
      highlightStyleId: settings.highlightStyleId,
    );
    _shortcutController = ShortcutController();
    _loadSavedShortcuts(settings);
    _shortcutController.addListener(_persistShortcuts);
    _chatStore = ChatStore();
    _approvalGate = ApprovalGate();
    // F6：MCP elicitation 接审批门串行队列——server 请求用户输入时经
    // ApprovalGate 弹卡（kind='mcp' 非只读白名单：超时/拒绝均 fail-closed，
    // 会话回 cancel）。单输入框：用户输入经 textInput 通知器带回，回填
    // schema 唯一 string 属性。未装配（此行缺失）时 McpManager 自动回 cancel。
    McpManager.instance.elicitationApprover = (request) async {
      final input = ValueNotifier<String>('');
      final approved = await _approvalGate.askApproval(
        PendingApproval(
          kind: 'mcp',
          title: 'MCP 服务器请求输入',
          detail: request.message.isEmpty ? '（无文案）' : request.message,
          textInput: input,
        ),
      );
      return (approved: approved, text: input.value);
    };
    // F6：MCP sampling 转发（设置开关 mcpSamplingEnabled 开启时生效，连接
    // 时派生 forward 档）——经当前模型通道一次有界补全；未配置模型返回
    // null，协议侧按结构化拒绝收敛。
    McpManager.instance.samplingForwardHandler = (params) async {
      final resolved = _samplingBridge.resolveActiveModel(
        SettingsStore.instance,
      );
      if (resolved == null) return null;
      return _samplingBridge.forward(
        params,
        provider: resolved.provider,
        model: resolved.model,
      );
    };
    _remoteSteward = RemoteSteward(chats: _chatStore, gate: _approvalGate);
    _checkpointStore = CheckpointStore();
    _diagnosticsStore = DiagnosticsStore();
    // B8：MobileBridge 装配（默认关闭，start 才起服务；不给 tunnel 预启动）。
    _mobileWrite = MobileWriteToRunner(
      chats: _chatStore,
      gate: _approvalGate,
      checkpoints: _checkpointStore,
    );
    _mobileBridge = MobileBridge(
      read: MobileReadFromChatStore(_chatStore),
      write: _mobileWrite,
      workDir: () => _mobileTunnelDir,
    );
    // WS 事件（delta/step/status/approval）转发到手机端：runner 流式回调
    // 与 gate 审批监听在写出口侧，总线取 bridge 持有的实例。
    _mobileWrite.events = _mobileBridge.events;
    unawaited(_resolveMobileTunnelDir());
    _themeController.addListener(_persistTheme);
    _lastConsumedSettings = settingsConsumedForTest(
      themeMode: settings.themeMode,
      highlightStyleId: settings.highlightStyleId,
    );
    settings.addListener(_syncFromSettings);
  }

  /// 隧道二进制缓存目录异步解析；失败在主文件内已回落临时目录。
  Future<void> _resolveMobileTunnelDir() async {
    _mobileTunnelDir = await resolveMobileTunnelDir();
  }

  /// 启动恢复：快捷键自定义落盘在 SettingsStore，重启后仍生效。
  void _loadSavedShortcuts(SettingsStore settings) {
    for (final action in ShortcutAction.values) {
      final raw = settings.getString('shortcut.${action.name}');
      if (raw != null && raw.isNotEmpty) {
        _shortcutController.applySavedBinding(action, raw);
      }
    }
  }

  void _persistShortcuts() {
    final settings = SettingsStore.instance;
    for (final action in ShortcutAction.values) {
      final value = _shortcutController.bindingPrefsValue(action);
      if (settings.getString('shortcut.${action.name}') != value) {
        // ignore: discarded_futures
        settings.setString('shortcut.${action.name}', value);
      }
    }
  }

  void _persistTheme() {
    final settings = SettingsStore.instance;
    if (settings.themeMode != _themeController.mode) {
      settings.setThemeMode(_themeController.mode);
    }
    if (settings.highlightStyleId != _themeController.highlightStyleId) {
      settings.setHighlightStyleId(_themeController.highlightStyleId);
    }
  }

  void _syncFromSettings() {
    final settings = SettingsStore.instance;
    // S5-11：仅消费键实际变化才 setState——此前无条件 setState，
    // 无关设置变更也整树 rebuild。消费键快照比对在纯函数内便于测试。
    final next = settingsConsumedForTest(
      themeMode: settings.themeMode,
      highlightStyleId: settings.highlightStyleId,
    );
    if (next == _lastConsumedSettings) return;
    _lastConsumedSettings = next;
    if (_themeController.mode != settings.themeMode) {
      _themeController.setMode(settings.themeMode);
    }
    if (_themeController.highlightStyleId != settings.highlightStyleId) {
      _themeController.setHighlightStyle(settings.highlightStyleId);
    }
    setState(() {});
  }

  @override
  void dispose() {
    SettingsStore.instance.removeListener(_syncFromSettings);
    _shortcutController.removeListener(_persistShortcuts);
    _themeController.removeListener(_persistTheme);
    _themeController.dispose();
    _shortcutController.dispose();
    _remoteSteward.dispose();
    _approvalGate.dispose();
    // 关闭即停（安全红线 4.7）：HttpServer + 隧道进程 + 撤销全部 token。
    unawaited(_mobileBridge.stop());
    // 摘除 gate 审批监听（写出口与 App 同生命周期，退出即摘）。
    _mobileWrite.dispose();
    _chatStore.dispose();
    _checkpointStore.dispose();
    _diagnosticsStore.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = SettingsStore.instance;
    return SettingsScope(
      store: settings,
      child: AnimatedBuilder(
        animation: settings,
        builder: (context, _) {
          return StringsScope(
            strings: AppStrings(settings.localeCode),
            child: ThemeScope(
              controller: _themeController,
              child: ShortcutScope(
                controller: _shortcutController,
                child: ChatScope(
                  store: _chatStore,
                  child: RemoteStewardScope(
                    steward: _remoteSteward,
                    gate: _approvalGate,
                    child: MobileBridgeScope(
                      bridge: _mobileBridge,
                      child: CheckpointScope(
                        store: _checkpointStore,
                        child: DiagnosticsScope(
                          store: _diagnosticsStore,
                          child: AnimatedBuilder(
                            animation: Listenable.merge([
                              _themeController,
                              _shortcutController,
                            ]),
                            builder: (context, _) {
                              return MaterialApp(
                                title: 'My IDE',
                                debugShowCheckedModeBanner: false,
                                theme: buildIdeTheme(Brightness.light),
                                darkTheme: buildIdeTheme(Brightness.dark),
                                themeMode: _themeController.mode,
                                home: const IdeShell(),
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// S5-11：_syncFromSettings 的消费键快照（themeMode + highlightStyleId）。
/// 相等即无关变更，直接跳过 setState；抽纯函数便于单测。
/// S5-11 测试钩子：构造消费键快照（纯函数）。
@visibleForTesting
({ThemeMode themeMode, String highlightStyleId}) settingsConsumedForTest({
  required ThemeMode themeMode,
  required String highlightStyleId,
}) => (themeMode: themeMode, highlightStyleId: highlightStyleId);

/// 屏幕小于最小窗口尺寸时的占位应用：不创建任何 Store / 不启动 MCP 与
/// Skills / 不打开工作区，仅提示更换更大屏幕。主题跟随设置，避免暗色闪白。
class UnsupportedScreenApp extends StatefulWidget {
  const UnsupportedScreenApp({super.key, this.screen});

  /// 最新检测到的可用屏幕尺寸（所有屏幕中最大可视区域）；null=未取到。
  final Size? screen;

  @override
  State<UnsupportedScreenApp> createState() => _UnsupportedScreenAppState();
}

class _UnsupportedScreenAppState extends State<UnsupportedScreenApp> {
  late final ThemeController _themeController;

  @override
  void initState() {
    super.initState();
    _themeController = ThemeController(mode: SettingsStore.instance.themeMode);
  }

  @override
  void dispose() {
    _themeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = SettingsStore.instance;
    return SettingsScope(
      store: settings,
      child: AnimatedBuilder(
        animation: settings,
        builder: (context, _) {
          return ThemeScope(
            controller: _themeController,
            child: AnimatedBuilder(
              animation: _themeController,
              builder: (context, _) {
                return MaterialApp(
                  title: 'My IDE',
                  debugShowCheckedModeBanner: false,
                  theme: buildIdeTheme(Brightness.light),
                  darkTheme: buildIdeTheme(Brightness.dark),
                  themeMode: _themeController.mode,
                  home: _UnsupportedScreenPage(screen: widget.screen),
                );
              },
            ),
          );
        },
      ),
    );
  }
}

class _UnsupportedScreenPage extends StatelessWidget {
  const _UnsupportedScreenPage({this.screen});

  /// 最新检测到的可用屏幕尺寸；null=未取到（直连调试时通道不可用，此时放行）。
  final Size? screen;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Scaffold(
      backgroundColor: colors.canvas,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.desktop_access_disabled_rounded,
                size: 56,
                color: colors.textMuted,
              ),
              const SizedBox(height: 20),
              Text(
                '屏幕不支持',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                  color: colors.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                'My IDE 需要至少 ${WindowLauncher.minWindowWidth.toInt()} × '
                '${WindowLauncher.minWindowHeight.toInt()} 的可用屏幕区域。'
                '当前屏幕小于最小窗口尺寸，请在更大的屏幕或调整显示缩放后重启。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: colors.textSecondary),
              ),
              if (screen != null) ...[
                const SizedBox(height: 10),
                // 动态门禁把检测值摆到明面上：外接屏是否真的被算进来，一眼可查。
                Text(
                  '当前检测到可用屏幕 ${screen!.width.toInt()} × '
                  '${screen!.height.toInt()}',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: colors.textMuted),
                ),
              ],
              const SizedBox(height: 10),
              Text(
                '屏幕变化会自动重判：把窗口拖到更大的显示器、'
                '插拔显示器或调整显示缩放后即时生效，无需重启。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: colors.textMuted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
