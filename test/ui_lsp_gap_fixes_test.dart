// A5 组（UI/LSP）13 项修复回归测试。
// 行为测试优先（A5-5/6/7/11/12）；其余源码口径（indexOf + substring 锚点
// 窗口断言，与 test/mcp_client_regression_test.dart 的 readLibSource 同式）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/lsp/lsp_client.dart';
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/mcp_settings_panel.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 读取 lib 源码：主文件与同名 `_` 前缀 part 文件（库拆分后按整库断言）。
String readLibSource(String relPath) {
  final base = File('lib/$relPath');
  var out = base.readAsStringSync();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent.listSync().whereType<File>().where((f) {
    final name = f.uri.pathSegments.last;
    return name.startsWith('${stem}_') && name.endsWith('.dart');
  }).toList()..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += f.readAsStringSync();
  }
  return out;
}

/// flutter test 下 resolvedExecutable 是 flutter_tester，跑不了 dart 脚本：
/// 从 flutter_tester 路径上溯定位 bin/cache/dart-sdk/bin/dart（与
/// test/lsp_client_regression_test.dart 同口径），最后退 PATH 里的 dart。
String _dartExecutable() {
  final exe = Platform.isWindows ? 'dart.exe' : 'dart';
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root != null && root.isNotEmpty) {
    final candidate = File(
      p.join(root, 'bin', 'cache', 'dart-sdk', 'bin', exe),
    );
    if (candidate.existsSync()) return candidate.path;
  }
  final resolved = Platform.resolvedExecutable;
  final name = p.basename(resolved);
  if (name == 'dart' || name == 'dart.exe') return resolved;
  var dir = p.dirname(resolved);
  for (var i = 0; i < 8; i++) {
    final candidate = File(p.join(dir, 'bin', 'cache', 'dart-sdk', 'bin', exe));
    if (candidate.existsSync()) return candidate.path;
    final parent = p.dirname(dir);
    if (parent == dir) break;
    dir = parent;
  }
  return 'dart';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // —— A5-1：symbol_index 切项目代际（源码口径） ————————————————————————

  test('A5-1 reindexFile 读盘 await 后复检项目代际，不匹配即丢弃', () {
    final src = readLibSource('lsp/symbol_index.dart');
    final start = src.indexOf('Future<void> reindexFile(');
    expect(start, greaterThanOrEqualTo(0));
    final endMarker = src.indexOf(
      'if (_fileHash[canon] == hash) return;',
      start,
    );
    expect(endMarker, greaterThan(start), reason: 'reindexFile 读盘后哈希短路锚点');
    final body = src.substring(start, endMarker);
    final capture = body.indexOf('final bindGen = _bindGen;');
    // 有界读收口后读盘锚点同步为 readFileBounded（TOCTOU 口径，语义等价）。
    final read = body.indexOf('readFileBounded(');
    final recheck = body.indexOf('if (bindGen != _bindGen) return;');
    expect(capture, greaterThanOrEqualTo(0), reason: '入口必须捕获项目代际');
    expect(read, greaterThan(capture), reason: '读盘在代际捕获之后');
    expect(
      recheck,
      greaterThan(read),
      reason: 'A5-1 复检必须位于读盘 await 之后（await 间隙切项目即丢弃）',
    );
    // bindProject 推进代际：切项目（含同根重绑）都会让旧读盘作废。
    final bindIdx = src.indexOf('Future<void> bindProject(');
    expect(bindIdx, greaterThanOrEqualTo(0));
    final bindBody = src.substring(
      bindIdx,
      src.indexOf('Future<void> rebuild(', bindIdx),
    );
    expect(
      bindBody.contains('_bindGen++'),
      isTrue,
      reason: 'bindProject 必须推进 _bindGen 代际',
    );
  });

  // —— A5-2：rebuild 互斥闸（源码口径） ————————————————————————————————

  test('A5-2 rebuild 开头在途互斥闸：_indexing 已置位即 return', () {
    final src = readLibSource('lsp/symbol_index.dart');
    final idx = src.indexOf('Future<void> rebuild() async {');
    expect(idx, greaterThanOrEqualTo(0));
    final gateIdx = src.indexOf('if (_indexing) return;', idx);
    final setIdx = src.indexOf('_indexing = true;', idx);
    expect(gateIdx, greaterThan(idx), reason: 'A5-2 互斥闸必须存在于 rebuild 开头');
    expect(
      setIdx,
      greaterThan(gateIdx),
      reason: '闸（在途 return）必须先于 _indexing = true 置位',
    );
  });

  // —— A5-3：code_editor 换文件 cancel 三防抖（源码口径） —————————————————

  test('A5-3 换文件路径窗口内统一 cancel signature/inline/documentColor 三防抖', () {
    final src = readLibSource('ui/code_editor.dart');
    final dIdx = src.indexOf('void didUpdateWidget(');
    expect(dIdx, greaterThanOrEqualTo(0));
    final pathChange = src.indexOf(
      'if (oldWidget.path != widget.path) {',
      dIdx,
    );
    expect(pathChange, greaterThan(dIdx));
    final body = src.substring(pathChange, pathChange + 700);
    final signature = body.indexOf('_signatureDebounce?.cancel();');
    final inline = body.indexOf('_inlineDebounce?.cancel();');
    final documentColor = body.indexOf('_documentColorDebounce?.cancel();');
    expect(signature, greaterThanOrEqualTo(0), reason: '换文件必须取消签名帮助防抖');
    expect(inline, greaterThan(signature), reason: '换文件必须取消内联补全防抖');
    expect(
      documentColor,
      greaterThan(inline),
      reason: '换文件必须取消文档颜色防抖（三者同处换文件路径窗口内）',
    );
  });

  // —— A5-4：AI 修复 prompt 去重（源码口径） —————————————————————————————

  test('A5-4 AI 修复指令前缀整库仅拼接一次', () {
    final src = readLibSource('ui/ide_shell.dart');
    const prefix = '请修复以下诊断问题，修完后调用 get_diagnostics 确认：';
    var count = 0;
    var i = -1;
    while ((i = src.indexOf(prefix, i + 1)) != -1) {
      count++;
    }
    expect(
      count,
      1,
      reason:
          'A5-4 指令性前缀只允许出现在 setState 外层（围栏内属外部数据区，'
          '不得重复拼接同一前缀）',
    );
  });

  // —— A5-5：MCP 设置头部按钮区 Wrap（widget 行为测试） ——————————————————

  Future<void> pumpMcpPanel(WidgetTester tester, {double width = 520}) async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final ws = WorkspaceController();
    addTearDown(ws.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildIdeTheme(Brightness.dark),
        home: ThemeScope(
          controller: ThemeController(),
          child: WorkspaceScope(
            controller: ws,
            child: Scaffold(
              body: SizedBox(
                width: width,
                // 纵向可滚（真实设置面板形态）：隔离说明文案在极窄宽度下
                // 逐字换行导致的纵向增高，横向溢出仍会被 takeException 捕获。
                child: SingleChildScrollView(child: McpSettingsPanel()),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('A5-5 窄视口渲染头部按钮区无 OverflowError 且按钮区为 Wrap', (tester) async {
    await pumpMcpPanel(tester, width: 520);
    expect(
      tester.takeException(),
      isNull,
      reason: 'A5-5 头部按钮区不得溢出（横向溢出即 OverflowError）',
    );
    // 4 个动作按钮全部渲染可达。
    expect(find.text('导入'), findsOneWidget);
    expect(find.text('导出'), findsOneWidget);
    expect(find.text('浏览 Registry'), findsOneWidget);
    expect(find.text('添加'), findsOneWidget);
    // 头部按钮区必须挂在 Wrap 下（防回退 Row 形态）。
    // U4.7：「添加」改面板私有 _SoftActionButton 软按钮，不再断言
    // FilledButton 祖先，保留 Wrap 形态与可达性断言。
    final addButton = find.text('添加');
    expect(addButton, findsOneWidget);
    expect(
      find.ancestor(of: addButton, matching: find.bySubtype<Wrap>()),
      findsOneWidget,
      reason: 'A5-5 头部动作按钮区必须是 Wrap（Row 形态窄视口恒溢出）',
    );
    // 460px 以下由 mcp_read_only_badge_test 覆盖上下布局；本用例锚定
    // 宽屏仍是说明文字 + Wrap 动作区同排，四个入口均不丢。
  });

  // —— A5-6：LSP 迟到诊断丢弃（行为测试：注入时钟 + debugFeedBytes） ———————

  test('A5-6 didChange 后 grace 窗口内无 version 推送被丢弃，窗口外放行', () async {
    expect(
      LspClient.diagnosticStaleGrace,
      const Duration(milliseconds: 1200),
      reason: '护栏窗口契约：1200ms（测试可调）',
    );
    final tmp = await Directory.systemTemp.createTemp('a56-');
    final script = File(
      p.join(Directory.current.path, 'test', 'fake_lsp_server.dart'),
    );
    expect(script.existsSync(), isTrue, reason: '缺少 test/fake_lsp_server.dart');
    final client = LspClient(
      command: _dartExecutable(),
      args: [script.path, 'incremental'],
    );
    try {
      await client.start(rootPath: tmp.path);
      final delivered = <String>[];
      client.ensureDiagnosticsHandler((_, diags) {
        for (final d in diags) {
          delivered.add(d.message);
        }
      });
      final mainFile = p.join(tmp.path, 'main.dart');
      // 编辑时刻登记（真实时钟）；推送到达时刻由 override 控制判定。
      final editBase = DateTime.now();
      client.didOpen(mainFile, 'typescript', 'A', version: 1);
      client.didChange(mainFile, 'B', version: 2);

      final uri = Uri.file(mainFile).toString();
      Map<String, dynamic> diagPush(String message, {int? version}) => {
        'jsonrpc': '2.0',
        'method': 'textDocument/publishDiagnostics',
        'params': {
          'uri': uri,
          'diagnostics': [
            {
              'range': {
                'start': {'line': 0, 'character': 0},
                'end': {'line': 0, 'character': 1},
              },
              'severity': 1,
              'message': message,
            },
          ],
          'version': ?version,
        },
      };
      void feed(Map<String, dynamic> msg) {
        final bodyBytes = utf8.encode(jsonEncode(msg));
        client.debugFeedBytesForTest(<int>[
          ...ascii.encode('Content-Length: ${bodyBytes.length}\r\n\r\n'),
          ...bodyBytes,
        ]);
      }

      // grace 窗口内（编辑后 ~100ms）：无 version 迟到回包视为旧文档残影丢弃。
      LspClient.diagnosticsNowOverrideForTest = () =>
          editBase.add(const Duration(milliseconds: 100));
      feed(diagPush('late-in-grace'));
      expect(delivered, isEmpty, reason: 'A5-6 编辑后 grace 窗口内的无 version 推送应被丢弃');

      // 同窗口内带 version 的正常推送不受护栏影响（护栏只针对无 version）。
      feed(diagPush('fresh-versioned', version: 2));
      expect(delivered, [
        'fresh-versioned',
      ], reason: '带 version 且不低于同步版本的推送不会被护栏吞掉');

      // 超过 grace 窗口：无 version 推送放行（不吞新版诊断）。
      LspClient.diagnosticsNowOverrideForTest = () =>
          editBase.add(const Duration(seconds: 5));
      feed(diagPush('late-after-grace'));
      expect(delivered, [
        'fresh-versioned',
        'late-after-grace',
      ], reason: 'A5-6 窗口外的无 version 推送必须送达');
    } finally {
      LspClient.diagnosticsNowOverrideForTest = null;
      try {
        await client.stop();
      } catch (_) {}
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  });

  // —— A5-7：MCP 托管根跟随（行为 + 源码口径） ————————————————————————————

  test('A5-7 切项目后 managedWorkspaceRoot 跟随新根，策略随根重载', () async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    final manager = McpManager.instance;
    final rootA = await Directory.systemTemp.createTemp('a57-a-');
    final rootB = await Directory.systemTemp.createTemp('a57-b-');
    await Directory(p.join(rootA.path, '.my_ide')).create(recursive: true);
    await File(p.join(rootA.path, '.my_ide', 'mcp-managed.json')).writeAsString(
      '{"deniedMcpServers":["internal-secrets"],"allowManagedOnly":true}',
      flush: true,
    );
    addTearDown(() async {
      manager.managedWorkspaceRoot = null;
      try {
        await rootA.delete(recursive: true);
      } catch (_) {}
      try {
        await rootB.delete(recursive: true);
      } catch (_) {}
    });

    // 打开项目 A：根注入 + A 的托管策略生效。
    manager.managedWorkspaceRoot = rootA.path;
    expect(manager.managedWorkspaceRoot, rootA.path);
    final deadlineA = DateTime.now().add(const Duration(seconds: 3));
    while (manager.managedPolicyForTest == null &&
        DateTime.now().isBefore(deadlineA)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(manager.managedPolicyForTest, isNotNull, reason: 'A 根托管策略应已加载');
    expect(manager.managedRejectionFor('internal-secrets'), isNotNull);

    // 切到项目 B：根与策略跟随新根（B 无策略文件 → 未托管）。
    manager.managedWorkspaceRoot = rootB.path;
    expect(
      manager.managedWorkspaceRoot,
      rootB.path,
      reason: 'A5-7 切项目后 getter 必须返回新根',
    );
    final deadlineB = DateTime.now().add(const Duration(seconds: 3));
    while (manager.managedPolicyForTest != null &&
        DateTime.now().isBefore(deadlineB)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(manager.managedPolicyForTest, isNull, reason: 'B 根无策略文件，旧项目策略不得回灌');
    expect(manager.managedRejectionFor('internal-secrets'), isNull);

    // 源码口径：设置面板在 didChangeDependencies 里跟随当前根。
    final src = readLibSource('ui/mcp_settings_panel.dart');
    final dcd = src.indexOf('void didChangeDependencies() {');
    expect(dcd, greaterThanOrEqualTo(0));
    expect(
      src.substring(dcd, dcd + 500).contains('managedWorkspaceRoot'),
      isTrue,
      reason: 'A5-7 面板必须用 managedWorkspaceRoot 跟随（didChangeDependencies）',
    );
  });

  // —— A5-8：_GitHunkCard key（源码口径） ————————————————————————————————

  test('A5-8 _GitHunkCard 构造器收 key，hunk 循环挂 ValueKey', () {
    final src = readLibSource('ui/git_staging_panel.dart');
    final ctor = src.indexOf('const _GitHunkCard({');
    expect(ctor, greaterThanOrEqualTo(0));
    expect(
      src.substring(ctor, ctor + 80).contains('super.key'),
      isTrue,
      reason: 'A5-8 构造器必须接收 key（super.key）',
    );
    final loop = src.indexOf('for (var i = 0; i < file.hunks.length; i++)');
    expect(loop, greaterThan(0));
    final loopBody = src.substring(
      loop,
      src.indexOf('class _GitHunkCard', loop),
    );
    final cardIdx = loopBody.indexOf('_GitHunkCard(');
    expect(cardIdx, greaterThanOrEqualTo(0));
    // key 必须挂在 _GitHunkCard 实例化处（调用体内含稳定 ValueKey）。
    // 第6轮教训：dart format 会把 `ValueKey('hunk-...')` 重排为多行
    // （`ValueKey(\n  'hunk-...`），断言改为只认结构不认格式的正则。
    final callBody = loopBody.substring(cardIdx, cardIdx + 300);
    expect(
      RegExp(r'''ValueKey\(\s*'hunk-''').hasMatch(callBody),
      isTrue,
      reason: 'A5-8 hunk 循环实例化处必须有稳定 ValueKey（防 State 错挂相邻块）',
    );
  });

  // —— A5-9：气泡自动关归属校验（源码口径） ————————————————————————————————

  test('A5-9 气泡 3s 自动关 delayed 闭包内 identical 归属校验', () {
    final src = readLibSource('ui/ide_shell.dart');
    final idx = src.indexOf('Future.delayed(const Duration(seconds: 3), () {');
    expect(idx, greaterThanOrEqualTo(0));
    final body = src.substring(idx, idx + 300);
    expect(
      RegExp(
        r'identical\(\s*_noProjectTipEntry\s*,\s*entry\s*\)',
      ).hasMatch(body),
      isTrue,
      reason:
          'A5-9 delayed 闭包必须捕获本条 entry 做 identical 归属校验'
          '（期间隐藏后重开的新气泡不被旧定时误杀）',
    );
  });

  // —— A5-10：version_panel 注解修正（源码口径） ————————————————————————————

  test('A5-10 workingSetUndoGuardForTest 无 @visibleForTesting（生产在用）', () {
    final src = readLibSource('ui/version_panel.dart');
    final idx = src.indexOf('Future<String?> workingSetUndoGuardForTest(');
    expect(idx, greaterThanOrEqualTo(0));
    // 声明所属文档块（前一个空行到声明之间）不得回挂注解。
    final blockStart = src.lastIndexOf('\n\n', idx);
    final block = src.substring(blockStart < 0 ? 0 : blockStart, idx);
    expect(
      block.contains('@visibleForTesting'),
      isFalse,
      reason:
          'A5-10 ide_shell_chat_revert.dart 生产链在用，'
          '@visibleForTesting 已撤销，回挂会使生产调用点分析报错',
    );
  });

  // —— A5-11：MCP 空态规格（widget 行为测试） ————————————————————————————————

  testWidgets('A5-11 空态规格：图标+标题+副文+FilledButton 主操作可点', (tester) async {
    await pumpMcpPanel(tester, width: 520);
    expect(
      find.byIcon(Icons.extension_rounded),
      findsOneWidget,
      reason: '空态需有图标',
    );
    expect(find.text('尚未配置 MCP 服务器'), findsOneWidget, reason: '空态需有标题');
    expect(
      find.text('导入 Claude Desktop / Cursor 的 mcpServers JSON，或手动添加'),
      findsOneWidget,
      reason: '空态需有副文',
    );
    final actionText = find.text('添加服务器');
    expect(actionText, findsOneWidget);
    expect(
      find.ancestor(of: actionText, matching: find.bySubtype<FilledButton>()),
      findsOneWidget,
      reason: '空态主操作必须是 FilledButton',
    );
    // 主操作可点：滚动至可见后点击应拉起添加对话框。
    await tester.ensureVisible(actionText);
    await tester.pumpAndSettle();
    await tester.tap(actionText);
    await tester.pumpAndSettle();
    expect(find.text('添加 MCP'), findsOneWidget, reason: '空态主操作应拉起添加 MCP 表单');
  });

  // —— A5-12：revealPosition 非文本不登记 pending（行为测试） —————————————————

  test('A5-12 revealPosition 非文本 kind 不登记 pendingReveal，文本正常登记', () async {
    final dir = await Directory.systemTemp.createTemp('a512-');
    final ws = WorkspaceController();
    addTearDown(ws.dispose);
    try {
      final png = File(p.join(dir.path, 'pic.png'));
      await png.writeAsBytes(<int>[0x89, 0x50, 0x4E, 0x47], flush: true);
      final dartFile = File(p.join(dir.path, 'a.dart'));
      await dartFile.writeAsString('void a() {}\n', flush: true);

      // 非文本（图片）：不登记 pending，consumeReveal 取不到目标。
      ws.revealPosition(png.path, 3, 5);
      expect(
        ws.consumeReveal(png.path),
        isNull,
        reason: 'A5-12 非文本 tab 无编辑器消费方，不得登记 pendingReveal',
      );

      // 文本：仍正常登记（防门禁过宽）。
      ws.revealPosition(dartFile.path, 1, 2);
      final target = ws.consumeReveal(dartFile.path);
      expect(target, isNotNull);
      expect(target!.line, 1);
      expect(target.character, 2);
    } finally {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  });

  // —— A5-13：ACP loadSession 能力声明（源码口径） ————————————————————————————

  test('A5-13 ACP initialize 能力声明 loadSession: true', () {
    final src = readLibSource('ai/acp/acp_agent_server.dart');
    final idx = src.indexOf('Map<String, dynamic> _initialize() {');
    expect(idx, greaterThanOrEqualTo(0));
    final body = src.substring(idx, idx + 700);
    final caps = body.indexOf("'agentCapabilities'");
    final load = body.indexOf("'loadSession': true");
    expect(caps, greaterThanOrEqualTo(0));
    expect(
      load,
      greaterThan(caps),
      reason:
          'A5-13 loadSession: true 必须声明在 agentCapabilities 内'
          '（能力声明与 session/load 实现一致）',
    );
  });
}
