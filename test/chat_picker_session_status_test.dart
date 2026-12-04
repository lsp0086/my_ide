import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/approval_gate.dart';

/// B1（Claude Code Agent view 口径，https://code.claude.com/docs/en/whats-new/ ）：
/// 多会话并行的阻塞态可见化回归。行为分两层：
/// 1) ApprovalGate.approvalCountForSession——按会话统计在途审批数
///    （队首归属 + 队列条目），供会话选择器渲染「待审批 N」徽标；
/// 2) 选择器接线（源码口径锚定）——_ChatPickerList 接收 runner、
///    条目副标题渲染运行/待审批/排队徽标、合并监听 chats+runner+
///    审批门禁使弹层挂起期间状态变化即时刷新。
void main() {
  group('approvalCountForSession 按会话在途审批计数', () {
    test('多会话排队按会话分计数，队首计入归属会话，空会话为全局口径', () async {
      final gate = ApprovalGate();
      final futures = <Future<bool>>[];
      try {
        futures
          ..add(gate.askApproval(
            PendingApproval(kind: 'file', title: 'a1', detail: 'd'),
            sessionId: 's-a',
          ))
          ..add(gate.askApproval(
            PendingApproval(kind: 'file', title: 'a2', detail: 'd'),
            sessionId: 's-a',
          ))
          ..add(gate.askApproval(
            PendingApproval(kind: 'file', title: 'b1', detail: 'd'),
            sessionId: 's-b',
          ))
          ..add(gate.askApproval(
            PendingApproval(kind: 'file', title: 'b2', detail: 'd'),
            sessionId: 's-b',
          ));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        // 队首 a1 归属 s-a；a2 在队列。
        expect(gate.approvalCountForSession('s-a'), 2);
        // b1/b2 均在队列，队首不归属 s-b。
        expect(gate.approvalCountForSession('s-b'), 2);
        // 空 sessionId = 全局口径（队首 + 全队列 3）。
        expect(gate.approvalCountForSession(''), 4);
        expect(gate.approvalCountForSession('s-other'), 0);

        // 决议队首（a1 放行）后计数随结算下降，泵出的新队首计入归属会话。
        gate.resolveApproval(true);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(gate.approvalCountForSession('s-a'), 1,
            reason: 'a1 已结算，a2 顶上成为队首仍计入 s-a');
        expect(gate.approvalCountForSession(''), 3);
        // 未知/空会话 id 之外的会话不受影响。
        expect(gate.approvalCountForSession('s-b'), 2);
      } finally {
        gate.endRun(sessionId: 's-a');
        gate.endRun(sessionId: 's-b');
        for (final f in futures) {
          try {
            await f;
          } catch (_) {}
        }
        gate.dispose();
      }
    });

    test('结算全部后计数归零（beginRun 清队列同口径）', () async {
      final gate = ApprovalGate();
      final futures = <Future<bool>>[];
      try {
        futures.add(gate.askApproval(
          PendingApproval(kind: 'file', title: 'c1', detail: 'd'),
          sessionId: 's-c',
        ));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(gate.approvalCountForSession('s-c'), 1);
        gate.resolveApproval(false);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(gate.approvalCountForSession('s-c'), 0);
        expect(gate.approvalCountForSession(''), 0);
      } finally {
        gate.endRun(sessionId: 's-c');
        for (final f in futures) {
          try {
            await f;
          } catch (_) {}
        }
        gate.dispose();
      }
    });
  });

  group('会话选择器状态徽标接线（源码口径锚定）', () {
    test('picker 条目渲染运行/待审批/排队徽标并合并监听 runner', () {
      final src = File('lib/ui/ide_shell_chat_composer.dart')
          .readAsStringSync();
      expect(src.contains('final AgentRunner? runner;'), isTrue,
          reason: 'picker 接收 runner（null 时退化为原样，不影响既有测试）');
      expect(src.contains('_sessionStatusLabel'), isTrue,
          reason: '条目副标题渲染状态徽标');
      expect(src.contains('approvalCountForSession'), isTrue,
          reason: '待审批计数取自审批门禁按会话统计');
      expect(src.contains("'运行中'"), isTrue);
      expect(src.contains("'待审批 \$n'"), isTrue);
      expect(src.contains("'排队 \$q'"), isTrue);
      expect(src.contains('Listenable.merge([widget.chats, r.approvals])'),
          isTrue,
          reason: 'D2 口径：merge 不含裸 runner，流式 delta 不驱动弹层重建');
      expect(src.contains('_subscribeRunner'), isTrue,
          reason: 'runner 结构态显式订阅（运行中/排队 N 徽标刷新链路）');
      expect(src.contains('addPostFrameCallback'), isTrue,
          reason: 'overlay 弹层通知顺延帧末重建，规避 build 期 setState 断言'
              '（chat_session_search_ui_test 复现的崩溃回归）');
      expect(src.contains('_pendingRefresh'), isTrue,
          reason: '同帧多次通知合并为一次重建');
      expect(src.contains('subtitle: _sessionStatusLabel(s.id)'), isTrue,
          reason: '会话条目副标题挂状态徽标');
    });

    test('打开对话列表传入 runner（_pickChat 接线）', () {
      final src = File('lib/ui/ide_shell_chat_sessions.dart')
          .readAsStringSync();
      expect(src.contains('runner: _runner,'), isTrue,
          reason: '对话列表弹层把 runner 交给 picker 渲染状态徽标');
    });

    test('approvalCountForSession 含来源注释（B1/Agent view 口径）', () {
      final src = File('lib/ai/approval_gate.dart').readAsStringSync();
      expect(src.contains('approvalCountForSession'), isTrue);
      expect(src.contains('code.claude.com/docs/en/whats-new'), isTrue,
          reason: '采纳项须注明来源链接');
    });
  });
}