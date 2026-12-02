import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../diagnostics/app_logger.dart';
import '../settings/settings_store.dart';

/// I4：本地桌面通知（Cline auto-approve 的 OS 通知对照，来源
/// https://docs.cline.bot/features/auto-approve ）。flutter_local_notifications
/// 纯本地通道，无远程服务依赖。触发点：cron 定时任务完成（agent_runner_cron）、
/// 审批挂起超 30s 仍未处理（approval_gate）。
///
/// macOS 最小接入说明（按插件文档，v22.3.3）：
/// - 本地通知无需特殊 entitlement（Runner 未开 App Sandbox，见
///   macos/Runner/*.entitlements），Info.plist 无需新增键；
/// - UNUserNotificationCenter delegate 由插件注册时自接（
///   GeneratedPluginRegistrant 已含 FlutterLocalNotificationsPlugin），
///   Dart 侧仅需 initialize + show；macOS 10.14+ 初始化时可弹一次
///   系统授权弹窗（DarwinInitializationSettings.requestAlertPermission）。
/// - 真实弹窗后验路径：设置开启 notifyDesktopEnabled 后触发任一 cron
///   任务/审批挂起，观察系统通知中心。
///
/// 通道抽象 [LocalNotificationChannel] 可注入：测试用 mock 通道断言事件
/// 与去重，不触平台通道（flutter_test 无插件实现，直调必抛 MissingPlugin）。
abstract class LocalNotificationChannel {
  Future<void> show({required String title, required String body});
}

/// 生产通道：懒初始化插件（桌面三平台最小配置），失败不抛（通知属旁路
/// 能力，失败只 warn 不影响主流程）。
class PluginNotificationChannel implements LocalNotificationChannel {
  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;
  int _nextId = 1;

  Future<void> _ensureInitialized() async {
    if (_initialized) return;
    // Darwin（iOS/macOS）：本地通知权限在初始化时申请；badge 不申请
    //（桌面无 App 图标角标语义），声音跟随系统默认。
    const darwin = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    const linux = LinuxInitializationSettings(defaultActionName: '显示通知');
    // Windows 8+ 需要 AUMID + 固定 GUID 标识应用（插件文档要求）。
    const windows = WindowsInitializationSettings(
      appName: 'my_ide',
      appUserModelId: 'com.my-ide.desktop',
      guid: '8f14e45f-ceea-467f-a8d5-4c57b8a2d6f1',
    );
    final settings = InitializationSettings(
      iOS: darwin,
      macOS: darwin,
      linux: linux,
      windows: windows,
    );
    await _plugin.initialize(settings: settings);
    _initialized = true;
  }

  @override
  Future<void> show({required String title, required String body}) async {
    await _ensureInitialized();
    // 平台细节传空 = 全默认（macOS 走 Darwin 默认 presentation）；递增 id
    // 让连续事件不互相覆盖（同 id 会替换旧通知）。
    await _plugin.show(
      id: _nextId++,
      title: title,
      body: body,
      notificationDetails: const NotificationDetails(),
    );
  }
}

/// 本地桌面通知服务（进程单例 [instance]）。
///
/// - 开关：settings `notifyDesktopEnabled`（默认 false，见
///   [SettingsStore.notifyDesktopEnabled]）。关后 [show] 直接返回，不调用
///   通道（测试注入 [enabled] 模拟开关翻转）。
/// - 去重：同 tag 在 [dedupWindow]（默认 5s）内不重复弹——cron 多任务
///   同拍完成/多条审批同窗挂起时收敛为一条，不打扰。
/// - 失败容错：通道异常只 warn 不抛。
class LocalNotifier {
  LocalNotifier({
    LocalNotificationChannel? channel,
    bool Function()? enabled,
    DateTime Function()? now,
    this.dedupWindow = const Duration(seconds: 5),
  }) : _channel = channel ?? PluginNotificationChannel(),
       _enabled = enabled ?? _defaultEnabled,
       _now = now ?? DateTime.now;

  static bool _defaultEnabled() {
    try {
      return SettingsStore.maybeInstance?.notifyDesktopEnabled ?? false;
    } catch (_) {
      return false;
    }
  }

  final LocalNotificationChannel _channel;
  final bool Function() _enabled;
  final DateTime Function() _now;

  /// 同 tag 去重窗口。
  final Duration dedupWindow;

  final Map<String, DateTime> _lastShownByTag = {};

  /// 发一条本地通知。返回 true=已交付通道；false=被开关/去重拦截或发送失败。
  /// [tag] 相同的通知在去重窗口内合并（窗口过期后可再发）。
  Future<bool> show(String title, String body, {String? tag}) async {
    if (!_enabled()) return false;
    final key = tag ?? '';
    final now = _now();
    final last = _lastShownByTag[key];
    if (last != null && now.difference(last) < dedupWindow) return false;
    // 先占去重坑再调通道：并发同 tag（如同一拍多条审批挂起同时到点）
    // 不会双双越过检查重复弹；发送失败释放占坑，允许紧接的重试。
    _lastShownByTag[key] = now;
    try {
      await _channel.show(title: title, body: body);
    } catch (e) {
      _lastShownByTag.remove(key);
      try {
        AppLogger.instance.warn('notify', '本地通知发送失败：$e');
      } catch (_) {}
      return false;
    }
    return true;
  }

  /// 审批挂起提示（approval_gate 调用）：挂起超时阈值处只发一次，
  /// 多条并发挂起按同 tag 去重收敛。
  Future<bool> notifyApprovalPending({
    required String title,
    required String detail,
  }) => show('审批待处理：$title', detail, tag: 'approval-pending');

  /// cron 定时任务完成提示（agent_runner_cron 调用）：按 job id 去
  /// 重，同拍多任务各自一条。
  Future<bool> notifyCronJobDone({required String jobId, required String promptSnippet}) =>
      show('定时任务完成', promptSnippet, tag: 'cron:$jobId');

  /// 测试钩子：清空去重窗口记录。
  @visibleForTesting
  void clearDedupForTest() => _lastShownByTag.clear();

  static LocalNotifier? _instance;

  /// 进程单例（approval_gate / cron 无构造注入点，走全局访问）。
  static LocalNotifier get instance => _instance ??= LocalNotifier();

  /// 测试注入/恢复单例（approval_gate 触发链路断言用）。
  @visibleForTesting
  static set instanceForTest(LocalNotifier? value) => _instance = value;
}
