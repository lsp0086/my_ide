// 两个真实故障的回归：
// 1) 子 Agent 用自建 AgentClient，此前只继承 maxRetries——输出上限与首包/
//    空闲超时全是 client 默认值。高思考档模型把默认输出预算整块花在
//    reasoning 上，正文与 tool_calls 双双为空：卡片表现成「1 步 · 14s ·
//    未产出任何内容」或「已完成但没有正文结论」。父循环必须把预算下发。
// 2) 版本面板「变更文件」被工具链产物污染：跑一次 `flutter pub get` /
//    `flutter build` 就冒出 macos/Flutter/ephemeral/… 与
//    .flutter-plugins-dependencies。快照侧不收录、变更列表也滤掉。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/subagent_runtime.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;

void main() {
  group('子 Agent 继承父 client 预算', () {
    test('输出上限/首包/空闲超时都落到自建 client', () {
      final runtime = SubagentRuntime();
      addTearDown(runtime.dispose);

      runtime.inheritClientBudget(
        maxOutputTokens: 4096,
        idleTimeoutSec: 120,
        connectTimeoutSec: 90,
      );

      expect(runtime.debugMaxOutputTokens, 4096);
      expect(runtime.debugIdleTimeoutSec, 120);
      expect(runtime.debugConnectTimeoutSec, 90);
    });

    test('父未设上限（0）时保持服务端默认，不硬塞数字', () {
      final runtime = SubagentRuntime();
      addTearDown(runtime.dispose);

      runtime.inheritClientBudget(
        maxOutputTokens: 0,
        idleTimeoutSec: 0,
        connectTimeoutSec: 0,
      );

      expect(runtime.debugMaxOutputTokens, 0);
      expect(runtime.debugIdleTimeoutSec, 45);
      expect(runtime.debugConnectTimeoutSec, 60);
    });

    test('空产出诊断带出结束原因与输出上限（源码口径）', () {
      final src = File('lib/ai/subagent_runtime.dart').readAsStringSync();
      expect(
        src.contains('_emptyDiagnosis(thoughtBuf.toString().trim().length)'),
        isTrue,
        reason: '空产出文案要带上"为什么空"，不能只说未产出',
      );
      expect(
        src.contains('_lastFinishReason = finish'),
        isTrue,
        reason: 'finishReason 要落下来，length 截断与模型空回复才能区分',
      );
    });
  });

  group('工具链生成文件不进版本变更', () {
    test('ephemeral 与 .flutter-plugins-dependencies 不记入变更列表', () async {
      final root = await Directory.systemTemp.createTemp('ck-gen-');
      final store = CheckpointStore();
      await store.bindProject(root.path);
      addTearDown(() async {
        store.dispose();
        await root.delete(recursive: true);
      });

      await File(p.join(root.path, 'a.txt')).writeAsString('v1');
      final first = await store.checkpoint(
        message: 'chore: init',
        kind: 'manual',
      );
      expect(first, isNotNull);

      // 一次 pub get / build 的真实产物 + 一处真实源码改动
      await File(p.join(root.path, 'a.txt')).writeAsString('v2');
      final ephem = Directory(
        p.join(root.path, 'macos', 'Flutter', 'ephemeral'),
      );
      await ephem.create(recursive: true);
      await File(
        p.join(ephem.path, 'Flutter-Generated.xcconfig'),
      ).writeAsString('generated');
      await File(
        p.join(root.path, '.flutter-plugins-dependencies'),
      ).writeAsString('{}');

      final second = await store.checkpoint(
        message: 'chore: edit',
        kind: 'manual',
      );
      expect(second, isNotNull);

      final paths = (await store.changesOf(
        second!.id,
      )).map((c) => c.path).toList();
      expect(paths, contains('a.txt'), reason: '真实改动仍要出现在变更列表');
      expect(
        paths.where((x) => x.contains('ephemeral')),
        isEmpty,
        reason: 'Flutter 生成目录不该当成用户改动',
      );
      expect(
        paths.where((x) => x.contains('.flutter-plugins-dependencies')),
        isEmpty,
        reason: '工具链写出的插件清单不该进变更列表',
      );
    });
  });
}
