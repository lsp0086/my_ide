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
import 'package:my_ide/ui/ide_shell.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/safe_delete.dart';

/// UI 打磨批次回归（任务清单 D 组）：
/// - 文件树虚拟化（扁平可见行 + ListView.builder，行数受视口约束）；
/// - 流式重建收窄（尾块独立子树，面板不随 delta 重建，源码口径）；
/// - 会话运行中输入框保持可编辑、仅发送被禁（源码口径）；
/// - 活动栏窄窗口可滚动无溢出；气泡短版本标识与自适应宽度；
/// - 统一 EmptyState 组件三处接入；输入 hint 精简 + tooltip；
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

      // 占位目录默认展开但子项未加载：点击收拢（进中央折叠记录）。
      await tester.tap(find.text('sub'));
      await tester.pump();
      expect(find.text('inner.txt'), findsNothing);

      // 再点击：懒加载接通（expandDir），子行出现。
      await tester.tap(find.text('sub'));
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
        streaming.indexOf('class _StreamingBlock'),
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

  group('运行中输入可用性（源码口径）', () {
    test('输入框只按“是否打开项目”限 readOnly，发送仍由 canCompose 禁用', () async {
      final chat = await readLib('ui/ide_shell.dart');
      expect(chat.contains('enableInteractiveSelection: hasProject'), isTrue);
      expect(chat.contains('readOnly: !hasProject'), isTrue);
      expect(chat.contains('enableInteractiveSelection: canCompose'), isFalse);
      expect(chat.contains('readOnly: !canCompose'), isFalse);
      // 发送键仍受 canCompose 门禁；Cmd/Ctrl+Enter 改为 canCompose 即发送
      // ——运行中由 _sendMessage 按 chat.queueMode 排队/打断（T-QUEUE），
      // 不再整体丢弃（Trae 排队口径）。
      expect(chat.contains('canCompose ? _sendMessage : null'), isTrue);
      expect(
        chat.contains(
          'if (canCompose) {\n                      _sendMessage();',
        ),
        isTrue,
      );
      // 排队/打断分支与排队条接线在 chat_build / chat_queue part 中。
      final build = await readLib('ui/ide_shell_chat_build.dart');
      expect(build.contains('_QueuedMessagesStrip('), isTrue);
      expect(build.contains('queueMode'), isTrue);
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
      expect(dock.contains("_BottomPanelTab { terminal, console }"), isTrue);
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

    test('气泡/流式块 maxWidth 随面板宽自适应（≤560）', () async {
      expect(chatBubbleMaxWidthForTest(380), 380);
      expect(chatBubbleMaxWidthForTest(420), 420);
      expect(chatBubbleMaxWidthForTest(560), 560);
      expect(chatBubbleMaxWidthForTest(700), 560);
      expect(chatBubbleMaxWidthForTest(double.infinity), 560);

      final bubble = await readLib('ui/ide_shell_chat_bubble.dart');
      final streaming = await readLib('ui/ide_shell_chat_streaming.dart');
      for (final src in [bubble, streaming]) {
        expect(src.contains('chatBubbleMaxWidthForTest(box.maxWidth)'), isTrue);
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

    test('聊天两处空态接入统一组件（源码口径）', () async {
      final build = await readLib('ui/ide_shell_chat_build.dart');
      expect(build.contains('icon: Icons.folder_off_rounded,'), isTrue);
      expect(build.contains('icon: Icons.forum_rounded,'), isTrue);
      final messagesArea = build.substring(
        build.indexOf('_chatMessagesArea'),
        build.indexOf('ChatHistoryShardList('),
      );
      expect(
        RegExp(r'EmptyState\(').allMatches(messagesArea).length,
        greaterThanOrEqualTo(2),
        reason: '未打开项目/暂无对话两处空态均用 EmptyState',
      );
    });
  });

  group('输入区 hint 精简', () {
    test('hint 为一句短文案，详细说明移入 tooltip（含 en 口径）', () async {
      const zh = AppStrings('zh');
      const en = AppStrings('en');
      expect(zh.composerHint, '描述你想做的改动…');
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

  group('编辑器工具行（不做项：软换行/小地图移除）', () {
    testWidgets('软换行/小地图入口与实现整体移除，工具行只留 查找/替换/签名', (tester) async {
      final dir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('editor_toolbar_'),
      );
      addTearDown(() {
        safeDeleteDir(dir!);
      });
      final file = await tester.runAsync(() async {
        final f = File('${dir!.path}/t.txt');
        await f.writeAsString('int a = 1;\nint b = 2;\n');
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
      // 加载态整 pane 是 spinner，等 loaded 帧（工具栏就绪）落树。
      await pumpUntil(tester, () => find.byTooltip('查找').evaluate().isNotEmpty);

      // 不做项回归：两个入口（tooltip/图标）均不存在。
      expect(find.byTooltip('软换行'), findsNothing);
      expect(find.byTooltip('小地图'), findsNothing);
      expect(find.byIcon(Icons.wrap_text_rounded), findsNothing);
      expect(find.byIcon(Icons.map_rounded), findsNothing);
      // 小地图 5px 文本不再渲染（实现随入口一并移除）。
      expect(
        tester
            .widgetList<Text>(find.byType(Text))
            .any((t) => t.style?.fontSize == 5),
        isFalse,
      );
      // 工具行其余入口保持不变。
      expect(find.byTooltip('查找'), findsOneWidget);
      expect(find.byTooltip('替换'), findsOneWidget);
      expect(find.text('签名'), findsOneWidget);
      // 编辑器固定不软换行（re_editor 默认 true，不传参会变软换行）。
      final editor = File('lib/ui/code_editor.dart').readAsStringSync();
      expect(editor.contains('wordWrap: false'), isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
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
      expect(en.themeLight, 'Light');
      expect(en.shortcutsTitle, 'Shortcuts');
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
