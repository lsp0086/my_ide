import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/lsp/local_definition.dart';

void main() {
  group('findLocalDeclaration', () {
    test('Dart 函数内 final 变量：从使用处向上跳到声明', () {
      const src = '''
class A {
  void run() {
    final total = compute();
    print(total);
  }
}
''';
      final loc = findLocalDeclaration(
        source: src,
        filePath: '/p/a.dart',
        name: 'total',
        atLine: 3,
        atCharacter: 10,
      );
      expect(loc, isNotNull);
      expect(loc!.line, 2);
      expect(loc.character, '    final '.length);
    });

    test('参数列表里的形参也能跳', () {
      const src = '''
void draw(String label, int count) {
  print(label);
}
''';
      final loc = findLocalDeclaration(
        source: src,
        filePath: '/p/a.dart',
        name: 'label',
        atLine: 1,
        atCharacter: 8,
      );
      expect(loc, isNotNull);
      expect(loc!.line, 0);
    });

    test('内层块的变量在块外不可见（不做跨作用域误跳）', () {
      const src = '''
void run() {
  if (ok) {
    final inner = 1;
    print(inner);
  }
  print(inner);
}
''';
      // 第 5 行（块外）引用 inner：内层声明不可见 → 返回 null
      final outside = findLocalDeclaration(
        source: src,
        filePath: '/p/a.dart',
        name: 'inner',
        atLine: 5,
        atCharacter: 8,
      );
      expect(outside, isNull);

      // 第 3 行（块内）引用 inner：可跳回第 2 行声明
      final inside = findLocalDeclaration(
        source: src,
        filePath: '/p/a.dart',
        name: 'inner',
        atLine: 3,
        atCharacter: 10,
      );
      expect(inside, isNotNull);
      expect(inside!.line, 2);
    });

    test('for-in 循环变量', () {
      const src = '''
void run(List<int> xs) {
  for (final item in xs) {
    print(item);
  }
}
''';
      final loc = findLocalDeclaration(
        source: src,
        filePath: '/p/a.dart',
        name: 'item',
        atLine: 2,
        atCharacter: 10,
      );
      expect(loc, isNotNull);
      expect(loc!.line, 1);
    });

    test('catch 参数', () {
      const src = '''
void run() {
  try {
    work();
  } catch (err) {
    print(err);
  }
}
''';
      final loc = findLocalDeclaration(
        source: src,
        filePath: '/p/a.dart',
        name: 'err',
        atLine: 4,
        atCharacter: 10,
      );
      expect(loc, isNotNull);
      expect(loc!.line, 3);
    });

    test('光标停在声明本体上时返回 null（不跳自己）', () {
      const src = '''
void run() {
  final value = 1;
}
''';
      final loc = findLocalDeclaration(
        source: src,
        filePath: '/p/a.dart',
        name: 'value',
        atLine: 1,
        atCharacter: 9,
      );
      expect(loc, isNull);
    });

    test('JS/TS const 与赋值兜底', () {
      const src = '''
function run() {
  const cache = new Map();
  let cursor = 0;
  return cache.size + cursor;
}
''';
      final cache = findLocalDeclaration(
        source: src,
        filePath: '/p/a.js',
        name: 'cache',
        atLine: 3,
        atCharacter: 12,
      );
      expect(cache, isNotNull);
      expect(cache!.line, 1);

      final cursor = findLocalDeclaration(
        source: src,
        filePath: '/p/a.js',
        name: 'cursor',
        atLine: 3,
        atCharacter: 23,
      );
      expect(cursor, isNotNull);
      expect(cursor!.line, 2);
    });

    test('Python def 参数与局部赋值', () {
      const src = '''
def handle(path, options):
    result = load(path)
    return result
''';
      final result = findLocalDeclaration(
        source: src,
        filePath: '/p/a.py',
        name: 'result',
        atLine: 2,
        atCharacter: 12,
      );
      expect(result, isNotNull);
      expect(result!.line, 1);
    });

    test('字符串里的同名文本不算声明', () {
      const src = '''
void run() {
  print("value = 1");
  final value = 2;
  print(value);
}
''';
      final loc = findLocalDeclaration(
        source: src,
        filePath: '/p/a.dart',
        name: 'value',
        atLine: 4,
        atCharacter: 8,
      );
      expect(loc, isNotNull);
      expect(loc!.line, 3);
    });

    test('没有声明时返回 null', () {
      const src = '''
void run() {
  print(mystery);
}
''';
      final loc = findLocalDeclaration(
        source: src,
        filePath: '/p/a.dart',
        name: 'mystery',
        atLine: 1,
        atCharacter: 10,
      );
      expect(loc, isNull);
    });
  });
}
