// I3：repo map 依赖图排序（来源 aider repo map
// https://aider.chat/docs/repomap.html ）。
// 校验标准：
// a) import 解析覆盖 dart/ts/js/py/java/c 系（package:/裸包名等仓外目标不计）；
// b) A import B 则 B 被引 +1，同 (from,to) 对去重、自引用不计；
// c) 符号表按被引度降序 + 相对路径字典序重排，小预算裁剪下高被引文件保留；
// d) 同输入两次构建输出逐字符一致（确定性/可快照，大仓 token 稳定）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/workspace/repo_map_dep_rank.dart';
import 'package:my_ide/workspace/semantic_index.dart';
import 'package:path/path.dart' as p;

void main() {
  group('I3 import 目标解析', () {
    test('dart：import/export/part 捕获；注释行不计', () {
      const src = '''
import 'payment_cb.dart';
export 'src/api.dart';
part '.g/part.dart';
// import 'commented.dart';
final url = 'https://example.com';
''';
      final targets = extractImportTargets('.dart', src);
      expect(targets, containsAll(<String>[
        'payment_cb.dart',
        'src/api.dart',
        '.g/part.dart',
      ]));
      expect(targets, isNot(contains('commented.dart')));
      expect(targets, isNot(contains('https://example.com')));
    });

    test('ts/js：import from 与 require；npm 裸包名由 resolve 阶段过滤', () {
      const src = '''
import { pay } from './payment_cb';
import * as api from "../lib/api";
const fs = require('fs');
import('./lazy.ts');
// require('./commented-out');
''';
      final targets = extractImportTargets('.ts', src);
      expect(targets, containsAll(<String>[
        './payment_cb',
        '../lib/api',
        'fs',
        './lazy.ts',
      ]));
      expect(targets, isNot(contains('./commented-out')));
    });

    test('py：from X import 与 import X；# 注释不计', () {
      const src = '''
from payment.cb import on_paid
import payment.service
# import commented_out
''';
      final targets = extractImportTargets('.py', src);
      expect(targets, containsAll(<String>['payment.cb', 'payment.service']));
      expect(targets, isNot(contains('commented_out')));
    });

    test('c 系：双引号 include 计入，尖括号系统头不计', () {
      const src = '''
#include "payment_cb.h"
#include <stdio.h>
// #include "commented.h"
''';
      final targets = extractImportTargets('.c', src);
      expect(targets, contains('payment_cb.h'));
      expect(targets, isNot(contains('stdio.h')));
      expect(targets, isNot(contains('commented.h')));
    });

    test('无规则扩展名返回空', () {
      expect(extractImportTargets('.txt', 'import anything'), isEmpty);
      expect(extractImportTargets('.md', '#include "x.h"'), isEmpty);
    });
  });

  group('I3 目标归仓内相对路径', () {
    final known = <String>{
      'lib/a.dart',
      'lib/b.dart',
      'payment_cb.dart',
      'lib/helper.ts',
      'lib/util/helper.ts',
      'util.ts',
      'src/helper.ts',
      'payment/cb.py',
      'pkg/payment/cb.py',
      'pkg/__init__.py',
      'payment.py',
      'com/x/y/Foo.java',
      'src/payment_cb.h',
      'src/main.rs',
      'src/payment/mod.rs',
      'src/payment/cb.rs',
    };

    test('dart：相对命中；package:/dart: 仓外不计', () {
      expect(
        resolveImportTarget('lib/a.dart', 'b.dart', known),
        'lib/b.dart',
      );
      expect(
        resolveImportTarget('lib/a.dart', '../payment_cb.dart', known),
        'payment_cb.dart',
      );
      expect(resolveImportTarget('lib/a.dart', 'package:foo/a.dart', known),
          isNull);
      expect(resolveImportTarget('lib/a.dart', 'dart:io', known), isNull);
      // 目标不在仓内已知文件集合 → 不计边。
      expect(resolveImportTarget('lib/a.dart', 'missing.dart', known), isNull);
    });

    test('js：./ ../ 与 @ 别名命中；npm 裸包名不计；补扩展名', () {
      expect(
        resolveImportTarget('lib/a.ts', './helper.ts', known),
        'lib/helper.ts',
      );
      expect(
        resolveImportTarget('lib/a.ts', './helper', known),
        'lib/helper.ts',
        reason: '无扩展名自动补 .ts',
      );
      expect(
        resolveImportTarget('lib/a.ts', '../util.ts', known),
        'util.ts',
      );
      expect(
        resolveImportTarget('lib/a.ts', '@/src/helper', known),
        'src/helper.ts',
      );
      expect(resolveImportTarget('lib/a.ts', 'lodash', known), isNull,
          reason: 'npm 包名视为仓外目标');
    });

    test('py：模块点路径映射 .py 与 __init__.py；相对导入回退层级', () {
      expect(
        resolveImportTarget('main.py', 'payment.cb', known),
        'payment/cb.py',
        reason: '绝对模块从仓根解析（sys.path 口径）',
      );
      expect(
        resolveImportTarget('main.py', 'pkg', known),
        'pkg/__init__.py',
      );
      expect(
        resolveImportTarget('pkg/payment/service.py', '.cb', known),
        'pkg/payment/cb.py',
        reason: 'from .cb import … 当前包内解析',
      );
      expect(
        resolveImportTarget('pkg/payment/service.py', 'payment.cb', known),
        'payment/cb.py',
      );
    });

    test('java：a.b.C → a/b/C.java；c 系相对当前文件目录', () {
      expect(
        resolveImportTarget('com/x/Other.java', 'com.x.y.Foo', known),
        'com/x/y/Foo.java',
      );
      expect(
        resolveImportTarget('src/main.c', 'payment_cb.h', known),
        'src/payment_cb.h',
      );
      // 系统头（尖括号）本就不在捕获集合，仓外相对目标同样不计。
      expect(resolveImportTarget('src/main.c', 'missing.h', known), isNull);
    });

    test('rust：mod 同目录（x.rs 或 x/mod.rs）；crate:: 走 src/', () {
      expect(
        resolveImportTarget('src/main.rs', 'payment', known),
        'src/payment/mod.rs',
        reason: 'mod payment; 优先命中 x/mod.rs 形式（仓内实际存在的形态）',
      );
      expect(
        resolveImportTarget('src/main.rs', 'crate::payment::cb', known),
        'src/payment/cb.rs',
      );
    });
  });

  group('I3 引用计数与排序', () {
    test('A import B 则 B 被引 +1；同对去重；自引用不计', () {
      final imports = <String, List<String>>{
        'a.dart': ['b.dart', 'b.dart', 'a.dart', 'c.dart'],
        'b.dart': ['c.dart'],
        'c.dart': ['missing.dart'],
      };
      final inbound = countInboundRefs(imports, {
        'a.dart',
        'b.dart',
        'c.dart',
      });
      expect(inbound['b.dart'], 1, reason: 'a 两次 import b 按一条边计');
      expect(inbound['c.dart'], 2);
      expect(inbound.containsKey('a.dart'), isFalse, reason: '自引用不计');
      expect(inbound.containsKey('missing.dart'), isFalse,
          reason: '仓外目标不计');
    });

    test('被引度降序，同分按路径字典序（确定性）', () {
      final ordered = rankFilesByRefs(
        ['z.dart', 'a.dart', 'm.dart', 'b.dart'],
        {'z.dart': 3, 'a.dart': 1, 'm.dart': 1},
      );
      expect(ordered, ['z.dart', 'a.dart', 'm.dart', 'b.dart']);
      final ordered2 = rankFilesByRefs(
        ordered.reversed.toList(),
        {'z.dart': 3, 'a.dart': 1, 'm.dart': 1},
      );
      expect(ordered2, ordered, reason: '输入顺序无关，输出恒定');
    });
  });

  group('I3 buildRepoMap 集成', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('repomap-dep-');
      addTearDown(() async {
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
    });

    Future<void> writeDart(
      String rel,
      String className,
      List<String> imports,
    ) async {
      final buf = StringBuffer();
      for (final i in imports) {
        buf.writeln("import '$i';");
      }
      buf.writeln('class $className {');
      // 无返回类型方法名（规则按行首 ident( 提取），确保每文件 8 个符号行。
      for (var i = 0; i < 7; i++) {
        buf.writeln('  m$i$i() {}');
      }
      buf.writeln('}');
      await File(p.join(root.path, rel)).writeAsString(buf.toString());
    }

      test('三文件链式 import：预算压缩后高被引文件保留，低被引被裁', () async {
        // 依赖：app → payment_service → payment_cb，且 app → payment_cb。
        // 被引：payment_cb=2 > payment_service=1 > app=0；misc 无依赖 0。
        await writeDart('app.dart', 'App', [
          'payment_service.dart',
          'payment_cb.dart',
        ]);
        await writeDart('payment_service.dart', 'PaymentService', [
          'payment_cb.dart',
        ]);
        await writeDart('payment_cb.dart', 'PaymentCb', []);
        await writeDart('misc.dart', 'Misc', []);
        final map = await buildRepoMap(root.path, maxChars: 400);
        expect(map.symbols, contains('PaymentCb'),
            reason: '被引最高的文件在 200 字符符号预算内必须保留');
        expect(map.symbols, contains('payment_cb.dart'));
        expect(map.symbols, isNot(contains('PaymentService')),
            reason: '低被引文件在预算紧张时被裁');
        expect(map.symbols, isNot(contains('Misc (')));
        expect(map.symbols, contains('已按'), reason: '截断必须注明');
        // 完整预算下全部文件符号可见。
        final full = await buildRepoMap(root.path);
        expect(full.symbols, contains('PaymentService'));
        expect(full.symbols, contains('Misc'));
      });

      test('同输入两次构建输出逐字符一致（确定性/可快照）', () async {
        await writeDart('main.dart', 'Main', ['payment_cb.dart']);
        await writeDart('payment_cb.dart', 'PaymentCb', []);
        for (var i = 0; i < 20; i++) {
          await writeDart('f$i.dart', 'F$i', ['payment_cb.dart']);
        }
        final a = await buildRepoMap(root.path);
        final b = await buildRepoMap(root.path);
        expect(a.toString(), b.toString(), reason: '同输入输出必须完全一致');
        // 小预算同样一致（裁剪路径确定性）。
        final small1 = await buildRepoMap(root.path, maxChars: 600);
        final small2 = await buildRepoMap(root.path, maxChars: 600);
        expect(small1.toString(), small2.toString());
        expect(small1.toString().length, lessThan(700),
            reason: '预算约束输出体积（大仓 token 稳定）');
        // 被引最高的 payment_cb 符号在小预算下仍保留。
        expect(small1.symbols, contains('PaymentCb'));
      });

      test('无 import 仓库输出不受影响（符号表保持路径序）', () async {
        await writeDart('a.dart', 'A', []);
        await writeDart('b.dart', 'B', []);
        final map = await buildRepoMap(root.path);
        final idxA = map.symbols.indexOf('A (');
        final idxB = map.symbols.indexOf('B (');
        expect(idxA, greaterThanOrEqualTo(0));
        expect(idxB, greaterThan(idxA), reason: '零被引同分按路径字典序');
      });
  });
}
