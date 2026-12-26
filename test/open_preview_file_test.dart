import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Dock 图标拖入的两种语义回归：
/// - 拖**文件夹** → 作为项目打开（原有 openNewWindow 链路）；
/// - 拖**文件** → 临时预览，不新开项目窗口、不改项目根、不锁项目，
///   也不因"是否在当前项目内"被拦（区外允许打开成预览标签）。
///
/// 断言用源码口径（原生 openFiles 分发无法在 widget 测试里驱动）。
void main() {
  test('原生按目录/文件分流，文件不进项目链路', () async {
    final swift = await File('macos/Runner/AppDelegate.swift').readAsString();

    expect(
      swift.contains('pendingPreviewPaths'),
      isTrue,
      reason: '启动期拖入的文件要单独排队，不能和目录一起进项目链路',
    );
    expect(
      swift.contains('private func openFilePreview('),
      isTrue,
      reason: '文件必须有独立的预览入口',
    );
    // 目录仍然走 openExternalPath（新窗口承接 = 作为项目打开）。
    expect(
      swift.contains('openExternalPath(path)'),
      isTrue,
      reason: '目录拖入必须保持"作为项目打开"',
    );
    expect(
      swift.contains('invokeMethod("openPreviewFile"'),
      isTrue,
      reason: '运行期文件预览要送到当前 key 窗口，不新开项目窗口',
    );
    // 分流判据是 isDirectory，不能只看 .app 之类扩展名。
    expect(
      swift.contains('isDir.boolValue'),
      isTrue,
      reason: '目录/文件分流必须用 FileManager 的 isDirectory 判定',
    );

    final window = await File('macos/Runner/MainFlutterWindow.swift')
        .readAsString();
    expect(window.contains('pendingPreviewFile'), isTrue);
    expect(window.contains('takePendingPreviewFile'), isTrue);
    final controller = await File(
      'macos/Runner/MainFlutterWindowController.swift',
    ).readAsString();
    expect(
      controller.contains('takePendingPreviewFile'),
      isTrue,
      reason: '同进程新窗口也要应答 take，否则 Dart 首帧取不到会丢预览',
    );
  });

  test('workspace 的预览标签：绕围栏但不改项目根、不写 session', () async {
    final tree = await File('lib/workspace/workspace_controller_tree.dart')
        .readAsString();
    final start = tree.indexOf('void openPreviewFile(String path)');
    expect(start, greaterThan(0), reason: 'workspace 必须提供 openPreviewFile');
    // openFile 现有可选参数 {bool transient = false}，只匹配方法签名前缀。
    final end = tree.indexOf('void openFile(String path', start);
    final body = tree.substring(start, end);

    // 区内降级为普通标签：不能给项目内文件贴"预览"（会被 session 漏记）。
    expect(
      body.contains('openFile(abs)'),
      isTrue,
      reason: '区内文件要降级为普通标签',
    );
    // 区外仍要打开：本入口不得出现围栏 return。
    expect(
      body.contains('_insideAnyRootAfterRealpath(abs)) return'),
      isFalse,
      reason: '预览入口不能沿用"区外直接 return"的围栏逻辑',
    );
    expect(
      body.contains('isPreview: true'),
      isTrue,
      reason: '区外文件必须标记 isPreview',
    );
    // 不持久化：预览标签不该写回会话，否则下次启动会出现幽灵 tab。
    expect(
      body.contains('scheduleSessionPersist'),
      isFalse,
      reason: '预览标签不参与会话持久化',
    );

    // 模型字段 + copyWith 保留（脏标记 copyWith 会重建 tab）。
    final models =
        await File('lib/workspace/workspace_controller_models.dart')
            .readAsString();
    expect(models.contains('this.isPreview = false'), isTrue);
    expect(models.contains('isPreview: isPreview'), isTrue);
  });

  test('预览标签在 UI 上可辨识，且通道齐全', () async {
    final editor = await File('lib/ui/ide_shell_editor.dart').readAsString();
    expect(editor.contains('· 预览'), isTrue, reason: '标签要标出预览身份');
    expect(editor.contains('FontStyle.italic'), isTrue, reason: '预览标签斜体');
    expect(
      editor.contains('临时预览：不在当前项目中'),
      isTrue,
      reason: '悬停要说明它不属于当前项目、关闭不保留',
    );

    final launcher = await File('lib/workspace/window_launcher.dart')
        .readAsString();
    expect(launcher.contains("case 'openPreviewFile':"), isTrue);
    expect(launcher.contains('takePendingPreviewFile'), isTrue);

    final shell = await File('lib/ui/ide_shell.dart').readAsString();
    expect(
      shell.contains('WindowLauncher.onOpenPreviewFile('),
      isTrue,
      reason: 'IdeShell 必须注册预览通道',
    );
    expect(
      shell.contains('_workspace.openPreviewFile(path)'),
      isTrue,
      reason: '预览必须落到 workspace 的新入口',
    );
  });

  test('单实例闸门区分同进程引擎（新窗口不得 exit 掉整个进程）', () async {
    final src = await File('lib/workspace/single_instance.dart').readAsString();
    expect(
      src.contains('_ServeState.servingSelf'),
      isTrue,
      reason: '同进程第二个引擎必须放行：否则新窗口的引擎会把进程带走',
    );
    expect(
      src.contains("socket.write('\$pid"),
      isTrue,
      reason: '监听方要报文自己的 pid，对面才能区分同进程/跨进程',
    );
  });

  test('odoc 事件在 willFinishLaunching 注册（冷启动拖入才能进 pending）', () async {
    final swift = await File('macos/Runner/AppDelegate.swift').readAsString();
    final willIndex = swift.indexOf('override func applicationWillFinishLaunching');
    final didIndex = swift.indexOf('override func applicationDidFinishLaunching');
    final odocIndex = swift.indexOf('#selector(handleOpenDocuments');
    expect(willIndex, greaterThan(0));
    expect(didIndex, greaterThan(willIndex));
    expect(odocIndex, greaterThan(willIndex),
        reason: 'odoc handler 必须在 willFinishLaunching 里注册');
    expect(odocIndex, lessThan(didIndex),
        reason: '不能等到 didFinishLaunching：冷启动的拖入事件会漏');
    final plist = await File('macos/Runner/Info.plist').readAsString();
    expect(
      plist.contains('LSMultipleInstancesProhibited'),
      isTrue,
      reason: '同 bundle 不允许起第二个进程，外部打开事件才会回到已运行实例',
    );
  });
}
