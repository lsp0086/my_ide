import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:my_ide/i18n/app_strings.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/ui/terminal_panel.dart';

/// E2 常驻终端面板：状态机单测（fake 会话后端）+ 挂载冒烟。
/// fake 实现与 TerminalSessionPanelBackend 同接口（TerminalPanelBackend），
/// 不起真进程，行为对齐 TerminalSessionStore 语义（poll 消费游标、
/// kill 返回是否终止、disposeAll 清空）。
class _FakeSession {
  final List<String> pending = <String>[];
  bool finished = false;
  int? exitCode;
  String? stateHint;
  String? cwd;
}

class _FakeBackend implements TerminalPanelBackend {
  final Map<String, _FakeSession> sessions = {};
  final List<String> written = <String>[];
  final List<String> killed = <String>[];
  int created = 0;
  int seq = 0;
  bool failCreate = false;
  bool killSucceeds = true;
  String? gateDeny;

  void queue(String id, Iterable<String> lines) =>
      sessions[id]!.pending.addAll(lines);

  @override
  Future<String> create() async {
    if (failCreate) throw StateError('boom');
    created++;
    final id = 'fake-${seq++}';
    sessions[id] = _FakeSession();
    return id;
  }

  @override
  String poll(String id) {
    final s = sessions[id];
    if (s == null || s.pending.isEmpty) return '';
    final out = s.pending.join('\n');
    s.pending.clear();
    return out;
  }

  @override
  Future<void> write(String id, String input) async {
    final s = sessions[id];
    if (s == null) throw StateError('no session');
    written.add('$id|$input');
    // 对齐生产 TerminalSession.noteInputState：cd 后更新会话目录，
    // 使 openAtDirectory 第二次能定位到已停在该目录的会话。
    final m = RegExp(r'(?:^|[;\n&|])\s*cd\s+(.+)$').firstMatch(input.trim());
    if (m != null) {
      var target = m.group(1)!.trim();
      if (target.startsWith("'") && target.endsWith("'")) {
        target = target
            .substring(1, target.length - 1)
            .replaceAll("'\\''", "'");
      }
      s.cwd = target;
    }
  }

  @override
  bool isFinished(String id) => sessions[id]?.finished ?? true;

  @override
  int? exitCodeOf(String id) => sessions[id]?.exitCode;

  @override
  String? stateHintOf(String id) => sessions[id]?.stateHint;

  @override
  String? cwdOf(String id) => sessions[id]?.cwd;

  @override
  String? writeGate(String input) => gateDeny;

  @override
  Future<bool> kill(String id) async {
    if (!sessions.containsKey(id)) return false;
    if (!killSucceeds) return false;
    killed.add(id);
    sessions[id]!.finished = true;
    return true;
  }

  @override
  Future<void> disposeAll() async {
    sessions.clear();
  }
}

void main() {
  group('终端面板状态机', () {
    test('创建会话：入列并激活、标题自增；达 4 上限后拒绝且不触达后端', () async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      for (var i = 0; i < 4; i++) {
        await m.createSession();
      }
      expect(m.tabs.length, 4);
      expect(m.hasActive, isTrue);
      expect(m.activeIndex, 3, reason: '新建后自动切为活动 tab');
      expect(m.tabs.map((t) => t.title).toSet().length, 4, reason: '标题不重复');
      expect(m.creating, isFalse);
      await m.createSession();
      expect(m.tabs.length, 4, reason: '超上限不得再建');
      expect(m.errorKind, TerminalPanelErrorKind.limitReached);
      expect(b.created, 4, reason: '超上限不得触达后端');
      // 关一个腾出名额后可再建，错误被清。
      m.clearError();
      m.closeSession(0);
      await m.createSession();
      expect(m.tabs.length, 4);
      expect(m.errorKind, isNull);
    });

    test('创建失败：错误置位且 creating 复位', () async {
      final b = _FakeBackend()..failCreate = true;
      final m = TerminalPanelModel(backend: b);
      await m.createSession();
      expect(m.tabs, isEmpty);
      expect(m.creating, isFalse);
      expect(m.errorKind, TerminalPanelErrorKind.createFailed);
    });

    test('输出追加与截断：tick 只保留最近 maxLines(1000) 行', () async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      await m.createSession();
      final id = m.tabs.first.id;
      b.queue(id, [for (var i = 1; i <= 1200; i++) 'line-$i']);
      m.tick();
      final tab = m.tabs.first;
      expect(tab.lines.length, m.maxLines);
      expect(tab.lines.first, 'line-201', reason: '只保留最近 1000 行');
      expect(tab.lines.last, 'line-1200');
      expect(tab.truncated, isTrue);
      // 空行过滤 + 续批追加仍在上限内。
      b.queue(id, ['', 'after', '']);
      m.tick();
      expect(tab.lines.last, 'after');
      expect(tab.lines.length, m.maxLines);
    });

    test('终端输出的转义序列被剥掉，不显示成乱码', () async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      await m.createSession();
      final id = m.tabs.first.id;
      // 真实终端程序（ls --color/npm/pytest）输出带 SGR 色码与光标控制。
      b.queue(id, [
        '\u001b[32mok\u001b[0m 完成',
        '\u001b[1m\u001b[31merror:\u001b[0m bad',
        '进度\u001b[2K\u001b[1A回退',
      ]);
      m.tick();
      final lines = m.tabs.first.lines;
      expect(lines, ['ok 完成', 'error: bad', '进度回退']);
      for (final l in lines) {
        expect(l.contains('\u001b'), isFalse, reason: 'ESC 未剥离：$l');
      }
    });

    test('tick 同步结束态：finished/exitCode 与结束前输出一并消费', () async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      await m.createSession();
      final id = m.tabs.first.id;
      b.queue(id, ['done']);
      b.sessions[id]!.finished = true;
      b.sessions[id]!.exitCode = 3;
      m.tick();
      final tab = m.tabs.first;
      expect(tab.finished, isTrue);
      expect(tab.exitCode, 3);
      expect(tab.lines.last, 'done');
    });

    test('写入：先过策略门，命中拒绝不触达后端；成功回显命令行', () async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      await m.createSession();
      final id = m.tabs.first.id;
      b.gateDeny = 'deny!';
      await m.sendCommand('rm -rf .my_ide');
      expect(b.written, isEmpty);
      expect(m.errorKind, TerminalPanelErrorKind.gateRejected);
      expect(m.errorDetail, 'deny!');
      b.gateDeny = null;
      await m.sendCommand('echo hi');
      expect(b.written, <String>['$id|echo hi']);
      expect(m.errorKind, isNull);
      expect(
        m.tabs.first.lines.any((l) => l.contains('\$ echo hi')),
        isTrue,
        reason: '无 PTY 需回显（统一提示符前缀与输入行同源）',
      );
      // 空输入忽略；已结束会话拒绝写入。
      await m.sendCommand('   ');
      expect(b.written.length, 1);
      m.tabs.first.finished = true;
      await m.sendCommand('ls');
      expect(m.errorKind, TerminalPanelErrorKind.sessionFinished);
      expect(b.written.length, 1);
    });

    test('中断：失败保留会话可重试；成功置结束；重复中断幂等', () async {
      final b = _FakeBackend()..killSucceeds = false;
      final m = TerminalPanelModel(backend: b);
      await m.createSession();
      await m.killActive();
      expect(m.tabs.first.finished, isFalse);
      expect(m.tabs.first.killing, isFalse, reason: '失败后 killing 复位');
      expect(m.errorKind, TerminalPanelErrorKind.killFailed);
      b.killSucceeds = true;
      await m.killActive();
      expect(m.tabs.first.finished, isTrue);
      // 首次失败未计入 killed（fake 早退），重试成功计入一次。
      expect(b.killed.length, 1, reason: '失败后允许重试，第二次成功');
      // 已结束再中断为 no-op（防双扣/双杀）。
      await m.killActive();
      expect(b.killed.length, 1);
    });

    test('关闭会话：立即摘除并后台终止；活动索引钳制不越界', () async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      for (var i = 0; i < 3; i++) {
        await m.createSession();
      }
      final removedId = m.tabs[2].id;
      m.setActive(2);
      m.closeSession(2);
      expect(m.tabs.length, 2);
      expect(m.activeIndex, 1, reason: '活动索引钳制到末尾');
      expect(b.killed, <String>[removedId], reason: '未结束会话后台终止（kill 已发起）');
      // 再关最后一个：activeIndex 归 0，不越界。
      m.closeSession(1);
      m.closeSession(0);
      expect(m.tabs, isEmpty);
      expect(m.activeIndex, 0);
      expect(m.hasActive, isFalse);
    });

    test('setActive 切换 tab；disposeAll 清空并关闭后端全部会话', () async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      await m.createSession();
      await m.createSession();
      m.setActive(0);
      expect(m.activeIndex, 0);
      await m.disposeAll();
      expect(m.tabs, isEmpty);
      expect(b.sessions, isEmpty, reason: '后端全部会话已关闭');
    });
  });

  group('TerminalSessionPanelBackend 真后端集成（复用 terminal_session）', () {
    test('create→write→poll→kill 全链路：输出/状态跟踪/策略门经 Store 真实路径', () async {
      if (Platform.isWindows) return;
      final workspace = await Directory.systemTemp.createTemp(
        'terminal-panel-',
      );
      addTearDown(() async {
        try {
          if (await workspace.exists()) {
            await workspace.delete(recursive: true);
          }
        } catch (_) {}
      });
      final b = TerminalSessionPanelBackend(
        rootPathResolver: () => workspace.path,
      );
      final id = await b.create();
      expect(id, startsWith('term-'), reason: 'id 由 TerminalSessionStore 生成');
      await b.write(id, 'echo panel-ok');
      var saw = false;
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (b.poll(id).contains('panel-ok')) {
          saw = true;
          break;
        }
      }
      expect(saw, isTrue, reason: '命令输出应经 poll 增量返回');
      // 状态逃逸跟踪（与 agent terminal_write 同口径）：cd 后标记，回根复位。
      await b.write(id, 'cd /tmp');
      expect(b.stateHintOf(id), isNotNull);
      await b.write(id, 'cd ${workspace.path}');
      expect(b.stateHintOf(id), isNull, reason: '回根应复位 cwd hint');
      // 策略门：.my_ide 永拒、高危拒、普通放行。
      expect(b.writeGate('rm -rf .my_ide'), isNotNull);
      expect(b.writeGate('sudo rm -rf /'), isNotNull);
      expect(b.writeGate('echo ok'), isNull);
      // kill 终止进程树。
      expect(await b.kill(id), isTrue);
      expect(b.isFinished(id), isTrue);
      await b.disposeAll();
    });
  });

  group('终端面板挂载冒烟', () {
    testWidgets('进入自动新建会话 → 发送命令 → 中断 → 卸载', (tester) async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: StringsScope(
            strings: const AppStrings('zh'),
            child: Scaffold(
              body: SizedBox(height: 320, child: TerminalPanel(model: m)),
            ),
          ),
        ),
      );
      // 进入终端无会话：首帧后自动新建（不再显示整页空态与新建会话按钮）。
      await tester.pumpAndSettle();
      expect(m.tabs, hasLength(1), reason: '进入终端自动创建一个会话');
      expect(find.byType(TextField), findsOneWidget, reason: '会话态显示命令输入行');
      expect(find.text('无活动会话'), findsNothing);
      expect(find.text('新建会话'), findsNothing);

      // 发送命令（回车）：写入后端 + 回显命令行。
      await tester.enterText(find.byType(TextField), 'echo hi');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(b.written, <String>['${m.tabs.first.id}|echo hi']);
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && (w.data ?? '').contains('\$ echo hi'),
        ),
        findsOneWidget,
        reason: '回显行为提示符前缀 + 命令，按包含匹配 SelectableText 内容',
      );

      // 输出流式渲染（tick 消费后端增量）。
      b.queue(m.tabs.first.id, const ['hello', 'world']);
      m.tick();
      await tester.pump();
      expect(find.text('hello'), findsOneWidget);
      expect(find.text('world'), findsOneWidget);

      // 中断活动会话：中断/关闭操作已上移到坞统一标题栏，TerminalPanel
      // 独立挂载时直接经 model 触发 killActive（与坞栏按钮同一后端路径）。
      await m.killActive();
      await tester.pumpAndSettle();
      expect(m.tabs.first.finished, isTrue);
      expect(find.text('已结束 (exit ?)'), findsOneWidget);

      // 收起（卸载）：取消轮询 Timer，不留 pending timer。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets('输出区空白单击聚焦输入行（tap-to-focus），无 autofocus 不抢焦', (tester) async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: StringsScope(
            strings: const AppStrings('zh'),
            child: Scaffold(
              body: SizedBox(height: 320, child: TerminalPanel(model: m)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 进入终端无会话：首帧后自动新建，无需再点新建会话按钮。
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      expect(find.byType(ListView), findsOneWidget);

      final focusNode = tester
          .widget<EditableText>(find.byType(EditableText))
          .focusNode;
      // 无 autofocus：新建会话后输入行不自动抢焦（真机表现为需精确点提示行）。
      expect(focusNode.hasFocus, isFalse);

      // 列表中部为空白输出视口（内容从顶部排，提示行内联在输出末尾）：整块
      // 输出单击即聚焦输入行。
      await tester.tap(find.byType(ListView));
      await tester.pumpAndSettle();
      expect(focusNode.hasFocus, isTrue, reason: '单击输出空白应把焦点交给终端输入');

      // 聚焦后直接输入并回车：经已连接的 EditableText → onSubmitted → 后端写入。
      await tester.enterText(find.byType(TextField), 'echo focus');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(b.written, <String>['${m.tabs.first.id}|echo focus']);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets('「在终端打开」预填：命令进输入行并聚焦，回车才经策略门执行', (tester) async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: StringsScope(
            strings: const AppStrings('zh'),
            child: Scaffold(
              body: SizedBox(height: 320, child: TerminalPanel(model: m)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 面板外（命令块「在终端打开」）预填：只写入输入行，不触达后端。
      m.prefillInput('flutter test test/a_test.dart');
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'flutter test test/a_test.dart',
      );
      expect(b.written, isEmpty, reason: '预填不自动执行');
      expect(m.pendingInput, isNull, reason: '消费一次即清空');

      // 用户回车后才走 sendCommand 同一策略门。
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(b.written, <String>[
        '${m.tabs.first.id}|flutter test test/a_test.dart',
      ]);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets('「在终端打开」预填仍受策略门约束：高危命令回车即拒', (tester) async {
      final b = _FakeBackend()..gateDeny = '拒绝执行高危命令';
      final m = TerminalPanelModel(backend: b);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildIdeTheme(Brightness.dark),
          home: StringsScope(
            strings: const AppStrings('zh'),
            child: Scaffold(
              body: SizedBox(height: 320, child: TerminalPanel(model: m)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      m.prefillInput('rm -rf .my_ide');
      await tester.pumpAndSettle();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(b.written, isEmpty);
      expect(m.errorKind, TerminalPanelErrorKind.gateRejected);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  });
}
