import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';

/// 规则1 #4：跨 Runner 同会话在途声明。远控 Runner 与主窗口 Runner 双
/// 实例共享同一个 ChatStore/审批门，但 AgentRunner._runningSessions 仅
/// 实例内互斥——两个入口可对同一会话并发跑回合、消息交错。声明下沉到
/// 共享层：run() 开跑前 tryAcquire、finally 三路径 releaseSession，
/// 拿不到声明的第二入口直接拒绝开跑。
void main() {
  test('tryAcquire/release/isSessionInFlight：互斥与幂等语义', () {
    final chats = ChatStore();
    addTearDown(chats.dispose);

    expect(chats.tryAcquireSession('s-1'), isTrue);
    expect(chats.isSessionInFlight('s-1'), isTrue);

    // 第二入口（远控 Runner）拿不到声明 → 拒绝开跑。
    expect(chats.tryAcquireSession('s-1'), isFalse);

    // 空 sessionId 兜底不登记（旧单测/兜底路径不因此被拒）。
    expect(chats.tryAcquireSession(''), isTrue);

    // release 后可再声明：正常结束/异常/取消 finally 三路径都不泄漏。
    chats.releaseSession('s-1');
    expect(chats.isSessionInFlight('s-1'), isFalse);
    expect(chats.tryAcquireSession('s-1'), isTrue);

    // 幂等 release：未持有/重复释放均为无操作。
    chats.releaseSession('s-1');
    chats.releaseSession('s-1');
    chats.releaseSession('nobody');
    expect(chats.isSessionInFlight('s-1'), isFalse);

    // 不同会话互不影响。
    expect(chats.tryAcquireSession('s-2'), isTrue);
    expect(chats.isSessionInFlight('s-1'), isFalse);
    expect(chats.isSessionInFlight('s-2'), isTrue);
  });

  test('接线口径：run() 开跑前 tryAcquire、拒绝文案明确、finally release', () {
    final src = File('lib/ai/agent_runner_run.dart').readAsStringSync();
    expect(
      src.contains('_chats.tryAcquireSession(sessionId)'),
      isTrue,
      reason: '两个 Runner 入口共享 ChatStore 的互斥必须接线在 run 路径',
    );
    expect(
      src.contains('kOtherEntryRunningNotice'),
      isTrue,
      reason: '第二入口拒绝文案必须明确（不含糊吞掉或静默重试）',
    );
    expect(
      src.contains('_chats.releaseSession('),
      isTrue,
      reason: '回合结束必须成对释放，否则声明泄漏会永久锁死该会话',
    );
  });
}