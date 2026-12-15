// B9 MemoryStore 告警文案与行为一致回归：
// memory.json 顶层不是数组时，日志此前写"按空记忆处理"，实际代码 return
// 前并未清空 _entries（沿用内存态）——文案与行为相反。修复为"按损坏跳过
// 读取，沿用内存态"，测试锁文案 + 行为一致性（内存态不被清空）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/memory_store.dart';
import 'package:my_ide/diagnostics/app_logger.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('memory-corrupt-');
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  File memoryFile() => File(p.join(dir.path, '.my_ide', 'memory.json'));

  test('B9 顶层非数组：文案改为"按损坏跳过读取，沿用内存态"且内存态保留',
      () async {
    // 先用好盘落一条内存条目，再把盘换成坏内容（顶层是对象而非数组）。
    final store = await MemoryStore.init(rootPath: dir.path);
    final kept = await store.add(content: '沿用内存态的既有条目');
    expect(kept, isNotNull);
    expect(store.list(), hasLength(1));
    await memoryFile().writeAsString(jsonEncode({'a': 1}));
    AppLogger.instance.clearForTest();
    // 显式 reload 触发读盘：顶层非数组 → warn + 沿用内存态。
    await store.reload();
    final warns = AppLogger.instance.recent
        .where((e) => e.message.contains('memory.json 顶层不是数组'))
        .map((e) => e.message)
        .toList();
    expect(warns, isNotEmpty, reason: 'B9：必须 warn 可观测');
    expect(
      warns.last,
      contains('按损坏跳过读取，沿用内存态'),
      reason: 'B9：文案必须与行为一致（不清空内存态）',
    );
    expect(warns.last, isNot(contains('按空记忆处理')),
        reason: 'B9：与行为相反的旧文案不得残留');
    // 行为一致性：内存条目仍在（未被当空记忆清空）。
    expect(store.list(), hasLength(1));
    expect(store.list().first.id, kept!.id);
  });

  test('B9 源码口径：坏盘分支注释说明 return 前未清空', () {
    final src = File('lib/ai/memory_store.dart').readAsStringSync();
    expect(
      src.contains('memory.json 顶层不是数组，按损坏跳过读取，沿用内存态'),
      isTrue,
      reason: 'B9：文案替换必须落在读盘分支',
    );
    expect(src.contains('按损坏跳过读取'), isTrue);
    expect(src.contains('按空记忆处理'), isFalse,
        reason: 'B9：旧文案全库清除');
  });
}