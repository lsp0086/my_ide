// 工作区路径与快照安全回归：回收站路径判定、写侧/补丁回收站门禁、托管目录清理
// 相对路径前置拒绝、快照遍历不 descend 忽略目录、回收站敏感复检、单文件拖拽 512MB 门禁。
// 行为可测项走真实断言，源码结构断言锁定修复点。按功能域从自检回归集归位。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/fs/workspace_fs.dart';

String src(String path) => File(path).readAsStringSync();

void main() {
  group('WorkspaceFs.isTrashRelative', () {
    test('回收站路径判定（相对/绝对/反斜杠/大小写）', () {
      expect(WorkspaceFs.isTrashRelative('.my_ide/trash/x'), isTrue);
      expect(WorkspaceFs.isTrashRelative('/root/proj/.my_ide/trash/a/b'), isTrue);
      expect(WorkspaceFs.isTrashRelative(r'C:\proj\.my_ide\trash\a'), isTrue);
      expect(WorkspaceFs.isTrashRelative('.MY_IDE/TRASH/x'), isTrue);
      expect(WorkspaceFs.isTrashRelative('src/main.dart'), isFalse);
      expect(WorkspaceFs.isTrashRelative('.my_ide/memory.json'), isFalse);
      // 词法子串不得误伤：trash 作为普通目录名不在 .my_ide 下。
      expect(WorkspaceFs.isTrashRelative('docs/my_trash/x'), isFalse);
    });
  });

  group('写侧与快照安全（源码锁定）', () {
    test('写侧复检与补丁 recheck 均拒回收站路径', () {
      final paths = src('lib/ai/agent_tools_paths.dart');
      expect(paths.contains('WorkspaceFs.isTrashRelative(rel)'), isTrue,
          reason: '_recheckWriteTarget 须拒回收站写入');
      final patch = src('lib/ai/agent_tools_file_io_patch.dart');
      expect(patch.contains('WorkspaceFs.isTrashRelative(rel)'), isTrue,
          reason: '补丁 recheckTarget 须拒回收站写入');
    });

    test('托管目录清理相对路径前置拒绝', () {
      final s = src('lib/mcp/mcp_manager_servers.dart');
      expect(s.contains('if (!p.isAbsolute(dir)) return;'), isTrue);
    });

    test('快照遍历跳目录（不 descend 忽略目录）', () {
      final s = src('lib/version/checkpoint_store_capture.dart');
      expect(s.contains('_snapshotSkipDirs.contains('), isTrue,
          reason: '目录名命中即不 descend');
      expect(s.contains('pending = <Directory>[rootDir]'), isTrue,
          reason: '栈式遍历须就位');
      // 旧 recursive 全量枚举代码须删除（注释里的 "recursive:true" 无空格，
      // 不会误命中带空格的真实代码形态）。
      expect(s.contains('.list(recursive: true'), isFalse,
          reason: 'recursive 全量枚举须删除');
    });

    test('回收站敏感复检单次调用', () {
      final s = src('lib/fs/workspace_fs.dart');
      expect(s.contains('final stripped = trashStripOriginalName(lower);'),
          isTrue);
    });

    test('单文件拖拽导入 512MB 门禁', () {
      final wc = src('lib/workspace/workspace_controller_files.dart');
      expect(wc.contains('512 * 1024 * 1024'), isTrue,
          reason: '单文件拖拽导入须 512MB 门禁');
    });
  });
}
