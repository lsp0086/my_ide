import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:path/path.dart' as p;

/// C3 回归：工作区内 file:// 白名单——本地 HTML 可在自研浏览器预览；
/// 区外 file:// 与未开项目场景仍拒绝（fail-closed）。

void main() {
  late Directory root;
  late BrowserService svc;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('browser-file-gate-');
    svc = BrowserService();
  });

  tearDown(() async {
    svc.dispose();
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  test('工作区内 file:// 放行；区外 file:// 拒绝', () async {
    final inner = await File(p.join(root.path, 'index.html'))
        .writeAsString('<html><body>hi</body></html>');
    // 未挂工作区根：file 一律拒绝。
    final noRoot = await svc.gateUrl('file://${inner.path}');
    expect(noRoot, isNotNull, reason: '未打开项目时本地预览不可用');

    // 挂工作区根后：区内放行（gateUrl 返回 null 即通过）。
    svc.workspaceRoot = root.path;
    final inside = await svc.gateUrl('file://${inner.path}');
    expect(inside, isNull, reason: '工作区内 html 应可预览');

    // 区外文件拒绝。
    final outside = await Directory.systemTemp.createTemp('outside-gate-');
    addTearDown(() async {
      try {
        await outside.delete(recursive: true);
      } catch (_) {}
    });
    final outsideFile =
        await File(p.join(outside.path, 'x.html')).writeAsString('x');
    final why = await svc.gateUrl('file://${outsideFile.path}');
    expect(why, isNotNull);
    expect(why, contains('仅支持工作区内文件'));
  });
}
