// A3（2026-12-23）：截图 ifChanged 哈希有界读收口。
// fileSha1ShortForTest 此前裸 File.readAsBytesSync 无门禁（TOCTOU/无上限
// 全量进内存）；改 CheckpointStore.readBytesBoundedSync 单句柄判大+读
// （8MB 上限），超界/读失败返 null，调用方按无哈希走正常输出路径。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_browser_tools.dart';

void main() {
  test('常规文件返回 sha1 前 16 位且确定性', () async {
    final dir = await Directory.systemTemp.createTemp('a3hash');
    addTearDown(() => dir.delete(recursive: true));
    final f = File('${dir.path}/shot.png')..writeAsStringSync('hello shot');
    final h1 = AgentBrowserTools.fileSha1ShortForTest(f.path);
    final h2 = AgentBrowserTools.fileSha1ShortForTest(f.path);
    expect(h1, isNotNull);
    expect(h1!.length, 16);
    expect(h1, h2);
  });

  test('超 8MB 文件返 null 不崩（有界收口）', () async {
    final dir = await Directory.systemTemp.createTemp('a3big');
    addTearDown(() => dir.delete(recursive: true));
    final f = File('${dir.path}/big.bin')
      ..writeAsBytesSync(List<int>.filled(8 * 1024 * 1024 + 1, 7));
    expect(AgentBrowserTools.fileSha1ShortForTest(f.path), isNull);
  });

  test('缺失文件返 null（与旧 try/catch 口径一致）', () async {
    expect(
      AgentBrowserTools.fileSha1ShortForTest('/nonexistent/a3/shot.png'),
      isNull,
    );
  });

  test('源码口径：agent_browser_tools 库无裸 readAsBytesSync 调用', () async {
    final src = await File('lib/ai/agent_browser_tools.dart').readAsString();
    // 结构断言（锚调用语法而非散文——注释里允许出现提及该 API 的文字）。
    expect(src.contains('.readAsBytesSync('), isFalse);
    expect(src.contains('CheckpointStore.readBytesBoundedSync'), isTrue);
  });
}
