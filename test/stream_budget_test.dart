import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/stream_budget.dart';
import 'package:my_ide/ai/usage_ledger.dart';
import 'package:my_ide/diagnostics/app_logger.dart';
import 'package:my_ide/diagnostics/diagnostics_store.dart';
import 'package:my_ide/diagnostics/ide_diagnostic.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('累计字节超限', () {
    final b = StreamBudget(maxTotalBytes: 10);
    b.addBytes(6);
    expect(() => b.addBytes(5), throwsStateError);
  });

  test('默认不再设累计总字节闸（长任务不再被 8MiB 掐死）', () {
    // 默认 maxTotalBytes=0（不限）：连续灌入远超旧 8MiB 的字节不抛错。
    final b = StreamBudget();
    expect(b.maxTotalBytes, 0);
    for (var i = 0; i < 64; i++) {
      b.addBytes(1024 * 1024);
    }
    expect(b.totalBytes, 64 * 1024 * 1024);
    // 其它维度仍各自设限（默认值保持有效）。
    expect(() => b.checkLine(1024 * 1024), throwsStateError);
  });

  test('未换行缓冲超限', () {
    final b = StreamBudget(maxBufferBytes: 8);
    expect(() => b.checkBuffer(9), throwsStateError);
    b.checkBuffer(8);
  });

  test('单行和工具参数超限', () {
    final b = StreamBudget(maxLineBytes: 4, maxToolArgsBytes: 5);
    expect(() => b.checkLine(5), throwsStateError);
    expect(() => b.checkToolArgs(6), throwsStateError);
  });

  test('错误体截断', () {
    final b = StreamBudget(maxErrorBytes: 4);
    expect(b.clipError('abcdef'), 'abcd');
  });

  test('空闲超时流会结束', () async {
    final controller = StreamController<List<int>>();
    final events = <Object>[];
    final sub = withIdleTimeout(
      controller.stream,
      const Duration(milliseconds: 30),
    ).listen(
      events.add,
      onError: events.add,
      onDone: () => events.add('done'),
    );
    controller.add([1]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(events.whereType<TimeoutException>(), isNotEmpty);
    await sub.cancel();
    await controller.close();
  });

  // 首字节宽限：响应头已到、模型还在思考时，不能按"两包间隔"抢判超时。
  test('首包按 firstByte 等，首个字节之后才回到 idle 口径', () async {
    final controller = StreamController<List<int>>();
    final events = <Object>[];
    final sub = withIdleTimeout(
      controller.stream,
      const Duration(milliseconds: 30),
      firstByte: const Duration(milliseconds: 200),
    ).listen(
      events.add,
      onError: events.add,
      onDone: () => events.add('done'),
    );
    // 60ms 时还没有任何数据：idle 已过，但仍在首包宽限内，不得报错。
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(events, isEmpty);
    controller.add([1]);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(events, [
      [1],
    ]);
    // 首字节到达后按 idle(30ms) 计时：不再有新数据即超时并结束。
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final timeouts = events.whereType<TimeoutException>().toList();
    expect(timeouts, isNotEmpty);
    expect('${timeouts.first}', contains('流空闲超时'));
    expect(events.last, 'done');
    await sub.cancel();
    await controller.close();
  });

  test('首包宽限内必报首包超时（文案可识别）', () async {
    final controller = StreamController<List<int>>();
    final events = <Object>[];
    final sub = withIdleTimeout(
      controller.stream,
      const Duration(milliseconds: 200),
      firstByte: const Duration(milliseconds: 30),
    ).listen(
      events.add,
      onError: events.add,
      onDone: () => events.add('done'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final timeouts = events.whereType<TimeoutException>().toList();
    expect(timeouts, isNotEmpty);
    expect('${timeouts.first}', contains('首包超时'));
    expect(events.last, 'done');
    await sub.cancel();
    await controller.close();
  });

  // 原开源对标 R6：日志缓冲
  group('日志缓冲开源对标', () {
    test('内存保留最近条目', () {
      AppLogger.instance.info('t', 'hello');
      AppLogger.instance.warn('t', 'careful');
      AppLogger.instance.error('t', 'boom', StateError('x'));
      final recent = AppLogger.instance.recent;
      expect(recent.length, greaterThanOrEqualTo(3));
      expect(recent.last.level, 'E');
      expect(recent.last.message, 'boom');
    });
  });

  // 原 R14R1：AppLogger pending 有界/切项目隔离
  group('AppLogger pending 有界/切项目隔离', () {
    setUp(() {
      AppLogger.instance.clearForTest();
    });

    tearDown(() async {
      await AppLogger.instance.flush();
      AppLogger.instance.clearForTest();
    });

    test('R1 pending有界：未绑定时2000条不膨胀', () {
      AppLogger.instance.bindProject(null);
      for (var i = 0; i < 2000; i++) {
        AppLogger.instance.info('r1', 'msg-$i');
      }
      expect(AppLogger.instance.pendingLengthForTest(), lessThanOrEqualTo(1000));
      expect(AppLogger.instance.recent.length, lessThanOrEqualTo(500));
    });

    test('R1 切项目不串目录：各回各家', () async {
      final dirA = await Directory.systemTemp.createTemp('log-a-');
      final dirB = await Directory.systemTemp.createTemp('log-b-');
      try {
        AppLogger.instance.bindProject(dirA.path);
        AppLogger.instance.info('r1', 'marker-A-12345');
        AppLogger.instance.bindProject(dirB.path);
        AppLogger.instance.info('r1', 'marker-B-67890');
        await AppLogger.instance.flush();
        final logA = await File('${dirA.path}/.my_ide/logs/app.log').readAsString();
        final logB = await File('${dirB.path}/.my_ide/logs/app.log').readAsString();
        expect(logA, contains('marker-A-12345'));
        expect(logA, isNot(contains('marker-B-67890')));
        expect(logB, contains('marker-B-67890'));
        expect(logB, isNot(contains('marker-A-12345')));
      } finally {
        try {
          await dirA.delete(recursive: true);
        } catch (_) {}
        try {
          await dirB.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('R1 时间戳为产生时刻：落盘不取样晚', () async {
      final before = DateTime.now().subtract(const Duration(seconds: 1));
      final entry = AppLogEntry('I', 'r1', 'ts-check');
      expect(entry.ts.isAfter(before), isTrue);
      final tsJson = entry.toJson()['ts'] as String;
      // 延迟后 toJson 不变：此前每次 toJson 取 now，延迟落盘即错位。
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(entry.toJson()['ts'], tsJson);
      expect(DateTime.parse(tsJson).difference(DateTime.now()).inSeconds.abs(),
          lessThan(5));
    });
  });

  // 原 R15R9：diagnostics 版本键
  group('diagnostics 版本键', () {
    test('R15R9 clearFile同步清版本键', () {
      final store = DiagnosticsStore();
      store.bumpContentVersion('a.dart');
      store.setForFileSource(
        path: 'a.dart',
        source: 'test',
        diagnostics: const [
          IdeDiagnostic(
            filePath: 'a.dart',
            startLine: 0,
            startChar: 0,
            endLine: 0,
            endChar: 1,
            severity: DiagnosticSeverity.error,
            message: 'e',
            source: 'test',
          ),
        ],
      );
      expect(store.contentVersionOf('a.dart'), 1);
      store.clearFile('a.dart');
      expect(store.contentVersionOf('a.dart'), 0);
      expect(store.diagnosticsOf('a.dart'), isEmpty);
      store.dispose();
    });

    test('R15R9 clearAll同步清版本键', () {
      final store = DiagnosticsStore();
      store.bumpContentVersion('b.dart');
      store.clearAll();
      // 空表时 clearAll 早返：先放一条再清验证版本键清空。
      store.bumpContentVersion('b.dart');
      store.setForFileSource(
        path: 'b.dart',
        source: 'test',
        diagnostics: const [
          IdeDiagnostic(
            filePath: 'b.dart',
            startLine: 0,
            startChar: 0,
            endLine: 0,
            endChar: 1,
            severity: DiagnosticSeverity.error,
            message: 'e',
            source: 'test',
          ),
        ],
      );
      store.clearAll();
      expect(store.contentVersionOf('b.dart'), 0);
      store.dispose();
    });
  });

  test('用量账本按日聚合', () {
    final ledger = UsageLedger();
    ledger.record(promptTokens: 100, completionTokens: 50, pricePer1K: 1.0);
    ledger.record(promptTokens: 100, completionTokens: 50, pricePer1K: 1.0);
    expect(ledger.totalTokens, 300);
    expect(ledger.totalCost, closeTo(0.3, 1e-9));
    expect(UsageLedger.dayKey(DateTime(2026, 1, 2)), '2026-01-02');
    // 复现：负值记账此前污染累计致费用为负，毒账本读入绕过熔断。
    ledger.record(promptTokens: -10, completionTokens: -5, pricePer1K: 1.0);
    expect(ledger.totalTokens, 300);
    // 毒单价同样钳制：负/NaN 单价此前直通致费用为负绕过日熔断。
    ledger.record(promptTokens: 100, completionTokens: 0, pricePer1K: -2.0);
    ledger.record(
      promptTokens: 100,
      completionTokens: 0,
      pricePer1K: double.nan,
    );
    expect(ledger.totalCost, closeTo(0.3, 1e-9));
    final poisoned = UsageDayEntry.fromJson({
      'day': '2026-01-02',
      'promptTokens': -100,
      'completionTokens': -50,
      'cost': -1.0,
    });
    expect(poisoned.promptTokens, 0);
    expect(poisoned.cost, 0.0);
  });

  test('R6-2 NaN/Infinity不断熔断判定', () {
    // 复现：prefs字符串"NaN"直返致熔断永久关闭；账本Infinity致永久熔断。
    // 修复：非有限值一律按不限处理。
    expect(UsageLedger.dayCostExceededForTest(double.nan, 5), isFalse);
    expect(UsageLedger.dayCostExceededForTest(5, double.nan), isFalse);
    expect(
      UsageLedger.dayCostExceededForTest(double.infinity, 5),
      isFalse,
    );
    expect(
      UsageDayEntry.fromJson({'day': 'd', 'cost': double.infinity}).cost,
      0.0,
    );
  });

  test('R8-01 日费用熔断判定', () {
    expect(UsageLedger.dayCostExceededForTest(5, 0), isFalse);
    expect(UsageLedger.dayCostExceededForTest(5, -1), isFalse);
    expect(UsageLedger.dayCostExceededForTest(4.9, 5), isFalse);
    expect(UsageLedger.dayCostExceededForTest(5, 5), isTrue);
    expect(UsageLedger.dayCostExceededForTest(6, 5), isTrue);
  });

  test('R6-2 日费用上限NaN字符串读0不断熔断', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('agentDayCostLimit', 'NaN');
    expect(await UsageLedger.loadDayCostLimit(), 0);
    await prefs.setString('agentDayCostLimit', 'Infinity');
    expect(await UsageLedger.loadDayCostLimit(), 0);
  });

  test('日费用上限double与字符串双读', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('agentDayCostLimit', 7.5);
    expect(await UsageLedger.loadDayCostLimit(), 7.5);
    await prefs.remove('agentDayCostLimit');
    await prefs.setString('agentDayCostLimit', '8.5');
    expect(await UsageLedger.loadDayCostLimit(), 8.5);
    await prefs.remove('agentDayCostLimit');
    expect(await UsageLedger.loadDayCostLimit(), 0);
  });

  test('R7: 记账链一次失败不毒化后续记账', () async {
    // 复现：_saveQueue 链上某次回调抛错后链变 error，后续所有 then 跳过，
    // 用量静默全丢。修复后失败只影响当次，后续照常落盘。
    SharedPreferences.setMockInitialValues({});
    UsageLedger.poisonQueueForTest(StateError('injected'));
    await UsageLedger.recordAndSave(
      promptTokens: 100,
      completionTokens: 0,
      pricePer1K: 1.0,
      provider: 'p',
      model: 'm',
    );
    final loaded = await UsageLedger.load();
    expect(loaded.totalPrompt, 100);
    await UsageLedger.recordAndSave(
      promptTokens: 50,
      completionTokens: 0,
      pricePer1K: 1.0,
      provider: 'p',
      model: 'm',
    );
    final loaded2 = await UsageLedger.load();
    expect(loaded2.totalPrompt, 150);
  });

  test('A1: 写盘抛错调用方收到错误且镜像future无未处理异常', () async {
    // 复现：recordAndSave 的 whenComplete 镜像复制了写盘错误通道且无人
    // 监听，write 抛错即 Zone 级未处理异常（flutter_test 直挂）。修复后
    // 镜像链尾 catchError 消音，业务错误仍由调用方 await next 感知。
    SharedPreferences.setMockInitialValues({});
    UsageLedger.debugLedgerWriteHookForTest = () =>
        throw StateError('injected disk full');
    try {
      await expectLater(
        UsageLedger.recordAndSave(
          promptTokens: 10,
          completionTokens: 0,
          pricePer1K: 1.0,
          provider: 'p',
          model: 'm',
        ),
        throwsStateError,
      );
    } finally {
      UsageLedger.debugLedgerWriteHookForTest = null;
    }
    // 链尾复位正常：失败后继续记账照常落盘，不被毒化。
    await UsageLedger.recordAndSave(
      promptTokens: 5,
      completionTokens: 0,
      pricePer1K: 1.0,
      provider: 'p',
      model: 'm',
    );
    final loaded = await UsageLedger.load();
    expect(loaded.totalPrompt, 5);
  });

  group('用量账本 Infinity 容错', () {
    test('prefs 写 1e400 后 load 不清空其余日期且该条钳 0', () async {
      // 毒化串按字面写入（jsonDecode 后 1e400 → double.infinity，
      // jsonEncode 无法编码 Infinity，故不构造 Map 再编码）。
      SharedPreferences.setMockInitialValues({
        'usageLedger': '{"days":{'
            '"2026-10-01":{"day":"2026-10-01","promptTokens":100,'
            '"completionTokens":50,"cost":0.5},'
            '"2026-10-02":{"day":"2026-10-02","promptTokens":1e400,'
            '"completionTokens":20,"cost":0.2}}}',
      });
      final ledger = await UsageLedger.load();
      expect(ledger.day('2026-10-01')?.promptTokens, 100,
          reason: '历史日期不得被 Infinity 拖垮整本清空');
      final bad = ledger.day('2026-10-02');
      expect(bad, isNotNull);
      expect(bad!.promptTokens, 0, reason: '非有限值钳 0');
      expect(bad.completionTokens, 20);
    });

    test('UsageModelEntry 同口径：Infinity token 钳 0', () {
      final e = UsageModelEntry.fromJson({
        'provider': 'p',
        'model': 'm',
        'promptTokens': double.infinity,
      });
      expect(e.promptTokens, 0);
    });

    test('毒单价 Infinity/NaN 落 cost 为 0 且 recordAndSave 不抛', () async {
      SharedPreferences.setMockInitialValues({});
      final ledger = UsageLedger();
      ledger.record(
        promptTokens: 1000,
        completionTokens: 1000,
        pricePer1K: double.infinity,
      );
      ledger.record(
        promptTokens: 1000,
        completionTokens: 1000,
        pricePer1K: double.nan,
      );
      expect(ledger.totalCost, 0.0);
      // 累计写入钳制后仍有限：日熔断可正常触发判定。
      expect(
        UsageLedger.dayCostExceededForTest(ledger.totalCost, 5),
        isFalse,
      );
      await UsageLedger.recordAndSave(
        promptTokens: 100,
        completionTokens: 0,
        pricePer1K: double.infinity,
        provider: 'p',
        model: 'm',
      );
      final loaded = await UsageLedger.load();
      expect(loaded.totalCost.isFinite, isTrue);
      expect(loaded.totalCost, 0.0);
    });
  });
}
