// B9 Shell 环境持久化校验：常驻终端（terminal_create/write 即"会话内
// 维持单 shell 进程"方案）跨命令保留 cwd/env——顺序 `cd sub && export`
// 后下条 `pwd; echo $FOO` 正确；会话死亡被探测（exit 探测/名额回收）。
// 真实 /bin/sh 交互进程验证（Windows 无 /bin/sh 跳过）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/command_process_manager.dart';

void main() {
  late Directory workspace;
  late CommandProcessManager manager;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('b9-term-env-');
    await Directory('${workspace.path}/sub').create();
    manager = CommandProcessManager();
  });

  tearDown(() async {
    await manager.dispose();
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  test('常驻终端跨命令保留 cwd/env：cd+export 后 pwd/echo 正确', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    final created = await tools.execute(
      'terminal_create',
      {},
      sessionId: 'b9-env',
    );
    expect(created.ok, isTrue, reason: created.output);
    final sid =
        RegExp('term-\\d+-\\d+').firstMatch(created.output)?.group(0) ?? '';
    expect(sid, isNotEmpty);

    Future<void> write(String input) => tools.execute(
          'terminal_write',
          {'sessionId': sid, 'input': input},
          sessionId: 'b9-env',
        );

    await write('cd sub');
    await write('export B9FOO=hello-b9');
    await write('pwd; echo "\$B9FOO"');
    // 轮询收集输出（增量不丢行，最多等 10s）。
    var collected = '';
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final p = await tools.execute(
        'terminal_poll',
        {'sessionId': sid},
        sessionId: 'b9-env',
      );
      collected += p.output;
      if (collected.contains('/sub') && collected.contains('hello-b9')) break;
    }
    expect(collected.contains('/sub'), isTrue, reason: 'cwd 应持久：$collected');
    expect(
      collected.contains('hello-b9'),
      isTrue,
      reason: 'export 的 env 应跨命令保留：$collected',
    );
    await tools.execute(
      'terminal_kill',
      {'sessionId': sid},
      sessionId: 'b9-env',
    );
    await tools.disposeBackgroundTasks(sessionId: 'b9-env');
  });

  test('shell 自然退出被探测：会话移除且名额回收（可再建）', () async {
    if (Platform.isWindows) {
      // ignore: avoid_print
      print('SKIP: Windows 无 /bin/sh 跳过');
      return;
    }
    final tools = AgentTools(rootPath: workspace.path, processManager: manager);
    final created = await tools.execute(
      'terminal_create',
      {},
      sessionId: 'b9-exit',
    );
    final sid =
        RegExp('term-\\d+-\\d+').firstMatch(created.output)?.group(0) ?? '';
    expect(sid, isNotEmpty);
    // 让 shell 主动退出。
    await tools.execute(
      'terminal_write',
      {'sessionId': sid, 'input': 'exit'},
      sessionId: 'b9-exit',
    );
    // 自然退出回收是异步的：轮询等会话从表中摘除（最多 5s）。
    var gone = false;
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final sessions = tools.terminals.sessions;
      if (!sessions.containsKey(sid)) {
        gone = true;
        break;
      }
    }
    expect(gone, isTrue, reason: 'shell 退出后会话应被回收');
    // 名额回收后可再建（上限 8 未被死会话占满）。
    final again = await tools.execute(
      'terminal_create',
      {},
      sessionId: 'b9-exit',
    );
    expect(again.ok, isTrue, reason: again.output);
    await tools.disposeBackgroundTasks(sessionId: 'b9-exit');
  });
}
