import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/lsp/symbol_index.dart';
import 'package:path/path.dart' as p;

/// 跳转亲疏权重 + 全局符号搜索的回归用例。
///
/// 用真实临时项目喂 [SymbolIndex]（它会 spawn isolate 扫盘），验证：
/// 1) 同名符号散落多文件时，本文件 import 的那份优先（旧实现按"同扩展名
///    第一个"挑，会跳到无关文件）；
/// 2) 全局搜索能按前缀/词首命中，且类定义排在变量前。
void main() {
  late Directory temp;
  late String mainFile;
  late String importedFile;
  late String unrelatedFile;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('my_ide_symbol_index_');
    // 被 import 的定义
    importedFile = p.join(temp.path, 'shared.dart');
    await File(importedFile).writeAsString('''
/// 真正被 main.dart import 的定义。
class Shared {
  void run() {}
}
''');
    // 无关目录里的同名定义（旧口径会跳到这里）
    final other = Directory(p.join(temp.path, 'unrelated'));
    await other.create(recursive: true);
    unrelatedFile = p.join(other.path, 'shared.dart');
    await File(unrelatedFile).writeAsString('''
class Shared {
  void other() {}
}
''');
    mainFile = p.join(temp.path, 'main.dart');
    await File(mainFile).writeAsString('''
import 'shared.dart';

void use() {
  final Shared s = Shared();
  s.run();
}
''');
    await SymbolIndex.instance.bindProject(temp.path);
  });

  tearDownAll(() async {
    await SymbolIndex.instance.bindProject(null);
    await temp.delete(recursive: true);
  });

  test('索引已建立', () {
    expect(SymbolIndex.instance.symbolCount, greaterThan(0));
    expect(SymbolIndex.instance.indexing, isFalse);
  });

  test('同名符号：优先跳本文件 import 的那份', () {
    final loc = SymbolIndex.instance.lookup(
      name: 'Shared',
      currentPath: mainFile,
    );
    expect(loc, isNotNull);
    expect(
      p.equals(loc!.filePath, importedFile),
      isTrue,
      reason: '应命中 import 的 shared.dart，实际 ${loc.filePath}',
    );
  });

  test('import 边已解析（A import B 记为一条依赖）', () {
    final deps = SymbolIndex.instance.importsOfForTest(mainFile);
    expect(deps, isNotNull);
    expect(deps!.any((f) => p.equals(f, importedFile)), isTrue);
  });

  test('全局符号搜索：前缀命中 + 类优先', () {
    final hits = SymbolIndex.instance.searchSymbols('shar');
    expect(hits, isNotEmpty);
    expect(hits.first.name, 'Shared');
    // 两个文件各一份定义，都应出现在结果里（同一符号多定义）
    expect(hits.where((h) => h.name == 'Shared').length, greaterThanOrEqualTo(2));
  });

  test('全局符号搜索：不匹配返回空', () {
    expect(SymbolIndex.instance.searchSymbols('zzzz_not_exist'), isEmpty);
  });

  test('同文件内定义优先于同目录其他文件', () {
    final hits = SymbolIndex.instance.searchSymbols('use');
    expect(hits, isNotEmpty);
    final loc = SymbolIndex.instance.lookup(name: 'use', currentPath: mainFile);
    expect(loc, isNotNull);
    expect(p.equals(loc!.filePath, mainFile), isTrue);
  });
}
