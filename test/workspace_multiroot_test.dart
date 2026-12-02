import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' show Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart'
    show AgentMode, ApprovalAction, PendingApproval;
import 'package:my_ide/ai/agent_tools.dart' show AgentToolResult;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/fs/workspace_fs.dart';
import 'package:my_ide/main.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// F7 多根工作区（附加根）：审批档位分类（区内/区外八档）、展示名与
/// 持久化、嵌套/越界拒绝、资源管理器双根渲染、快照仍只锚主根。
/// fs 收敛点/链接逃逸等更细口径见 additional_roots_test.dart。
void main() {
  late Directory mainRoot;
  late Directory extraRoot;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    mainRoot = await Directory.systemTemp.createTemp('f7mr-main-');
    extraRoot = await Directory.systemTemp.createTemp('f7mr-extra-');
  });

  tearDown(() async {
    // 注册表清理：防静态附加根跨测试残留（fail-closed 不依赖用例自身注销）。
    WorkspaceFs.setAdditionalRoots(mainRoot.path, const []);
    for (final d in [mainRoot, extraRoot]) {
      try {
        if (await d.exists()) await d.delete(recursive: true);
      } catch (_) {}
    }
  });

  Future<WorkspaceController> openMain() async {
    final c = WorkspaceController();
    final err = await c.openFolder(mainRoot.path);
    expect(err, isNull);
    return c;
  }

  group('F7 审批档位：附加根按区内分类（ToolRegistry 端到端）', () {
    late ApprovalGate gate;
    late ToolRegistry registry;

    setUp(() {
      gate = ApprovalGate();
      ApprovalGate.approvalTimeoutSecondsForTest = 5;
      registry = ToolRegistry(gate: gate)
        // 区外档设为 ask：区内/区外分类差异由此可观测（区内 auto 直放）。
        ..approveCreateOutside = ApprovalAction.ask
        // 显式 auto 规则压掉 first-seen 提级，档位差异不被首次弹卡干扰。
        ..autoApprovalRules = [
          AutoApprovalRule(
            tool: 'write_file',
            pattern: '',
            action: ApprovalAction.auto,
          ),
        ];
    });

    tearDown(() {
      ApprovalGate.approvalTimeoutSecondsForTest = null;
      gate.dispose();
    });

    Future<AgentToolResult?> write(String path) =>
        registry.executeWithGuards(
      toolName: 'write_file',
      args: {'path': path, 'content': 'f7-content'},
      mode: AgentMode.agent,
      provider: AiProviderConfig(
        id: 'p1',
        name: 'p1',
        baseUrl: 'http://127.0.0.1:1',
        fullUrl: true,
      ),
      model: AiModelOption(id: 'm1'),
      rootPath: mainRoot.path,
      sessionId: 'f7',
    );

    /// 轮询等待审批卡出现（ask 档入队即弹）。
    Future<PendingApproval> waitForApproval() async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (gate.pendingApproval == null) {
        if (DateTime.now().isAfter(deadline)) {
          fail('审批未在限时内出现');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return gate.pendingApproval!;
    }

    test('附加根内 write/read 通过范围校验，按区内档直放（不弹区外审批）', () async {
      WorkspaceFs.setAdditionalRoots(mainRoot.path, [extraRoot.path]);
      final target = p.join(extraRoot.path, 'in-extra.txt');
      final res = await write(target);
      expect(res, isNotNull, reason: '区内档 auto 不得弹审批被拒');
      expect(res!.ok, isTrue, reason: res.output);
      expect(gate.pendingApproval, isNull, reason: '附加根写不得按区外档弹卡');
      expect(File(target).readAsStringSync(), 'f7-content');
      // read 工具同样按区内档放行：经 AgentTools 直接校验范围。
      final tools = (await registry.obtainWorkspaceTools(mainRoot.path))!;
      final read = await tools.execute('read_file', {'path': target});
      expect(read.ok, isTrue, reason: read.output);
      expect(read.output, contains('f7-content'));
    });

    test('两根之外仍按区外档 ask 弹卡（title 标注工作区外）', () async {
      WorkspaceFs.setAdditionalRoots(mainRoot.path, [extraRoot.path]);
      final outside = await Directory.systemTemp.createTemp('f7mr-out-');
      addTearDown(() async {
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      });
      final future = write(p.join(outside.path, 'x.txt'));
      final approval = await waitForApproval();
      expect(approval.title, contains('（工作区外）'));
      gate.resolveApproval(false);
      final res = await future;
      expect(res, isNull, reason: '拒绝后应返回 null（用户拒绝语义）');
      expect(File(p.join(outside.path, 'x.txt')).existsSync(), isFalse);
    });

    test('移除附加根后同路径写入立刻回到区外档', () async {
      WorkspaceFs.setAdditionalRoots(mainRoot.path, [extraRoot.path]);
      final target = p.join(extraRoot.path, 'after-remove.txt');
      final res = await write(target);
      expect(res?.ok, isTrue, reason: '移除前应按区内档直放');
      WorkspaceFs.setAdditionalRoots(mainRoot.path, const []);
      expect(
        WorkspaceFs(rootPath: mainRoot.path).zoneOf(target),
        FsZone.outside,
        reason: '移除后 zoneOf 必须回到区外',
      );
      final future = write(p.join(extraRoot.path, 'revert-check.txt'));
      final approval = await waitForApproval();
      expect(approval.title, contains('（工作区外）'), reason: '移除后写入按区外档');
      gate.resolveApproval(false);
      await future;
      expect(
        File(p.join(extraRoot.path, 'revert-check.txt')).existsSync(),
        isFalse,
      );
    });
  });

  group('F7 控制器：展示名与持久化', () {
    test('add/remove 展示名读写；未设置回退 basename', () async {
      final c = await openMain();
      addTearDown(() async {
        await c.closeWorkspace();
        c.dispose();
      });
      expect(
        await c.addAdditionalRoot(extraRoot.path, displayName: ' 我的库 '),
        isNull,
      );
      expect(c.displayNameOfAdditionalRoot(extraRoot.path), '我的库');
      // 空白展示名回退 basename。
      await c.removeAdditionalRoot(extraRoot.path);
      expect(await c.addAdditionalRoot(extraRoot.path), isNull);
      expect(
        c.displayNameOfAdditionalRoot(extraRoot.path),
        p.basename(extraRoot.path),
      );
    });

    test('session.json 持久化 {path,name}，重开同项目恢复展示名', () async {
      final c = await openMain();
      await c.addAdditionalRoot(extraRoot.path, displayName: '第二个项目根');
      await c.persistSessionNow();
      final session = File(
        p.join(mainRoot.path, '.my_ide', 'session.json'),
      ).readAsStringSync();
      expect(session, contains('"name":"第二个项目根"'));
      await c.closeWorkspace();
      c.dispose();
      final c2 = WorkspaceController();
      await c2.openFolder(mainRoot.path);
      addTearDown(() async {
        await c2.closeWorkspace();
        c2.dispose();
      });
      expect(c2.additionalRoots, [p.normalize(extraRoot.path)]);
      expect(c2.displayNameOfAdditionalRoot(extraRoot.path), '第二个项目根');
      // 树节点标题=展示名（而非目录 basename）。
      expect(c2.tree.last.name, '第二个项目根');
    });

    test('旧版 session（纯字符串数组）兼容恢复，展示名回退 basename', () async {
      final sessionFile = File(
        p.join(mainRoot.path, '.my_ide', 'session.json'),
      );
      await sessionFile.parent.create(recursive: true);
      await sessionFile.writeAsString(
        jsonEncode({
          'tabs': <String>[],
          'active': null,
          'additionalRoots': [extraRoot.path],
        }),
      );
      final c = WorkspaceController();
      await c.openFolder(mainRoot.path);
      addTearDown(() async {
        await c.closeWorkspace();
        c.dispose();
      });
      expect(c.additionalRoots, [p.normalize(extraRoot.path)]);
      expect(
        c.displayNameOfAdditionalRoot(extraRoot.path),
        p.basename(extraRoot.path),
      );
    });

    test('嵌套/越界添加被拒（子目录/父目录/重复/不存在）', () async {
      final c = await openMain();
      addTearDown(() async {
        await c.closeWorkspace();
        c.dispose();
      });
      final child = Directory(p.join(mainRoot.path, 'sub-f7'))..createSync();
      expect(await c.addAdditionalRoot(child.path), isNotNull,
          reason: '主根子目录（嵌套）拒绝');
      expect(await c.addAdditionalRoot(mainRoot.parent.path), isNotNull,
          reason: '主根父目录（反向嵌套）拒绝');
      expect(await c.addAdditionalRoot(mainRoot.path), isNotNull,
          reason: '与主根重复拒绝');
      expect(await c.addAdditionalRoot('/nonexistent_dir_f7mr'), isNotNull,
          reason: '不存在的文件夹拒绝');
      expect(await c.addAdditionalRoot(extraRoot.path), isNull);
      expect(await c.addAdditionalRoot(extraRoot.path), isNotNull,
          reason: '与既有附加根重复拒绝');
      final nested = Directory(p.join(extraRoot.path, 'nest-f7'))..createSync();
      expect(await c.addAdditionalRoot(nested.path), isNotNull,
          reason: '与既有附加根嵌套拒绝');
    });
  });

  group('F7 资源管理器双根渲染（widget）', () {
    // 整个 MyIdeApp 含常驻动画（状态栏/AI 面板轮询等），pumpAndSettle 永不
    // 收敛（widget_test.dart 基线亦只用单 pump）；改用有界泵等待异步装配。
    Future<void> pumpBounded(WidgetTester tester, {int rounds = 24}) async {
      for (var i = 0; i < rounds; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets('主根与附加根并列展示（展示名+分组），右键可移除附加根', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(const MyIdeApp());
      await tester.pump();
      final ws = WorkspaceScope.of(
        tester.element(find.text('资源管理器').first),
      );
      // 真实 IO（文件锁/目录扫描）在 widget 假异步区不完成，须包 runAsync
      // （与 ui_panel_regression_test.dart 同口径）。
      await tester.runAsync(() => ws.openFolder(mainRoot.path));
      await pumpBounded(tester);
      final err = await tester.runAsync(
        () => ws.addAdditionalRoot(
          extraRoot.path,
          displayName: '第二个项目根',
        ),
      );
      expect(err, isNull);
      await pumpBounded(tester);

      // 双根渲染：主根节点名保留，附加根以展示名为标题、归入"附加根"分组。
      expect(find.text(p.basename(mainRoot.path)), findsOneWidget);
      expect(find.text('附加根'), findsOneWidget);
      expect(find.text('第二个项目根'), findsOneWidget);

      // 右键附加根节点 → 菜单含"移除附加根" → 点击后立即收回且不删磁盘。
      await tester.tap(
        find.text('第二个项目根'),
        buttons: kSecondaryButton,
      );
      await pumpBounded(tester);
      expect(find.text('移除附加根'), findsOneWidget);
      await tester.tap(find.text('移除附加根'));
      await pumpBounded(tester);
      expect(find.text('第二个项目根'), findsNothing);
      expect(find.text('附加根'), findsNothing);
      expect(ws.additionalRoots, isEmpty);
      expect(Directory(extraRoot.path).existsSync(), isTrue);

      // 清理：widget 树卸载由框架负责，这里仅注销静态注册表（tearDown 兜底）。
    });
  });

  group('F7 快照边界', () {
    test('checkpoint 仍只锚主根：附加根文件不入快照', () async {
      final c = await openMain();
      addTearDown(() async {
        await c.closeWorkspace();
        c.dispose();
      });
      expect(await c.addAdditionalRoot(extraRoot.path), isNull);
      await File(p.join(mainRoot.path, 'main-file.txt')).writeAsString('m');
      await File(
        p.join(extraRoot.path, 'EXTRA_ONLY_F7MR.txt'),
      ).writeAsString('e');
      final store = CheckpointStore();
      await store.bindProject(mainRoot.path);
      addTearDown(() => store.dispose());
      final info = await store.checkpoint(message: 'chore: f7mr', kind: 'manual');
      expect(info, isNotNull);
      expect(info!.files, contains('main-file.txt'));
      expect(
        info.files.where((f) => f.contains('EXTRA_ONLY_F7MR')).toList(),
        isEmpty,
        reason: '附加根文件不得进入 checkpoint 快照（只锚主根）',
      );
    });
  });
}
