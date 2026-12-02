import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/fs/workspace_fs.dart';
import 'package:path/path.dart' as p;

/// S4-8 迁移：writeText 孤儿 API 已删除（B12——生产零调用，且未来调用方
/// 会绕开写锁/审批/乐观锁）。本文件保留 WorkspaceFs 解析围栏的最小回归：
/// resolveInside 拒绝越界、realpathOf 消别名——原子写语义由
/// AgentTools（apply_patch/write_file）测试覆盖。
void main() {
  late Directory tmp;
  late WorkspaceFs ws;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('wsfs_fence');
    ws = WorkspaceFs(rootPath: tmp.path);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('resolveInside 拒绝工作区外路径', () {
    expect(
      () => ws.resolveInside(p.join(tmp.parent.path, 'outside.txt')),
      throwsA(isA<FsDeniedException>()),
    );
  });

  test('resolveInside 接受区内相对路径并消别名', () {
    final abs = ws.resolveInside('a/b.txt');
    // macOS /tmp 是 /private/tmp 符号链接：以根目录 realpath 为锚比较。
    final rootReal = ws.resolveInside('.');
    expect(abs == rootReal || p.isWithin(rootReal, abs), isTrue);
  });

  test('B8：终点存在但解析失败（链接环）标未解析并 fail-closed 判区外', () {
    if (Platform.isWindows) return;
    // 链接环使 resolveSymbolicLinksSync 必然抛错（ELOOP）——悬空链在
    // Dart 实现下可“解析”到不存在的目标路径不抛错，不构成解析失败。
    final a = Link(p.join(tmp.path, 'loop-a'));
    final b = Link(p.join(tmp.path, 'loop-b'));
    a.createSync(b.path);
    b.createSync(a.path);
    final checked = WorkspaceFs.realpathOfChecked(a.path);
    expect(checked.$2, isFalse,
        reason: '解析失败必须显式标未解析（此前父目录 realpath+basename 拼接标 resolved=true）');
    expect(ws.zoneOf(a.path), FsZone.outside,
        reason: '未解析终点按区外 fail-closed，unresolved 隔离语义生效');
  });
}
