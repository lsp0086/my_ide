// 规则1 #6 回归：readAllForUi 异步 + 有界读——子 Agent 面板读取不再在
// 主 isolate 做全量同步解压（dir.list()/openRead/readAsString 全异步），
// 单文件大小/文件数超限即跳过并记日志，不抛错、不 OOM。
// 校验标准：
// 1. 千条记录（>1000）下异步读取完整返回且不抛异常；
// 2. 单文件超 8MB 上限被跳过，其余记录完整返回；
// 3. 文件数超 512 上限后只读前 512 个文件；
// 4. 跨会话合并、新→旧、坏文件跳过、空根/不存在目录不抛错。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/subagent_research_store.dart';
import 'package:path/path.dart' as p;

Map<String, dynamic> _recordJson(String spawnId, int startedAtMs,
        {String status = 'ok', String summary = '摘要'}) =>
    {
      'spawnId': spawnId,
      'sessionId': 'sess-x',
      'task': '任务 $spawnId',
      'mode': 'research',
      'files': <String>[],
      'status': status,
      'summary': summary,
      'promptTokens': 1,
      'completionTokens': 1,
      'startedAtMs': startedAtMs,
      'finishedAtMs': startedAtMs + 1,
    };

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('f5-uiread-');
    SubagentResearchStore.debugDropCacheForTest(root.path);
  });

  tearDown(() async {
    SubagentResearchStore.debugDropCacheForTest(root.path);
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  test('readAllForUi：跨会话合并、新→旧、坏文件跳过', () async {
    final store = SubagentResearchStore.forRoot(root.path);
    await store.recordSettled(SubagentResearchRecord(
      spawnId: 'ui-1',
      sessionId: 'sess-a',
      task: '会话 A 任务',
      mode: 'research',
      status: 'ok',
      summary: 'A 摘要',
      startedAtMs: 8000,
    ));
    await store.recordSpawn(SubagentResearchRecord(
      spawnId: 'ui-2',
      sessionId: 'sess-b',
      task: '会话 B 任务',
      startedAtMs: 9000,
    ));
    // 坏文件：目录下放一个非 JSON（应被跳过不抛错）。
    await Directory(p.join(root.path, '.my_ide', 'subagents'))
        .create(recursive: true);
    await File(p.join(root.path, '.my_ide', 'subagents', 'broken.json'))
        .writeAsString('not-json');
    final all = await SubagentResearchStore.readAllForUi(root.path);
    expect(all.length, 2);
    expect(all.first.spawnId, 'ui-2', reason: '新的在前');
    expect(all.last.spawnId, 'ui-1');
    // 空根/不存在目录：空列表不抛错。
    expect(await SubagentResearchStore.readAllForUi(''), isEmpty);
    expect(await SubagentResearchStore.readAllForUi('   '), isEmpty);
    expect(
      await SubagentResearchStore.readAllForUi('/nonexistent-root-x'),
      isEmpty,
    );
  });

  test('千条记录：异步读取完整返回且不抛异常', () async {
    final dir = p.join(root.path, '.my_ide', 'subagents');
    await Directory(dir).create(recursive: true);
    // 12 个会话文件，每文件 100 条，共 1200 条（>1000）。
    var expected = 0;
    for (var s = 0; s < 12; s++) {
      final list = <Map<String, dynamic>>[];
      for (var i = 0; i < 100; i++) {
        final at = s * 1000 + i;
        list.add({
          'spawnId': 'sp-$s-$i',
          'sessionId': 'sess-$s',
          'task': '任务 $s-$i',
          'mode': 'research',
          'files': <String>[],
          'status': 'ok',
          'summary': '摘要 $s-$i',
          'promptTokens': 1,
          'completionTokens': 1,
          'startedAtMs': at,
          'finishedAtMs': at + 1,
        });
        expected++;
      }
      await File(p.join(dir, 'sess-$s.json')).writeAsString(jsonEncode(list));
    }
    final all = await SubagentResearchStore.readAllForUi(root.path);
    expect(all, hasLength(expected), reason: '1200 条记录应完整返回');
    // 新→旧顺序。
    for (var i = 1; i < all.length; i++) {
      expect(all[i - 1].startedAtMs, greaterThanOrEqualTo(all[i].startedAtMs));
    }
    expect(all.first.startedAtMs, 11099);
  });

  test('单文件超 8MB 上限：跳过该文件，其余记录完整返回', () async {
    final dir = p.join(root.path, '.my_ide', 'subagents');
    await Directory(dir).create(recursive: true);
    await File(p.join(dir, 'small.json')).writeAsString(jsonEncode([
      _recordJson('ok-1', 1000),
      _recordJson('ok-2', 1001),
      _recordJson('ok-3', 1002),
    ]));
    // 巨型文件：单文件超 8MB（summary 里塞 9MB）——有界读必须跳过。
    final huge = jsonEncode([
      {
        'spawnId': 'huge-1',
        'sessionId': 'sess-huge',
        'task': '巨型任务',
        'mode': 'research',
        'files': <String>[],
        'status': 'ok',
        'summary': 'x' * (9 * 1024 * 1024),
        'promptTokens': 0,
        'completionTokens': 0,
        'startedAtMs': 9999,
      },
    ]);
    expect(huge.length, greaterThan(SubagentResearchStore.maxUiFileBytes));
    await File(p.join(dir, 'huge.json')).writeAsString(huge);

    final all = await SubagentResearchStore.readAllForUi(root.path);
    expect(
      all.map((r) => r.spawnId).toList(),
      ['ok-3', 'ok-2', 'ok-1'],
      reason: '超限文件被跳过不抛错，其余按新→旧返回',
    );
  });

  test('文件数超 512 上限：只读前 512 个文件', () async {
    final dir = p.join(root.path, '.my_ide', 'subagents');
    await Directory(dir).create(recursive: true);
    for (var i = 0; i < 600; i++) {
      await File(p.join(dir, 'f$i.json'))
          .writeAsString(jsonEncode([_recordJson('sp-$i', i)]));
    }
    final all = await SubagentResearchStore.readAllForUi(root.path);
    expect(all, hasLength(SubagentResearchStore.maxUiFiles),
        reason: '文件数上限外的文件跳过，不多读');
  });
}