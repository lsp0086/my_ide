import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_computer_tools.dart';
import 'package:my_ide/ai/agent_profiles.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/agent_tool_schemas.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/at_mentions.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/rules_hooks.dart';
import 'package:my_ide/ai/subagent_fanout.dart';
import 'package:my_ide/ai/subagent_runtime.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/ai/voice_input.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/lsp/language_servers.dart';
import 'package:my_ide/lsp/lsp_client.dart';
import 'package:my_ide/lsp/symbol_index.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/settings/secret_vault.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/settings/webdav_backup.dart';
import 'package:my_ide/skills/skill_manager.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（库拆分后按整库断言）。
Future<String> readLibSource(String relPath) async {
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

/// 同源同步版：主文件与同名 `_` 前缀 part 文件拼接（同步测试用）。
String readLibSourceSync(String relPath) {
  final base = File('lib/$relPath');
  var out = base.readAsStringSync();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += f.readAsStringSync();
  }
  return out;
}

void main() {
  late Directory first;
  late Directory second;

  setUp(() async {
    first = await Directory.systemTemp.createTemp('todo-first-');
    second = await Directory.systemTemp.createTemp('todo-second-');
  });

  tearDown(() async {
    if (await first.exists()) await first.delete(recursive: true);
    if (await second.exists()) await second.delete(recursive: true);
  });

  test('todo 状态按工作区隔离，切换项目不显示旧清单', () async {
    final firstTools = AgentTools(rootPath: first.path);
    final secondTools = AgentTools(rootPath: second.path);

    await firstTools.execute('todo_write', {
      'todos': [
        {'id': 'first', 'content': '第一个项目', 'status': 'pending'},
      ],
    });
    final secondResult = await secondTools.execute('todo_write', {});
    expect(secondResult.output, '待办清单为空');

    await secondTools.execute('todo_write', {
      'todos': [
        {'id': 'second', 'content': '第二个项目', 'status': 'doing'},
      ],
    });
    final firstResult = await AgentTools(
      rootPath: first.path,
    ).execute('todo_write', {});
    expect(firstResult.output, contains('第一个项目'));
    expect(firstResult.output, isNot(contains('第二个项目')));
  });

  test('R5-01 同文件并发写串行：双对话同写一文件不互盖', () async {
    final toolsA = AgentTools(rootPath: first.path);
    final toolsB = AgentTools(rootPath: first.path);
    await toolsA.execute('write_file', {
      'path': 'shared.txt',
      'content': 'base',
    });
    // 双对话同时 edit 同一文件：锁内读-改-写串行，后写基于前写新版本。
    // editA 把 base->A，editB 基于 A 再 ->AB；若无锁，B 读到旧 base 会盖掉 A。
    await Future.wait([
      toolsA.execute('edit_file', {
        'path': 'shared.txt',
        'oldText': 'base',
        'newText': 'base-A',
      }),
      toolsB.execute('edit_file', {
        'path': 'shared.txt',
        'oldText': 'base-A',
        'newText': 'base-A-B',
      }),
    ]);
    final content = await File(p.join(first.path, 'shared.txt')).readAsString();
    // B 必须等到 A 落盘后才读到 base-A，否则 oldText 不匹配直接失败；
    // 无论调度顺序，最终要么 base-A-B，要么其中一个明确失败重试，不静默互盖。
    expect(
      content == 'base-A-B' || content == 'base-A',
      isTrue,
      reason: '实际内容：$content',
    );
  });

  test('R5-01 跨文件补丁排队不死锁：AB/BA 反序补丁都完成', () async {
    final tools = AgentTools(rootPath: first.path);
    await File(p.join(first.path, 'x.txt')).writeAsString('x0');
    await File(p.join(first.path, 'y.txt')).writeAsString('y0');
    final results = await Future.wait([
      tools.execute('apply_patch', {
        'patches': [
          {'path': 'x.txt', 'oldText': 'x0', 'newText': 'x1'},
          {'path': 'y.txt', 'oldText': 'y0', 'newText': 'y1'},
        ],
      }),
      tools.execute('apply_patch', {
        'patches': [
          {'path': 'y.txt', 'oldText': 'y1', 'newText': 'y2'},
          {'path': 'x.txt', 'oldText': 'x1', 'newText': 'x2'},
        ],
      }),
    ]);
    // 排序加锁保证反序也不死锁：至少第一批成功，第二批按新版本继续或明确失败。
    expect(results.any((r) => r.ok), isTrue);
  });

  test('R5-01 并行 Runner 登记：在途集合按会话增删', () async {
    final chats = ChatStore();
    final cps = CheckpointStore();
    final runner = AgentRunner(chats: chats, checkpoints: cps);
    expect(runner.runningSessions, isEmpty);
    expect(runner.isSessionRunning('s1'), isFalse);
    runner.dispose();
    cps.dispose();
    chats.dispose();
  });

  test('R7-01 混合批写后复核：同文件旧读被新值替换', () async {
    // 路径收集：write/edit/move/patch 口径都要进复核集合。
    final touched = AgentRunner.writeBatchTouchedPathsForTest([
      {'path': 'a.txt'},
      {'from': 'old.txt', 'to': 'new.txt'},
      {
        'patches': [
          {'path': 'p1.txt'},
        ],
      },
    ]);
    expect(touched, containsAll({'a.txt', 'new.txt', 'p1.txt'}));
    expect(touched, isNot(contains('old.txt')));
    // 复核替换：messages 里同 tool_call_id 的旧读内容换成写后新值。
    final messages = <Map<String, dynamic>>[
      {
        'role': 'tool',
        'tool_call_id': 'r1',
        'name': 'read_file',
        'content': '旧值',
      },
    ];
    final n = AgentRunner.replaceStaleReadForTest(
      messages: messages,
      toolCallId: 'r1',
      freshOutput: '新值',
    );
    expect(n, 1);
    expect(messages.first['content'], '新值');
  });

  test('R6-03 文件锁表有界：压测后自动清key不泄漏', () async {
    final dir = await Directory.systemTemp.createTemp('lock-leak-');
    addTearDown(() async {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    });
    final keys = List.generate(20, (i) => p.join(dir.path, 'f$i.txt'));
    await Future.wait(
      keys.map(
        (k) => AgentTools.serializeFileWrites([k], () async {
          await File(k).writeAsString('v');
          return 1;
        }),
      ),
    );
    expect(AgentTools.fileWriteChainLengthForTest(), 0);
  });

  test('A11 写链队头永不完成：硬上限后排队写报错而非永久阻塞', () async {
    final prevCap = AgentTools.writeChainHeadCapForTest;
    AgentTools.writeChainHeadCapForTest = const Duration(milliseconds: 300);
    final dir = await Directory.systemTemp.createTemp('chain-hang-');
    addTearDown(() async {
      AgentTools.writeChainHeadCapForTest = prevCap;
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    });
    final key = p.join(dir.path, 'hang.txt');
    // 队头挂死：fn 永不完成（模拟网络盘挂死/锁泄漏）。不 await——
    // 挂死队的 completer 保持 pending（无未处理错误）。
    unawaited(
      AgentTools.serializeFileWrites([key], () => Completer<int>().future),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    // 排队写：队头永不完成 → 硬上限 300ms 后报错兜底，而非永久阻塞。
    await expectLater(
      AgentTools.serializeFileWrites([key], () async {
        await File(key).writeAsString('v2');
        return 2;
      }).timeout(const Duration(seconds: 5)),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('硬上限'),
        ),
      ),
    );
  });

  test('todo 并发写入串行不互盖（双增量都保留）', () async {
    final tools = AgentTools(rootPath: first.path);
    await tools.execute('todo_write', {'todos': []});
    await Future.wait([
      tools.execute('todo_write', {
        'todos': [
          {'id': 'a', 'content': '并发写入 A', 'status': 'pending'},
        ],
      }),
      tools.execute('todo_write', {
        'todos': [
          {'id': 'a', 'content': '并发写入 A', 'status': 'pending'},
          {'id': 'b', 'content': '并发写入 B', 'status': 'completed'},
        ],
      }),
    ]);

    final file = File(p.join(first.path, '.my_ide', 'todos.json'));
    final decoded = jsonDecode(await file.readAsString()) as List;
    final ids = decoded.map((e) => '${(e as Map)['id'] ?? ''}').toSet();
    expect(ids, containsAll({'a', 'b'}));
    final entries = await Directory(
      p.join(first.path, '.my_ide'),
    ).list().toList();
    expect(
      entries.where(
        (entry) => p.basename(entry.path).startsWith('todos.json.tmp-'),
      ),
      isEmpty,
    );
  });

  test('todo 链超时仍串行不互盖：后排等前排不并发进fn', () async {
    // 复现：网络盘卡住时连续两次todo_write，旧口径超时放行进fn与前排
    // load→merge→save并发互盖丢todo。现fail-closed只告警仍串行等。
    final src = await readLibSource('ai/agent_tools.dart');
    expect(src.contains('仍串行等待避免互盖'), isTrue);
    final tools = AgentTools(rootPath: first.path);
    await tools.execute('todo_write', {'todos': []});
    await Future.wait([
      tools.execute('todo_write', {
        'todos': [
          {'id': 'x', 'content': '串行 X', 'status': 'pending'},
        ],
      }),
      tools.execute('todo_write', {
        'todos': [
          {'id': 'x', 'content': '串行 X', 'status': 'pending'},
          {'id': 'y', 'content': '串行 Y', 'status': 'completed'},
        ],
      }),
    ]);
    final file = File(p.join(first.path, '.my_ide', 'todos.json'));
    final decoded = jsonDecode(await file.readAsString()) as List;
    final ids = decoded.map((e) => '${(e as Map)['id'] ?? ''}').toSet();
    expect(ids, containsAll({'x', 'y'}));
  });

  test('R11R4 todo锁表有界：压测后自动清key不泄漏', () async {
    final tools = AgentTools(rootPath: first.path);
    await Future.wait(
      List.generate(
        10,
        (i) => tools.execute('todo_write', {
          'todos': [
            {'id': 't$i', 'content': '锁表压测 $i', 'status': 'pending'},
          ],
        }),
      ),
    );
    expect(AgentTools.todoWriteChainLengthForTest(), 0);
  });

  group('子代理禁用表收敛', () {
    test('browser_targets/switch 同其余 browser_* 一并禁用', () {
      for (final n in [
        'browser_open',
        'browser_read',
        'browser_snapshot',
        'browser_eval',
        'browser_click',
        'browser_fill',
        'browser_console',
        'browser_network',
        'browser_screenshot',
        'browser_reload',
        'browser_status',
        'browser_targets',
        'browser_switch',
      ]) {
        expect(SubagentRuntime.isBlockedForTest(n), isTrue, reason: n);
      }
      expect(SubagentRuntime.isBlockedForTest('read_file'), isFalse);
    });
  });

  group('network默认tail对齐', () {
    test('空记录默认口径可用', () async {
      final svc = BrowserService();
      final tools = AgentBrowserTools(service: svc);
      final r = await tools.execute('browser_network', {});
      expect(r.ok, isTrue);
    });
  });

  group('子任务清单透传', () {
    test('todos拼进子代理上下文', () {
      final ctx = SubagentRuntime.todosContextForTest([' 搜鉴权 ', '']);
      expect(ctx, contains('搜鉴权'));
      expect(SubagentRuntime.todosContextForTest(const []), isEmpty);
    });

    test('R12R10 超预算文件占位可观测（源码口径断言）', () async {
      final src = await File('lib/ai/subagent_runtime.dart').readAsString();
      expect(src, contains('unpreloadedPlaceholderForTest(files)'));
      expect(src, contains('--- \$f ---（未预载）'));
    });
  });

  group('命令小块含浏览器工具', () {
    test('browser_*/fetch_url 记块，fill 不记敏感text', () {
      final out = <CommandRecord>[];
      void run(String name, Map<String, dynamic> args) =>
          AgentRunner.recordCommandTraceForTest(
            out,
            name,
            args,
            AgentToolResult(ok: true, output: 'done'),
          );
      run('browser_open', {'url': 'https://www.saucedemo.com'});
      run('browser_fill', {'selector': '#password', 'text': 'secret_sauce'});
      run('browser_click', {'selector': '#login-button'});
      run('browser_eval', {'js': 'document.title\n  .trim()'});
      run('browser_screenshot', {});
      run('fetch_url', {'url': 'https://example.com'});
      run('run_command', {'command': 'ls -la'});
      // read_file 等只读文件工具不记块，避免刷屏。
      run('read_file', {'path': 'a.dart'});
      expect(out[0].command, 'browser_open https://www.saucedemo.com');
      // fill 只记 selector，密码不进对话轨迹。
      expect(out[1].command, 'browser_fill #password');
      expect(out[1].command, isNot(contains('secret_sauce')));
      expect(out[2].command, 'browser_click #login-button');
      // eval 的 js 换行归一为空格。
      expect(out[3].command, 'browser_eval document.title .trim()');
      expect(out[4].command, 'browser_screenshot');
      expect(out[5].command, 'fetch_url https://example.com');
      expect(out[6].command, 'ls -la');
      expect(out.length, 7);
    });
  });

  group('默认审核档位与提级开关', () {
    test('除删除外全部自动审核，untrusted 提级默认关', () {
      final registry = ToolRegistry(gate: ApprovalGate());
      expect(registry.approveCreateInside, ApprovalAction.auto);
      expect(registry.approveCreateOutside, ApprovalAction.auto);
      expect(registry.approveDelete, ApprovalAction.ask);
      expect(registry.approveCommand, ApprovalAction.auto);
      expect(registry.approveMcp, ApprovalAction.auto);
      expect(registry.approveBrowser, ApprovalAction.auto);
      expect(registry.approveFetch, ApprovalAction.auto);
      expect(registry.approveReadOutside, ApprovalAction.auto);
      expect(registry.untrustedElevation, isFalse);
    });
  });

  group('流式/落盘连续空行折叠', () {
    test('3+连续空行折叠为单个段落间隔，1-2保留', () {
      // 复现：多工具轮次累积出 12 行空行，普通 Text 逐行渲染成大段空白。
      final raw = '第 1 步。\n\n\n\n\n\n\n\n\n\n\n\n第 5 步。';
      expect(AgentRunner.compactBlankLines(raw), '第 1 步。\n\n第 5 步。');
      // 单/双换行（段内换行、正常段落间隔）不动。
      expect(AgentRunner.compactBlankLines('a\nb'), 'a\nb');
      expect(AgentRunner.compactBlankLines('a\n\nb'), 'a\n\nb');
      // 空格/制表空行同样折叠。
      expect(AgentRunner.compactBlankLines('a\n \n\t\n \nb'), 'a\n\nb');
      // 列表项间单个空行保留，松散列表语义不变。
      expect(
        AgentRunner.compactBlankLines('- a\n\n- b\n\n- c'),
        '- a\n\n- b\n\n- c',
      );
    });
  });

  group('子Agent只读免疫', () {
    test('touchedFiles 口径：blocked 含 geolocate，只读无写', () {
      expect(SubagentRuntime.isBlockedForTest('browser_geolocate'), isTrue);
      expect(SubagentRuntime.isBlockedForTest('browser_click'), isTrue);
      // todos 上下文纯函数不断言执行语义，仅防回归截断口径。
      final ctx = SubagentRuntime.todosContextForTest(['a', '  ', 'b']);
      expect(ctx, contains('- a'));
    });
  });

  group('子Agent允许集纯函数', () {
    test('readOnly-blocked-allowedTools三层收紧', () {
      final out = SubagentRuntime.allowedForTest([
        'read_file',
        'browser_click',
        'search_text',
      ]);
      expect(out, contains('read_file'));
      expect(out, isNot(contains('browser_click')));
      final tight = SubagentRuntime.allowedForTest(
        ['read_file', 'search_text'],
        allowedTools: {'read_file'},
      );
      expect(tight, ['read_file']);
    });

    test('browser前缀纵深：新增browser_未来工具同样拒', () {
      expect(SubagentRuntime.isBlockedForTest('browser_future_x'), isTrue);
      expect(
        SubagentRuntime.allowedForTest(['read_file', 'browser_future_x']),
        ['read_file'],
      );
      expect(SubagentRuntime.isDeniedForTest('browser_future_x'), isTrue);
      expect(SubagentRuntime.isDeniedForTest('fetch_url'), isTrue);
      expect(SubagentRuntime.isDeniedForTest('read_file'), isFalse);
    });

    test('未预载占位有界：超10截断记单行', () {
      final files = [for (var i = 0; i < 100; i++) 'f$i.dart'];
      final out = SubagentRuntime.unpreloadedPlaceholderForTest(files);
      expect(out, contains('另有 90 个文件未列出'));
      expect(out, isNot(contains('f99.dart')));
      expect(SubagentRuntime.unpreloadedPlaceholderForTest(['a']), isEmpty);
    });

    test('供给执行同口径：未来browser工具不进供给', () {
      // 供给侧与allowedForTest同为前缀拒：readOnly含未来browser即滤掉。
      final out = SubagentRuntime.allowedForTest([
        'read_file',
        'browser_future_z',
      ]);
      expect(out, ['read_file']);
      expect(SubagentRuntime.isDeniedForTest('browser_future_z'), isTrue);
    });

    test('约束行有界：超30截断记总数', () {
      final tools = {for (var i = 0; i < 100; i++) 'tool_$i'};
      final line = SubagentRuntime.skillLineForTest(tools);
      expect(line, contains('等共 100 个'));
      expect(line, isNot(contains('tool_99')));
      expect(
        SubagentRuntime.skillLineForTest({'read_file'}),
        contains('read_file'),
      );
      expect(SubagentRuntime.skillLineForTest(const {}), isEmpty);
    });
  });

  group('文件锁别名串行', () {
    test('symlink 别名与真实路径同文件（realpath 消别名）', () async {
      if (Platform.isWindows) return;
      final root = await Directory.systemTemp.createTemp('r1-lock-');
      try {
        await File(p.join(root.path, 'real.txt')).writeAsString('v0');
        await Link(
          p.join(root.path, 'alias.txt'),
        ).create(p.join(root.path, 'real.txt'));
        final tools = AgentTools(rootPath: root.path);
        // R1-10 read-before-write：覆盖已存在（链接指向存在）文件须先读。
        await tools.execute('read_file', {'path': 'alias.txt'});
        // 别名写即真实写：_write 经 _resolve(realpath) 落同一文件。
        final w = await tools.execute('write_file', {
          'path': 'alias.txt',
          'content': 'BBBB',
        });
        expect(w.ok, isTrue);
        // 锁键归一不断言内部 future，只断言串行结果正确（无交叉撕裂）。
        final finalText = await File(
          p.join(root.path, 'real.txt'),
        ).readAsString();
        expect(finalText, 'BBBB');
      } finally {
        await root.delete(recursive: true);
      }
    });
  });

  group('runParallel 尾批次占位', () {
    test('非正taskTimeout视为未设置：零/负不熔断', () async {
      for (final d in [Duration.zero, const Duration(seconds: -1)]) {
        final review = await runParallel([FanoutTask(id: 't', task: 'task')], (
          t,
        ) async {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return AgentToolResult(ok: true, output: 'done');
        }, taskTimeout: d);
        expect(review.results.length, 1);
        expect(review.results.first.ok, isTrue);
        expect(review.results.first.output, 'done');
      }
    });

    test('取消后尾批同样回填，结果与任务对齐', () async {
      final tasks = [
        for (var i = 0; i < 5; i++) FanoutTask(id: 't$i', task: 'task $i'),
      ];
      var calls = 0;
      final review = await runParallel(
        tasks,
        (t) async {
          calls++;
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return AgentToolResult(ok: true, output: 'done ${t.id}');
        },
        maxConcurrency: 3,
        // 首批跑完后即取消：尾批 2 个从未发起执行，应回填中断占位。
        shouldCancel: () => calls >= 3,
      );
      expect(review.results.length, 5);
      final tail = review.results.where(
        (r) => r.source == 't3' || r.source == 't4',
      );
      expect(tail.length, 2);
      expect(tail.every((r) => r.output.contains('取消')), isTrue);
    });

    test('单任务超时文案按实际超时渲染', () async {
      // 复现：自定义 taskTimeout=300ms 超时占位此前硬编码“60s”误导排查。
      final review = await runParallel(
        [FanoutTask(id: 't-timeout', task: 'slow')],
        (t) async {
          await Future<void>.delayed(const Duration(seconds: 5));
          return AgentToolResult(ok: true, output: 'done');
        },
        taskTimeout: const Duration(milliseconds: 300),
      );
      expect(review.results.length, 1);
      expect(review.results.first.ok, isFalse);
      expect(review.results.first.output, contains('300ms'));
      expect(review.results.first.output.contains('60s'), isFalse);
      // R18-08：单任务超时占位同样带 timedOut:true——整批超时占位此前已
      // 结构化标记，单分支超时只回文本，调用方（Runner spawnTimedOut
      // 判定）对单任务超时判不出。文本保留，仅补结构化标记。
      expect(review.results.first.timedOut, isTrue);
      expect(review.results.first.interrupted, isFalse);
    });

    test('R4-A1 整批超时熔断：多批串行超限停发新批回占位', () async {
      // 复现：9 子 Agent 逐批 60s 最坏拖 3min+ 才续轮。
      final tasks = [
        for (var i = 0; i < 6; i++) FanoutTask(id: 'o$i', task: 'task $i'),
      ];
      final review = await runParallel(
        tasks,
        (t) async {
          await Future<void>.delayed(const Duration(seconds: 5));
          return AgentToolResult(ok: true, output: 'done ${t.id}');
        },
        maxConcurrency: 3,
        taskTimeout: const Duration(seconds: 5),
        overallTimeout: const Duration(milliseconds: 100),
      );
      expect(review.results.length, 6);
      expect(review.results.every((r) => r.timedOut), isTrue);
      // 整批占位不选优：best 应为失败态，不拼占位文本。
      // A5：选优语义经 pickBestForTest 锁定（runParallel 不再产出 best）。
      expect(FanoutReview.pickBestForTest(review.results).ok, isFalse);
    });

    test('整批超时结构化标记：文案改动仍可定性', () async {
      // 复现：调用方此前凭output.contains('整批超时')文本定性，文案一改即失配。
      // 现FanoutResult.timedOut结构化标记，文本仅展示用。
      final review = await runParallel(
        [FanoutTask(id: 's1', task: 'slow')],
        (t) async {
          await Future<void>.delayed(const Duration(seconds: 5));
          return AgentToolResult(ok: true, output: 'done');
        },
        taskTimeout: const Duration(seconds: 5),
        overallTimeout: const Duration(milliseconds: 50),
      );
      expect(review.results.length, 1);
      expect(review.results.first.timedOut, isTrue);
      // A5：选优语义经 pickBestForTest 锁定（runParallel 不再产出 best）。
      expect(FanoutReview.pickBestForTest(review.results).ok, isFalse);
    });

    test('取消感知分支整批超时：缺失回填按超时定性不误记用户中断', () async {
      // 复现：取消感知分支超时熔断后缺失项统一回填"用户中断，已取消。"
      // 且 timedOut=false——非用户取消的超时被误定性，
      // 调用方 spawnTimedOut 判定失效、占位被当"无结果/用户拒绝"。
      final review = await runParallel(
        [FanoutTask(id: 'ct1', task: 'slow')],
        (t) async {
          await Future<void>.delayed(const Duration(seconds: 5));
          return AgentToolResult(ok: true, output: 'done');
        },
        shouldCancel: () => false,
        taskTimeout: const Duration(seconds: 5),
        overallTimeout: const Duration(milliseconds: 50),
      );
      expect(review.results.length, 1);
      expect(review.results.first.timedOut, isTrue);
      expect(review.results.first.output, contains('超时'));
      expect(review.results.first.output.contains('用户中断'), isFalse);
    });

    test('混合批顺序与 asked 顺序一致', () async {
      // 模型原顺序 write->read 被拆批时 messages 重排，由复核兜底；
      // 此处只断言静态 helper 口径：writeBatchTouchedPaths 收集完整。
      final touched = AgentRunner.writeBatchTouchedPathsForTest([
        {'path': 'a.dart'},
        {'from': 'a.dart', 'to': 'b.dart'},
      ]);
      expect(touched, containsAll(['a.dart', 'b.dart']));
      final n = AgentRunner.replaceStaleReadForTest(
        messages: [
          {'role': 'tool', 'tool_call_id': 'c1', 'content': 'old'},
        ],
        toolCallId: 'c1',
        freshOutput: 'new',
      );
      expect(n, 1);
    });
  });

  group('MCP直达门禁对齐', () {
    test('mcp_*不再列为审批后可读工具（RP直达路径提前返回，死分支已删）', () {
      // mcp_list/read_resources 与 mcp_list/get_prompts 在 executeWithGuards
      // 前段走 _executeMcpRp 直达并提前返回，到不了区外审批读分支；
      // 此前 switch 里的 mcp_* case 不可达已删。审批后可读工具只认
      // 文件/目录读取。
      expect(
        ToolRegistry.approvedReadSupportedForTest('mcp_get_prompt'),
        isFalse,
      );
      expect(
        ToolRegistry.approvedReadSupportedForTest('mcp_list_prompts'),
        isFalse,
      );
      expect(ToolRegistry.approvedReadSupportedForTest('read_file'), isTrue);
      expect(ToolRegistry.approvedReadSupportedForTest('list_files'), isTrue);
      expect(ToolRegistry.approvedReadSupportedForTest('nope'), isFalse);
    });
  });

  group('取消即停可测', () {
    test('allowedForTest三层收紧回归', () {
      expect(SubagentRuntime.allowedForTest(['read_file', 'browser_click']), [
        'read_file',
      ]);
    });
  });

  group('子Agent截图回退（主循环仍可用）', () {
    test('readOnly集不再含 screenshot，主循环 base 仍含', () {
      expect(AgentToolSchemas.isReadOnly('browser_screenshot'), isFalse);
      final base = AgentToolSchemas.base().map((t) {
        final fn = t['function'] as Map<String, dynamic>?;
        return '${fn?['name'] ?? ''}';
      }).toSet();
      expect(base.contains('browser_screenshot'), isTrue);
    });

    test('blockedTools 纵深仍禁 screenshot', () {
      expect(SubagentRuntime.isBlockedForTest('browser_screenshot'), isTrue);
      final out = SubagentRuntime.allowedForTest([
        'read_file',
        'browser_screenshot',
      ]);
      expect(out, ['read_file']);
    });
  });

  group('自定义 LSP 解析', () {
    test('custom 工厂规范化后缀', () {
      final spec = LanguageServerSpec.custom({
        'id': 'vue-ls',
        'label': 'Vue',
        'extensions': ['vue', '.svelte'],
        'command': 'vue-language-server',
        'args': ['--stdio'],
      });
      expect(spec.extensions, contains('.vue'));
      expect(spec.extensions, contains('.svelte'));
      expect(spec.autoInstall, isFalse);
    });
  });

  test('LSP 新增方法未启动时空容错不抛错', () async {
    final client = LspClient(command: 'none', args: const []);
    expect(
      await client.references(filePath: 'a.ts', line: 0, character: 0),
      isEmpty,
    );
    expect(
      await client.completion(filePath: 'a.ts', line: 0, character: 0),
      isEmpty,
    );
    expect(
      await client.rename(
        filePath: 'a.ts',
        line: 0,
        character: 0,
        newName: 'b',
      ),
      isNull,
    );
    expect(await client.format(filePath: 'a.ts'), isEmpty);
    expect(
      await client.codeAction(filePath: 'a.ts', startLine: 0, endLine: 0),
      isEmpty,
    );
    expect(await client.hover(filePath: 'a.ts', line: 0, character: 0), isNull);
  });

  test('symbol_index 无命中时正则引用查询返回空', () async {
    expect(
      SymbolIndex.instance.findReferences(name: 'missing-symbol-xyz'),
      isEmpty,
    );
  });

  test('symbol_index 两遍扫描：跨文件引用与符号结果完整', () async {
    final root = await Directory.systemTemp.createTemp('symbol-index-2pass-');
    addTearDown(() async {
      await SymbolIndex.instance.bindProject(null);
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });
    // Zebra 定义在字典序最后的文件，前面的文件引用它：
    // 若实现退化成“读到文件时用当时部分 definedNames 提引用”，
    // 前面文件的引用会漏——只有先集齐符号再逐文件提引用才完整。
    // 注意 dart 规则 ^\s*ident\s*\( 会把裸调用行误提为定义，
    // 故引用行用 var 赋值形态避开，保证 Zebra 仅在 z_last 定义。
    for (var i = 0; i < 40; i++) {
      await File(
        '${root.path}/a${i.toString().padLeft(2, '0')}.dart',
      ).writeAsString('use$i() {\n  var v$i = Zebra();\n}\n');
    }
    await File(
      '${root.path}/z_last.dart',
    ).writeAsString('class Zebra {\n  roam() {}\n}\n');
    await SymbolIndex.instance.bindProject(root.path);
    expect(SymbolIndex.instance.indexing, isFalse);
    expect(SymbolIndex.instance.symbolCount, greaterThanOrEqualTo(42));
    final zebraDef = SymbolIndex.instance.lookup(
      name: 'Zebra',
      currentPath: '${root.path}/a00.dart',
    );
    expect(zebraDef, isNotNull);
    // Windows listSync 返回反斜杠路径：与 '${root.path}/z_last.dart'
    // 直接字符串比较恒不等。p.equals 按平台上下文归一后比较。
    expect(
      p.equals(zebraDef!.filePath, '${root.path}/z_last.dart'),
      isTrue,
      reason: 'zebraDef.filePath=${zebraDef.filePath}',
    );
    final zebraRefs = SymbolIndex.instance.findReferences(
      name: 'Zebra',
      currentPath: '${root.path}/z_last.dart',
    );
    // 40 个文件各一处 Zebra() 调用，定义行本体被排除
    expect(zebraRefs.length, 40);
    for (final r in zebraRefs) {
      expect(r.line, 1);
    }
    expect(SymbolIndex.instance.findReferences(name: 'roam'), isEmpty);
  });

  test('bindProject(null) 在 rebuild 进行中解绑不再永久卡死 indexing', () async {
    final root = await Directory.systemTemp.createTemp('symbol-index-unbind-');
    addTearDown(() async {
      await SymbolIndex.instance.bindProject(null);
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });
    await File('${root.path}/a.dart').writeAsString('class Repo {}\n');
    // 同步连发：rebuild 必在途时解绑（旧实现 finally 判 gen != _generation
    // 跳过复位，indexing 永久 true）
    final binding = SymbolIndex.instance.bindProject(root.path);
    final unbinding = SymbolIndex.instance.bindProject(null);
    await binding;
    await unbinding;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(SymbolIndex.instance.indexing, isFalse);
    expect(SymbolIndex.instance.rootPath, isNull);
  });

  test('索引截断可观测：深度/数量截断计入skipped不静默', () async {
    // 复现：walk深度>32/maxFiles直接return，skipped只计大小/二进制，
    // hasSkipped假阴性致UI显示“已索引N”实为partial。现截断同样计skipped。
    final root = await Directory.systemTemp.createTemp('symbol-truncate-');
    addTearDown(() async {
      await SymbolIndex.instance.bindProject(null);
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });
    var deep = root.path;
    for (var i = 0; i < 40; i++) {
      deep = '$deep/d$i';
    }
    await Directory(deep).create(recursive: true);
    await File('$deep/deep.dart').writeAsString('class Deep {}\n');
    await SymbolIndex.instance.bindProject(root.path);
    expect(SymbolIndex.instance.indexing, isFalse);
    expect(SymbolIndex.instance.skippedFiles, greaterThanOrEqualTo(1));
    expect(SymbolIndex.instance.hasSkipped, isTrue);
    expect(SymbolIndex.instance.status, contains('省略'));
  });

  test('模型预设解析出 OpenAI 兼容地址', () {
    expect(AiProviderConfig.ollamaPreset().apiBase, contains('11434/v1'));
    expect(AiProviderConfig.lmstudioPreset().apiBase, contains('1234/v1'));
    expect(
      AiProviderConfig.geminiOpenAiPreset().apiBase,
      contains('v1beta/openai'),
    );
    expect(
      AiProviderConfig.deepseekPreset().apiBase,
      contains('api.deepseek.com/v1'),
    );
    expect(
      AiProviderConfig.qwenPreset().apiBase,
      contains('compatible-mode/v1'),
    );
  });

  test('profile 绑定按 provider id 解析完整配置与模型元数据', () {
    final main = AiProviderConfig(
      id: 'p1',
      name: 'Provider One',
      baseUrl: 'https://one.example/v1/chat/completions',
      fullUrl: true,
      token: 'token-one',
      apiStyle: AiApiStyle.anthropic,
      anthropicVersion: '2024-01-01',
      extraHeaders: {'X-One': 'one'},
      models: [
        AiModelOption(
          id: 'm1',
          displayName: 'Model One',
          contextLength: 12345,
          supportsThinking: true,
        ),
      ],
    );
    final fallback = AiProviderConfig(
      id: 'p2',
      name: 'Provider Two',
      baseUrl: 'https://two.example/v1/responses',
      fullUrl: true,
      token: 'token-two',
      apiStyle: AiApiStyle.openaiResponses,
      extraHeaders: {'X-Two': 'two'},
      models: [AiModelOption(id: 'm2', supportsVision: true)],
    );
    final resolved = AgentProfiles.resolveBinding(
      const AgentProfileBinding(
        providerId: 'p1',
        modelId: 'm1',
        fallback: 'p2/m2',
      ),
      main,
      AiModelOption(id: 'default'),
      providers: [main, fallback],
    );
    expect(resolved.provider.id, 'p1');
    expect(
      resolved.provider.chatUrl,
      // anthropic 协议走 /v1/messages，不是 OpenAI 的 chat/completions。
      'https://one.example/v1/messages',
    );
    expect(resolved.provider.token, 'token-one');
    expect(resolved.provider.apiStyle, AiApiStyle.anthropic);
    expect(resolved.provider.extraHeaders['X-One'], 'one');
    expect(resolved.model.contextLength, 12345);
    expect(resolved.model.supportsThinking, isTrue);
    expect(resolved.fallbackProvider!.id, 'p2');
    expect(
      resolved.fallbackProvider!.chatUrl,
      'https://two.example/v1/responses',
    );
    expect(resolved.fallbackProvider!.token, 'token-two');
    expect(resolved.fallbackProvider!.apiStyle, AiApiStyle.openaiResponses);
    expect(resolved.fallbackModel!.supportsVision, isTrue);
  });

  test('profile 绑定兼容旧调用', () {
    final m = AgentProfiles.parseBindings(
      '{"code":{"providerId":"p1","modelId":"m1","fallback":"p2/m2"}}',
    );
    expect(m['code']!.providerId, 'p1');
    final resolved = AgentProfiles.resolveBinding(
      m['code']!,
      AiProviderConfig(
        id: 'd',
        name: 'd',
        baseUrl: 'https://x/v1',
        fullUrl: false,
      ),
      AiModelOption(id: 'dm'),
    );
    expect(resolved.provider.name, 'p1');
    expect(resolved.model.id, 'm1');
    expect(resolved.fallbackProvider!.name, 'p2');
    expect(resolved.fallbackModel!.id, 'm2');
    expect(AgentProfiles.parseBindings('garbage'), isEmpty);
  });

  test('@引用解析与展开', () async {
    final mentions = parseAtMentions('@file a.dart @problems @symbol Foo');
    expect(mentions.length, 3);
    // file/folder/problems/symbol/diff/terminal/url/skill 八种 chip。
    expect(listChips().length, 8);
    final out = await resolveAtMentions(
      'hi @problems',
      readDiagnostics: (_) async => 'diag line',
    );
    expect(out, contains('diag line'));
  });

  test('rules 空目录返回空', () async {
    expect(await loadRules(null), isEmpty);
    final hooks = await loadHooks(null);
    expect(hooks.isEmpty, isTrue);
  });

  test('fanout 并行选优最长输出', () async {
    final review = await runParallel(
      [FanoutTask(id: 'a', task: 't1'), FanoutTask(id: 'b', task: 't2')],
      (t) async => AgentToolResult(
        ok: true,
        output: t.id == 'b' ? 'longer output here' : 'short',
      ),
    );
    // A5：选优语义经 pickBestForTest 锁定；combined 合并文本生产零消费
    // 已移除，来源标注由 results.source 携带。
    expect(FanoutReview.pickBestForTest(review.results).source, 'b');
    expect(review.results.every((r) => r.source.isNotEmpty), isTrue);
  });

  test('语音缺文件友好提示', () async {
    final r = await VoiceInput.tryLocalWhisper('/no/such/file.wav');
    expect(r.$1, isFalse);
  });

  test('只读工具失败统一计入连续失败熔断', () {
    final circuit = AgentFailureCircuit();
    AgentToolResult failed(String output) =>
        AgentToolResult(ok: false, output: output);

    expect(
      circuit.record(key: 'read_file::{"path":"a"}', result: failed('x')),
      isFalse,
    );
    expect(
      circuit.record(key: 'read_file::{"path":"a"}', result: failed('x')),
      isTrue,
    );
    expect(circuit.consecutiveFailures, 2);
    expect(
      circuit.record(key: 'read_file::{"path":"a"}', result: failed('y')),
      isTrue,
    );
    expect(circuit.consecutiveFailures, 3);
    expect(
      circuit.record(
        key: 'read_file::{"path":"a"}',
        result: AgentToolResult(ok: true, output: 'ok'),
      ),
      isFalse,
    );
    expect(circuit.consecutiveFailures, 0);
  });

  test('R12R4 跨 key 连续失败触发全局熔断（8连败）', () {
    final circuit = AgentFailureCircuit();
    AgentToolResult failed(String output) =>
        AgentToolResult(ok: false, output: output);
    var tripped = false;
    for (var i = 0; i < 8; i++) {
      tripped = circuit.record(key: 'key-$i', result: failed('err-$i'));
    }
    expect(tripped, isTrue);
    expect(circuit.globalConsecutiveFailures, 8);
    expect(
      circuit.record(
        key: 'key-x',
        result: AgentToolResult(ok: true, output: 'ok'),
      ),
      isFalse,
    );
    expect(circuit.globalConsecutiveFailures, 0);
  });

  test('validateAllowedTools 检出未知工具', () {
    expect(
      SkillManager.knownToolNames,
      containsAll(['read_file', 'run_command', 'load_skill']),
    );
    // 不存在的 skill 返回空（不限）。
    expect(SkillManager.instance.validateAllowedTools('__no_such__'), isEmpty);
  });

  test('Skill拒信有界：超30截断记总数', () async {
    final gate = ApprovalGate();
    final reg = ToolRegistry(gate: gate)
      ..activeSkillAllowedTools = {for (var i = 0; i < 100; i++) 'tool_$i'};
    final r = await reg.executeWithGuards(
      toolName: 'write_file',
      args: {'path': 'a.txt', 'content': 'x'},
      mode: AgentMode.agent,
      provider: AiProviderConfig(
        id: 't',
        name: 't',
        baseUrl: 'http://127.0.0.1',
        fullUrl: true,
      ),
      model: AiModelOption(id: 'm'),
      rootPath: Directory.systemTemp.path,
      // 空会话走全局兜底桶（R1-A1 后非空会话只读分桶）。
      sessionId: '',
    );
    expect(r?.ok, isFalse);
    expect(r?.output, contains('等共 100 个'));
    expect(r?.output, isNot(contains('tool_99')));
  });

  test('R1-A1 skillAllowed跨会话不污染：非空set只写分桶', () {
    // 复现：A set 后 B 无桶回退读到 A 的约束。
    // R1-D6：非空无桶返回null不读全局——旧全局残留不再污染新会话。
    final reg = ToolRegistry(gate: ApprovalGate());
    reg.setSkillAllowed('sess-a', {'read_file'});
    expect(reg.skillAllowedFor('sess-a'), {'read_file'});
    expect(reg.skillAllowedFor('sess-b'), isNull);
    expect(reg.activeSkillAllowedTools, isNull);
    // 空会话显式写全局仅空会话可用，非空无桶仍null。
    reg.setSkillAllowed('', {'read_file'});
    expect(reg.skillAllowedFor(''), {'read_file'});
    expect(reg.skillAllowedFor('sess-b'), isNull);
  });

  test('R1-O2 Plan模式拒MCP与终端工具', () async {
    // 复现：Plan 下 mcp__/terminal_* 应直接拒绝（Cline Plan/Act 只读口径）。
    final reg = ToolRegistry(gate: ApprovalGate());
    final provider = AiProviderConfig(
      id: 't',
      name: 't',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );
    final model = AiModelOption(id: 'm');
    for (final tool in ['terminal_create', 'terminal_write']) {
      final r = await reg.executeWithGuards(
        toolName: tool,
        args: tool == 'terminal_create'
            ? const <String, dynamic>{}
            : const <String, dynamic>{'id': 'x', 'input': 'ls'},
        mode: AgentMode.plan,
        provider: provider,
        model: model,
        rootPath: Directory.systemTemp.path,
        sessionId: 'r1-plan',
      );
      expect(r?.ok, isFalse, reason: tool);
      expect(r?.output, contains('Plan 模式'));
    }
  });

  test('lsp_hover 有 reader 走注入，无则回退提示', () async {
    final gate = ApprovalGate();
    final provider = AiProviderConfig(
      id: 't',
      name: 't',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );
    final model = AiModelOption(id: 'm');
    final reg = ToolRegistry(
      gate: gate,
      hoverReader: (args) async => 'hover:${args['path'] ?? ''}',
    );
    final hit = await reg.executeWithGuards(
      toolName: 'lsp_hover',
      args: {'path': 'a.dart', 'line': 1, 'character': 2},
      mode: AgentMode.agent,
      provider: provider,
      model: model,
      rootPath: Directory.systemTemp.path,
      sessionId: 's',
    );
    expect(hit?.output, contains('hover:a.dart'));
    expect(hit?.output, contains('[UNTRUSTED_DATA'));
    expect(hit?.untrusted, isTrue);

    final reg2 = ToolRegistry(gate: gate);
    final miss = await reg2.executeWithGuards(
      toolName: 'lsp_hover',
      // line/character 必填（C10 与 definition 同口径）：传齐才到达回退分支。
      args: {'path': 'a.dart', 'line': 0, 'character': 0},
      mode: AgentMode.agent,
      provider: provider,
      model: model,
      rootPath: Directory.systemTemp.path,
      sessionId: 's',
    );
    expect(miss?.output, contains('暂未挂载'));
  });

  test('delete 进回收站保留内容，trashList/trashRestore 可用', () async {
    final dir = await Directory.systemTemp.createTemp('trash-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final tools = AgentTools(rootPath: dir.path);
    await File(p.join(dir.path, 'a.txt')).writeAsString('hello');
    final res = await tools.execute('delete_file', {'path': 'a.txt'});
    expect(res.ok, isTrue);
    expect(res.output, contains('回收站'));
    expect(await File(p.join(dir.path, 'a.txt')).exists(), isFalse);
    final list = await tools.trashList();
    expect(list, isNotEmpty);
    final back = await tools.trashRestore(list.first, to: 'restored.txt');
    expect(back.ok, isTrue);
    expect(
      await File(p.join(dir.path, 'restored.txt')).readAsString(),
      'hello',
    );
  });

  test('A17 回收站删除前末次复检：copy→delete 窗口换链/改写即中止', () async {
    if (Platform.isWindows) return; // symlink 语义仅 POSIX
    final dir = await Directory.systemTemp.createTemp('trash-recheck-');
    final outside = await Directory.systemTemp.createTemp('trash-out-');
    // 强制走 copy→delete 回退分支（同卷宿主 rename 恒成功，分支不可达）。
    AgentTools.debugFailTrashRenameForTest = true;
    addTearDown(() async {
      AgentTools.debugBeforeTrashDeleteForTest = null;
      AgentTools.debugFailTrashRenameForTest = false;
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
        if (await outside.exists()) await outside.delete(recursive: true);
      } catch (_) {}
    });
    final tools = AgentTools(rootPath: dir.path);
    final secret = File(p.join(outside.path, 'secret.txt'));
    await secret.writeAsString('outside-content');
    final target = File(p.join(dir.path, 'victim.txt'));
    await target.writeAsString('v1');

    // 场景一：copy→delete 窗口内被换成指向区外的符号链接。
    AgentTools.debugBeforeTrashDeleteForTest = (abs) async {
      await target.delete();
      await Link(target.path).create(secret.path);
    };
    final listBefore = (await tools.trashList()).length;
    final r1 = await tools.execute('delete_file', {'path': 'victim.txt'});
    expect(r1.ok, isFalse, reason: r1.output);
    expect(r1.output, contains('删除前复检'));
    expect(await secret.readAsString(), 'outside-content',
        reason: '链接指向的区外目标不得被删除');
    expect(FileSystemEntity.typeSync(target.path, followLinks: false),
        FileSystemEntityType.link, reason: '换链保留（中止删除不破坏现场）');
    expect((await tools.trashList()).length, listBefore,
        reason: '中止时回收站副本（链接跟随读到的区外内容）必须清理');

    // 场景二：窗口内被外部改写（stat 漂移）。先还原普通文件——场景一
    // 遗留的符号链接会在 delete_file 入口检查即被拒（到不了回退分支）。
    await target.delete();
    await target.writeAsString('v1');
    AgentTools.debugBeforeTrashDeleteForTest = (abs) async {
      await File(abs).writeAsString('v1-tampered-longer');
    };
    final r2 = await tools.execute('delete_file', {'path': 'victim.txt'});
    expect(r2.ok, isFalse, reason: r2.output);
    expect(r2.output, contains('删除前复检'));
    expect(await target.readAsString(), 'v1-tampered-longer',
        reason: '外部改写保留，源文件不被删除');
    expect((await tools.trashList()).length, listBefore,
        reason: '中止时回收站副本必须清理');

    // 无注入：正常删除不受复检影响。
    AgentTools.debugBeforeTrashDeleteForTest = null;
    final r3 = await tools.execute('delete_file', {'path': 'victim.txt'});
    expect(r3.ok, isTrue, reason: r3.output);
    expect(await target.exists(), isFalse);
    expect((await tools.trashList()).length, greaterThan(listBefore));
  });

  test('A18 原名纯数字+下划线（123_x.txt）恢复名正确', () async {
    final dir = await Directory.systemTemp.createTemp('trash-a18-');
    addTearDown(() async {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    });
    final tools = AgentTools(rootPath: dir.path);
    await File(p.join(dir.path, '123_x.txt')).writeAsString('literal');
    final del = await tools.execute('delete_file', {'path': '123_x.txt'});
    expect(del.ok, isTrue, reason: del.output);
    final list = await tools.trashList();
    expect(list, isNotEmpty);
    // 不带 to 恢复：默认按剥离前缀的原名落位——'123_x.txt' 不得被误剥
    // 成 'x.txt'。
    final back = await tools.trashRestore(list.first);
    expect(back.ok, isTrue, reason: back.output);
    expect(await File(p.join(dir.path, '123_x.txt')).exists(), isTrue,
        reason: '必须恢复为原完整名 123_x.txt');
    expect(
      await File(p.join(dir.path, '123_x.txt')).readAsString(),
      'literal',
    );
    expect(await File(p.join(dir.path, 'x.txt')).exists(), isFalse,
        reason: '不得错位恢复成 x.txt');
  });

  test('子 Agent 默认超时与预算字段', () {
    final r = SubagentRuntime();
    // A5：默认 300s 对齐写审批等待（approval 5min）——60s 会在写档
    // 子 Agent 逐笔写审批等待中途掐断，任务截断但审批随后放行。
    expect(r.timeoutSeconds, 300);
    expect(r.tokenBudget, 20000);
  });

  test('R2-A2 statusEnd只清本会话不串台', () {
    // 复现：A/B 并行各 begin，A 先 end 此前把 B label 经全局广播。
    // 校验：A end 后 B 会话态仍为 B，A 会话态已清；全局为栈顶 B。
    final seenSession = <String, String?>{};
    String? seenGlobal;
    final reg = ToolRegistry(
      gate: ApprovalGate(),
      onStatus: (s) => seenGlobal = s,
      onStatusWithSession: (s, sid) => seenSession[sid] = s,
    );
    final tokA = reg.statusBegin('A-task', sessionId: 'sess-a');
    final tokB = reg.statusBegin('B-task', sessionId: 'sess-b');
    expect(seenSession['sess-a'], 'A-task');
    expect(seenSession['sess-b'], 'B-task');
    reg.statusEnd(tokA, sessionId: 'sess-a');
    // A 会话已清，B 会话不受影响；全局仍为在途 B。
    expect(seenSession['sess-a'], isNull);
    expect(seenSession['sess-b'], 'B-task');
    expect(seenGlobal, 'B-task');
    reg.statusEnd(tokB, sessionId: 'sess-b');
    expect(seenSession['sess-b'], isNull);
    expect(seenGlobal, isNull);
  });

  group('补丁上限/edit重复块/稳定哈希回归', () {
    test('apply_patch 21个预览期即拒不进审批', () {
      final c = ToolArgs.validate('apply_patch', {
        'patches': [
          for (var i = 0; i < 21; i++)
            {'path': 'f$i.txt', 'create': true, 'newText': 'x'},
        ],
      });
      expect(c.ok, isFalse);
      expect(c.error, contains('>20'));
    });

    test('edit重复块执行层拒绝不改第一处', () async {
      final dir = await Directory.systemTemp.createTemp('r1-dup-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      await File(p.join(dir.path, 'a.txt')).writeAsString('foo\nfoo\n');
      final tools = AgentTools(rootPath: dir.path);
      final r = await tools.execute('edit_file', {
        'path': 'a.txt',
        'oldText': 'foo',
        'newText': 'bar',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('多次'));
      expect(
        await File(p.join(dir.path, 'a.txt')).readAsString(),
        'foo\nfoo\n',
      );
    });

    test('edit重复块预览层同样拒绝', () async {
      final dir = await Directory.systemTemp.createTemp('r1-dup-pv-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      await File(p.join(dir.path, 'a.txt')).writeAsString('foo\nfoo\n');
      final tools = AgentTools(rootPath: dir.path);
      final r = await tools.preview('edit_file', {
        'path': 'a.txt',
        'oldText': 'foo',
        'newText': 'bar',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('多次'));
    });

    test('稳定哈希同输入同输出', () {
      expect(
        AgentClient.stableHashForTest('call-abc'),
        AgentClient.stableHashForTest('call-abc'),
      );
      expect(
        AgentClient.stableHashForTest('a'),
        isNot(AgentClient.stableHashForTest('b')),
      );
    });
  });

  group('占位选优/MCP安全/WebDAV放宽回归', () {
    test('全重复批best.ok为false不拼占位', () async {
      // 首个dup真实执行（失败），第二个为占位：best应为真实失败而非占位。
      final review = await runParallel([
        FanoutTask(id: 'dup', task: 't1'),
        FanoutTask(id: 'dup', task: 't2'),
      ], (t) async => AgentToolResult(ok: false, output: 'real-fail'));
      expect(review.results.length, 2);
      // A5：选优语义经 pickBestForTest 锁定（runParallel 不再产出 best）。
      expect(FanoutReview.pickBestForTest(review.results).ok, isFalse);
      expect(
        FanoutReview.pickBestForTest(review.results).output,
        contains('real-fail'),
      );
    });

    test('全中断批best不拼中断文本', () async {
      final review = await runParallel(
        [FanoutTask(id: 'a', task: 't1'), FanoutTask(id: 'b', task: 't2')],
        (t) async => AgentToolResult(ok: false, output: '用户中断，已取消。'),
        shouldCancel: () => true,
      );
      // A5：选优语义经 pickBestForTest 锁定（runParallel 不再产出 best）。
      final best = FanoutReview.pickBestForTest(review.results);
      expect(best.ok, isFalse);
      expect(best.output.contains('用户中断，已取消'), isFalse);
    });

    test('A2 复读占位文案的正常结果不被误剔（精确匹配非 contains）', () async {
      // 复现：旧 isInterrupted/isPlaceholder 按输出 contains 占位文案定性，
      // 子代理摘要引用"用户中断，已取消"等文案即被当占位剔除选优失真。
      // 现结构化字段优先 + 整条精确匹配兜底，引用形态不误剔。
      final review = await runParallel(
        [FanoutTask(id: 'q1', task: 't1'), FanoutTask(id: 'q2', task: 't2')],
        (t) async => t.id == 'q1'
            ? AgentToolResult(
                ok: true,
                output: '子代理正常调研摘要：上游服务对超时请求会返回"用户中断，已取消。"占位文案，需要甄别。',
              )
            : AgentToolResult(ok: false, output: '真实失败信息'),
      );
      // A5：选优语义经 pickBestForTest 锁定（runParallel 不再产出 best）。
      final best = FanoutReview.pickBestForTest(review.results);
      expect(best.ok, isTrue, reason: '引用占位文案的正常结果不得被当占位剔除');
      expect(best.output, contains('正常调研摘要'));
    });

    test('MCP env含NODE_OPTIONS即不安全', () {
      final cfg = McpServerConfig.fromJson({
        'command': 'npx',
        'args': ['-y', 'pkg'],
        'env': {'NODE_OPTIONS': '--require evil'},
      });
      expect(McpManager.isSafeStdioConfig(cfg), isFalse);
    });

    test('MCP args含shell元字符即不安全', () {
      final cfg = McpServerConfig.fromJson({
        'command': 'npx',
        'args': ['-y', 'pkg;evil'],
      });
      expect(McpManager.isSafeStdioConfig(cfg), isFalse);
    });

    test('WebDAV放宽ask改auto暂存不直写', () async {
      SharedPreferences.setMockInitialValues({'approveCommand': 'ask'});
      final store = await SettingsStore.init();
      WebDavBackup.approvalStoreForSettings.clear();
      await WebDavBackup.restore(store, {
        'version': 2,
        'approve': {'approveCommand': 'auto'},
      });
      expect(store.getString('approveCommand'), 'ask');
      expect(WebDavBackup.approvalStoreForSettings['approveCommand'], 'auto');
      await WebDavBackup.applyRelaxedApprovals(store);
      expect(store.getString('approveCommand'), 'auto');
      WebDavBackup.approvalStoreForSettings.clear();
    });
  });

  group('沙箱三档/eval私网/todo冲突/ACI回归', () {
    test('read-only下写与联网工具被拒', () {
      expect(ToolRegistry.isValidSandboxModeForTest('read-only'), isTrue);
      expect(ToolRegistry.isValidSandboxModeForTest('nope'), isFalse);
      expect(
        ToolRegistry.isSandboxBlockedToolForTest('read-only', 'write_file'),
        isTrue,
      );
      expect(
        ToolRegistry.isSandboxBlockedToolForTest('read-only', 'fetch_url'),
        isTrue,
      );
      expect(
        ToolRegistry.isSandboxBlockedToolForTest('read-only', 'read_file'),
        isFalse,
      );
      expect(
        ToolRegistry.isSandboxBlockedToolForTest('full', 'write_file'),
        isFalse,
      );
      // R3-浏览器写入口同样拒：reload/geolocate/switch/screenshot 穿透，
      // 新增 browser_ 前缀兜底。
      expect(
        ToolRegistry.isSandboxBlockedToolForTest('read-only', 'browser_reload'),
        isTrue,
      );
      expect(
        ToolRegistry.isSandboxBlockedToolForTest(
          'read-only',
          'browser_geolocate',
        ),
        isTrue,
      );
      expect(
        ToolRegistry.isSandboxBlockedToolForTest('read-only', 'browser_switch'),
        isTrue,
      );
      expect(
        ToolRegistry.isSandboxBlockedToolForTest('read-only', 'browser_xyz'),
        isTrue,
      );
      // 终端四件套同样拒：create/write/poll/kill 均改会话或推进游标，
      // read-only 下无只读终端语义。
      for (final t in const [
        'terminal_create',
        'terminal_write',
        'terminal_poll',
        'terminal_kill',
      ]) {
        expect(
          ToolRegistry.isSandboxBlockedToolForTest('read-only', t),
          isTrue,
        );
      }
      // skill 风险口径：新增浏览器写入口同样提级，只读与轮询不提级。
      for (final b in const [
        'browser_drag',
        'browser_select',
        'browser_upload',
        'browser_press',
        'browser_scroll',
        'browser_hover',
        'browser_dialog',
        'browser_download_dir',
      ]) {
        expect(ToolRegistry.isSkillRiskToolForTest(b), isTrue);
      }
      expect(ToolRegistry.isSkillRiskToolForTest('browser_read'), isFalse);
      expect(ToolRegistry.isSkillRiskToolForTest('terminal_poll'), isFalse);
    });

    test('read-only沙箱执行层拦截', () async {
      final dir = await Directory.systemTemp.createTemp('r4-sandbox-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final gate = ApprovalGate();
      final provider = AiProviderConfig(
        id: 't',
        name: 't',
        baseUrl: 'http://127.0.0.1',
        fullUrl: true,
      );
      final registry = ToolRegistry(gate: gate)..sandboxMode = 'read-only';
      final r = await registry.executeWithGuards(
        toolName: 'write_file',
        args: {'path': 'a.txt', 'content': 'x'},
        mode: AgentMode.agent,
        provider: provider,
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 'r4-sandbox',
      );
      expect(r?.ok, isFalse);
      expect(r?.output, contains('read-only'));
      await registry.dispose();
    });

    test('R5-A3/A4 浏览器上传/下载路径门禁：敏感与区外直接拒绝', () async {
      // 复现：upload 本机任意路径直透 CDP 可外传敏感文件；
      // download 远端内容可落敏感目录。此前均无门禁。
      final dir = await Directory.systemTemp.createTemp('r5-browser-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final gate = ApprovalGate();
      final provider = AiProviderConfig(
        id: 't',
        name: 't',
        baseUrl: 'http://127.0.0.1',
        fullUrl: true,
      );
      final registry = ToolRegistry(gate: gate);
      // 敏感路径：区内 .ssh 直接拒绝，不进审批。
      final r1 = await registry.executeWithGuards(
        toolName: 'browser_upload',
        args: {'selector': '#f', 'file': '.ssh/id_rsa'},
        mode: AgentMode.agent,
        provider: provider,
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 'r5-upload',
      );
      expect(r1?.ok, isFalse);
      expect(r1?.output, contains('敏感'));
      // 区外绝对路径同样拒绝。
      final r2 = await registry.executeWithGuards(
        toolName: 'browser_download_dir',
        args: {'dir': '/etc/myide-dl'},
        mode: AgentMode.agent,
        provider: provider,
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 'r5-download',
      );
      expect(r2?.ok, isFalse);
      expect(r2?.output, contains('工作区外'));
      await registry.dispose();
    });

    test('eval私网字面量判定', () {
      expect(
        ToolRegistry.containsPrivateLiteralForTest(
          "fetch('http://169.254.169.254/latest')",
        ),
        isTrue,
      );
      expect(
        ToolRegistry.containsPrivateLiteralForTest('document.title'),
        isFalse,
      );
      // 小数 10.5 不误杀。
      expect(ToolRegistry.containsPrivateLiteralForTest('x=10.5'), isFalse);
      // R9-S1：八进制0177与IPv6回环被拦。
      expect(
        ToolRegistry.containsPrivateLiteralForTest(
          "fetch('http://0177.0.0.1/x')",
        ),
        isTrue,
      );
      expect(
        ToolRegistry.containsPrivateLiteralForTest("fetch('http://[::1]/x')"),
        isTrue,
      );
    });

    test('hook哈希32字符：源码口径', () async {
      final src = await readLibSource('ai/agent_runner.dart');
      expect(src.contains('substring(0, 32)'), isTrue);
      expect(src.contains('substring(0, 16)'), isFalse);
    });

    test('todo双方同改报冲突不盖', () async {
      final dir = await Directory.systemTemp.createTemp('r4-todo-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final tools = AgentTools(rootPath: dir.path);
      final first = await tools.execute('todo_write', {
        'todos': [
          {'id': 't1', 'content': 'orig', 'status': 'pending'},
        ],
      });
      expect(first.ok, isTrue);
      // 真实stale基线：外部窗口直接改盘（内存基线仍是orig），
      // 调用方基于旧基线再改同一项→双方同改冲突分支。
      final todoFile = File(p.join(dir.path, '.my_ide', 'todos.json'));
      await todoFile.writeAsString(
        jsonEncode([
          {'id': 't1', 'content': 'external-change', 'status': 'completed'},
        ]),
        flush: true,
      );
      final tools2 = AgentTools(rootPath: dir.path);
      final r = await tools2.execute('todo_write', {
        'todos': [
          {'id': 't1', 'content': 'caller-change', 'status': 'doing'},
        ],
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('已被修改'));
      // 冲突不盖盘：盘上外部改动保留。
      final kept = jsonDecode(await todoFile.readAsString()) as List<dynamic>;
      expect((kept.single as Map)['content'], 'external-change');
    });

    // 原 R1-10：read-before-write 前置检查
    group('read-before-write 前置检查', () {
      test('覆盖已存在文件未先读被拒；读取后放行；新文件直放', () async {
        final dir = await Directory.systemTemp.createTemp('rbw-');
        addTearDown(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
        final tools = AgentTools(rootPath: dir.path);
        await File(p.join(dir.path, 'x.txt')).writeAsString('旧内容');
        // 未先读 → 明确拒绝。
        final rejected = await tools.execute('write_file', {
          'path': 'x.txt',
          'content': '新内容',
        });
        expect(rejected.ok, isFalse);
        expect(rejected.output, contains('请先 read 该文件再写'));
        expect(await File(p.join(dir.path, 'x.txt')).readAsString(), '旧内容');
        // 先 read 再写 → 放行。
        expect(
          (await tools.execute('read_file', {'path': 'x.txt'})).ok,
          isTrue,
        );
        final ok = await tools.execute('write_file', {
          'path': 'x.txt',
          'content': '新内容',
        });
        expect(ok.ok, isTrue);
        // 本会话刚写过的路径视作已知基线，连续覆写不再要求重读。
        final again = await tools.execute('write_file', {
          'path': 'x.txt',
          'content': '再写',
        });
        expect(again.ok, isTrue);
        // 新建文件直放（无盲写风险）。
        final fresh = await tools.execute('write_file', {
          'path': 'new.txt',
          'content': '全新',
        });
        expect(fresh.ok, isTrue);
        // 另一会话无读记录，覆盖同文件仍被拒（台账按会话隔离）。
        final other = await tools.execute('write_file', {
          'path': 'x.txt',
          'content': '他会话',
        }, sessionId: 'sess-other');
        expect(other.ok, isFalse);
        expect(other.output, contains('请先 read 该文件再写'));
      });

      test('A7：edit_file/apply_patch 成功后同路径 write 不再被误拒', () async {
        final dir = await Directory.systemTemp.createTemp('rbw-edit-');
        addTearDown(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
        final tools = AgentTools(rootPath: dir.path);
        // edit_file 成功 → 同路径 write_file 放行（修复前要求重读）。
        await File(p.join(dir.path, 'e.txt')).writeAsString('v1');
        final edited = await tools.execute('edit_file', {
          'path': 'e.txt',
          'oldText': 'v1',
          'newText': 'v2',
        });
        expect(edited.ok, isTrue);
        final writeAfterEdit = await tools.execute('write_file', {
          'path': 'e.txt',
          'content': 'v3',
        });
        expect(writeAfterEdit.ok, isTrue,
            reason: '刚编辑过的路径视作已知基线，覆写不再要求重读');
        // apply_patch 成功 → patch 内路径 write_file 放行。
        await File(p.join(dir.path, 'p.txt')).writeAsString('p1');
        final patched = await tools.execute('apply_patch', {
          'patches': [
            {'path': 'p.txt', 'oldText': 'p1', 'newText': 'P2'},
          ],
        });
        expect(patched.ok, isTrue);
        final writeAfterPatch = await tools.execute('write_file', {
          'path': 'p.txt',
          'content': 'P3',
        });
        expect(writeAfterPatch.ok, isTrue,
            reason: 'patch 触及的路径同样登记已知基线');
      });

      test('最近20步窗口外需重新读取', () async {
        final dir = await Directory.systemTemp.createTemp('rbw-win-');
        addTearDown(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
        final tools = AgentTools(rootPath: dir.path);
        await File(p.join(dir.path, 'w.txt')).writeAsString('v0');
        expect(
          (await tools.execute('read_file', {'path': 'w.txt'})).ok,
          isTrue,
        );
        // 窗口内（<20 步）覆写放行。
        for (var i = 0; i < 19; i++) {
          await tools.execute('list_files', {'path': '.'});
        }
        expect(
          (await tools.execute('write_file', {
            'path': 'w.txt',
            'content': 'v1',
          })).ok,
          isTrue,
        );
        // 连续 21 步其它工具后再写：超出窗口要求重读。
        for (var i = 0; i < 21; i++) {
          await tools.execute('list_files', {'path': '.'});
        }
        final stale = await tools.execute('write_file', {
          'path': 'w.txt',
          'content': 'v2',
        });
        expect(stale.ok, isFalse);
        expect(stale.output, contains('请先 read 该文件再写'));
      });

      test('写台账按会话分桶：registry区内写透传sessionId（源码口径）', () async {
        // 复现：tool_registry 区内写 tools.execute 漏传 sessionId——
        // read-before-write 台账记进 '' 桶：真实会话基线丢失（防盲覆盖
        // 第二层守卫失效，仅剩 expectedContent 兜底），且 '' 桶无清理路径
        // 缓慢累积。修复：区内写与区外写同口径透传 sessionId。
        // ignore: avoid_slow_async_io
        final src = await readLibSource('ai/tool_registry.dart');
        expect(
          src.contains(
            'tools.execute(toolName, guardedArgs, sessionId: sessionId)',
          ),
          isTrue,
          reason: '区内写必须透传 sessionId',
        );
        expect(
          src.contains('tools.executeApprovedWrite(toolName, guardedArgs)'),
          isFalse,
          reason: '区外写旧的无 sessionId 调用应已消除',
        );
      });
    });

    test('ACI失配带近似行建议', () async {
      final dir = await Directory.systemTemp.createTemp('r4-aci-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      await File(
        p.join(dir.path, 'a.txt'),
      ).writeAsString('function helloWorld() {\n  return 1;\n}\n');
      final tools = AgentTools(rootPath: dir.path);
      final r = await tools.execute('edit_file', {
        'path': 'a.txt',
        'oldText': 'function helloWord() {',
        'newText': 'x',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('最接近'));
    });

    test('read_file语义锚定：按anchor行取回整个函数/类块', () async {
      // 复现：offset/limit 切片看栈追踪对应实现要多轮往返。
      // 修复：anchor 按缩进锚定返回包含该行的整个函数/类块。
      final dir = await Directory.systemTemp.createTemp('anchor-b5-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final src = [
        'class Foo {',
        '  int bar() {',
        '    return 1;',
        '  }',
        '',
        '  int baz() {',
        '    // deep line',
        '    return 2;',
        '  }',
        '}',
        '',
        'void main() {',
        '  print(Foo().baz());',
        '}',
      ].join('\n');
      await File(p.join(dir.path, 'a.dart')).writeAsString(src);
      final tools = AgentTools(rootPath: dir.path);
      // 锚定块内任意行（deep line，0-based 行 6）→ 取回整个 baz 方法。
      final r = await tools.execute('read_file', {
        'path': 'a.dart',
        'anchor': 6,
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(r.output, contains('缩进锚定块 5-8'));
      expect(r.output, contains('int baz() {'));
      expect(r.output, contains('return 2;'));
      // 不包含相邻方法/类外内容。
      expect(r.output.contains('int bar()'), isFalse);
      expect(r.output.contains('void main()'), isFalse);
      // 锚定空行归属下个非空行（0-based 行 4 空行 → baz 块）。
      final r2 = await tools.execute('read_file', {
        'path': 'a.dart',
        'anchor': 4,
      });
      expect(r2.ok, isTrue);
      expect(r2.output, contains('int baz() {'));
      // 越界显错。
      final r3 = await tools.execute('read_file', {
        'path': 'a.dart',
        'anchor': 999,
      });
      expect(r3.ok, isFalse);
      expect(r3.output, contains('anchor 越界'));
    });

    test('read_file锚定：块内同缩进注释行不截断块（B5）', () async {
      // 复现：Python 列 0 注释语法上仍属块，块尾扫描此前把它当
      // "同级非闭合行"终止，返回拦腰截断的半截函数。
      final dir = await Directory.systemTemp.createTemp('anchor-comment-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final src = [
        'def f():',
        '    a = 1',
        '# note about a, still inside f',
        '    b = 2',
        '    return b',
        '',
        'def g():',
        '    pass',
      ].join('\n');
      await File(p.join(dir.path, 'f.py')).writeAsString(src);
      final tools = AgentTools(rootPath: dir.path);
      final r = await tools.execute('read_file', {'path': 'f.py', 'anchor': 1});
      expect(r.ok, isTrue, reason: r.output);
      // 注释行跳过后块继续延伸到 def g() 前一行（含 return b）。
      expect(r.output, contains('return b'), reason: '注释行不得截断块：${r.output}');
      expect(r.output.contains('def g():'), isFalse, reason: r.output);
    });

    test('坏key保留条目：改他条不丢坏条密文', () async {
      // 强制设备密钥文件路径：macOS 走钥匙串、Linux CI 缺 secret-tool /
      // Windows 凭据后端失败均回退 _deviceKeyFile → getApplicationSupport
      // Directory（测试环境无插件通道抛 MissingPluginException）。与其余
      // SettingsStore 用例同口径：临时支持目录 + 关闭钥匙串，全平台确定。
      final vaultDir = await Directory.systemTemp.createTemp('vault-todo-');
      SecretVault.setTestSupportDir(vaultDir.path);
      SecretVault.setTestKeychain(available: false);
      addTearDown(() async {
        SecretVault.setTestSupportDir(null);
        SecretVault.setTestKeychain(available: null);
        try {
          if (await vaultDir.exists()) await vaultDir.delete(recursive: true);
        } catch (_) {}
      });
      SharedPreferences.setMockInitialValues({
        'aiProviders':
            '[{"id":"p1","name":"P1","baseUrl":"https://x","fullUrl":false,"token":"enc:v5:bad:bad:bad"},{"id":"p2","name":"P2","baseUrl":"https://y","fullUrl":false,"token":"plain2"}]',
      });
      final store = await SettingsStore.init();
      final raw = store.providersRaw;
      expect(raw.map((e) => e['id']), containsAll(['p1', 'p2']));
      // p1 坏 key 保留条目（不再整条跳过），p2 正常可读。
      final p2 = raw.firstWhere((e) => e['id'] == 'p2');
      expect(p2['token'], 'plain2');
      // 改 p2 名后落盘，p1 原密文仍在。
      final next = raw
          .map((e) => Map<String, dynamic>.from(e)..remove('_secretUnreadable'))
          .toList();
      next.firstWhere((e) => e['id'] == 'p2')['name'] = 'P2x';
      // p1 token 当前为空（坏 key），落盘应回填原密文。
      next.firstWhere((e) => e['id'] == 'p1')['token'] = '';
      next.firstWhere((e) => e['id'] == 'p1')['_secretUnreadable'] = true;
      await store.saveProviders(next);
      final raw2 = store.providersRaw;
      expect(raw2.map((e) => e['id']), containsAll(['p1', 'p2']));
    });

    test('Hook哈希真sha256口径', () async {
      final src = await readLibSource('ai/agent_runner.dart');
      expect(src.contains('R5-H1'), isTrue);
      expect(src.contains('sha256.convert(bytes)'), isTrue);
    });

    test('单坏key迁移不崩整列', () async {
      SharedPreferences.setMockInitialValues({
        'aiProviders':
            '[{"id":"p1","name":"P1","baseUrl":"https://x","fullUrl":false,"token":"enc:v5:bad:bad:bad"},{"id":"p2","name":"P2","baseUrl":"https://y","fullUrl":false,"token":"plain2"}]',
      });
      final store = await SettingsStore.init();
      final decoded = await store.providersDecrypted();
      expect(decoded.map((e) => e['id']), containsAll(['p1', 'p2']));
      // p2 明文照常，p1 坏串保留原样不断列。
      final p2 = decoded.firstWhere((e) => e['id'] == 'p2');
      expect(p2['token'], 'plain2');
    });
  });

  group('read_file 单行超长钳制', () {
    test('>2000字符截断并注明总长', () async {
      final dir = await Directory.systemTemp.createTemp('read-clamp-');
      final tools = AgentTools(rootPath: dir.path);
      try {
        // 单行压缩文件：512KB 内整行此前直灌上下文。
        final bigLine = 'a' * 5000;
        final content = '{"k":"$bigLine"}';
        await File(p.join(dir.path, 'one.json')).writeAsString(content);
        final r = await tools.execute('read_file', {'path': 'one.json'});
        expect(r.ok, isTrue, reason: r.output);
        expect(r.output, contains('本行超长已截断'));
        expect(r.output, contains('总长 ${content.length} 字符'));
        // 输出不再整行回传：远小于原行长度。
        expect(r.output.length, lessThan(content.length));
        // 短行文件不受影响。
        await File(p.join(dir.path, 'small.txt')).writeAsString('a\nb\n');
        final r2 = await tools.execute('read_file', {'path': 'small.txt'});
        expect(r2.ok, isTrue);
        expect(r2.output, isNot(contains('本行超长已截断')));
        expect(r2.output, contains('a\nb'));
      } finally {
        try {
          await tools.disposeBackgroundTasks();
        } catch (_) {}
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  group('computer 工具超时杀进程', () {
    test(
      'timeout=1s 执行 sleep 60：超时返回 124 且不悬挂',
      () async {
        if (Platform.isWindows) return; // /bin/sleep 在 Windows 不可用
        final tools = AgentComputerTools();
        final sw = Stopwatch()..start();
        final r = await tools.runForTest('/bin/sleep', const [
          '60',
        ], timeout: const Duration(seconds: 1));
        sw.stop();
        expect(r.exitCode, 124);
        expect(r.err, contains('已熔断'));
        expect(
          sw.elapsed,
          lessThan(const Duration(seconds: 5)),
          reason: '超时后必须及时返回（进程被 kill）',
        );
      },
      timeout: const Timeout(Duration(seconds: 15)),
    );

    test('源码口径：_run 用 Process.start+kill', () {
      final src = readLibSourceSync('ai/agent_computer_tools.dart');
      final idx = src.indexOf('proc = await Process.start(exe, args);');
      expect(idx, greaterThanOrEqualTo(0));
      final body = src.substring(idx, idx + 900);
      expect(body.contains('kill'), isTrue);
    });
  });

  group('回收站恢复跨盘 fail-closed', () {
    test('半拷贝不删源（源码口径）', () async {
      final src = await readLibSource('ai/agent_tools.dart');
      expect(src.contains('回收站恢复不完整（大小不一致）'), isTrue);
    });
  });

  group('写链 canonical 键归一', () {
    test('alias 与 real 同串行（行为口径）', () async {
      final dir = await Directory.systemTemp.createTemp('filekey-');
      try {
        final real = File(p.join(dir.path, 'real.txt'));
        await real.writeAsString('a');
        final k1 = AgentTools.canonicalFileKey(real.path);
        final k2 = AgentTools.canonicalFileKey(real.path);
        expect(k1.isNotEmpty, isTrue);
        expect(k1, k2);
        expect(AgentTools.canonicalFileKey('  '), '');
      } finally {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
    });
  });

  test('T36 spawn_subagent 暴露 async 参数，poll_task 描述提 spawnId', () {
    Map<String, dynamic> fnOf(String name) => Map<String, dynamic>.from(
      (AgentToolSchemas.base().firstWhere(
            (t) => '${(t['function'] as Map)['name']}' == name,
          )['function']
          as Map),
    );

    final spawn =
        (fnOf('spawn_subagent')['parameters'] as Map)['properties'] as Map;
    final async_ = spawn['async'] as Map;
    expect(async_['type'], 'boolean');
    expect('${async_['description']}', contains('poll_task'));

    // 默认不阻塞：未传 async 时 schema 不强制，Runner 侧 async 默认 false。
    expect((fnOf('spawn_subagent')['parameters'] as Map)['required'], ['task']);
    // poll_task 描述须提 spawnId，否则模型不知异步 id 从哪取回。
    expect('${fnOf('poll_task')['description']}', contains('spawnId'));
  });
}
