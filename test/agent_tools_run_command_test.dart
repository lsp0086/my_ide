// A2/A5 回归：run_command 工作区快照降级与收尾 terminate 吞错。
// A2：快照入降级 try（快照实现内部已吞 IO 错，无法行为注入，走源码口径）；
// A5：命令失败收尾 terminate 抛错属次生错误，必须吞掉不顶掉原错误。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/command_process_manager.dart';

void main() {
  group('A2 工作区快照降级（源码口径）', () {
    test('terminal 快照入 try、空基线降级且失败留痕', () {
      final src = File('lib/ai/agent_tools_terminal.dart').readAsStringSync();
      final fallbackIdx =
          src.indexOf('Map<String, String> before = const {};');
      final snapIdx = src.indexOf('before = await _snapshotWorkspace();');
      expect(fallbackIdx, greaterThan(0), reason: 'A2：空基线降级默认值必须在位');
      expect(snapIdx, greaterThan(fallbackIdx));
      // 快照调用与降级默认值之间必须有 try {：此前快照在 try 外，
      // IO 异常穿透整轮 catch 把单步工具失败折叠成整轮"请求失败"。
      final tryIdx = src.lastIndexOf('try {', snapIdx);
      expect(tryIdx, greaterThan(fallbackIdx),
          reason: 'A2：快照必须位于降级 try 内');
      expect(src.indexOf('catch (e)', snapIdx), greaterThan(snapIdx));
      expect(src.contains('工作区快照失败'), isTrue,
          reason: 'A2：降级必须留 AppLogger warn 可观测');
    });

    test('background 快照入 try、空基线降级且失败留痕', () {
      final src =
          File('lib/ai/agent_tools_background.dart').readAsStringSync();
      final fallbackIdx =
          src.indexOf('Map<String, String> before = const {};');
      final snapIdx = src.indexOf('before = await _snapshotWorkspace();');
      expect(fallbackIdx, greaterThan(0));
      expect(snapIdx, greaterThan(fallbackIdx));
      final tryIdx = src.lastIndexOf('try {', snapIdx);
      expect(tryIdx, greaterThan(fallbackIdx),
          reason: 'A2：后台任务快照必须位于降级 try 内');
      expect(src.indexOf('catch (e)', snapIdx), greaterThan(snapIdx));
      expect(src.contains('工作区快照失败'), isTrue,
          reason: 'A2：降级必须留 AppLogger warn 可观测');
    });
  });

  group('A5 收尾 terminate 抛错不顶掉原错误', () {
    test('命令失败路径 terminate 次生错误被吞，原错误保留在输出', () async {
      final workspace = await Directory.systemTemp.createTemp('a5-term-');
      final boom = _StdioBoomManager();
      addTearDown(() async {
        await boom.dispose();
        try {
          await workspace.delete(recursive: true);
        } catch (_) {}
      });
      final tools = AgentTools(rootPath: workspace.path, processManager: boom);
      // start 成功 → stdout 取流出错（非超时异常）→ 落通用 catch →
      // 收尾 terminate 抛错。修复前次生错误从 catch 内二次抛出顶掉原错误。
      final result = await tools.executeCommand(
        {'command': 'echo whatever', 'timeout': 5},
        sessionId: 'a5-swallow',
        allowShell: true,
      );
      expect(result.ok, isFalse);
      expect(result.output, contains('命令执行失败'),
          reason: 'A5：必须走"命令执行失败"分支：${result.output}');
      expect(result.output, contains('stdout boom'),
          reason: 'A5：原始错误不得丢失：${result.output}');
      expect(result.output, isNot(contains('terminate boom')),
          reason: 'A5：次生 terminate 错误必须被吞：${result.output}');
    });
  });
}

/// stdout 取流即抛错的进程桩：逼 _runCommand 进通用 catch（非超时路径），
/// exitCode 永不完成（无未处理异步错误源）。
class _StdioBoomProcess implements Process {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  int get pid => 424243;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;

  @override
  Stream<List<int>> get stdout => throw StateError('stdout boom');

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  Future<int> get exitCode => Completer<int>().future;
}

/// start 返回 stdout 出错进程、terminate 恒抛错的管理器桩：
/// 复现 A5（catch 分支内 terminate 抛错顶掉原错误）。
class _StdioBoomManager extends CommandProcessManager {
  @override
  Future<Process> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
    bool startNewSession = false,
    String? sessionLabel,
    String sessionId = '',
  }) async {
    return _StdioBoomProcess();
  }

  @override
  Future<void> terminate(
    Process process, {
    Duration gracePeriod = const Duration(seconds: 2),
  }) async {
    throw StateError('terminate boom');
  }
}
