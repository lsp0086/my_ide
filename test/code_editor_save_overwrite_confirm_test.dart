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

/// 保存链覆盖确认清理顺序：确认弹窗 await 间隙用户可能切走文件
/// （didUpdateWidget 换 path 复用同一 pane），清理必须锚定入口快照
/// pathAtStart 且推迟到 path 复检之后执行——否则新路径的 pending 确认
/// 被误清（下次直接覆盖磁盘，违背上次"保留本地"承诺），旧路径标记
/// 残留重复弹窗。
void main() {
  test('D4 覆盖确认清理锚定 pathAtStart 且在 path 复检之后（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('ui/code_editor.dart');

    // 限定断言域为 save() 函数体（从入口到下一个成员声明前）。
    final saveStart = src.indexOf('Future<bool> save() async {');
    expect(saveStart, greaterThan(0), reason: 'save() 入口存在');
    final saveEnd = src.indexOf('void requestFocus()', saveStart);
    expect(saveEnd, greaterThan(saveStart), reason: 'save() 边界可定位');
    final saveRegion = src.substring(saveStart, saveEnd);

    // 旧形态（复检前按 widget.path 清理）不得回归。
    expect(
      saveRegion.contains('clearOverwriteConfirm(widget.path);'),
      isFalse,
      reason: '不得在复检前按当前 widget.path 清理（会误清新路径 pending 确认）',
    );

    // 新形态：锚定入口快照 pathAtStart。
    final anchoredIdx = saveRegion.indexOf('clearOverwriteConfirm(pathAtStart)');
    expect(
      anchoredIdx,
      greaterThan(0),
      reason: '清理必须锚定入口快照 pathAtStart',
    );

    // 顺序：清理发生在 path 复检（widget.path != pathAtStart）之后。
    final recheckIdx = saveRegion.indexOf(
      'widget.path != pathAtStart) return false;',
    );
    expect(recheckIdx, greaterThan(0), reason: 'save() 存在 path 复检门禁');
    expect(
      anchoredIdx,
      greaterThan(recheckIdx),
      reason: 'clearOverwriteConfirm 必须推迟到复检之后执行',
    );

    // 暂存标记存在：弹窗内不即时清理，仅置位待复检通过后消费。
    expect(
      saveRegion.contains('overwriteConfirmed = true;'),
      isTrue,
      reason: '确认结果暂存到复检之后再消费',
    );
  });
}