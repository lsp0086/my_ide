import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 「my_ide 关不掉 / 关了还在后台」的回归口径：
/// 退出流程不能有任何一条能把 AppExitResponse 永久挂住或误判为 cancel 的路径。
void main() {
  final src = File('lib/ui/ide_shell.dart').readAsStringSync();

  int at(String needle) {
    final i = src.indexOf(needle);
    expect(i, greaterThan(0), reason: '找不到锚点：$needle');
    return i;
  }

  test('didRequestAppExit 有 6s 整体死线，超时按放行退出', () {
    final i = at('Future<AppExitResponse> didRequestAppExit() async {');
    final seg = src.substring(i, i + 900);
    expect(seg, contains('_runExitFlow().timeout('));
    expect(seg, contains('Duration(seconds: 6)'));
    expect(seg, contains('onTimeout: () => AppExitResponse.exit'));
  });

  test('mounted=false 必须放行，不能 cancel', () {
    final flow = at('Future<AppExitResponse> _runExitFlow() async {');
    final seg = src.substring(flow, flow + 3200);
    final cancelCount = 'AppExitResponse.cancel'.allMatches(seg).length;
    expect(
      cancelCount,
      1,
      reason: '只剩「用户明确取消」一处 cancel；其它分支一律 exit',
    );
    // cancel 必须出现在 mounted 判断之后（即只有确认框显式取消才拦）。
    final mountedIdx = seg.indexOf('if (!mounted) {');
    final cancelIdx = seg.lastIndexOf('AppExitResponse.cancel');
    expect(mountedIdx, greaterThan(0));
    expect(cancelIdx, greaterThan(mountedIdx));
  });

  test('退出刷盘整体 4s 上限，不再逐步串到十几秒', () {
    final flow = at('Future<void> flushForExit() async {');
    final seg = src.substring(flow, flow + 1400);
    expect(seg, contains('Duration(seconds: 4)'));
    expect(
      seg.contains('Future<void> flushForExit()'),
      isTrue,
      reason: 'flushForExit 定义应还在',
    );
  });

  test('确认框返回 null 且对话已结束时放行退出', () {
    final i = at('final exitNow = await _showCodexConfirmDialog(');
    final seg = src.substring(i, i + 900);
    expect(seg, contains('exitNow == null && !_aiRunning'));
  });
}
