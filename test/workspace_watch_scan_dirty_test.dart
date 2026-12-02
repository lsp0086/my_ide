import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/workspace_controller.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// B8 watch 先过滤后置脏回归：扫描窗口内的忽略路径（.my_ide/.git）与
/// 越界/旧 root 残余事件不得置脏补扫；合法工作区事件仍保留
/// R-WATCH-DIRTY「置脏补跑一轮」语义。
void main() {
  late Directory root;
  late WorkspaceController c;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('ws-watch-b8-');
    c = WorkspaceController();
    await c.openFolder(root.path);
  });

  tearDown(() async {
    c.debugScanningExternalForTest = false;
    await c.closeWorkspace();
    c.dispose();
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  });

  test('扫描期间忽略路径/越界事件不置脏，合法事件仍置脏', () {
    c.debugScanningExternalForTest = true;
    // 1) 越界（旧 root 残余）事件：root 校验先于置脏判定，不得置脏。
    c.debugDeliverWatchEventForTest(
      FileSystemModifyEvent(
        p.join(root.parent.path, 'elsewhere.txt'),
        false,
        true,
      ),
    );
    expect(c.debugWatchDirtyDuringScanForTest, isFalse,
        reason: 'B8：越界/旧 root 残余事件先剔除，不再置脏补扫');
    // 2) .my_ide 自写事件（版本库 checkpoint 落盘常态）：忽略路径不置脏。
    c.debugDeliverWatchEventForTest(
      FileSystemModifyEvent(
        p.join(root.path, '.my_ide', 'versions', 'manifest.json'),
        false,
        true,
      ),
    );
    expect(c.debugWatchDirtyDuringScanForTest, isFalse,
        reason: 'B8：扫描期间自写目录事件不得触发无谓全量补扫');
    // 3) .git 事件同样不置脏。
    c.debugDeliverWatchEventForTest(
      FileSystemModifyEvent(p.join(root.path, '.git', 'index'), false, true),
    );
    expect(c.debugWatchDirtyDuringScanForTest, isFalse);
    // 4) 合法工作区事件在扫描窗口仍置脏（R-WATCH-DIRTY 语义保留）。
    c.debugDeliverWatchEventForTest(
      FileSystemModifyEvent(p.join(root.path, 'a.txt'), false, true),
    );
    expect(c.debugWatchDirtyDuringScanForTest, isTrue,
        reason: '合法事件扫描期间仍置脏，burst 收尾补跑一轮');
  });

  test('非扫描期间合法事件走防抖路径（过滤顺序调整不误伤）', () async {
    // 置脏旗标只在 _scanningExternal 时使用；正常路径应走防抖调度且不置脏。
    c.debugDeliverWatchEventForTest(
      FileSystemModifyEvent(p.join(root.path, 'b.txt'), false, true),
    );
    expect(c.debugWatchDirtyDuringScanForTest, isFalse);
    // 防抖 500ms 后触发 burst（无打开文件 → loadTree 刷树），不抛错即通过。
    await Future<void>.delayed(const Duration(milliseconds: 700));
  });
}
