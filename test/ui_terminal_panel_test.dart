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
    if (!sessions.containsKey(id)) throw StateError('no session');
    written.add('$id|$input');
  }

  @override
  bool isFinished(String id) => sessions[id]?.finished ?? true;

  @override
  int? exitCodeOf(String id) => sessions[id]?.exitCode;

  @override
  String? stateHintOf(String id) => sessions[id]?.stateHint;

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
      await m.closeSession(0);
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
      expect(m.tabs.first.lines, contains('\$ echo hi'), reason: '无 PTY 需回显');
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

    test('关闭会话：未结束先终止再摘除；活动索引钳制不越界', () async {
      final b = _FakeBackend();
      final m = TerminalPanelModel(backend: b);
      for (var i = 0; i < 3; i++) {
        await m.createSession();
      }
      final removedId = m.tabs[2].id;
      m.setActive(2);
      await m.closeSession(2);
      expect(m.tabs.length, 2);
      expect(m.activeIndex, 1, reason: '活动索引钳制到末尾');
      expect(b.killed, <String>[removedId], reason: '未结束会话先终止');
      // 再关最后一个：activeIndex 归 0，不越界。
      await m.closeSession(1);
      await m.closeSession(0);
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
      final workspace = await Directory.systemTemp.createTemp('terminal-panel-');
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
    testWidgets('空态引导 → 新建会话 → 发送命令 → 中断 → 卸载', (tester) async {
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
      await tester.pump();
      expect(find.text('无活动会话'), findsOneWidget);
      expect(find.text('新建会话'), findsOneWidget);

      // 新建会话（空态引导按钮）。
      await tester.tap(find.text('新建会话'));
      await tester.pumpAndSettle();
      expect(find.text('终端 1'), findsOneWidget);
      expect(find.text('无活动会话'), findsNothing);

      // 发送命令（回车）：写入后端 + 回显命令行。
      await tester.enterText(find.byType(TextField), 'echo hi');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(b.written, <String>['${m.tabs.first.id}|echo hi']);
      expect(find.text('\$ echo hi'), findsOneWidget);

      // 输出流式渲染（tick 消费后端增量）。
      b.queue(m.tabs.first.id, const ['hello', 'world']);
      m.tick();
      await tester.pump();
      expect(find.text('hello'), findsOneWidget);
      expect(find.text('world'), findsOneWidget);

      // 中断活动会话。
      await tester.tap(find.byIcon(Icons.stop_rounded));
      await tester.pumpAndSettle();
      expect(m.tabs.first.finished, isTrue);
      expect(find.text('已结束 (exit ?)'), findsOneWidget);

      // 收起（卸载）：取消轮询 Timer，不留 pending timer。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  });
}
