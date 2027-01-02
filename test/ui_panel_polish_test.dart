import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/diagnostics/diagnostics_store.dart';
import 'package:my_ide/i18n/app_strings.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/shortcut_controller.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:my_ide/ui/empty_state.dart';
import 'package:my_ide/ui/file_preview.dart';
import 'package:my_ide/ui/ide_shell.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/safe_delete.dart';

/// UI 打磨批次回归（任务清单 D 组）：
/// - 文件树虚拟化（扁平可见行 + ListView.builder，行数受视口约束）；
/// - 流式重建收窄（尾块独立子树，面板不随 delta 重建，源码口径）；
/// - 会话运行中输入框保持可编辑、仅发送被禁（源码口径）；
/// - 运行中发送三门禁（快捷键/粘贴兜底/发送键）放行，排队/打断由
///   _sendMessage 按 chat.queueMode 分派（T-QUEUE 接线口径）；
/// - 活动栏窄窗口可滚动无溢出；气泡短版本标识与自适应宽度；
/// - 统一 EmptyState 组件（含终端/会话选择器/Git 三处收敛）；
/// - AI 面板头部按钮 28px 真宽；弹层定位 clamp 窄 overlay 兜底；
/// - 欢迎页速查卡 hint 标明真实命令入口；
/// - 输入 hint 精简 + tooltip；
/// - 大文件提示合并单条可关闭；编辑器工具行图标 toggle。
/// 命名口径：用例名描述行为，不做代次式命名。
Future<String> readLib(String relPath) async {
  // 整库口径：主文件 + 同名 `_` 前缀 part 拼接（库拆分后断言不漂移）。
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent.listSync().whereType<File>().where((f) {
    final name = f.uri.pathSegments.last;
    return name.startsWith('${stem}_') && name.endsWith('.dart');
  }).toList()..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

/// 完整外壳宿主（活动栏窄窗口/头部按钮几何断言共用）：
/// 顶层——多个 group 的 widget 用例都要挂 IdeShell 验证真实布局。
Widget ideShellHost() {
  return MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: SettingsScope(
      store: SettingsStore.instance,
      child: ThemeScope(
        controller: ThemeController(),
        child: ShortcutScope(
          controller: ShortcutController(),
          child: ChatScope(
            store: ChatStore(),
            child: CheckpointScope(
              store: CheckpointStore(),
              child: DiagnosticsScope(
                store: DiagnosticsStore(),
                child: const IdeShell(),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() condition, {
    int maxMs = 10000,
  }) async {
    var waited = 0;
    while (waited < maxMs) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      waited += 50;
      await tester.pump();
      if (condition()) return;
    }
    fail('pumpUntil 条件超时未满足');
  }

  Widget host(Widget child) => MaterialApp(
    theme: buildIdeTheme(Brightness.dark),
    home: ThemeScope(
      controller: ThemeController(),
      child: Scaffold(body: child),
    ),
  );

  group('文件树虚拟化（扁平可见行 + builder）', () {
    testWidgets('行数受视口约束：视口外的文件行不构建', (tester) async {
      final dir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('ft_virtual_'),
      );
      addTearDown(() {
        safeDeleteDir(dir!);
      });
      // 文件平铺在根目录（根的首层子项随 loadTree 加载，无需手动展开）：
      // 121 行（根 + 120 文件），小视口下只有部分行应进 Element 树。
      for (var i = 0; i < 120; i++) {
        File(
          '${dir!.path}/f${i.toString().padLeft(3, '0')}.txt',
        ).writeAsStringSync('x');
      }

      final ws = WorkspaceController();
      addTearDown(ws.dispose);
      await tester.runAsync(() => ws.openFolder(dir!.path));

      // 小视口（高 600 逻辑像素）：旧实现 121 行全量挂载，虚拟化后仅视口
      // （+cacheExtent）内的行进 Element 树。
      final oldPhysical = tester.view.physicalSize;
      final oldRatio = tester.view.devicePixelRatio;
      addTearDown(() {
        tester.view.physicalSize = oldPhysical;
        tester.view.devicePixelRatio = oldRatio;
      });
      tester.view.physicalSize = const Size(400, 600);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(host(FileExplorerPanel(workspace: ws)));
      await pumpUntil(
        tester,
        () => find.text('f000.txt').evaluate().isNotEmpty,
      );

      // 结构断言：树主体为 ListView.builder（SliverChildBuilderDelegate）。
      final listView = tester.widget<ListView>(find.byType(ListView).first);
      expect(listView.childrenDelegate, isA<SliverChildBuilderDelegate>());

      // 视口外行不构建：首文件可见，深处的 f100 不可达。
      expect(find.text('f000.txt'), findsOneWidget);
      expect(find.text('f100.txt'), findsNothing);
      final builtFileRows = tester
          .widgetList<Text>(
            find.byWidgetPredicate(
              (w) =>
                  w is Text && RegExp(r'^f\d{3}\.txt$').hasMatch(w.data ?? ''),
            ),
          )
          .length;
      expect(builtFileRows, lessThan(40), reason: '虚拟化后可见行应远小于 120');
    });

    testWidgets('展开/折叠经中央状态：懒目录点击展开加载、再点收拢', (tester) async {
      final dir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('ft_toggle_'),
      );
      addTearDown(() {
        safeDeleteDir(dir!);
      });
      Directory('${dir!.path}/sub').createSync(recursive: true);
      File('${dir.path}/sub/inner.txt').writeAsStringSync('inner');
      File('${dir.path}/top.txt').writeAsStringSync('top');

      final ws = WorkspaceController();
      addTearDown(ws.dispose);
      await tester.runAsync(() => ws.openFolder(dir.path));

      await tester.pumpWidget(host(FileExplorerPanel(workspace: ws)));
      await pumpUntil(tester, () => find.text('sub').evaluate().isNotEmpty);

      // 默认口径：只展开根下一层，子目录 sub 收起且占位未加载。
      expect(find.text('inner.txt'), findsNothing);

      // 首次点击 sub：中央展开集合加入 + 懒加载接通（expandDir）。真实目录
      // IO 在 widget 假异步区永不完成，必须走 runAsync 泵（expandDir 幂等）。
      await tester.tap(find.text('sub'));
      await tester.runAsync(() => ws.expandDir('${dir.path}/sub'));
      await tester.pump();
      await pumpUntil(
        tester,
        () => find.text('inner.txt').evaluate().isNotEmpty,
      );

      // 滚动/重建不丢状态：再点一次收拢，子行消失。
      await tester.tap(find.text('sub'));
      await tester.pump();
      expect(find.text('inner.txt'), findsNothing);
    });
  });

  group('流式重建收窄（源码口径）', () {
    test('面板不监听裸 runner，尾块为独立 AnimatedBuilder(runner) 子树', () async {
      final chat = await readLib('ui/ide_shell.dart');
      // 外层 Listenable.merge 不再含裸 runner（流式 delta 不再整面板重建）。
      expect(
        RegExp(
          r'Listenable\.merge\(\s*\[\s*chats,\s*runner\.approvals',
        ).hasMatch(chat),
        isTrue,
        reason: '外层监听应为 chats+approvals+settings+workspace',
      );
      expect(
        RegExp(r'Listenable\.merge\(\s*\[\s*chats,\s*runner,').hasMatch(chat),
        isFalse,
        reason: '裸 runner 不得再进外层 merge',
      );
      // 结构态代理：runner 通知按结构签名去重后才 setState。
      expect(chat.contains('_onRunnerStructureChanged'), isTrue);
      expect(chat.contains('_runnerStructureSig'), isTrue);

      final streaming = await readLib('ui/ide_shell_chat_streaming.dart');
      // 尾块槽：内部 AnimatedBuilder(runner) 消费 delta，空闲零高占位。
      expect(streaming.contains('class _StreamingTailSlot'), isTrue);
      final slotStart = streaming.indexOf('class _StreamingTailSlot');
      final slotSeg = streaming.substring(
        slotStart,
        streaming.indexOf('class StreamingBlock'),
      );
      expect(slotSeg.contains('AnimatedBuilder'), isTrue);
      expect(slotSeg.contains('animation: runner'), isTrue);
      expect(slotSeg.contains('isSessionRunning(sessionId)'), isTrue);

      final build = await readLib('ui/ide_shell_chat_build.dart');
      // 消息区把常驻尾块槽接入分片列表（不再按 isSessionRunning 条件内联）。
      expect(
        build.contains('_StreamingTailSlot('),
        isTrue,
        reason: '气泡列表尾接入独立尾块子树',
      );
    });
  });

  group('运行中发送入口与排队/打断接线', () {
    test('发送/停止键跟随输入框文本重建（在途打完字要变排队发送）', () async {
      final build = await readLib('ui/ide_shell_chat_build.dart');
      // 真机缺陷：主键判定在 build 期一次算死，外层不跟 TextEditingController
      // 重建 → 在途时打完字按钮仍显示「停止本轮」，一点就中断本轮，排队追问
      // 永远排不上（用户观感「排队只能排一条」）。判定必须挪进跟随输入框的
      // ListenableBuilder 里重算。
      const judge = 'final stopNow = inTransit && !_composerHasContent;';
      final judgeIdx = build.indexOf(judge);
      expect(judgeIdx, greaterThan(0), reason: '主键判定要在跟随输入框的 builder 里算');
      final head = build.substring(0, judgeIdx);
      final listenableIdx = head.lastIndexOf('listenable: _controller');
      expect(listenableIdx, greaterThan(0), reason: '判定前应已进入 _controller 监听作用域');
      // 旧写法：build 期一次性算死，脸上写死后再没机会变。
      expect(
        build.contains('final primaryIsStop = inTransit && !_composerHasContent;'),
        isFalse,
      );
      expect(build.contains('interruptMode: primaryIsStop'), isFalse);
      expect(build.contains('label: primaryIsStop'), isFalse);
    });

    test('输入框只按“是否打开项目”限 readOnly', () async {
      final chat = await readLib('ui/ide_shell.dart');
      expect(chat.contains('enableInteractiveSelection: hasProject'), isTrue);
      expect(chat.contains('readOnly: !hasProject'), isTrue);
      expect(chat.contains('enableInteractiveSelection: canCompose'), isFalse);
      expect(chat.contains('readOnly: !canCompose'), isFalse);
    });

    test('快捷键/粘贴兜底/发送键三门禁改为 hasProject，运行中可达', () async {
      final build = await readLib('ui/ide_shell_chat_build.dart');
      // ⌘/Ctrl+Enter：门禁为 hasProject（原 canCompose 含 !activeLocked，
      // 会话在途时整条快捷键被丢弃，排队/打断 UI 不可达）。主操作入口
      // 自 Trae 口径统一为 _primaryComposerAction（在途空内容=停止本轮，
      // 其余=发送/入队），门禁语义不变。
      expect(
        RegExp(
          r'if \(isSendEvent && hasProject\) \{\s*_primaryComposerAction\(\);',
        ).hasMatch(build),
        isTrue,
        reason: '快捷键应放行运行中的发送，由主操作入口分派',
      );
      // 粘贴兜底：粘图只入 _images 桶、不发送，与发送能力无关。
      expect(build.contains('isPaste && hasProject'), isTrue);
      // 发送键：已打开项目才可点（运行中同样可达，由主操作入口决定
      // 是停止还是发送）。
      expect(
        RegExp(
          r'hasProject\s*\?\s*_primaryComposerAction\s*:\s*null',
        ).hasMatch(build),
        isTrue,
      );
      // 反模式：三门禁不得再引用 canCompose。
      expect(build.contains('if (canCompose) {'), isFalse);
      expect(build.contains('isPaste && canCompose'), isFalse);
      expect(build.contains('canCompose ? _primaryComposerAction : null'), isFalse);
      // 停止键能力不变：运行中会话仍走 requestCancel。
      // 第6轮-C2：换行无关——dart format 曾把实参拆行。
      // 停止键目标会话标识现为 activeId（= chats.active?.id，同一语义），
      // 并保留 keepQueue 以不丢弃已排队追问。
      expect(
        RegExp(r'requestCancel\(\s*sessionId: activeId').hasMatch(build),
        isTrue,
      );
      expect(build.contains('keepQueue: true'), isTrue);
      // 语音入口等其他入口仍按 canCompose 门禁（未随本次变更）：当前形态是
      // InkWell.onTap 三元里的 `canCompose && hasProject && ...`，不再是
      // 旧的 `enabled: canCompose`。
      expect(
        RegExp(r'onTap:\s*\(canCompose &&\s*hasProject').hasMatch(build),
        isTrue,
      );
    });

    test('_sendMessage 内按 chat.queueMode 分派排队/打断并接排队条', () async {
      final streaming = await readLib('ui/ide_shell_chat_streaming.dart');
      final seg = streaming.substring(
        streaming.indexOf('Future<void> _sendMessage()'),
      );
      // 在途判定后按设置分派：queue 入队 / interrupt 打断后继续发送。
      expect(seg.contains("getString('chat.queueMode') ?? 'queue'"), isTrue);
      expect(seg.contains('_enqueueWhileRunning('), isTrue);
      // interrupt：保留已排队追问（keepQueue）并等本轮收尾再发，否则
      // 新消息会被 run 入口入队、滞留到下次 run。
      expect(
        seg.contains('requestCancel(sessionId: activeId, keepQueue: true)'),
        isTrue,
      );
      expect(seg.contains('_awaitSessionIdle(runner, activeId)'), isTrue);
      // 入队走 runner.queueMessage（排队条同源数据）。
      expect(streaming.contains('runner.queueMessage('), isTrue);
      // 入队被拒（depth==0，会话已删除）时保留草稿并提示，不能清空输入。
      expect(streaming.contains('排队失败：会话已不可用，内容保留在输入框'), isTrue);
      // 排队条接线：输入区外上方 + runner 按会话出队 API。
      final build = await readLib('ui/ide_shell_chat_build.dart');
      expect(build.contains('QueuedMessagesStrip('), isTrue);
      final queue = await readLib('ui/ide_shell_chat_queue.dart');
      expect(queue.contains('queuedMessagesOf'), isTrue);
      expect(queue.contains('clearQueue'), isTrue);
      expect(queue.contains('dequeueMessage'), isTrue);
      // 停止键保留排队：keepQueue 防静默丢弃已排队追问。
      expect(
        build.contains('keepQueue: true'),
        isTrue,
        reason: '停止只停当前轮，排队条里的追问不能被静默清掉',
      );
    });
  });

  group('T-DOCK 底部停靠面板（中间列下部）', () {
    // 布局口径：终端/浏览器控制台停在"资源管理器右侧的中间列下部"，
    // 不占满工作区底部全宽、不把三栏整体顶起（对齐 VS Code/Trae）。
    // 终端 Widget 行为单测在 ui_terminal_panel_test.dart。
    test('工作区三层结构：资源管理器全高 | 中间列(编辑器+停靠面板) | AI 全高', () async {
      final build = await readLib('ui/ide_shell_build.dart');
      // 主区为 Row：侧栏与 AI 在 Row 顶层（全高），中间为 Column（编辑器+停靠）。
      expect(build.contains('return Row('), isTrue);
      expect(build.contains('Expanded(\n              child: Column('), isTrue);
      // 停靠面板挂在中间 Column 尾部（不再有占满宽度的外层 Column 终端条）。
      expect(build.contains('_BottomDockPanel('), isTrue);
      expect(build.contains('_showBottomPanel'), isTrue);
      expect(build.contains('_bottomPanelHeight'), isTrue);
    });

    test('中间编辑器列最小宽按比例：拖宽两侧面板不挤成细条', () async {
      final shell = await readLib('ui/ide_shell.dart');
      final build = await readLib('ui/ide_shell_build.dart');
      // 比例常量与 280px 绝对下限并存：窄窗仍以绝对下限为准（0.3×T<280）。
      expect(
        shell.contains('static const double _minEditorRatio = 0.3;'),
        isTrue,
      );
      // 中间列下限 = max(_minEditor, ratio×工作区宽)。
      expect(build.contains('total * _IdeShellState._minEditorRatio'), isTrue);
      // 两侧拖拽上界与布局上界都按 minEditor 让位（布局同源，缩窗同样保住）。
      expect(RegExp(r'8 -\s+minEditor\)').allMatches(build).length, 2);
      expect(
        RegExp(
          r'_explorerWidth\.clamp\(\s*_IdeShellState\._minExplorer,\s*dragMaxExplorer\s*\)',
        ).hasMatch(build),
        isTrue,
      );
      expect(
        RegExp(
          r'_aiWidth\.clamp\(_IdeShellState\._minAi, dragMaxAi\)',
        ).hasMatch(build),
        isTrue,
      );
    });

    test('停靠面板双页签：终端 + 浏览器控制台（console 可视化读认领 service）', () async {
      final dock = await readLib('ui/ide_shell_bottom_dock.dart');
      expect(
        dock.contains("_BottomPanelTab { terminal, console, problems }"),
        isTrue,
      );
      expect(dock.contains('TerminalPanel('), isTrue);
      expect(dock.contains('_BrowserConsoleView('), isTrue);
      // 控制台视图读 BrowserConsoleStore 条目（700ms 轮询 + seq 去重刷新）。
      expect(dock.contains('service.console.tail(200)'), isTrue);
      expect(dock.contains('e.format()'), isTrue);
      // 壳层登记认领的 service（pageOpened 归属）供控制台页签读取。
      final shell = await readLib('ui/ide_shell.dart');
      expect(shell.contains('_browserService = e.service;'), isTrue);
      expect(shell.contains('browserService: _browserService'), isTrue);
    });

    test('命令面板含 terminal:toggle 与 console:toggle 两个入口', () async {
      // 非 macOS 无系统菜单栏：命令面板是停靠面板的兜底入口。
      // readLib 是真实 IO——必须走普通 test，不能进 testWidgets 的
      // FakeAsync（await 真实文件读取永不完成会挂死用例）。
      final palette = await readLib('ui/command_palette.dart');
      expect(palette.contains("id: 'terminal:toggle'"), isTrue);
      expect(palette.contains("id: 'console:toggle'"), isTrue);
      final shell = await readLib('ui/ide_shell.dart');
      expect(shell.contains("case 'console:toggle':"), isTrue);
      expect(
        shell.contains("_openBottomPanel(_BottomPanelTab.console)"),
        isTrue,
      );
    });
  });

  group('活动栏窄窗口（可滚动）', () {
    // 源码口径单独走普通 test（readLib 真实 IO 不得进 testWidgets 的
    // FakeAsync——await 真实文件读取永不完成会挂死用例）。
    test('活动栏中段图标区为可滚动结构', () async {
      final chrome = await readLib('ui/ide_shell_chrome.dart');
      expect(chrome.contains('SingleChildScrollView'), isTrue);
      final barStart = chrome.indexOf('class _ActivityBar');
      final barEnd = chrome.indexOf('class _ActivityIcon');
      final barSeg = chrome.substring(barStart, barEnd);
      expect(barSeg.contains('Expanded('), isTrue, reason: '滚动区占中段');
    });

    testWidgets('窗口高 400px 时活动栏不 RenderFlex overflow，设置钮可达', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      final oldPhysical = tester.view.physicalSize;
      final oldRatio = tester.view.devicePixelRatio;
      addTearDown(() {
        tester.view.physicalSize = oldPhysical;
        tester.view.devicePixelRatio = oldRatio;
      });
      tester.view.physicalSize = const Size(1000, 400);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(ideShellHost());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 修复前：11 个图标 + 设置固定高约 492px > 可视区，Column 溢出黄黑条。
      expect(tester.takeException(), isNull);
      // 设置按钮钉底仍可命中。
      expect(find.byTooltip('设置'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  group('气泡尾版本标识与自适应宽度', () {
    test('短版本标识：取随机段前 7 字符，完整 id 不再直出', () {
      expect(shortVersionId('1732684800000000-3fk2m9x1'), '3fk2m9x');
      expect(shortVersionId('1234567890-abc'), 'abc');
      expect(shortVersionId('plainlongid'), 'plainlo');
      expect(shortVersionId('ab'), 'ab');
      expect(shortVersionId('  '), '');
    });

    test('气泡尾部渲染短标识 + Tooltip 全 id（源码口径）', () async {
      final bubble = await readLib('ui/ide_shell_chat_bubble.dart');
      expect(bubble.contains('shortVersionId(versionId!)'), isTrue);
      expect(bubble.contains("message: '版本 \$versionId'"), isTrue);
      // 旧形态（整串 id 直接进 Text）不得回归。
      expect(RegExp(r"Text\(\s*'版本 \$versionId'").hasMatch(bubble), isFalse);
    });

    test('气泡/流式块 maxWidth：助手满宽、用户气泡 70% 封顶 560', () async {
      // 助手/流式块满宽直排（对照 Trae 截图轮：取消 560 封顶，宽面板
      // 不再右侧留白）；无限宽仅作防失控兜底。
      expect(chatBubbleMaxWidthForTest(380), 380);
      expect(chatBubbleMaxWidthForTest(420), 420);
      expect(chatBubbleMaxWidthForTest(560), 560);
      expect(chatBubbleMaxWidthForTest(700), 700);
      expect(chatBubbleMaxWidthForTest(double.infinity), 560);
      // 用户气泡：面板宽 70%，封顶 560。
      expect(chatBubbleMaxWidthForTest(380, isUser: true), closeTo(266, 0.01));
      expect(chatBubbleMaxWidthForTest(700, isUser: true), closeTo(490, 0.01));
      expect(chatBubbleMaxWidthForTest(1000, isUser: true), 560);
      expect(chatBubbleMaxWidthForTest(double.infinity, isUser: true), 560);

      final bubble = await readLib('ui/ide_shell_chat_bubble.dart');
      final streaming = await readLib('ui/ide_shell_chat_streaming.dart');
      expect(
        RegExp(
          r'chatBubbleMaxWidthForTest\(\s*box\.maxWidth,\s*isUser: isUser,?\s*\)',
        ).hasMatch(bubble),
        isTrue,
      );
      expect(
        streaming.contains('chatBubbleMaxWidthForTest(box.maxWidth)'),
        isTrue,
      );
      for (final src in [bubble, streaming]) {
        expect(src.contains('maxWidth: 420'), isFalse);
      }
    });
  });

  group('统一 EmptyState 组件', () {
    testWidgets('组件渲染：图标 + 主文案 + 副文案 + 可选动作', (tester) async {
      var tapped = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: ThemeScope(
            controller: ThemeController(),
            child: Scaffold(
              body: EmptyState(
                icon: Icons.search_off_rounded,
                title: '无结果',
                detail: '换个关键词再试',
                action: FilledButton(
                  onPressed: () => tapped++,
                  child: const Text('重试'),
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.text('无结果'), findsOneWidget);
      expect(find.text('换个关键词再试'), findsOneWidget);
      await tester.tap(find.text('重试'));
      expect(tapped, 1);
    });

    testWidgets('矮视口空态可滚动且动作可达，不发生底部溢出', (tester) async {
      var tapped = 0;
      await tester.pumpWidget(
        host(
          SizedBox(
            height: 160,
            child: EmptyState(
              icon: Icons.folder_off_rounded,
              title: '未打开项目',
              detail: '选择一个本地文件夹作为工作区',
              action: FilledButton(
                onPressed: () => tapped++,
                child: const Text('打开项目'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -140),
      );
      await tester.pump();
      await tester.tap(find.text('打开项目'));
      expect(tapped, 1);
    });

    testWidgets('父级滚动视图提供无界高度时空态仍可按内容布局', (tester) async {
      await tester.pumpWidget(
        host(
          const SingleChildScrollView(
            child: Column(
              children: [
                SizedBox(height: 80),
                EmptyState(icon: Icons.extension_rounded, title: '尚未发现 Skill'),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('尚未发现 Skill'), findsOneWidget);
    });

    testWidgets('文件树未打开项目空态引用统一组件', (tester) async {
      final ws = WorkspaceController();
      addTearDown(ws.dispose);
      await tester.pumpWidget(host(FileExplorerPanel(workspace: ws)));
      await tester.pump();
      expect(find.byType(EmptyState), findsOneWidget);
      expect(find.text('尚未打开项目'), findsOneWidget);
      expect(find.text('选择一个本地文件夹作为工作区'), findsOneWidget);
      expect(find.text('打开项目'), findsOneWidget);
    });

    testWidgets('搜索面板空态引用统一组件', (tester) async {
      final ws = WorkspaceController();
      addTearDown(ws.dispose);
      await tester.pumpWidget(host(SearchPanel(workspace: ws)));
      await tester.pump();
      expect(find.byType(EmptyState), findsOneWidget);
      expect(find.text('打开项目后即可搜索'), findsOneWidget);
    });

    test('聊天空态口径：未打开项目用统一组件、对话空态走独立设计', () async {
      final build = await readLib('ui/ide_shell_chat_build.dart');
      final empty = await readLib('ui/ide_shell_chat_build_empty.dart');
      // 未打开项目：统一 EmptyState（与文件树/搜索同规格）。
      expect(build.contains('icon: Icons.folder_off_rounded,'), isTrue);
      final messagesArea = build.substring(
        build.indexOf('_chatMessagesArea'),
        build.indexOf('ChatHistoryShardList('),
      );
      expect(
        RegExp(r'EmptyState\(').allMatches(messagesArea).length,
        greaterThanOrEqualTo(1),
        reason: '未打开项目空态用 EmptyState',
      );
      // 对话空态（新对话/草稿态）改为独立设计的引导页：图标徽章 + 标题
      // + 副文案 + starter 卡片，不再套统一 EmptyState（用户口径：
      // 「暂时没有对话提示和这个都要自己设计一下 UI」）。
      expect(empty.contains('Icons.auto_awesome_rounded'), isTrue);
      expect(empty.contains('t.emptyChat'), isTrue);
      expect(empty.contains('t.chatDraftEmptyTitle'), isTrue);
      expect(empty.contains('t.chatEmptySubtitle'), isTrue);
      // 草稿态不重复「新对话」按钮：空态动作只在 fresh 分支保留（仅提示）。
      expect(empty.contains('if (fresh)'), isTrue);
      expect(empty.contains('_ChatStarterChip('), isTrue);
    });

    test('终端无阻塞空态页：进入无会话自动新建（源码口径）', () async {
      final term = await readLib('ui/terminal_panel.dart');
      // 旧的整页 EmptyState + "新建会话"引导按钮已移除（进入终端自动新建）。
      expect(term.contains("import 'empty_state.dart';"), isFalse);
      expect(term.contains('EmptyState('), isFalse);
      expect(term.contains('_buildEmpty'), isFalse);
      expect(term.contains('strings.terminalNewSession'), isFalse);
      // 首帧后无会话即自动创建；极简加载/留白占位替代整页大气泡空态。
      expect(term.contains('model.createSession()'), isTrue);
      expect(term.contains('_buildStartingOrBlank'), isTrue);
    });

    test('会话选择器与 Git 面板空态收敛统一组件（源码口径）', () async {
      final composer = await readLib('ui/ide_shell_chat_composer.dart');
      // 会话列表全空时的空态条目。
      expect(
        composer.contains("icon: Icons.chat_bubble_outline_rounded,"),
        isTrue,
      );
      expect(composer.contains("title: '暂无对话'"), isTrue);
      // 旧手写空态残迹：22px 图标 + 12.5 手写 Column 已删除。
      expect(composer.contains('size: 22,'), isFalse);

      final git = await readLib('ui/git_staging_panel.dart');
      expect(git, contains("import 'empty_state.dart';"));
      // 错误态（保留"重试"动作）与两组空态都走统一组件。
      expect(
        RegExp(r'EmptyState\(').allMatches(git).length,
        greaterThanOrEqualTo(2),
      );
      expect(git.contains("label: const Text('重试')"), isTrue);
      // 旧手写 28/13 空态 Column 不再回来。
      expect(git.contains('size: 28,'), isFalse);
    });
  });

  group('输入区 hint 精简', () {
    test('hint 为一句短文案，详细说明移入 tooltip（含 en 口径）', () async {
      const zh = AppStrings('zh');
      const en = AppStrings('en');
      expect(zh.composerHint, '@ 添加上下文，/ 使用命令和技能');
      expect(zh.composerHint.contains('（@'), isFalse, reason: '长说明不再占 hint');
      expect(zh.composerHint.runes.length, lessThan(20), reason: 'hint 行数≤2');
      expect(zh.composerHintDetail.contains('@'), isTrue);
      expect(en.composerHint, isNot(contains('（@')));
      expect(en.composerHintDetail, isNotEmpty);

      final chat = await readLib('ui/ide_shell.dart');
      expect(chat.contains('hintText: hasProject'), isTrue);
      expect(chat.contains('? t.composerHint'), isTrue);
      expect(chat.contains(': t.projectRequiredHint'), isTrue);
      expect(chat.contains('message: t.composerHintDetail'), isTrue);
      // 旧 60+ 字长 hint 不再内联。
      expect(chat.contains('描述你想做的改动…（@ 可引用'), isFalse);
    });
  });

  group('大文件提示单条可关闭', () {
    testWidgets('警示/动作/窗口化提示合并单条，可关闭且重开文件重置', (tester) async {
      final dir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('editor_banner_'),
      );
      addTearDown(() {
        safeDeleteDir(dir!);
      });
      final line = 'a' * 419;
      final sb = StringBuffer();
      for (var i = 0; i < 3000; i++) {
        sb.write(line);
        if (i != 2999) sb.write('\n');
      }
      final file = await tester.runAsync(() async {
        final f = File('${dir!.path}/big.txt');
        await f.writeAsString(sb.toString());
        return f;
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: ThemeScope(
            controller: ThemeController(),
            child: Scaffold(body: CodeEditorPane(path: file!.path)),
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => find.textContaining('仅加载前 2000 行').evaluate().isNotEmpty,
      );

      // 单条结构：窗口化提示在条内，旧警示条默认文案不再另起一行。
      expect(find.textContaining('仅加载前 2000 行'), findsOneWidget);
      expect(find.textContaining('文件较大，默认安全只读打开'), findsNothing);
      expect(find.text('加载全部'), findsOneWidget);
      expect(find.text('局部编辑'), findsOneWidget);

      // 关闭提示条：动作一并收起。
      // 图标统一为 close_rounded 后，横幅关闭键（size 14）与查找条关闭键
      // （size 18）同族，按尺寸谓词定位横幅上的那颗。
      await tester.tap(
        find.byWidgetPredicate(
          (w) => w is Icon && w.icon == Icons.close_rounded && w.size == 14,
        ),
      );
      await tester.pump();
      expect(find.textContaining('仅加载前 2000 行'), findsNothing);
      expect(find.text('加载全部'), findsNothing);

      // 切到新大文件：提示条重置再现。
      final file2 = await tester.runAsync(() async {
        final f = File('${dir!.path}/big2.txt');
        await f.writeAsString(sb.toString());
        return f;
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: ThemeScope(
            controller: ThemeController(),
            child: Scaffold(body: CodeEditorPane(path: file2!.path)),
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => find.textContaining('仅加载前 2000 行').evaluate().isNotEmpty,
      );
      expect(find.text('加载全部'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
    });
  });

  group('AI 面板头部按钮窄面板口径', () {
    test('头部六个操作按钮统一 28px 约束（与文件树同口径）', () async {
      final build = await readLib('ui/ide_shell_chat_build.dart');
      final seg = build.substring(
        build.indexOf('List<Widget> _chatHeaderArea('),
        build.indexOf('List<Widget> _chatMessagesArea('),
      );
      // 6 个头部 IconButton 逐个挂 28×28 口径（M3 默认实宽 40：
      // 48 - compact 密度 8；6×40 + 头部 padding 28 在 280px 最窄面板溢出）。
      expect(
        RegExp(
          r'constraints: _kHeaderActionConstraints',
        ).allMatches(seg).length,
        6,
        reason: '导出/压缩/回退/对话列表/新建对话/悬浮窗六个按钮都要窄口径',
      );
      expect(RegExp(r'style: headerActionStyle').allMatches(seg).length, 6);
      // 口径常量定义在扩展内（defs 在 _chatHeaderArea 之前，取整段断言）。
      expect(
        build.contains(
          'BoxConstraints.tightFor(\n    width: 28,\n    height: 28,\n  );',
        ),
        isTrue,
        reason: '28×28 口径常量（与文件树 headerAction 同款）',
      );
      expect(build.contains('MaterialTapTargetSize.shrinkWrap'), isTrue);
      // 费用角标不得被顺手删掉。
      expect(seg.contains('SessionCostChip('), isTrue);
    });

    testWidgets('AI 面板头部按钮渲染为 28px 真宽', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      final oldPhysical = tester.view.physicalSize;
      final oldRatio = tester.view.devicePixelRatio;
      addTearDown(() {
        tester.view.physicalSize = oldPhysical;
        tester.view.devicePixelRatio = oldRatio;
      });
      tester.view.physicalSize = const Size(1000, 800);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(ideShellHost());
      // 外壳首帧后给几帧稳定（面板头随 shell 首帧构建）。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);
      expect(find.byTooltip('设置'), findsOneWidget, reason: '外壳已起来');

      // 头部入口按 tooltip 定位（私有 _AiPanel 不可见），逐个断言渲染宽高。
      // "新建对话"在未打开项目时 tooltip 退化为 '未打开项目'，按那一项断言。
      for (final tooltip in const [
        '导出为 MD',
        '立即压缩上下文',
        '撤销上次压缩',
        '对话列表',
        '未打开项目',
      ]) {
        final finder = find.byTooltip(tooltip);
        expect(finder, findsOneWidget, reason: '头部入口 $tooltip 应可达');
        final size = tester.getSize(finder);
        expect(size.width, lessThanOrEqualTo(28), reason: '$tooltip 宽度应收敛');
        expect(size.height, lessThanOrEqualTo(28), reason: '$tooltip 高度应收敛');
      }

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  group('弹层定位 clamp 兜底', () {
    test('三处弹层定位上界 math.max 兜底（源码口径）', () async {
      final composer = await readLib('ui/ide_shell_chat_composer.dart');
      // low=8、high 受 overlay 尺寸影响；窄 overlay 下 high<low 时
      // num.clamp 直接抛 ArgumentError，菜单入口整个无反应。
      expect(
        RegExp(
          r'math\.max\(8\.0, overlay\.size\.width - width - 8\)',
        ).allMatches(composer).length,
        2,
        reason: '_showCodexContextMenu 与 _showSoftMenu 都要兜底',
      );
      expect(
        composer.contains('math.max(8.0, overlay.size.height - menuHeight)'),
        isTrue,
      );
      // 反模式：裸 clamp 上界（无 math.max 兜底）不得回归。
      expect(
        RegExp(
          r'clamp\(8\.0, overlay\.size\.width - width - 8\)',
        ).hasMatch(composer),
        isFalse,
      );
      expect(
        RegExp(
          r'clamp\(8\.0, \(overlay\.size\.height - menuHeight\)\)',
        ).hasMatch(composer),
        isFalse,
      );
      // 软菜单纵向也有界：可用高度按锚点上下方向计算并给下限，
      // 内容限高滚动，不再顶出 overlay 上沿。
      expect(
        composer.contains('final double availableHeight = math.max('),
        isTrue,
      );
      expect(
        composer.contains('BoxConstraints(maxHeight: availableHeight)'),
        isTrue,
      );
    });

    testWidgets('极窄视口下打开文件树溢出菜单：位置有限且不抛异常', (tester) async {
      final dir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('ft_clamp_'),
      );
      addTearDown(() {
        safeDeleteDir(dir!);
      });
      File('${dir!.path}/a.txt').writeAsStringSync('a');

      final ws = WorkspaceController();
      addTearDown(ws.dispose);
      await tester.runAsync(() => ws.openFolder(dir.path));

      // 视口 200px 宽：菜单 width 默认 220 → overlay 比菜单窄，触发 low>high。
      final oldPhysical = tester.view.physicalSize;
      final oldRatio = tester.view.devicePixelRatio;
      addTearDown(() {
        tester.view.physicalSize = oldPhysical;
        tester.view.devicePixelRatio = oldRatio;
      });
      tester.view.physicalSize = const Size(200, 600);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(host(FileExplorerPanel(workspace: ws)));
      await pumpUntil(
        tester,
        () => find.byTooltip('更多操作').evaluate().isNotEmpty,
      );

      await tester.tap(find.byTooltip('更多操作'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // 修复前：clamp(8.0, -28.0) 抛 ArgumentError；修复后菜单照常弹出。
      expect(tester.takeException(), isNull);
      expect(find.text('全部折叠'), findsOneWidget);

      // 位置落在 8px 边距（有限值），不出现负坐标把菜单甩出屏。
      final menuTop = tester.getTopLeft(find.text('全部折叠')).dy;
      expect(menuTop, greaterThanOrEqualTo(0));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  group('欢迎页速查卡 hint 入口描述', () {
    test('三条命令面板入口 hint 标明真实命令 id，不虚构快捷键', () async {
      final preview = await readLib('ui/file_preview.dart');
      expect(preview.contains("hint: '命令面板 → chat:new'"), isTrue);
      expect(preview.contains("hint: '命令面板 → terminal:toggle'"), isTrue);
      expect(preview.contains("hint: '命令面板 → console:toggle'"), isTrue);
      // 反模式：与真实快捷键列混排的裸"命令面板"不得残留。
      expect(preview.contains("hint: '命令面板',"), isFalse);
      // 真实快捷键列保持原样。
      expect(preview.contains("hint: 'Ctrl/⌘ + K'"), isTrue);
      expect(preview.contains("hint: 'Ctrl/⌘ + S'"), isTrue);
    });

    testWidgets('速查卡 280px 窄宽下三行入口 hint 不溢出', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: ThemeScope(
            controller: ThemeController(),
            child: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 280,
                  height: 560,
                  child: EmptyEditorPane(
                    hasWorkspace: true,
                    onRunCommand: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('快捷键速查'), findsOneWidget);
      expect(find.text('命令面板 → chat:new'), findsOneWidget);
      // 速查卡是 220px 上限的 ListView（懒构建）：窄高窗下末尾两行本来就
      // 要滚动才进视口，不能直断言 findsOneWidget——按真实滚动口径迁移。
      final cardList = find
          .descendant(
            of: find.byType(EmptyEditorPane),
            matching: find.byType(Scrollable),
          )
          .last;
      await tester.scrollUntilVisible(
        find.text('命令面板 → terminal:toggle'),
        60,
        scrollable: cardList,
      );
      expect(find.text('命令面板 → terminal:toggle'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('命令面板 → console:toggle'),
        60,
        scrollable: cardList,
      );
      expect(find.text('命令面板 → console:toggle'), findsOneWidget);
      // RenderFlex overflow 会以异常失败本用例；滚到底无异常即通过。
      expect(tester.takeException(), isNull);
    });
  });

  group('A10-A12 小窗与长标题', () {
    testWidgets('空编辑器 400×360：欢迎区可滚动，无 RenderFlex overflow', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: ThemeScope(
            controller: ThemeController(),
            child: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 400,
                  height: 360,
                  child: EmptyEditorPane(
                    hasWorkspace: true,
                    onRunCommand: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        tester.takeException(),
        isNull,
        reason: '360 高的欢迎区此前固定 220 底栏 + 顶部内容会纵向溢出',
      );
      expect(find.text('快捷键速查'), findsOneWidget);
    });

    testWidgets('320×200 不支持预览长文件名：错误态可滚动不溢出', (tester) async {
      final dir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('preview_msg_'),
      );
      addTearDown(() => safeDeleteDir(dir!));
      final name = '${'x' * 200}.bin';
      final file = File('${dir!.path}/$name')
        ..writeAsBytesSync(List<int>.filled(64, 0));
      await tester.pumpWidget(
        host(
          Center(
            child: SizedBox(
              width: 320,
              height: 200,
              child: FilePreviewPane(
                tab: OpenEditorTab(
                  path: file.path,
                  name: name,
                  kind: FileKind.unsupported,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('暂不支持预览'), findsOneWidget);
      expect(
        tester.takeException(),
        isNull,
        reason: '200 高预览区 + 200 字符文件名此前直接 RenderFlex overflow',
      );
    });

    test('底部坞页签区为 Expanded 横向滚动且无 Spacer（源码口径）', () async {
      final src = await readLib('ui/ide_shell_bottom_dock.dart');
      final start = src.indexOf('Widget _buildTabBar(');
      final end = src.indexOf('List<Widget> _terminalActions(');
      final seg = src.substring(start, end);
      expect(seg, contains('Expanded('));
      expect(seg, contains('SingleChildScrollView('));
      expect(seg, contains('scrollDirection: Axis.horizontal'));
      expect(
        seg,
        isNot(contains('Spacer()')),
        reason: '固定宽标签 + Spacer 会把右侧操作簇挤出窄窗口',
      );
    });

    test('编辑器标签长标题挂 Tooltip(message: widget.label)（源码口径）', () async {
      final src = await readLib('ui/ide_shell_editor.dart');
      expect(src, contains('Tooltip('));
      // message 已从字面 widget.label 扩成三元：preview / transient 标签在
      // 完整标题后追加"临时预览/预览标签"说明，普通标签仍直接显示全名。
      expect(src, contains('widget.label'));
      expect(
        src.contains(': widget.label,'),
        isTrue,
        reason: '长文件名被 180px+ellipsis 截断时需悬停看全名',
      );
      expect(src, contains('临时预览：不在当前项目中'));
      expect(src, contains('预览标签：编辑或再次点击后保留'));
    });
  });

  group('i18n 有限批次', () {
    test('设置页文案切换 en 后无中文残留（除语言专名）', () async {
      final src = await File('lib/ui/ide_shell_settings.dart').readAsString();
      final zhLits = RegExp("'([^'\n]*)'")
          .allMatches(src)
          .map((m) => m.group(1) ?? '')
          .where((l) => RegExp(r'[\u4e00-\u9fff]').hasMatch(l))
          .toSet();
      // 语言选项的「中文」是语言自身名称（任何语言下正确），允许保留。
      zhLits.remove('中文');
      expect(zhLits, isEmpty, reason: '设置页仍残留中文文案：$zhLits');
    });

    test('AppStrings 中英口径：设置页/空态/菜单 getter 双语可取', () {
      const zh = AppStrings('zh');
      const en = AppStrings('en');
      // 设置页。
      expect(zh.settings, '设置');
      expect(en.settings, 'Settings');
      expect(zh.uiStyle, '界面风格');
      expect(en.uiStyle, 'UI style');
      // 编辑器缩放（本轮补进 i18n 的键）：zh 原串保持，en 不留中文。
      expect(zh.editorZoom, '编辑器缩放');
      expect(en.editorZoom, 'Editor zoom');
      expect(RegExp(r'[\u4e00-\u9fff]').hasMatch(en.editorZoomDesc), isFalse);
      expect(en.themeLight, 'Light');
      expect(en.shortcutsTitle, 'Shortcuts');
      expect(en.fixedShortcutsTitle, 'Common shortcuts (fixed keys)');
      expect(zh.fixedShortcutRows.length, en.fixedShortcutRows.length);
      expect(
        en.fixedShortcutRows.any(
          (row) => RegExp(r'[\u4e00-\u9fff]').hasMatch(row.$2),
        ),
        isFalse,
      );
      expect(en.memoryNav, 'Memory');
      expect(zh.i18nCoverageNote.contains('仍为中文'), isTrue);
      expect(en.i18nCoverageNote.contains('Chinese'), isTrue);
      // 空态/菜单短文案。
      expect(en.openProject, 'Open project');
      expect(en.noProjectYet, 'No project open yet');
      expect(zh.noProjectYet, '尚未打开项目');
      expect(en.searchNeedsProject, 'Open a project to search');
      expect(en.noResults, 'No results');
      expect(en.collapseAll, 'Collapse all');
      expect(en.chatList, 'Chats');
    });
  });
}
