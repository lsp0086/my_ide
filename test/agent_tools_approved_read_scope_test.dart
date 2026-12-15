// A9：executeApprovedRead 死分支回归——search_text/git_status/git_diff/
// git_preflight/default 分支此前列在 switch 中，但 _approvedReadSupported
// 仅 read_file/list_files 为 true（tool_registry.dart），区外读取只会把
// 这两个工具送入本方法，其余分支永不可达。修复后删除不可达分支、保留
// default 兜底。本文件锁定：支持口径仍只有 read_file/list_files；非支持
// 工具一律落 default 拒绝（search_text 区外全文扫不被放行）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:path/path.dart' as p;

void main() {
  group('A9 executeApprovedRead 支持口径', () {
    late Directory root;
    late AgentTools tools;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('a9-apprread-');
      tools = AgentTools(rootPath: root.path);
      await File(p.join(root.path, 'a.txt')).writeAsString('inside');
    });

    tearDown(() async {
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('_approvedReadSupported 仅 read_file/list_files', () {
      expect(ToolRegistry.approvedReadSupportedForTest('read_file'), isTrue);
      expect(ToolRegistry.approvedReadSupportedForTest('list_files'), isTrue);
      for (final t in const [
        'search_text',
        'git_status',
        'git_diff',
        'git_preflight',
        'get_diagnostics',
        'lsp_hover',
      ]) {
        expect(ToolRegistry.approvedReadSupportedForTest(t), isFalse,
            reason: '$t 不得进入区外审批读白名单');
      }
    });

    test('非支持工具走 default 拒绝（search_text 区外全文扫不放行）', () async {
      final outside = await Directory.systemTemp.createTemp('a9-out-');
      try {
        final r = await tools.executeApprovedRead(
          'search_text',
          {'query': 'x', 'path': outside.path},
        );
        expect(r.ok, isFalse);
        expect(r.output, contains('仅支持 read_file / list_files'),
            reason: 'A9 修复后 default 兜底拒绝即为实际生效分支');
      } finally {
        try {
          if (await outside.exists()) await outside.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('read_file/list_files 审批后读取口径不变（不弱化）', () async {
      final read = await tools.executeApprovedRead('read_file', {'path': 'a.txt'});
      expect(read.ok, isTrue, reason: read.output);
      expect(read.output, contains('inside'));
      // list_files 审批读既有口径：仅区外单文件 stat（目录枚举拒绝）。
      final outside = await Directory.systemTemp.createTemp('a9-list-');
      try {
        final outsideFile = File(p.join(outside.path, 'one.txt'));
        await outsideFile.writeAsString('12345');
        final list =
            await tools.executeApprovedRead('list_files', {'path': outsideFile.path});
        expect(list.ok, isTrue, reason: list.output);
        expect(list.output, contains('5 字节'));
      } finally {
        try {
          if (await outside.exists()) await outside.delete(recursive: true);
        } catch (_) {}
      }
    });
  });
}