import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show PendingApproval;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/local_notifier.dart';

/// 可记录事件的 mock 通知通道：断言弹窗事件（标题/正文）与去重语义，
/// 不触 flutter_local_notifications 平台通道（flutter_test 无插件实现）。
class MockNotificationChannel implements LocalNotificationChannel {
  final List<({String title, String body})> events = [];
  Object? throwOnShow;

  @override
  Future<void> show({required String title, required String body}) async {
    final err = throwOnShow;
    if (err != null) throw err;
    events.add((title: title, body: body));
  }
}

void main() {
  setUp(() {
    // 恢复生产单例与延迟默认值，防用例间串扰。
    LocalNotifier.instanceForTest = null;
    ApprovalGate.pendingApprovalNotifyDelayForTest = const Duration(seconds: 30);
  });
  tearDown(() {
    LocalNotifier.instanceForTest = null;
    ApprovalGate.pendingApprovalNotifyDelayForTest = const Duration(seconds: 30);
  });

  group('LocalNotifier 基础行为', () {
    test('设置开关默认关：关后不调用通道（不产生事件）', () async {
      final channel = MockNotificationChannel();
      // enabled 注入 false 等价 SettingsStore.notifyDesktopEnabled 默认值。
      final notifier = LocalNotifier(
        channel: channel,
        enabled: () => false,
      );
      final delivered = await notifier.show('标题', '正文', tag: 't1');
      expect(delivered, isFalse, reason: '开关关闭应短路');
      expect(channel.events, isEmpty, reason: '关后不得触达通道');
    });

    test('开关开启后调用通道并记录事件', () async {
      final channel = MockNotificationChannel();
      final notifier = LocalNotifier(channel: channel, enabled: () => true);
      final delivered = await notifier.show('定时任务完成', '运行测试', tag: 'cron:job-a');
      expect(delivered, isTrue);
      expect(channel.events, hasLength(1));
      expect(channel.events.single.title, '定时任务完成');
      expect(channel.events.single.body, '运行测试');
    });

    test('同 tag 短窗内去重：第二条不调用通道；过期后可再发', () async {
      final channel = MockNotificationChannel();
      var now = DateTime(2026, 1, 1, 12);
      final notifier = LocalNotifier(
        channel: channel,
        enabled: () => true,
        now: () => now,
        dedupWindow: const Duration(seconds: 5),
      );
      expect(await notifier.show('a', '1', tag: 'same'), isTrue);
      // 3s 后同 tag：窗口内去重。
      now = now.add(const Duration(seconds: 3));
      expect(await notifier.show('a', '2', tag: 'same'), isFalse);
      expect(channel.events, hasLength(1), reason: '短窗内同 tag 不重复弹');
      // 不同 tag 不受去重影响。
      expect(await notifier.show('b', '3', tag: 'other'), isTrue);
      expect(channel.events, hasLength(2));
      // 6s 后同 tag：窗口已过，可再发。
      now = now.add(const Duration(seconds: 6));
      expect(await notifier.show('a', '4', tag: 'same'), isTrue);
      expect(channel.events, hasLength(3));
      expect(channel.events.last.body, '4');
    });

    test('无 tag 通知共用去重桶', () async {
      final channel = MockNotificationChannel();
      var now = DateTime(2026, 1, 1);
      final notifier = LocalNotifier(
        channel: channel,
        enabled: () => true,
        now: () => now,
      );
      expect(await notifier.show('x', '1'), isTrue);
      expect(await notifier.show('y', '2'), isFalse, reason: '无 tag 同桶去重');
      expect(channel.events, hasLength(1));
    });

    test('通道异常不抛出：返回 false 且不影响后续调用', () async {
      final channel = MockNotificationChannel()..throwOnShow = StateError('boom');
      final notifier = LocalNotifier(channel: channel, enabled: () => true);
      expect(await notifier.show('a', 'b', tag: 'e'), isFalse);
      channel.throwOnShow = null;
      expect(await notifier.show('a', 'c', tag: 'e'), isTrue);
    });

    test('notifyCronJobDone / notifyApprovalPending 按语义 tag 去重', () async {
      final channel = MockNotificationChannel();
      final notifier = LocalNotifier(channel: channel, enabled: () => true);
      expect(
        await notifier.notifyCronJobDone(jobId: 'j1', promptSnippet: '跑测试'),
        isTrue,
      );
      // 同 job 短窗内第二条被去重。
      expect(
        await notifier.notifyCronJobDone(jobId: 'j1', promptSnippet: '跑测试'),
        isFalse,
      );
      // 不同 job 不去重。
      expect(
        await notifier.notifyCronJobDone(jobId: 'j2', promptSnippet: '构建'),
        isTrue,
      );
      // 审批挂起提示独立 tag：同窗内多条挂起收敛为一条。
      expect(
        await notifier.notifyApprovalPending(title: '执行命令', detail: 'rm -rf'),
        isTrue,
      );
      expect(
        await notifier.notifyApprovalPending(title: '删除文件', detail: '/tmp/x'),
        isFalse,
      );
      expect(channel.events, hasLength(3));
    });
  });

  group('审批挂起触发链路（ApprovalGate 接线）', () {
    test('挂起超过阈值仍 pending：发一次本地通知', () async {
      final channel = MockNotificationChannel();
      LocalNotifier.instanceForTest = LocalNotifier(
        channel: channel,
        enabled: () => true,
        dedupWindow: const Duration(seconds: 1),
      );
      ApprovalGate.pendingApprovalNotifyDelayForTest =
          const Duration(milliseconds: 60);
      final gate = ApprovalGate();
      final fut = gate.askApproval(
        PendingApproval(
          kind: 'command',
          title: '执行命令',
          detail: 'flutter test',
        ),
        sessionId: 's-notify-1',
      );
      // 等 30s 阈值（测试注入 60ms）触发。
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(channel.events, hasLength(1), reason: '挂起超阈值应通知一次');
      expect(channel.events.single.title, contains('审批待处理'));
      expect(channel.events.single.title, contains('执行命令'));
      // 仍 pending：不再重复通知（单发语义）。
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(channel.events, hasLength(1));
      gate.resolveApproval(false);
      expect(await fut, isFalse);
      gate.dispose();
    });

    test('阈值内已结算：不发通知', () async {
      final channel = MockNotificationChannel();
      LocalNotifier.instanceForTest = LocalNotifier(
        channel: channel,
        enabled: () => true,
      );
      ApprovalGate.pendingApprovalNotifyDelayForTest =
          const Duration(milliseconds: 250);
      final gate = ApprovalGate();
      final fut = gate.askApproval(
        PendingApproval(kind: 'file', title: '写入文件', detail: 'a.dart'),
        sessionId: 's-notify-2',
      );
      gate.resolveApproval(true);
      expect(await fut, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(channel.events, isEmpty, reason: '审批已处理不得再通知');
      gate.dispose();
    });

    test('通知开关关闭：挂起超阈值也不触达通道（不崩不弹）', () async {
      // 默认 LocalNotifier 单例读 SettingsStore（本测试未初始化 → 关），
      // 且通道为生产插件通道——若误触达会在 flutter_test 下抛
      // MissingPluginException 并被 LocalNotifier 吞掉，这里以事件数恒 0
      // 断言"关后不调用通道"。
      final channel = MockNotificationChannel();
      LocalNotifier.instanceForTest = LocalNotifier(channel: channel);
      ApprovalGate.pendingApprovalNotifyDelayForTest =
          const Duration(milliseconds: 60);
      final gate = ApprovalGate();
      final fut = gate.askApproval(
        PendingApproval(kind: 'command', title: '执行命令', detail: 'ls'),
        sessionId: 's-notify-3',
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(channel.events, isEmpty, reason: '开关关闭不触达通道');
      gate.resolveApproval(false);
      expect(await fut, isFalse);
      gate.dispose();
    });

    test('多条并发挂起同窗收敛为一条（同 tag 去重）', () async {
      final channel = MockNotificationChannel();
      LocalNotifier.instanceForTest = LocalNotifier(
        channel: channel,
        enabled: () => true,
        dedupWindow: const Duration(seconds: 5),
      );
      ApprovalGate.pendingApprovalNotifyDelayForTest =
          const Duration(milliseconds: 60);
      final gate = ApprovalGate();
      final f1 = gate.askApproval(
        PendingApproval(kind: 'command', title: '命令一', detail: 'a'),
        sessionId: 's-notify-4',
      );
      final f2 = gate.askApproval(
        PendingApproval(kind: 'file', title: '写入二', detail: 'b'),
        sessionId: 's-notify-4',
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(channel.events, hasLength(1), reason: '同 tag 短窗收敛');
      gate.resolveApproval(true);
      gate.resolveApproval(false);
      expect(await f1, isTrue);
      expect(await f2, isFalse);
      gate.dispose();
    });
  });
}
