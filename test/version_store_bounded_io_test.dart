import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/version/shadow_store.dart';
import 'package:path/path.dart' as p;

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

/// B2：redo 二进制回放前 blob sha1 复核——篡改/损坏 blob 直接写回会
/// 把错误内容落入工作区（内容寻址完整性防线），不符必须中止。
/// B13：shadow json 读取有界化——length 预检后裸 readAsString 有
/// TOCTOU（门→读间隙被换大可全量进内存），超大 shadow 必须被跳过。
/// B15：危险子串清单去重——`chmod -R 777 /` 小写化后与
/// `chmod -r 777 /` 完全重复、恒不可达的死项已删其一。
void main() {
  test('B2 redo 二进制回放前 blob 校验失败即中止（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/checkpoint_store_restore.dart');
    expect(
      src.contains('sha1.convert(bytes).toString() != c.hash'),
      isTrue,
      reason: 'redo 二进制回放须 sha1 复核 blob 内容',
    );
    expect(
      src.contains('版本数据 blob 校验失败'),
      isTrue,
      reason: '校验失败须抛错按 missing 中止本轮',
    );
  });

  test('B13 超大 shadow json 被跳过且不整读内存（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('version/shadow_store.dart');
    // Stream.take 限的是数据块事件数而非字节（每块约 64KB，cap+1 块
    // ≈128GB），曾把“有界读”误写成无上限；必须按字节范围读并在累计
    // 超 cap 时提前中止。
    expect(
      src.contains('.take(cap + 1)'),
      isFalse,
      reason: '不得用 Stream.take 按块计数冒充字节上限',
    );
    expect(
      src.contains('openRead(0, cap + 1)'),
      isTrue,
      reason: 'shadow 读取须按字节范围有界读（cap+1 探超限）',
    );
    expect(
      src.contains('total > cap'),
      isTrue,
      reason: '累计字节超 cap 须立即中止并跳过该文件',
    );
    expect(
      src.contains('await e.readAsString()'),
      isFalse,
      reason: 'length 预检后不得再裸 readAsString（TOCTOU）',
    );
  });

  test('B13 loadAllShadows 行为校验：超大文件跳过、正常文件保留', () async {
    final dir = await Directory.systemTemp.createTemp('b13-shadow-');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final versions = p.join(dir.path, 'versions');
    final shadows = Directory(p.join(versions, 'shadow'));
    await shadows.create(recursive: true);
    // 正常影子：id 与文件名一致才入表。
    final okJson = jsonEncode({
      'id': 'ok-id',
      'files': {'a.txt': 'hash-a'},
    });
    await File(p.join(shadows.path, 'ok-id.json')).writeAsString(okJson);
    // 超大影子：>2MB，必须被跳过（旧实现 readAsString 全量进内存）。
    final bigPayload = StringBuffer('{"id":"big-id","files":{');
    bigPayload.write('"${'x' * 32}": "${'y' * 32}",');
    while (bigPayload.length < 2 * 1024 * 1024 + 1024) {
      bigPayload.write('"${'x' * 32}": "${'y' * 32}",');
    }
    bigPayload.write('"end":"z"}}');
    await File(
      p.join(shadows.path, 'big-id.json'),
    ).writeAsString(bigPayload.toString());
    final loaded = await ShadowStore.loadAllShadows(versions);
    expect(loaded.containsKey('ok-id'), isTrue, reason: '正常影子仍入表');
    expect(
      loaded.containsKey('big-id'),
      isFalse,
      reason: '超 2MB 影子被跳过（有界读）',
    );
  });

  test('B15 危险子串清单无重复死项（源码口径）', () async {
    // ignore: avoid_slow_async_io
    final src = await readLibSource('fs/workspace_fs.dart');
    // 只数 _dangerousSubstrings 列表字面量内的项（排除注释引用）。
    final listStart = src.indexOf('_dangerousSubstrings = [');
    expect(listStart, greaterThan(0));
    final listEnd = src.indexOf('];', listStart);
    expect(listEnd, greaterThan(listStart));
    final listBody = src.substring(listStart, listEnd).toLowerCase();
    // 仅统计列表条目行（排除注释里的大小写引用）。
    final entryRe = RegExp(r"^\s*'chmod -r 777 /',?\s*$", multiLine: true);
    final count = entryRe.allMatches(listBody).length;
    expect(
      count,
      1,
      reason: '小写化后重复的死项只保留一条',
    );
    expect(
      entryRe.hasMatch(listBody),
      isTrue,
      reason: '保留小写口径项（判定逻辑按归一化小写匹配）',
    );
  });
}