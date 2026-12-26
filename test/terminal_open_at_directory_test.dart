import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/terminal_panel.dart';
import 'package:path/path.dart' as p;

/// 文件树右键「在终端中打开」→ [TerminalPanelModel.openAtDirectory]：
/// 优先定位已停在该目录的会话并切换（不重复 cd）；否则新建会话自动 `cd`；
/// 命令过同一写入策略门，被拒不写并置错误条。
///
/// fake 不起真进程；write 模拟生产 `TerminalSession.noteInputState` 的
/// cd 目录跟踪（含单引号路径反转义），以支撑"二次打开复用同会话"。
class _Session {
  _Session(this.cwd);
  String? cwd;
  bool finished = false;
}

class _Backend implements TerminalPanelBackend {
  final Map<String, _Session> sessions = {};
  final List<String> written = <String>[];
  int created = 0;
  int seq = 0;
  String? initialCwd;
  String? gateDeny;
  bool failCreate = false;

  @override
  Future<String> create() async {
    if (failCreate) throw StateError('boom');
    created++;
    final id = 's${seq++}';
    sessions[id] = _Session(initialCwd);
    return id;
  }

  @override
  String poll(String id) => '';

  @override
  Future<void> write(String id, String input) async {
    final s = sessions[id];
    if (s == null) throw StateError('no session');
    written.add('$id|$input');
    // 对齐生产 noteInputState + extractCdTarget：cd 后更新会话目录。
    final m = RegExp(r'(?:^|[;\n&|])\s*cd\s+(.+)$').firstMatch(input.trim());
    if (m != null) {
      var t = m.group(1)!.trim();
      if (t.startsWith("'") && t.endsWith("'")) {
        t = t.substring(1, t.length - 1).replaceAll("'\\''", "'");
      } else if (t.startsWith('"') && t.endsWith('"')) {
        t = t.substring(1, t.length - 1);
      }
      s.cwd = t;
    }
  }

  @override
  bool isFinished(String id) => sessions[id]?.finished ?? true;
  @override
  int? exitCodeOf(String id) => null;
  @override
  String? stateHintOf(String id) => null;
  @override
  String? cwdOf(String id) => sessions[id]?.cwd;
  @override
  String? writeGate(String input) => gateDeny;
  @override
  Future<bool> kill(String id) async {
    sessions[id]?.finished = true;
    return true;
  }

  @override
  Future<void> disposeAll() async => sessions.clear();
}

void main() {
  late Directory root;
  late String subA;
  late String subB;
  late String subSpace;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('myide_open_term_');
    for (final name in ['a', 'b', 'my project']) {
      await Directory(p.join(root.path, name)).create(recursive: true);
    }
    subA = p.join(root.path, 'a');
    subB = p.join(root.path, 'b');
    subSpace = p.join(root.path, 'my project');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('无会话：新建会话并 cd 到目标目录', () async {
    final b = _Backend()..initialCwd = root.path;
    final m = TerminalPanelModel(backend: b);

    final reused = await m.openAtDirectory(subA);

    expect(reused, isFalse, reason: '没有可复用会话，走新建+cd');
    expect(b.created, 1);
    expect(m.tabs.length, 1);
    expect(b.written.length, 1);
    expect(b.written.single, contains('cd '));
    expect(b.written.single, contains(subA));
  });

  test('路径含空格：cd 参数用单引号包裹，不被空格截断', () async {
    final b = _Backend()..initialCwd = root.path;
    final m = TerminalPanelModel(backend: b);

    await m.openAtDirectory(subSpace);

    expect(b.written.length, 1);
    final cmd = b.written.single;
    expect(cmd, contains("cd '"), reason: '含空格路径须单引号包裹');
    expect(cmd, contains("my project'"));
  });

  test('已有会话停在该目录：直接切换复用，不新建、不重复 cd', () async {
    final b = _Backend()..initialCwd = root.path;
    final m = TerminalPanelModel(backend: b);

    // 第一次：新建会话并 cd 到 a（fake write 把会话目录更新为 a）。
    final first = await m.openAtDirectory(subA);
    expect(first, isFalse);
    expect(b.created, 1);
    expect(b.written.length, 1);

    // 第二次对同一目录：定位到已有会话。
    final second = await m.openAtDirectory(subA);
    expect(second, isTrue, reason: '复用同目录会话');
    expect(b.created, 1, reason: '不得再新建会话');
    expect(b.written.length, 1, reason: '不得重复发送 cd');
    expect(m.activeIndex, 0);
  });

  test('已有 a 目录会话时打开 b：找不到同目录会话则新建并 cd b', () async {
    final b = _Backend()..initialCwd = root.path;
    final m = TerminalPanelModel(backend: b);

    await m.openAtDirectory(subA); // 会话1 → a
    expect(m.activeIndex, 0);

    final reused = await m.openAtDirectory(subB); // 无 b 会话 → 新建会话2
    expect(reused, isFalse);
    expect(b.created, 2);
    expect(m.tabs.length, 2);
    expect(m.activeIndex, 1, reason: '新会话自动激活');
    expect(b.written.length, 2);
    expect(b.written.last, contains(subB));
  });

  test('新会话初始目录即目标（右键工作区根）：不重复 cd', () async {
    final b = _Backend()..initialCwd = root.path;
    final m = TerminalPanelModel(backend: b);

    final reused = await m.openAtDirectory(root.path);

    expect(reused, isFalse);
    expect(b.created, 1);
    expect(b.written, isEmpty, reason: 'shell 已在工作区根，无需 cd');
  });

  test('写入策略门拒绝：不发送 cd，置 gateRejected 错误', () async {
    final b = _Backend()
      ..initialCwd = root.path
      ..gateDeny = '拒绝执行高危命令';
    final m = TerminalPanelModel(backend: b);

    final reused = await m.openAtDirectory(subA);

    expect(reused, isFalse);
    expect(b.written, isEmpty, reason: '被策略门拒绝不得写入');
    expect(m.errorKind, TerminalPanelErrorKind.gateRejected);
    expect(m.errorDetail, '拒绝执行高危命令');
  });
}
