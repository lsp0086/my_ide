// H4 审批自动复核策略化（来源：Codex approvals_reviewer / guardian policy
// https://developers.openai.com/codex/agent-approvals-security +
// https://github.com/openai/codex/blob/main/codex-rs/core/src/guardian/policy.md）：
// 1) 风险四级走向：critical=deny、high=review（强制 ask，超时=拒绝
//    fail-closed）、low/medium=pass（走既有八档）；
// 2) 默认（无策略文件）引擎不干预，行为不变；
// 3) 策略文件损坏/非法（坏 JSON/version 错/未知域/非法枚举）→
//    fail-closed 全拒，修复/删除后热加载恢复；
// 4) 策略文件热加载：改写 mtime 变化后下一审批即按新策略执行；
// 5) 八档审批域归类（kind+标题分区标签 → 策略域）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show ApprovalAction, PendingApproval;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<Directory> _tempDir(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

PendingApproval _approval({
  String kind = 'command',
  String title = '执行命令',
  String detail = 'ls',
}) =>
    PendingApproval(kind: kind, title: title, detail: detail);

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
  });

  setUp(() async {
    final dir = await _tempDir('h4-policy-');
    ApprovalReviewPolicy.policyDirForTest = dir.path;
  });

  tearDown(() async {
    final dirPath = ApprovalReviewPolicy.policyDirForTest;
    ApprovalReviewPolicy.policyDirForTest = null;
    ApprovalReviewPolicy.resetPolicyCacheForTest();
    if (dirPath != null) {
      try {
        await Directory(dirPath).delete(recursive: true);
      } catch (_) {}
    }
  });

  File policyFile() => File(
        '${ApprovalReviewPolicy.policyDirForTest}/approval_review_policy.json',
      );

  group('H4 复核策略引擎', () {
    test('B3 策略文件超限按 policy-invalid 全拒且不无界读', () async {
      // 写一个超过 1MB 上限的策略文件：必须 deny-all，而不是整体载入解析。
      final big = StringBuffer('{"version":1,"padding":"');
      big.write('a' * (1024 * 1024 + 64));
      big.write('"}');
      await policyFile().writeAsString(big.toString());
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      final r = await ApprovalReviewPolicy.evaluate(_approval());
      expect(r, isNotNull, reason: 'B3：超限仍给出判定（非放行）');
      expect(r!.action, 'deny');
      expect(r.domain, 'policy-invalid');
      // 合法小策略恢复后正常求值。
      await policyFile().writeAsString('{"version":1,"risks":{"command":"low"}}');
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      final ok = await ApprovalReviewPolicy.evaluate(_approval());
      expect(ok?.domain, 'command');
      expect(ok?.action, 'pass');
    });

    test('无策略文件时引擎不干预且既有档位行为不变', () async {
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      expect(await ApprovalReviewPolicy.evaluate(_approval()), isNull,
          reason: 'H4：无策略文件 evaluate 必须返回 null（不干预）');
      expect(await gate.shouldProceed(ApprovalAction.auto, _approval(),
          sessionId: 's1'), isTrue, reason: 'H4：默认行为 auto 直放不变');
      expect(
        await gate.shouldProceed(ApprovalAction.deny, _approval(),
            sessionId: 's1'),
        isFalse,
      );
    });

    test('critical风险级直接拒绝（覆盖auto与ask档）', () async {
      await policyFile().writeAsString(jsonEncode({
        'version': 1,
        'risks': {'command': 'critical'},
      }));
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      expect(
        await gate.shouldProceed(ApprovalAction.auto, _approval(),
            sessionId: 's1'),
        isFalse,
        reason: 'H4：critical 必须 deny（覆盖 auto）',
      );
      expect(
        await gate.shouldProceed(ApprovalAction.ask, _approval(),
            sessionId: 's1'),
        isFalse,
        reason: 'H4：critical 必须 deny（覆盖 ask，策略严于档位）',
      );
      final verdict = await ApprovalReviewPolicy.evaluate(_approval());
      expect(verdict, isNotNull);
      expect(verdict!.action, 'deny');
      expect(verdict.risk, ApprovalRiskLevel.critical);
      expect(verdict.domain, 'command');
    });

    test('high风险级强制复核：auto提级ask且超时=拒绝（fail-closed）', () async {
      // 默认缺省映射：write-inside=low、command=high；本用例把区内写提为 high。
      await policyFile().writeAsString(jsonEncode({
        'version': 1,
        'risks': {'write-inside': 'high'},
      }));
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      final prev = ApprovalGate.approvalTimeoutForTest;
      ApprovalGate.approvalTimeoutForTest = const Duration(milliseconds: 150);
      try {
        // 区内写档位 auto：策略 high=review → 提级 ask，无审批人 → 超时拒绝。
        final ok = await gate.shouldProceed(
          ApprovalAction.auto,
          _approval(kind: 'file', title: '写入文件'),
          sessionId: 's1',
        );
        expect(ok, isFalse, reason: 'H4：high=review 无审批人时超时=拒绝（fail-closed）');
        expect(gate.takeApprovalTimeout('s1'), isTrue,
            reason: 'H4：复核走 ask 队列，超时必须留下超时定性');
      } finally {
        ApprovalGate.approvalTimeoutForTest = prev;
      }
    });

    test('high风险级复核被批准后放行', () async {
      await policyFile().writeAsString(jsonEncode({
        'version': 1,
        'risks': {'write-inside': 'high'},
      }));
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      final done = Completer<bool>();
      unawaited(
        gate
            .shouldProceed(
          ApprovalAction.auto,
          _approval(kind: 'file', title: '写入文件'),
          sessionId: 's1',
        )
            .then(done.complete),
      );
      for (var i = 0; i < 100 && !done.isCompleted; i++) {
        if (gate.pendingApproval != null) {
          gate.resolveApproval(true);
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await done.future, isTrue,
          reason: 'H4：high=review 人工批准后放行（走既有 ask 队列）');
    });

    test('low与medium风险级走既有档位不干预', () async {
      // 默认映射：browser=medium、write-inside=low，actions 缺省 low/medium=pass。
      await policyFile().writeAsString(jsonEncode({'version': 1}));
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      expect(
        await gate.shouldProceed(
          ApprovalAction.auto,
          _approval(kind: 'network', title: '浏览器操作'),
          sessionId: 's1',
        ),
        isTrue,
        reason: 'H4：medium=pass 走既有档位（auto 直放）',
      );
      expect(
        await gate.shouldProceed(
          ApprovalAction.auto,
          _approval(kind: 'file', title: '写入文件'),
          sessionId: 's1',
        ),
        isTrue,
        reason: 'H4：low=pass 走既有档位（auto 直放）',
      );
    });

    test('坏JSON策略文件fail-closed全拒且热加载修复后恢复', () async {
      await policyFile().writeAsString('{not-valid-json');
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      expect(
        await gate.shouldProceed(ApprovalAction.auto, _approval(),
            sessionId: 's1'),
        isFalse,
        reason: 'H4：坏 JSON 必须 fail-closed 拒绝',
      );
      final verdict = await ApprovalReviewPolicy.evaluate(_approval());
      expect(verdict!.domain, 'policy-invalid');
      // 热加载修复：mtime 变化后下一审批即恢复。
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await policyFile().writeAsString(jsonEncode({
        'version': 1,
        'risks': {'command': 'low'},
      }));
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      expect(
        await gate.shouldProceed(ApprovalAction.auto, _approval(),
            sessionId: 's1'),
        isTrue,
        reason: 'H4：策略文件修复后热加载恢复（不再 deny-all）',
      );
    });

    test('非法version/未知域/非法枚举同样fail-closed', () async {
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      final cases = <String>[
        jsonEncode({'version': 2}),
        jsonEncode({
          'version': 1,
          'risks': {'not-a-domain': 'low'},
        }),
        jsonEncode({
          'version': 1,
          'risks': {'command': 'extreme'},
        }),
        jsonEncode({
          'version': 1,
          'actions': {'low': 'allow-all'},
        }),
        jsonEncode([1, 2, 3]),
      ];
      for (final raw in cases) {
        ApprovalReviewPolicy.resetPolicyCacheForTest();
        await policyFile().writeAsString(raw);
        expect(
          await gate.shouldProceed(ApprovalAction.auto, _approval(),
              sessionId: 's1'),
          isFalse,
          reason: 'H4：非法策略必须 fail-closed（$raw）',
        );
      }
    });

    test('策略文件热加载：改写后下一审批按新策略执行', () async {
      await policyFile().writeAsString(jsonEncode({
        'version': 1,
        'risks': {'command': 'low'},
      }));
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      expect(
        await gate.shouldProceed(ApprovalAction.auto, _approval(),
            sessionId: 's1'),
        isTrue,
      );
      // 改写策略：command → critical → 下一审批直接拒绝（无重启、无重载调用）。
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await policyFile().writeAsString(jsonEncode({
        'version': 1,
        'risks': {'command': 'critical'},
      }));
      expect(
        await gate.shouldProceed(ApprovalAction.auto, _approval(),
            sessionId: 's1'),
        isFalse,
        reason: 'H4：策略文件热加载必须生效（mtime 变化即重读）',
      );
      // 删除文件 → 引擎回到不干预（同样无需重启）。
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await policyFile().delete();
      expect(
        await gate.shouldProceed(ApprovalAction.auto, _approval(),
            sessionId: 's1'),
        isTrue,
        reason: 'H4：策略文件删除后热加载回到默认不干预',
      );
    });

    test('八档审批域归类（kind+标题分区标签）', () {
      String domainOf(PendingApproval a) => ApprovalReviewPolicy.domainOf(a);
      expect(domainOf(_approval(kind: 'file-delete')), 'delete');
      expect(domainOf(_approval(kind: 'file', title: '写入文件')), 'write-inside');
      expect(domainOf(_approval(kind: 'file', title: '写入文件（工作区外）')),
          'write-outside');
      expect(domainOf(_approval(kind: 'file-create', title: '删除文件（敏感路径）')),
          'write-outside');
      expect(domainOf(_approval(kind: 'file-move', title: '移动文件（工作区外）')),
          'write-outside');
      expect(domainOf(_approval(kind: 'command')), 'command');
      expect(domainOf(_approval(kind: 'terminal-command')), 'command');
      expect(domainOf(_approval(kind: 'network', title: '抓取网页')), 'fetch');
      expect(domainOf(_approval(kind: 'network', title: '浏览器操作')), 'browser');
      expect(domainOf(_approval(kind: 'file-read')), 'read-outside');
      expect(domainOf(_approval(kind: 'mcp')), 'mcp');
      expect(domainOf(_approval(kind: 'computer')), 'computer');
      expect(domainOf(_approval(kind: 'hook')), 'hook');
      expect(domainOf(_approval(kind: 'subagent-delegate')), 'subagent');
      expect(domainOf(_approval(kind: 'unknown-kind')), 'other');
    });

    test('actions可按风险级覆写（medium提为deny）', () async {
      await policyFile().writeAsString(jsonEncode({
        'version': 1,
        'actions': {'medium': 'deny'},
      }));
      ApprovalReviewPolicy.resetPolicyCacheForTest();
      final gate = ApprovalGate();
      addTearDown(gate.dispose);
      expect(
        await gate.shouldProceed(
          ApprovalAction.auto,
          _approval(kind: 'network', title: '浏览器操作'),
          sessionId: 's1',
        ),
        isFalse,
        reason: 'H4：actions 覆写生效（medium=deny 拒绝浏览器域）',
      );
    });
  });
}
