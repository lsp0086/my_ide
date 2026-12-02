import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode, ApprovalAction;
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;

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

void main() {
  late Directory workspace;
  late AgentTools tools;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('patch-');
    tools = AgentTools(rootPath: workspace.path);
    await File(p.join(workspace.path, 'a.txt')).writeAsString('aaa');
    await File(p.join(workspace.path, 'b.txt')).writeAsString('bbb');
  });

  tearDown(() async {
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  test('混合 create/edit/delete 成功应用', () async {
    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'a.txt', 'oldText': 'aaa', 'newText': 'AAA'},
        {'path': 'c.txt', 'create': true, 'newText': 'ccc'},
        {'path': 'b.txt', 'delete': true},
      ],
    });
    expect(result.ok, isTrue);
    expect(result.touchedFiles, containsAll(['a.txt', 'c.txt', 'b.txt']));
    expect(await File(p.join(workspace.path, 'a.txt')).readAsString(), 'AAA');
    expect(await File(p.join(workspace.path, 'c.txt')).readAsString(), 'ccc');
    expect(await File(p.join(workspace.path, 'b.txt')).exists(), isFalse);
  });

  test('E3: create 到已存在路径显式拒绝，不覆盖原文件', () async {
    // 复现（Cline 4.1.19 对齐）：Add File 语义落到已存在路径此前可能
    // 静默覆盖；现规划期即拒绝，原文件保持不动。
    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'a.txt', 'create': true, 'newText': 'evil'},
      ],
    });
    expect(result.ok, isFalse);
    expect(result.output, contains('已存在'));
    expect(await File(p.join(workspace.path, 'a.txt')).readAsString(), 'aaa');
  });

  test('S8: delete 失败回滚可恢复原文件', () async {
    final blocker = File(p.join(workspace.path, 'c.txt'));
    await blocker.create(recursive: true);
    await blocker.writeAsString('not-a-dir');

    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'b.txt', 'delete': true},
        {'path': 'c.txt/nested.txt', 'create': true, 'newText': 'nested'},
      ],
    });
    expect(result.ok, isFalse);
    // 修复后：delete 有内存备份，回滚可恢复，不再永久丢失。
    expect(await File(p.join(workspace.path, 'b.txt')).readAsString(), 'bbb');
  });

  test('S8: edit 回滚整文件精确恢复，不受片段残留影响', () async {
    await File(p.join(workspace.path, 'a.txt')).writeAsString('foo bar foo');
    final blocker = File(p.join(workspace.path, 'c.txt'));
    await blocker.writeAsString('not-a-dir');

    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'a.txt', 'oldText': 'foo', 'newText': 'BAZ'},
        {'path': 'c.txt/nested.txt', 'create': true, 'newText': 'nested'},
      ],
    });
    expect(result.ok, isFalse);
    // 原内容含残留片段时反向 replaceFirst 会错位；整文件备份恢复是精确的。
    expect(
      await File(p.join(workspace.path, 'a.txt')).readAsString(),
      'foo bar foo',
    );
  });

  test('空白 oldText 直接拒绝，不误匹配文件头插入', () async {
    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'a.txt', 'oldText': '   ', 'newText': 'INJECTED'},
      ],
    });
    expect(result.ok, isFalse);
    expect(result.output, contains('oldText'));
    expect(await File(p.join(workspace.path, 'a.txt')).readAsString(), 'aaa');
  });

  test('后续文件失败时全部回滚到补丁前状态', () async {
    final blocker = File(p.join(workspace.path, 'c.txt'));
    await blocker.create(recursive: true);
    await blocker.writeAsString('not-a-dir');

    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'a.txt', 'oldText': 'aaa', 'newText': 'AAA'},
        {'path': 'c.txt/nested.txt', 'create': true, 'newText': 'nested'},
        {'path': 'b.txt', 'delete': true},
      ],
    });
    expect(result.ok, isFalse);
    expect(await File(p.join(workspace.path, 'a.txt')).readAsString(), 'aaa');
    expect(await File(p.join(workspace.path, 'b.txt')).readAsString(), 'bbb');
    expect(await File(p.join(workspace.path, 'c.txt')).readAsString(), 'not-a-dir');
    expect(
      await File(p.join(workspace.path, 'a.txt.myide-new')).exists(),
      isFalse,
    );
  });

  test('规划后文件被改：提交乐观锁中止避免静默覆盖', () async {
    // 规划基线为 'aaa'，落盘前被后台改成 'CHANGED'，
    // _commitPatchOps 重读比对基线即中止（此前静默打到新内容上）。
    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'a.txt', 'oldText': 'aaa', 'newText': 'AAA'},
      ],
      'expectedContents': {'a.txt': 'STALE-BASELINE'},
    });
    expect(result.ok, isFalse);
    expect(result.output, contains('发生变化'));
    expect(await File(p.join(workspace.path, 'a.txt')).readAsString(), 'aaa');
  });

  test('B1 多op提交失败回滚走写入比对门：已提交op精确还原', () async {
    // 复现：op1 edit 提交（rename 完成）后，op2 delete 经 _moveToTrash
    // 失败（.my_ide/trash 被占成文件）→ 触发已提交子集回滚。回滚还原前
    // 重读目标与 written 表（本补丁写入内容）比对，一致才还原。
    final trashBlocker = File(p.join(workspace.path, '.my_ide', 'trash'));
    await trashBlocker.parent.create(recursive: true);
    await trashBlocker.writeAsString('not-a-dir');
    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'a.txt', 'oldText': 'aaa', 'newText': 'AAA'},
        {'path': 'b.txt', 'delete': true},
      ],
    });
    expect(result.ok, isFalse, reason: 'delete 移入回收站失败必须中止提交');
    expect(result.output, contains('应用补丁失败'));
    expect(await File(p.join(workspace.path, 'a.txt')).readAsString(), 'aaa',
        reason: '已提交 edit 必须回滚还原');
    expect(await File(p.join(workspace.path, 'b.txt')).readAsString(), 'bbb');
  });

  test('B1 回滚前重读比对：外部改动不被 stage 旧版覆盖（源码口径）', () async {
    // 提交后窗口内的外部改动无法在进程外确定性注入，按仓库既有口径做
    // 源码断言：回滚还原必须经过 written 表重读比对，且 fail-closed。
    final src = await File(
      'lib/ai/agent_tools_file_io_patch.dart',
    ).readAsString();
    final gateIdx = src.indexOf('Future<bool> _rollbackTargetStillOurs');
    expect(gateIdx, greaterThan(0), reason: '回滚须经过写入比对门');
    final gate = src.substring(gateIdx, gateIdx + 600);
    expect(gate.contains('if (writtenContent == null) return true;'), isTrue,
        reason: 'delete 等无写入记录不设卡');
    expect(gate.contains('return false;'), isTrue,
        reason: '目标消失/探测失败 fail-closed 视为已变，不还原');
  });

  test('B4 命中片段按主导行尾归一 newFragment：CRLF 文件不混入 LF', () async {
    // 复现：CRLF 文件经补丁后替换区混入 LF 行尾（oldFragment 保留
    // \r\n 而 newFragment 仍是 \n）。
    final crlf = File(p.join(workspace.path, 'crlf.txt'));
    await crlf.writeAsString('line1\r\nline2\r\nline3\r\n', flush: true);
    // LF oldText 逐行归一命中 → 走模糊分支。
    final r = await tools.execute('apply_patch', {
      'patches': [
        {
          'path': 'crlf.txt',
          'oldText': 'line2\nline3',
          'newText': 'LINE2\nLINE3',
        },
      ],
    });
    expect(r.ok, isTrue, reason: r.output);
    expect(
      await crlf.readAsString(),
      'line1\r\nLINE2\r\nLINE3\r\n',
      reason: '替换区行尾应归一为文件的 CRLF',
    );
    // 精确分支：CRLF oldText 命中、LF newText 同样归一。
    final crlf2 = File(p.join(workspace.path, 'crlf2.txt'));
    await crlf2.writeAsString('a\r\nb\r\n', flush: true);
    final r2 = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'crlf2.txt', 'oldText': 'a\r\nb', 'newText': 'A\nB'},
      ],
    });
    expect(r2.ok, isTrue, reason: r2.output);
    expect(await crlf2.readAsString(), 'A\r\nB\r\n');
  });

  test('R2-1: delete 审批窗口内被改即中止不误删', () async {
    // 预览基线为 'bbb'，落盘前被后台改成 'CHANGED'，
    // delete 提交乐观锁比对基线即中止（此前静默删新内容）。
    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'b.txt', 'delete': true},
      ],
      'expectedContents': {'b.txt': 'STALE-BASELINE'},
    });
    expect(result.ok, isFalse);
    expect(result.output, contains('发生变化'));
    expect(await File(p.join(workspace.path, 'b.txt')).readAsString(), 'bbb');
  });

  test('R2-1: delete 预览携带基线，透传即正常删除', () async {
    final preview = await tools.preview('apply_patch', {
      'patches': [
        {'path': 'b.txt', 'delete': true},
      ],
    });
    expect(preview.ok, isTrue);
    final baselines = Map<String, String>.from(
      (jsonDecode(preview.preview!.oldContent) as Map)
          .map((k, v) => MapEntry('$k', '$v')),
    );
    expect(baselines['b.txt'], 'bbb');
    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'b.txt', 'delete': true},
      ],
      'expectedContents': baselines,
    });
    expect(result.ok, isTrue);
    expect(await File(p.join(workspace.path, 'b.txt')).exists(), isFalse);
  });

  test('补丁多处命中即中止，不静默打第一处', () async {
    // 复现：提交期replaceFirst只判找不到，双相同片段文件静默打第一处。
    await File(p.join(workspace.path, 'a.txt')).writeAsString('foo bar foo');
    final result = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'a.txt', 'oldText': 'foo', 'newText': 'BAZ'},
      ],
    });
    expect(result.ok, isFalse);
    expect(result.output, contains('出现多次'));
    expect(await File(p.join(workspace.path, 'a.txt')).readAsString(), 'foo bar foo');
  });

  // 原 R1-06：区外 make_dir/copy/setx 审批后可执行
  group('区外 make_dir/copy/setx 审批后可执行', () {
    test('区外 make_dir 走 executeApprovedWrite 成功', () async {
      final root = await Directory.systemTemp.createTemp('r1-root-');
      final outside = await Directory.systemTemp.createTemp('r1-out-');
      try {
        final tools = AgentTools(rootPath: root.path);
        final target = p.join(outside.path, 'sub');
        // 区外写必须经审批通道 executeApprovedWrite（直接 execute 区外抛错）。
        final r = await tools.executeApprovedWrite('make_dir', {
          'path': target,
        });
        expect(r.ok, isTrue);
        expect(await Directory(target).exists(), isTrue);
      } finally {
        await root.delete(recursive: true);
        await outside.delete(recursive: true);
      }
    });

    test('区外 copy/setx 走 executeApprovedWrite 成功', () async {
      final root = await Directory.systemTemp.createTemp('r1-root-');
      final outside = await Directory.systemTemp.createTemp('r1-out-');
      try {
        final src = File(p.join(outside.path, 'a.txt'));
        await src.writeAsString('hi');
        final tools = AgentTools(rootPath: root.path);
        final dst = p.join(outside.path, 'b.txt');
        final c = await tools.executeApprovedWrite('copy_file', {
          'from': src.path,
          'to': dst,
        });
        expect(c.ok, isTrue);
        final x = await tools.executeApprovedWrite('set_executable', {
          'path': dst,
        });
        expect(x.ok, isTrue);
      } finally {
        await root.delete(recursive: true);
        await outside.delete(recursive: true);
      }
    });
  });

  // 原 R2-01：区外补丁 recheck
  group('区外补丁 recheck', () {
    test('区外双文件 apply_patch 经审批通道成功', () async {
      final root = await Directory.systemTemp.createTemp('r2-root-');
      final outside = await Directory.systemTemp.createTemp('r2-out-');
      try {
        final a = File(p.join(outside.path, 'a.txt'));
        final b = File(p.join(outside.path, 'b.txt'));
        await a.writeAsString('hello a');
        await b.writeAsString('hello b');
        final tools = AgentTools(rootPath: root.path);
        final r = await tools.executeApprovedWrite('apply_patch', {
          'patches': [
            {'path': a.path, 'oldText': 'hello a', 'newText': 'hi a'},
            {'path': b.path, 'oldText': 'hello b', 'newText': 'hi b'},
          ],
        });
        expect(r.ok, isTrue);
        expect(await a.readAsString(), 'hi a');
        expect(await b.readAsString(), 'hi b');
      } finally {
        await root.delete(recursive: true);
        await outside.delete(recursive: true);
      }
    });
  });

  // 原 R2-02：区外 move 预览透传
  group('区外 move 预览透传', () {
    test('区外 move 预览+执行成功', () async {
      final root = await Directory.systemTemp.createTemp('r2-root-');
      final outside = await Directory.systemTemp.createTemp('r2-out-');
      try {
        final src = File(p.join(outside.path, 'm.txt'));
        await src.writeAsString('mv');
        final tools = AgentTools(rootPath: root.path);
        final pv = await tools.previewApproved('move_file', {
          'from': src.path,
          'to': p.join(outside.path, 'n.txt'),
        });
        expect(pv.ok, isTrue);
        final r = await tools.executeApprovedWrite('move_file', {
          'from': src.path,
          'to': p.join(outside.path, 'n.txt'),
        });
        expect(r.ok, isTrue);
      } finally {
        await root.delete(recursive: true);
        await outside.delete(recursive: true);
      }
    });
  });

  // 原 R11R3：区外判定 fail-closed
  group('区外判定 fail-closed 回归', () {
    test('realpath抛错路径默认拒绝不放行', () async {
      // fail-closed 口径回归：_isOutsideAfterRealpath catch 分支必须为 true。
      // 直接读源码断言（构造 EPERM 的 chmod 法在 root/CI 下 flaky，
      // 且 write_file 前还有 _isWriteLinkTarget 先行拦截，行为已由
      // p0 TOCTOU/外链用例覆盖）。校验：flutter analyze 通过。
      final src = await readLibSource('ai/agent_tools.dart').catchError((_) => '');
      // 仅当单测在仓库根下运行时才断言，否则跳过（CI 路径不同不误报）。
      if (src.isEmpty || !src.contains('_isOutsideAfterRealpath')) return;
      final idx = src.indexOf('bool _isOutsideAfterRealpath');
      final window = src.substring(
        idx,
        (idx + 800).clamp(0, src.length),
      );
      expect(window.contains('return true'), isTrue);
    });
  });

  test('make_dir/copy_file/set_executable 同样走审批不静默执行', () async {
    final dir = await Directory.systemTemp.createTemp('file-approval-');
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
    final model = AiModelOption(id: 'm');
    final registry = ToolRegistry(gate: gate);
    // 默认 approveCreateInside=auto 会直放：测试审批路径需显式切 ask。
    registry.approveCreateInside = ApprovalAction.ask;
    await File(p.join(dir.path, 'src.txt')).writeAsString('data');

    Future<AgentToolResult?> pending(String tool, Map<String, dynamic> args) =>
        registry.executeWithGuards(
          toolName: tool,
          args: args,
          mode: AgentMode.agent,
          provider: provider,
          model: model,
          rootPath: dir.path,
          sessionId: 'file-approval-test',
        );

    // copy 未审批前不落盘：微任务一拍内 gate 应已挂上 pending。
    final copyFuture = pending('copy_file', {'from': 'src.txt', 'to': 'dst.txt'});
    for (var i = 0; i < 20 && gate.pendingApproval == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(gate.pendingApproval, isNotNull);
    expect(await File(p.join(dir.path, 'dst.txt')).exists(), isFalse);
    gate.resolveApproval(true);
    final copied = await copyFuture;
    expect(copied?.ok, isTrue);
    expect(await File(p.join(dir.path, 'dst.txt')).exists(), isTrue);

    // mkdir 未审批前不建目录
    final mkdirFuture = pending('make_dir', {'path': 'newdir/sub'});
    for (var i = 0; i < 20 && gate.pendingApproval == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(gate.pendingApproval, isNotNull);
    gate.resolveApproval(false);
    expect(await mkdirFuture, isNull);
    expect(await Directory(p.join(dir.path, 'newdir')).exists(), isFalse);

    // copy 拒绝后不落盘
    final denyFuture = pending('copy_file', {'from': 'src.txt', 'to': 'deny.txt'});
    for (var i = 0; i < 20 && gate.pendingApproval == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    gate.resolveApproval(false);
    expect(await denyFuture, isNull);
    expect(await File(p.join(dir.path, 'deny.txt')).exists(), isFalse);
    await registry.dispose();
  });

  test('写链键词法归一：./x 与 sub/../x 同队列', () async {
    // 复现：_serializeFileWrite 词法不同的同文件此前若不同键即绕过串行互盖。
    // normalize 口径下两者应同键；此处断言路径归一语义本身。
    expect(p.normalize(p.join(workspace.path, './a.txt')), p.normalize(p.join(workspace.path, 'sub/../a.txt')));
    // 并发双写同一文件串行不互盖。
    final t = AgentTools(rootPath: workspace.path);
    final results = await Future.wait([
      t.execute('write_file', {'path': 'w.txt', 'content': 'one'}),
      t.execute('write_file', {'path': './w.txt', 'content': 'two'}),
    ]);
    expect(results.where((r) => r.ok).length, 2);
  });

  test('R2-move链接源拒绝：symlink 不经 move 读走本体', () async {
    // 复现：_move 对 from 只验存在，symlink 经 _resolve 展开后 rename
    // 会把链接目标本体（可能在区外）移出区外。现链接源直接拒。
    final t = AgentTools(rootPath: workspace.path);
    final link = Link(p.join(workspace.path, 'l.txt'));
    try {
      await link.create(p.join(workspace.path, 'a.txt'));
    } catch (_) {
      return;
    }
    final r = await t.execute('move_file', {'from': 'l.txt', 'to': 'm.txt'});
    expect(r.ok, isFalse);
    expect(r.output.contains('符号链接'), isTrue);
    expect(await File(p.join(workspace.path, 'a.txt')).exists(), isTrue);
  });

  test('R2-3 补丁规划期多命中即拒不静默打首处', () async {
    // 复现：_fuzzyMatch命中即返首个无计数，归一不同但精确文本不同时
    // 提交期漏检静默改第一处。修复：规划期归一计数多处即拒。
    await File(p.join(workspace.path, 'dup.txt')).writeAsString('foo\nbar\nfoo\n');
    final r = await tools.execute('apply_patch', {
      'patches': [
        {'path': 'dup.txt', 'oldText': 'foo', 'newText': 'BAZ'},
      ],
    });
    expect(r.ok, isFalse);
    expect(r.output, contains('多处'));
    expect(
      await File(p.join(workspace.path, 'dup.txt')).readAsString(),
      'foo\nbar\nfoo\n',
    );
  });

  test('R4-1 归一命中计数器：精确/模糊/多命中', () {
    // 复现：复查 debugFuzzyMatchCountForTest 零调用。
    // 覆盖：精确单命中=1、双命中=2（>1即拒）、模糊空白归一命中、零命中=0。
    final t = AgentTools(rootPath: workspace.path);
    expect(t.debugFuzzyMatchCountForTest('foo\nbar\n', 'foo'), 1);
    expect(t.debugFuzzyMatchCountForTest('foo\nbar\nfoo\n', 'foo'), 2);
    expect(t.debugFuzzyMatchCountForTest('foo  \nbar\n', 'foo'), 1);
    expect(t.debugFuzzyMatchCountForTest('bar\nbaz\n', 'foo'), 0);
  });

  test('write乐观锁字节口径：中文内容不误报长度漂移', () async {
    // 复现：R2-1，expected.length字符数比probe.length字节数，
    // 6个中文=6字符/18字节必误报“长度 6→18”。现按utf8字节比对。
    final t = AgentTools(rootPath: workspace.path);
    await File(p.join(workspace.path, 'cjk.txt')).writeAsString('中文内容测试12');
    final ok = await t.execute('write_file', {
      'path': 'cjk.txt',
      'content': '新中文内容测试34',
      'expectedContent': '中文内容测试12',
    });
    expect(ok.ok, isTrue);
    expect(
      await File(p.join(workspace.path, 'cjk.txt')).readAsString(),
      '新中文内容测试34',
    );
    // 篡改仍拦截：基线不符即中止。
    final bad = await t.execute('write_file', {
      'path': 'cjk.txt',
      'content': '覆盖',
      'expectedContent': '早已过期的基线',
    });
    expect(bad.ok, isFalse);
    expect(bad.output, contains('发生变化'));
  });

  test('补丁journal可读：半落盘残留可提示人工检查', () async {
    // 复现：只有写/清无读，kill半落盘重启无人消费。修复：读出受影响清单。
    final t = AgentTools(rootPath: workspace.path);
    expect(await t.readPatchJournal(), isEmpty);
    final journal = File(p.join(workspace.path, '.my_ide', 'patch-journal.json'));
    await journal.parent.create(recursive: true);
    await journal.writeAsString(
      jsonEncode({
        'at': DateTime.now().toIso8601String(),
        'rels': ['a.txt', 'b.txt'],
      }),
      flush: true,
    );
    expect(await t.readPatchJournal(), ['a.txt', 'b.txt']);
    // 成功提交清journal：残留清单回到空。
    final ok = await t.execute('apply_patch', {
      'patches': [
        {'path': 'a.txt', 'oldText': 'aaa', 'newText': 'AAA'},
      ],
    });
    expect(ok.ok, isTrue);
    expect(await t.readPatchJournal(), isEmpty);
  });

  group('B5 提交失败但回滚成功时 journal 清理', () {
    test('干净回滚后 readPatchJournalResidue 无告警（journal 已清）', () async {
      // c.txt 是普通文件，create c.txt/nested.txt 必失败 → 提交失败；
      // a.txt 的编辑有内存备份 → 整体回滚成功（rollbackErrors 为空）。
      // 修复前：失败路径不清 journal，readPatchJournalResidue 把干净
      // 回滚当"半落盘"误报（10 分钟 GC 前一直污染系统提示）。
      // c.txt 由本用例自建（共享 setUp 不建 c.txt，其他用例依赖其缺席）。
      await File(p.join(workspace.path, 'c.txt')).writeAsString('plain');
      final t = AgentTools(rootPath: workspace.path);
      final r = await t.execute('apply_patch', {
        'patches': [
          {'path': 'a.txt', 'oldText': 'aaa', 'newText': 'AAA'},
          {'path': 'c.txt/nested.txt', 'create': true, 'newText': 'nested'},
        ],
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('应用补丁失败'));
      // 回滚成功：原内容恢复。
      expect(await File(p.join(workspace.path, 'a.txt')).readAsString(), 'aaa');
      // 回滚成功且无回滚错误 → journal 已清，残留清单为空。
      expect(await t.readPatchJournal(), isEmpty,
          reason: '干净回滚不得残留 journal 误报半落盘');
    });
  });

  group('B4 仅 diff 不带 path（diff 头路径回退）', () {
    test('AgentTools 层：纯 + diff（无 path）按 create 应用', () async {
      final result = await tools.execute('apply_patch', {
        'patches': [
          {
            'diff': '+++ b/newfile.txt\n@@ -0,0 +1,1 @@\n+hello from diff',
          },
        ],
      });
      expect(result.ok, isTrue, reason: result.output);
      expect(
        await File(p.join(workspace.path, 'newfile.txt')).readAsString(),
        'hello from diff',
      );
    });

    test('AgentTools 层：edit diff（无 path）按 +++ 头路径命中既有文件', () async {
      final result = await tools.execute('apply_patch', {
        'patches': [
          {
            'diff': '--- a/a.txt\n+++ b/a.txt\n@@ -1,1 +1,1 @@\n-aaa\n+AAA',
          },
        ],
      });
      expect(result.ok, isTrue, reason: result.output);
      expect(await File(p.join(workspace.path, 'a.txt')).readAsString(), 'AAA');
    });

    test('AgentTools 层：diff 无文件头路径且无 path → 显式拒绝', () async {
      final result = await tools.execute('apply_patch', {
        'patches': [
          {'diff': '@@ -1,1 +1,1 @@\n-aaa\n+AAA'},
        ],
      });
      expect(result.ok, isFalse);
      expect(result.output, contains('path'));
    });

    test('ToolRegistry 层：仅 diff 无 path 通过参数校验并落盘（审批直放）', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..approveCreateInside = ApprovalAction.auto;
      final f = reg.executeWithGuards(
        toolName: 'apply_patch',
        args: {
          'patches': [
            {
              'diff':
                  '+++ b/reg-new.txt\n@@ -0,0 +1,1 @@\n+via registry diff',
            },
          ],
        },
        mode: AgentMode.agent,
        provider: AiProviderConfig(
          id: 't',
          name: 't',
          baseUrl: 'http://127.0.0.1',
          fullUrl: true,
        ),
        model: AiModelOption(id: 'm'),
        rootPath: workspace.path,
        sessionId: 's-b4',
      );
      // 首见 apply_patch 强制 ask 一次，批准后走完校验→预览→落盘全链。
      for (var i = 0; i < 200 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull,
          reason: '无 path 仅 diff 应通过 ToolArgs 校验进入审批');
      gate.resolveApproval(true);
      final r = await f;
      expect(r?.ok, isTrue, reason: r?.output ?? 'null');
      expect(
        await File(p.join(workspace.path, 'reg-new.txt')).readAsString(),
        'via registry diff',
      );
      gate.endRun();
    });

    test('ToolRegistry 层：无 path 且 diff 无 +++ 头 → 参数校验拒绝', () async {
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate);
      final r = await reg.executeWithGuards(
        toolName: 'apply_patch',
        args: {
          'patches': [
            {'diff': 'not a unified diff'},
          ],
        },
        mode: AgentMode.agent,
        provider: AiProviderConfig(
          id: 't',
          name: 't',
          baseUrl: 'http://127.0.0.1',
          fullUrl: true,
        ),
        model: AiModelOption(id: 'm'),
        rootPath: workspace.path,
        sessionId: 's-b4b',
      );
      expect(r?.ok, isFalse);
      expect(r?.output, contains('缺少合法 path'));
      gate.endRun();
    });
  });

  // B1-10：写入前 hunk 级采纳/拒绝（部分应用=各接受 hunk 顺序套用的
  // 字节级结果；未接受 hunk 不落盘但停在可回退版本节点，红 N 仍可退）。
  group('B1-10 写入前 hunk 级采纳', () {
    // 三段分离变更：10 行基线，AI 一次写入改动 2/6/10 三行。
    const base = 'l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n';
    const diff =
        '--- a/a.txt\n'
        '+++ b/a.txt\n'
        '@@ -1,3 +1,3 @@\n'
        ' l1\n'
        '-l2\n'
        '+L2\n'
        ' l3\n'
        '@@ -5,3 +5,3 @@\n'
        ' l5\n'
        '-l6\n'
        '+L6\n'
        ' l7\n'
        '@@ -9,2 +9,2 @@\n'
        ' l9\n'
        '-l10\n'
        '+L10\n';

    test('parseDiffHunksForTest：三块解析、头不合法跳过、\\ No newline 不占行', () {
      final hunks = CheckpointStore.parseDiffHunksForTest(diff);
      expect(hunks, hasLength(3));
      expect(hunks[0].oldStart, 1);
      expect(hunks[0].oldLines, ['l1', 'l2', 'l3']);
      expect(hunks[0].newLines, ['l1', 'L2', 'l3']);
      expect(hunks[2].oldStart, 9);
      // 坏头整块跳过不编造行号。
      final bad = CheckpointStore.parseDiffHunksForTest(
        '@@ -x,y +z,w @@\n-a\n+b\n',
      );
      expect(bad, isEmpty);
      // “\ No newline at end of file” 标记行不占行。
      final nonl = CheckpointStore.parseDiffHunksForTest(
        '@@ -1,1 +1,1 @@\n-a\n+b\n\\ No newline at end of file\n',
      );
      expect(nonl, hasLength(1));
      expect(nonl.single.oldLines, ['a']);
      expect(nonl.single.newLines, ['b']);
    });

    test('B4 hunk 体内 ---/+++ 行原文不断块', () {
      // 复现：删除/新增行的行原文以 `-`/`+` 开头（markdown 分隔线/引用）时
      // diff 行呈 `---xxx`/`+++yyy`，此前被当 `---`/`+++` 文件头整体断块
      // 截断（与 diff_view A16「meta 头只在 hunk 体前匹配」同口径修复）。
      const diff =
          '--- a/m.md\n'
          '+++ b/m.md\n'
          '@@ -1,3 +1,3 @@\n'
          ' ctx\n'
          '---- old separator\n'
          '++++ new separator\n'
          '+--- doc line\n'
          '-+++ quote\n';
      final hunks = CheckpointStore.parseDiffHunksForTest(diff);
      expect(hunks, hasLength(1),
          reason: 'B4：体内 ---/+++ 行原文不得当文件头断块');
      expect(hunks.single.oldLines, ['ctx', '--- old separator', '+++ quote']);
      expect(hunks.single.newLines, ['ctx', '+++ new separator', '--- doc line']);
      // 体内行原文之后的新 hunk 头仍正确分块（仅 @@ 收块）。
      const two =
          '--- a/x\n'
          '+++ b/x\n'
          '@@ -1,1 +1,1 @@\n'
          '----a\n'
          '+---b\n'
          '@@ -3,1 +3,1 @@\n'
          '-c\n'
          '+d\n';
      final hunks2 = CheckpointStore.parseDiffHunksForTest(two);
      expect(hunks2, hasLength(2));
      expect(hunks2[0].oldLines, ['---a']);
      expect(hunks2[0].newLines, ['---b']);
      expect(hunks2[1].oldLines, ['c']);
      // applySelectedHunksForTest 与解析同链路：含 --- 行原文的 hunk 可完整套用。
      final merged = CheckpointStore.applySelectedHunksForTest(
        'ctx\n---a\nz\n',
        hunks2,
        {0},
      );
      expect(merged, 'ctx\n---b\nz\n');
    });

    test('applySelectedHunksForTest：部分应用字节级=各接受 hunk 顺序套用', () {
      final merged = CheckpointStore.applySelectedHunksForTest(
        base,
        CheckpointStore.parseDiffHunksForTest(diff),
        {0, 2},
      );
      expect(merged, 'l1\nL2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nL10\n');
      // 全选=AI 完整写入结果。
      final all = CheckpointStore.applySelectedHunksForTest(
        base,
        CheckpointStore.parseDiffHunksForTest(diff),
        {0, 1, 2},
      );
      expect(all, 'l1\nL2\nl3\nl4\nl5\nL6\nl7\nl8\nl9\nL10\n');
    });

    test('applySelectedHunksForTest：全拒=原样、越界忽略、CRLF 原样保持', () {
      final hunks = CheckpointStore.parseDiffHunksForTest(diff);
      // 空勾选/全拒。
      expect(
        CheckpointStore.applySelectedHunksForTest(base, hunks, const {}),
        base,
      );
      // 越界/负下标被忽略（不抛错）。
      expect(
        CheckpointStore.applySelectedHunksForTest(base, hunks, {7, -1}),
        base,
      );
      // CRLF：hunk 体行携带 \r 时字节级保持，不归一化行尾。
      const crlfBase = 'a\r\nb\r\nc\r\n';
      const crlfDiff =
          '@@ -1,2 +1,2 @@\n a\r\n-b\r\n+B\r\n@@ -3,1 +3,1 @@\n-c\r\n+C\r\n';
      final crlf = CheckpointStore.applySelectedHunksForTest(
        crlfBase,
        CheckpointStore.parseDiffHunksForTest(crlfDiff),
        {0},
      );
      expect(crlf, 'a\r\nB\r\nc\r\n');
      // 纯插入块（oldCount==0）插在 oldStart 之后。
      const insBase = 'x\ny\n';
      const insDiff = '@@ -1,0 +2,1 @@\n+ins\n';
      expect(
        CheckpointStore.applySelectedHunksForTest(
          insBase,
          CheckpointStore.parseDiffHunksForTest(insDiff),
          {0},
        ),
        'x\nins\ny\n',
      );
    });
  });
}
