import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 读取 lib 源码：主文件与同名 `_` 前缀的 part 文件（库拆分后按整库断言）。
Future<String> readLibSource(String relPath) async {
  final base = File('lib/$relPath');
  var out = await base.readAsString();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent.listSync().whereType<File>().where((f) {
    final name = f.uri.pathSegments.last;
    return name.startsWith('${stem}_') && name.endsWith('.dart');
  }).toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += await f.readAsString();
  }
  return out;
}

/// A1：session/prompt 完整轮（分钟级）不得阻塞 stdio 主循环——否则
/// stdin 后续帧（尤其 session/cancel）不被消费，用户取消无效、多会话
/// prompt 互相阻塞。prompt 帧必须预检后后台分派（unawaited），响应帧
/// 仍按 JSON-RPC id 回填。
/// A4：审批决议回填后必须再泵一次队——首个决议触发同步 listener 再入
/// 时去重键尚未摘除，连续第二个无 interruptId 审批会被丢弃并卡到 5
/// 分钟超时拒绝。
void main() {
  test('A1 prompt 帧后台分派、cancel 等控制帧同步处理（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('ai/acp/acp_bridge_runner.dart');
    final loopIdx = src.indexOf('await for (final line in lines)');
    expect(loopIdx, greaterThan(0), reason: 'stdio 主循环存在');
    final loopRegion = src.substring(loopIdx);
    // prompt 预检 + 后台分派。
    expect(
      loopRegion.contains("decoded['method'] == 'session/prompt'"),
      isTrue,
      reason: '主循环须预检 prompt 帧',
    );
    expect(
      loopRegion.contains('unawaited(() async {'),
      isTrue,
      reason: 'prompt 帧后台分派，不阻塞主循环',
    );
    expect(
      loopRegion.contains('promptRequestId'),
      isTrue,
      reason: 'prompt 响应按 id 回填（JSON-RPC 乱序响应）',
    );
    // 控制帧仍走同步 handleLine（cancel/dispose 即时消费）。
    final syncIdx = loopRegion.indexOf('final resp = await server.handleLine(line);');
    expect(syncIdx, greaterThan(0), reason: '非 prompt 帧仍同步处理');
  });

  test('A4 审批决议回填后再泵队（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('ai/acp/acp_bridge_runner.dart');
    final finallyIdx = src.indexOf(
      "_approvalAwaiting.remove('\$sessionId|\$key');",
    );
    expect(finallyIdx, greaterThan(0), reason: '去重键在 finally 摘除');
    final pumpIdx = src.indexOf(
      'unawaited(_onGateChanged(session, sessionId));',
      finallyIdx,
    );
    expect(
      pumpIdx,
      greaterThan(finallyIdx),
      reason: 'finally 摘键后必须主动复检转发后续在途审批',
    );
  });
}