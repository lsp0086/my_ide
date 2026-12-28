import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart' show sameFileIdentity;
import 'support/safe_delete.dart';

/// 规则1 #11：同文件身份判定按文件系统真实身份
/// （FileSystemEntity.identical，系统层 inode/file index 比对），不再按
/// 平台整体小写化归一——case-sensitive 卷上 a.dart/A.dart 是两个文件
///（旧实现误判同文件，合法补丁被误拒）；case-insensitive 卷仍判同
///（保留 R3-05 防同补丁双 op 互盖的保护）。
void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('samefile_identity');
  });

  tearDown(() {
    safeDeleteDirSync(dir);
  });

  /// 探测当前卷的 case 敏感性：写两个仅大小写不同的文件，同一条 inode
  /// 即 case-insensitive 卷。
  Future<bool> volumeCaseInsensitive() async {
    final lower = File('${dir.path}/probe.file');
    final upper = File('${dir.path}/PROBE.file');
    lower.writeAsStringSync('x');
    upper.writeAsStringSync('y');
    return FileSystemEntity.identical(lower.path, upper.path);
  }

  test('大小写别名按卷真实 case 敏感性定性：case-insensitive 判同，'
      'case-sensitive 判不同', () async {
    final insensitive = await volumeCaseInsensitive();
    final a = File('${dir.path}/alias.file');
    a.writeAsStringSync('a');
    final upper = File('${dir.path}/ALIAS.file');
    if (!insensitive) {
      upper.writeAsStringSync('b'); // case-sensitive 卷：确是第二个文件
    } else {
      upper.writeAsStringSync('a'); // 同一文件的别名写
    }
    expect(
      await sameFileIdentity(a.path, upper.path),
      insensitive,
      reason: insensitive ? 'case-insensitive 卷应判同一文件' : 'case-sensitive 卷应判不同文件',
    );
  });

  test('名字确实不同的两个文件恒判不同', () async {
    File('${dir.path}/a.dart').writeAsStringSync('a');
    File('${dir.path}/c.dart').writeAsStringSync('c');
    expect(
      await sameFileIdentity('${dir.path}/a.dart', '${dir.path}/c.dart'),
      isFalse,
    );
  });

  test('同一文件的不同路径写法判同（归一化）', () async {
    final f = File('${dir.path}/b.dart');
    f.writeAsStringSync('b');
    expect(
      await sameFileIdentity(f.path, '${dir.path}/./b.dart'),
      isTrue,
    );
    expect(
      await sameFileIdentity(f.path, '${dir.path}/sub/../b.dart'),
      isTrue,
    );
  });

  test('一存一不存在不可能是同一文件；两路都不存在亦不判同', () async {
    final f = File('${dir.path}/exists.dart');
    f.writeAsStringSync('e');
    expect(
      await sameFileIdentity(f.path, '${dir.path}/gone.dart'),
      isFalse,
    );
    expect(
      await sameFileIdentity('${dir.path}/n1.dart', '${dir.path}/n2.dart'),
      isFalse,
      reason: 'create 场景两路都不存在：无法证同即不判同（fail-closed）',
    );
  });
}