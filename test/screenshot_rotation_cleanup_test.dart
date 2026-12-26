import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:path/path.dart' as p;

void main() {
  test('截图轮转不被 2000+ 非截图噪声文件阻塞', () async {
    final dir = await Directory.systemTemp.createTemp('shot_rotation_');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    // 超过旧枚举上限 2000 的外部噪声文件，且排在截图文件之前。
    for (var i = 0; i < 2001; i++) {
      final f = File(p.join(dir.path, 'noise-$i.tmp'));
      await f.writeAsBytes(const [0]);
    }
    for (var i = 0; i < 25; i++) {
      final name =
          'shot-20260101000000-${i.toString().padLeft(3, '0')}-test.jpg';
      await File(p.join(dir.path, name)).writeAsBytes(const [1, 2, 3]);
    }

    await rotateBrowserScreenshotDirectory(dir);

    final entries = dir.listSync();
    final shots = entries
        .whereType<File>()
        .where((f) => p.basename(f.path).startsWith('shot-'))
        .toList();
    final noise = entries
        .whereType<File>()
        .where((f) => p.basename(f.path).startsWith('noise-'))
        .length;

    expect(noise, 2001, reason: '轮转只删除旧截图，不清理外部噪声文件');
    expect(shots.length, lessThanOrEqualTo(20),
        reason: '噪声占满旧枚举额度时，旧截图仍必须被轮转到保留上限内');
    expect(shots.length, 20);
  });
}
