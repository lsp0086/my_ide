// LSP/语言服务器资产安全回归：release 资产文件名经 basename 消毒、clangd 资产名
// 先取 rawName 再 basename、下载解压走 gzip 流式有界解码（不一次性整份 decode）。
// 源码结构断言锁定修复点防回退。按功能域从自检回归集归位（原 D4/D6 资产消毒 + C2/C4）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String src(String path) => File(path).readAsStringSync();

void main() {
  group('语言服务器资产与解压安全（源码锁定）', () {
    test('release 资产文件名 basename 消毒', () {
      final inst = src('lib/lsp/bundled_language_servers_install.dart');
      expect(inst.contains("p.basename('\${asset['name']}')"), isTrue,
          reason: 'release 资产文件名须消毒，防路径穿越');
    });

    test('clangd 资产名先取 rawName 再 basename', () {
      final s = src('lib/lsp/bundled_language_servers_install.dart');
      expect(s.contains("final rawName = asset['name'];"), isTrue);
      expect(s.contains('p.basename(rawName)'), isTrue);
    });

    test('gzip 流式有界解压（无一次性整份 decode）', () {
      final s = src('lib/lsp/bundled_language_servers.dart');
      expect(s.contains('gzip.decoder'), isTrue, reason: '须流式解压');
      expect(s.contains('maxOutBytes'), isTrue, reason: '产物须有上限');
      expect(s.contains('gzip.decode(bytes)'), isFalse,
          reason: '一次性整份 decode 须删除');
    });
  });
}
