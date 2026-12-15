// A8：_planPatch delete 分支探测失败 fail-open 回归——delete 分支此前
// catch(_){} 吞掉 length() 探测异常后继续读，IO/权限故障即静默 fail-open；
// 同族 agent_tools_file_io_write 与本文件提交期均显式拒绝。修复后同口径
// 返回 _PatchPlan.fail('$rel 大小探测失败…')。本文件锁定：探测抛错时
// delete 补丁被拒且原文件保持不动。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:path/path.dart' as p;

void main() {
  group('A8 apply_patch delete 探测失败', () {
    late Directory workspace;
    late AgentTools tools;

    setUp(() async {
      workspace = await Directory.systemTemp.createTemp('a8-del-');
      tools = AgentTools(rootPath: workspace.path);
      await File(p.join(workspace.path, 'a.txt')).writeAsString('aaa');
    });

    tearDown(() async {
      AgentTools.debugFileLengthProbeForTest = null;
      try {
        if (await workspace.exists()) await workspace.delete(recursive: true);
      } catch (_) {}
    });

    test('length() 抛错的 delete 分支被拒，原文件不删', () async {
      AgentTools.debugFileLengthProbeForTest = (file) async {
        throw const FileSystemException('probe boom', '/x');
      };
      final r = await tools.execute('apply_patch', {
        'patches': [
          {'path': 'a.txt', 'delete': true},
        ],
      });
      expect(r.ok, isFalse,
          reason: 'A8 修复前 catch(_){} 吞错后继续读，delete fail-open');
      expect(r.output, contains('大小探测失败'));
      expect(r.output, contains('a.txt'));
      expect(await File(p.join(workspace.path, 'a.txt')).exists(), isTrue,
          reason: '探测失败不得删除原文件');
      expect(await File(p.join(workspace.path, 'a.txt')).readAsString(), 'aaa');
    });

    test('探测正常时 delete 仍可成功（不误伤）', () async {
      final r = await tools.execute('apply_patch', {
        'patches': [
          {'path': 'a.txt', 'delete': true},
        ],
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(await File(p.join(workspace.path, 'a.txt')).exists(), isFalse);
    });
  });
}