// F3 回归：保存即格式化——接线既有 LspClient.format()。
// 覆盖：TextEdit 应用纯函数（越界/畸形/重叠跳过）、mock LSP 返回 TextEdit
// 后格式化文本生成、未开 LSP 的语言静默跳过、Agent 写盘后同样触发、
// 编辑器保存链接线（源码口径：结果回写走同一串行写链）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/lsp/format_on_save.dart';
import 'package:my_ide/lsp/language_servers.dart';
import 'package:my_ide/lsp/lsp_client.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// flutter test 下 resolvedExecutable 是 flutter_tester，跑不了 dart 脚本：
/// 优先取 FLUTTER_ROOT 内置 dart-sdk，再从 flutter_tester 路径上溯定位
/// bin/cache/dart-sdk/bin/dart，最后退 PATH 里的 dart。
String _dartExecutable() {
  final exe = Platform.isWindows ? 'dart.exe' : 'dart';
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root != null && root.isNotEmpty) {
    final candidate = File(p.join(root, 'bin', 'cache', 'dart-sdk', 'bin', exe));
    if (candidate.existsSync()) return candidate.path;
  }
  final resolved = Platform.resolvedExecutable;
  final name = p.basename(resolved);
  if (name == 'dart' || name == 'dart.exe') return resolved;
  var dir = p.dirname(resolved);
  for (var i = 0; i < 8; i++) {
    final candidate =
        File(p.join(dir, 'bin', 'cache', 'dart-sdk', 'bin', exe));
    if (candidate.existsSync()) return candidate.path;
    final parent = p.dirname(dir);
    if (parent == dir) break;
    dir = parent;
  }
  return 'dart';
}

Map<String, dynamic> _edit(
  int sl,
  int sc,
  int el,
  int ec,
  String newText,
) => {
  'range': {
    'start': {'line': sl, 'character': sc},
    'end': {'line': el, 'character': ec},
  },
  'newText': newText,
};

void main() {
  group('F3 TextEdit 应用纯函数', () {
    test('行首插入：正确处理 line/character 偏移', () {
      final out = FormatOnSave.applyTextEdits('a\nb\n', [_edit(0, 0, 0, 0, 'X')]);
      expect(out, 'Xa\nb\n');
    });

    test('区间替换：同行内替换文本', () {
      final out = FormatOnSave.applyTextEdits('hello world', [_edit(0, 6, 0, 11, 'dart')]);
      expect(out, 'hello dart');
    });

    test('多编辑按位置升序单趟应用（尾部编辑不干扰前部偏移）', () {
      final out = FormatOnSave.applyTextEdits('a\nb\nc\n', [
        _edit(2, 0, 2, 1, 'C'),
        _edit(0, 0, 0, 1, 'A'),
        _edit(1, 0, 1, 1, 'B'),
      ]);
      expect(out, 'A\nB\nC\n');
    });

    test('越界/畸形编辑跳过，合法编辑仍生效', () {
      final out = FormatOnSave.applyTextEdits('ab\ncd\n', [
        // 行号越界。
        _edit(9, 0, 9, 1, 'X'),
        // 列越界（超出该行内容长度）。
        _edit(0, 99, 0, 100, 'Y'),
        // 缺 range。
        {'newText': 'Z'},
        // end < start。
        _edit(1, 2, 1, 0, 'W'),
        // 合法。
        _edit(0, 0, 0, 0, 'ok-'),
      ]);
      expect(out, 'ok-ab\ncd\n');
    });

    test('重叠编辑保前弃后（前一条优先，不重叠的后续编辑仍生效）', () {
      final out = FormatOnSave.applyTextEdits('abcdef', [
        _edit(0, 0, 0, 3, 'A'),
        _edit(0, 2, 0, 5, 'B'),
        _edit(0, 4, 0, 6, 'C'),
      ]);
      // 第一条 abc→A；第二条 [2,5) 与第一条重叠被跳过；第三条 [4,6) 不与
      // 已应用区间重叠，仍生效（ef→C）。
      expect(out, 'AdC');
    });

    test('空编辑列表返回 null（调用方按原内容收尾）', () {
      expect(FormatOnSave.applyTextEdits('x', const []), isNull);
    });

    test('末行替换（无尾换行）', () {
      final out = FormatOnSave.applyTextEdits('one\ntwo', [_edit(1, 0, 1, 3, 'TWO')]);
      expect(out, 'one\nTWO');
    });
  });

  group('F3 保存后格式化链路（mock LSP）', () {
    late Directory tmp;
    final clients = <LspClient>[];

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      tmp = await Directory.systemTemp.createTemp('fmt-on-save-');
    });

    tearDown(() async {
      for (final c in clients) {
        try {
          await c.stop();
        } catch (_) {}
      }
      clients.clear();
      try {
        await DefinitionService.instance.disposeForRoot(tmp.path);
      } catch (_) {}
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    Future<LspClient> startFakeClient() async {
      final script =
          File(p.join(Directory.current.path, 'test', 'fake_lsp_server.dart'));
      expect(script.existsSync(), isTrue, reason: '缺少 test/fake_lsp_server.dart');
      final client = LspClient(
        command: _dartExecutable(),
        args: [script.path, 'format'],
      );
      clients.add(client);
      await client.start(rootPath: tmp.path);
      return client;
    }

    test('未注册扩展名（无 LSP 可格式）：静默跳过返回 null', () async {
      final f = File(p.join(tmp.path, 'note.xyz'));
      final out = await FormatOnSave.applyAfterWrite(
        filePath: f.path,
        text: 'anything',
        rootPath: tmp.path,
      );
      expect(out.formatted, isNull, reason: '不支持的 languageId 不得报错也不得改写');
      expect(out.versionsConsumed, 0, reason: '未同步即零版本消耗');
    });

    test('有 spec 但 LSP 未运行：静默跳过返回 null', () async {
      final f = File(p.join(tmp.path, 'main.dart'));
      final out = await FormatOnSave.applyAfterWrite(
        filePath: f.path,
        text: 'void main() {}',
        rootPath: tmp.path,
      );
      expect(out.formatted, isNull, reason: '未开 LSP 的语言静默跳过');
      expect(out.versionsConsumed, 0, reason: 'client 缺失即零版本消耗');
    });

    test('mock LSP 返回 TextEdit：保存后应用且文本同步回服务端', () async {
      final client = await startFakeClient();
      DefinitionService.debugRegisterRunningClientForTest(
        DefinitionService.instance.specForExtension('.dart')!,
        tmp.path,
        client,
      );
      final f = File(p.join(tmp.path, 'main.dart'));
      final out = await FormatOnSave.applyAfterWrite(
        filePath: f.path,
        text: 'void main() {}\n',
        rootPath: tmp.path,
        languageId: 'dart',
      );
      expect(out.formatted, '// formatted\nvoid main() {}\n');
      // E2：两次 didChange（落盘文本同步 + 格式化结果回写）= 消耗 2 个
      // 文档版本；调用方（编辑器保存链）须同量推进本地版本计数器。
      expect(out.versionsConsumed, 2);
      // 服务端应收到 didOpen + 两次 didChange（落盘文本 + 格式化后文本）。
      final observed =
          await client.completion(filePath: f.path, line: 0, character: 0);
      final changes = observed
          .where((e) =>
              e['type'] == 'notification' &&
              e['method'] == 'textDocument/didChange')
          .toList();
      expect(changes.length, greaterThanOrEqualTo(1),
          reason: '格式化结果必须同步回服务端保持基线一致');
    });

    test('Agent write_file 写盘后同样触发格式化（已开 LSP 的语言）', () async {
      final client = await startFakeClient();
      DefinitionService.debugRegisterRunningClientForTest(
        DefinitionService.instance.specForExtension('.dart')!,
        tmp.path,
        client,
      );
      final tools = AgentTools(rootPath: tmp.path);
      try {
        final r = await tools.execute('write_file', {
          'path': 'a.dart',
          'content': 'var x = 1;\n',
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(
          await File(p.join(tmp.path, 'a.dart')).readAsString(),
          '// formatted\nvar x = 1;\n',
          reason: '写盘后应落 LSP 格式化后的内容',
        );
      } finally {
        await tools.disposeBackgroundTasks();
      }
    });

    test('格式化回写前二次复检：首次复检后外部改写则放弃格式化', () async {
      final client = await startFakeClient();
      DefinitionService.debugRegisterRunningClientForTest(
        DefinitionService.instance.specForExtension('.dart')!,
        tmp.path,
        client,
      );
      final target = File(p.join(tmp.path, 'race.dart'));
      final tools = AgentTools(rootPath: tmp.path);
      AgentTools.debugBeforeFormatCommitForTest = (absPath) async {
        // 模拟 LSP 格式化返回后、原子回写前外部编辑器/进程改写文件。
        await File(absPath).writeAsString('external change\n');
      };
      try {
        final r = await tools.execute('write_file', {
          'path': 'race.dart',
          'content': 'var x = 1;\n',
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(
          await target.readAsString(),
          'external change\n',
          reason: '二次提交期复检发现外部改写时，格式化结果不得覆盖外部内容',
        );
      } finally {
        AgentTools.debugBeforeFormatCommitForTest = null;
        await tools.disposeBackgroundTasks();
      }
    });

    test('Agent edit_file 写盘后同样触发格式化', () async {
      final client = await startFakeClient();
      DefinitionService.debugRegisterRunningClientForTest(
        DefinitionService.instance.specForExtension('.dart')!,
        tmp.path,
        client,
      );
      final target = File(p.join(tmp.path, 'b.dart'));
      await target.writeAsString('var y = 2;\n');
      final tools = AgentTools(rootPath: tmp.path);
      try {
        final r = await tools.execute('edit_file', {
          'path': 'b.dart',
          'oldText': 'var y = 2;',
          'newText': 'var y = 3;',
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(await target.readAsString(), '// formatted\nvar y = 3;\n');
      } finally {
        await tools.disposeBackgroundTasks();
      }
    });

    test('未开 LSP 的语言写盘内容零改写（静默跳过）', () async {
      final tools = AgentTools(rootPath: tmp.path);
      try {
        final r = await tools.execute('write_file', {
          'path': 'c.txt',
          'content': 'plain text\n',
        });
        expect(r.ok, isTrue, reason: r.output);
        expect(
          await File(p.join(tmp.path, 'c.txt')).readAsString(),
          'plain text\n',
          reason: '无 LSP 的语言不得改写内容',
        );
      } finally {
        await tools.disposeBackgroundTasks();
      }
    });
  });

  group('F3 编辑器保存链接线（源码口径）', () {
    test('保存后走 FormatOnSave，且格式化结果回写同一串行写链', () {
      final src = File('lib/ui/code_editor_save.dart').readAsStringSync();
      expect(src.contains('FormatOnSave.applyAfterWrite'), isTrue,
          reason: '保存链必须接线保存即格式化');
      final fmtIdx = src.indexOf('FormatOnSave.applyAfterWrite');
      final chainIdx = src.indexOf('AgentTools.serializeFileWrites');
      expect(chainIdx, greaterThanOrEqualTo(0),
          reason: '原内容落盘仍走统一写链');
      // 格式化回写必须发生在第一次 serializeFileWrites 之后（同一串行链）。
      expect(fmtIdx, greaterThan(chainIdx));
      // 回写仍走串行写链 + restore 关口（无新路径）。
      final secondChain = src.indexOf('AgentTools.serializeFileWrites', chainIdx + 1);
      expect(secondChain, greaterThan(fmtIdx),
          reason: '格式化结果回写必须走同一串行写链');
      expect(src.contains('AgentToolsWriteChains.waitForNoRestoreGate'), isTrue);
      // 缓冲在 format 期间被编辑时放弃格式化结果，不覆盖新输入。
      expect(src.contains('_controller.text == saveText'), isTrue,
          reason: '缓冲变化时不得覆盖用户新输入');
      // 保存路径不得因格式化失败而失败：helper 内部吞异常返回 null。
      final imp = File('lib/ui/code_editor.dart').readAsStringSync();
      expect(imp.contains("import '../lsp/format_on_save.dart';"), isTrue);
    });

    test('Agent 写盘链接线（源码口径）', () {
      final src = File('lib/ai/agent_tools_file_io_write.dart')
          .readAsStringSync();
      expect(src.contains('_formatAfterWrite'), isTrue);
      expect(src.contains('FormatOnSave.applyAfterWrite'), isTrue);
      // write/edit 两条通道都已接线（补丁通道不接线：多文件+自带乐观锁）。
      expect(src.contains('await _writeFileAtomic(file, content);'), isTrue);
      expect(src.contains('await _writeFileAtomic(file, updated);'), isTrue);
      // 既有乐观锁/原子写口径不变（format 回写在同一串行链内）。
      expect(src.contains('_serializeFileWrite'), isTrue);
    });
  });
}