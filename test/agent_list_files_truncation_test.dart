// 契约审计：list_files 输出截断必须显式说明。
// 修复前只有扫描上限（scanCap=2000）触发时才提示「未列全」，200~2000 项的
// 目录扫描完整但输出被 take(200) 静默截断——模型据此认为目录只有 200 项，
// lib/ 这类目录必踩，属"让 agent 调用理解错误"的契约缺陷。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:path/path.dart' as p;

void main() {
  group('list_files 截断可见', () {
    late Directory root;
    late AgentTools tools;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('list-trunc-');
      tools = AgentTools(rootPath: root.path);
    });

    tearDown(() async {
      try {
        if (await root.exists()) await root.delete(recursive: true);
      } catch (_) {}
    });

    test('恰好 200 项不提示截断', () async {
      for (var i = 0; i < 200; i++) {
        await File(p.join(root.path, 'f$i.txt')).writeAsString('x');
      }
      final r = await tools.execute('list_files', {'path': '.'});
      expect(r.ok, isTrue);
      expect(r.output, isNot(contains('本次只列前')));
      expect(r.output, contains('f199.txt'));
    });

    test('超过 200 项必须说明总数与实际列出条数', () async {
      for (var i = 0; i < 250; i++) {
        await File(p.join(root.path, 'f$i.txt')).writeAsString('x');
      }
      final r = await tools.execute('list_files', {'path': '.'});
      expect(r.ok, isTrue);
      expect(r.output, contains('本目录共 250 项'));
      expect(r.output, contains('本次只列前 200 项'));
      // 提示里给出后续动作，避免模型反复重试同一调用。
      expect(r.output, contains('search_text'));
      // 第 201 项之后的条目确实未列出（按字典序 f9.txt 排在末尾），
      // 模型不会误以为已看全。
      expect(r.output, isNot(contains('f9.txt')));
    });
  });
}
