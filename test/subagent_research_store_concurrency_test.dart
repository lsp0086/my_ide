// 规则1 #9 回归：并发 recordSpawn/recordSettled 不再双读盘互相覆写
// （loadSession 单飞 + 同会话写路径串行），settlement 不丢记录。
// 校验标准：
// 1. 并发 recordSpawn + recordSettled（同会话不同 spawnId）：
//    最终快照两条记录都在（旧实现后写的新 list 丢先写记录）；
// 2. 并发 recordSpawn + recordSettled（同 spawnId）：upsert 为一条，
//    settlement（status/summary/finishedAtMs）不丢；
// 3. 写路径进行中并发 loadSession：不覆写已写入内存的记录；
// 4. 并发 loadSession 多次：单飞共享一次加载，记录不重复不丢失；
// 5. 并发写后重启（新实例）加载：落盘记录齐全。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/subagent_research_store.dart';

SubagentResearchRecord _spawn(String spawnId, String sessionId, int at) =>
    SubagentResearchRecord(
      spawnId: spawnId,
      sessionId: sessionId,
      task: '任务 $spawnId',
      mode: 'research',
      files: const [],
      startedAtMs: at,
    );

SubagentResearchRecord _settled(
  String spawnId,
  String sessionId,
  int at, {
  String status = 'ok',
  String summary = '结论：已确认',
}) =>
    SubagentResearchRecord(
      spawnId: spawnId,
      sessionId: sessionId,
      task: '任务 $spawnId',
      mode: 'research',
      files: const [],
      status: status,
      summary: summary,
      promptTokens: 10,
      completionTokens: 4,
      startedAtMs: at,
      finishedAtMs: at + 50,
    );

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('f5-conc-');
    SubagentResearchStore.debugDropCacheForTest(root.path);
  });

  tearDown(() async {
    SubagentResearchStore.debugDropCacheForTest(root.path);
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  test('并发 recordSpawn + recordSettled（同会话不同 spawnId）：两条记录都在', () async {
    final store = SubagentResearchStore.forRoot(root.path);
    await Future.wait([
      store.recordSpawn(_spawn('sp-A', 'sess-x', 1000)),
      store.recordSettled(_settled('sp-B', 'sess-x', 2000)),
    ]);
    final recs = store.recordsOf('sess-x');
    expect(recs, hasLength(2), reason: '并发双跑不得互相覆写丢记录');
    expect(recs.firstWhere((r) => r.spawnId == 'sp-A').status, 'running');
    final settled = recs.firstWhere((r) => r.spawnId == 'sp-B');
    expect(settled.status, 'ok');
    expect(settled.summary, contains('结论'));
    expect(settled.finishedAtMs, isNotNull);
  });

  test('并发 recordSpawn + recordSettled（同 spawnId）：upsert 一条且不丢结算', () async {
    final store = SubagentResearchStore.forRoot(root.path);
    await Future.wait([
      store.recordSpawn(_spawn('sp-1', 'sess-y', 3000)),
      store.recordSettled(_settled('sp-1', 'sess-y', 99999)),
    ]);
    final recs = store.recordsOf('sess-y');
    expect(recs, hasLength(1));
    expect(recs.single.status, 'ok');
    expect(recs.single.summary, contains('结论'));
    expect(recs.single.finishedAtMs, isNotNull);
    expect(recs.single.startedAtMs, 3000, reason: 'startedAtMs 沿用 running 记录');
  });

  test('并发两个 recordSpawn（不同 spawnId）：两条 running 都在', () async {
    final store = SubagentResearchStore.forRoot(root.path);
    await Future.wait([
      store.recordSpawn(_spawn('sp-p', 'sess-z', 4000)),
      store.recordSpawn(_spawn('sp-q', 'sess-z', 4001)),
    ]);
    final recs = store.recordsOf('sess-z');
    expect(recs, hasLength(2));
    expect(recs.every((r) => r.status == 'running'), isTrue);
  });

  test('写路径进行中并发 loadSession：不覆写已写入内存的记录', () async {
    final store = SubagentResearchStore.forRoot(root.path);
    // 先落一条 running，然后在写 settle 的在途期间并发 loadSession——
    // 旧实现中两者各自读盘，后到者用新 list 覆写先写记录。
    await store.recordSpawn(_spawn('sp-r', 'sess-w', 5000));
    await Future.wait([
      store.recordSettled(_settled('sp-s', 'sess-w', 5001)),
      store.loadSession('sess-w'),
      store.loadSession('sess-w'),
    ]);
    final recs = store.recordsOf('sess-w');
    expect(recs, hasLength(2), reason: '加载不得覆写内存中的记录');
    expect(recs.any((r) => r.spawnId == 'sp-r' && r.status == 'running'), isTrue);
    expect(recs.any((r) => r.spawnId == 'sp-s' && r.status == 'ok'), isTrue);
  });

  test('并发 loadSession 多次：单飞共享一次加载，记录不重复不丢失', () async {
    final writer = SubagentResearchStore.forRoot(root.path);
    for (var i = 0; i < 3; i++) {
      await writer.recordSettled(_settled('sp-d$i', 'sess-d', 6000 + i));
    }
    // 重启等价：丢缓存 + 新实例，然后并发五次 loadSession。
    SubagentResearchStore.debugDropCacheForTest(root.path);
    final reader = SubagentResearchStore.forRoot(root.path);
    await Future.wait([
      reader.loadSession('sess-d'),
      reader.loadSession('sess-d'),
      reader.loadSession('sess-d'),
      reader.loadSession('sess-d'),
      reader.loadSession('sess-d'),
    ]);
    expect(reader.recordsOf('sess-d'), hasLength(3));
  });

  test('并发写后重启（新实例）加载：落盘记录齐全', () async {
    final store = SubagentResearchStore.forRoot(root.path);
    await Future.wait([
      store.recordSpawn(_spawn('sp-A', 'sess-restart', 7000)),
      store.recordSettled(_settled('sp-B', 'sess-restart', 7100)),
      store.recordSettled(_settled('sp-C', 'sess-restart', 7200)),
    ]);
    SubagentResearchStore.debugDropCacheForTest(root.path);
    final store2 = SubagentResearchStore.forRoot(root.path);
    await store2.loadSession('sess-restart');
    final recs = store2.recordsOf('sess-restart');
    expect(recs, hasLength(3), reason: '串行写后落盘齐全，重启可查');
    expect(recs.where((r) => r.spawnId == 'sp-B').single.status, 'ok');
  });
}