import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// F2 回归：启动批量 connect 的并发闸。
/// N 个 enabled server 同时冷启动（npx/uvx 各起 node/python 进程）会形成
/// 尖峰。修复：manager 启动循环经信号量（上限 4）逐个 connect。
/// 校验：多 server 启动断言并发连接数 ≤ 信号量（以 stdio 进程工厂的
/// 并发调用计数为探针——hang 住的假进程让连接保持 in-flight）。
class _HangProcess implements Process {
  _HangProcess(this._pid);

  final int _pid;
  final _exit = Completer<int>();
  final _stdout = StreamController<List<int>>();
  final _stderr = StreamController<List<int>>();
  late final _Sink _stdin = _Sink();

  @override
  Stream<List<int>> get stdout => _stdout.stream;
  @override
  Stream<List<int>> get stderr => _stderr.stream;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  int get pid => _pid;
  @override
  IOSink get stdin => _stdin;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exit.isCompleted) _exit.complete(-9);
    return true;
  }
}

class _Sink implements IOSink {
  @override
  void writeln([Object? obj = '']) {}
  @override
  Future<void> flush() async {}
  @override
  Encoding get encoding => utf8;
  @override
  set encoding(Encoding value) {}
  @override
  void write(Object? obj) {}
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) {}
  @override
  void writeCharCode(int charCode) {}
  @override
  void add(List<int> data) {}
  @override
  void addError(Object error, [StackTrace? stackTrace]) {}
  @override
  Future<void> addStream(Stream<List<int>> stream) async {}
  @override
  Future<void> close() async {}
  @override
  Future<void> get done => Future<void>.value();
}

void main() {
  group('F2 启动连接并发闸（上限 4）', () {
    final manager = McpManager.instance;
    var spawns = 0;
    var inFlight = 0;
    var peak = 0;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      spawns = 0;
      inFlight = 0;
      peak = 0;
      // 清理既有 server（单例 manager 跨用例隔离）。
      for (final s in List<McpServerConfig>.from(manager.servers)) {
        await manager.remove(s.id);
      }
      // hang 住的假进程：连接停在 initialize（in-flight），工厂调用即"启动一次连接"。
      McpSession.processFactoryForTest = (command, args) async {
        spawns++;
        inFlight++;
        if (inFlight > peak) peak = inFlight;
        return _HangProcess(1000 + spawns);
      };
    });

    tearDown(() async {
      McpSession.processFactoryForTest = null;
      for (final s in List<McpServerConfig>.from(manager.servers)) {
        await manager.remove(s.id);
      }
    });

    test('8 个 enabled server 启动：并发连接数不超过 4', () async {
      const total = 8;
      for (var i = 0; i < total; i++) {
        await manager.upsert(McpServerConfig(
          id: 'f2-srv-$i',
          name: 'f2-srv-$i',
          command: 'npx',
          args: ['-y', 'srv-$i@1.0.0'],
        ));
      }
      // 启动加载（内部对 enabled server 逐个 connect；不经信号量的历史
      // 行为会让 8 个连接同时 in-flight）。forceDisabled=false = 正常启动
      // 路径（restore 注入才默认强制禁用，见 F3）。
      await manager.reloadFromStore(forceDisabled: false);
      // 观察窗口：填满信号量槽位（connect 前有 prefs 写等 await 前置，慢盘上
      // 需要更久才到达进程启动点）。
      for (var i = 0; i < 120; i++) {
        if (spawns >= 4) break;
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(peak, lessThanOrEqualTo(4),
          reason: '启动连接并发必须 ≤ 4（信号量）；实际峰值=$peak 次数=$spawns');
      expect(spawns, greaterThanOrEqualTo(1), reason: '启动应真正发起连接');
    });
  });
}