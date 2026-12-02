import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 模板 chip 口径定档回归（2026-12-01）：
/// 定档结论：模板入口从"三合一弹窗"提为输入区独立 chip（README 基线
/// "composer『模板』chip"的正名实现），弹窗只留模式/模型。
/// 校验口径（源码契约 + 基线一致性）：
/// 1. 输入区渲染 _ComposerTemplateChip（模板快捷入口）；
/// 2. 三合一弹窗不再有模板项、_pickTemplate 已移除（无重复入口）；
/// 3. 选中模板即 onPick 渲染插入输入框（render 契约保留）；
/// 4. README 基线描述与实现一致（chip + 内置/项目 + {{input}}）。
void main() {
  String readLib(String relPath) {
    var out = File('lib/$relPath').readAsStringSync();
    final base = File('lib/$relPath').parent;
    final stem = relPath.split('/').last.replaceAll('.dart', '');
    for (final f in base.listSync().whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path))) {
      final name = f.uri.pathSegments.last;
      if (name.startsWith('${stem}_') && name.endsWith('.dart')) {
        out += f.readAsStringSync();
      }
    }
    return out;
  }

  group('模板 chip 口径（输入区快捷入口定档）', () {
    test('输入区渲染独立模板 chip', () {
      final src = readLib('ui/ide_shell_chat_build.dart');
      expect(src.contains('class _ComposerTemplateChip'), isTrue,
          reason: '输入区必须有模板 chip 组件');
      expect(src.contains('_ComposerTemplateChip(\n'), isTrue,
          reason: 'composer 行必须挂载模板 chip');
      expect(src.contains("'模板'"), isTrue,
          reason: 'chip 文案为「模板」');
      expect(src.contains('插入 Prompt 模板'), isTrue,
          reason: 'chip 有 tooltip 说明');
      // onPick 契约：选中模板后 render 到输入框（{{input}} 渲染）。
      final pickSeg = src.substring(src.indexOf('_ComposerTemplateChip('));
      expect(pickSeg.contains('tpl.render(cur)'), isTrue,
          reason: 'chip 选中即渲染插入当前输入');
    });

    test('三合一弹窗只留模式/模型（模板无重复入口）', () {
      final src = readLib('ui/ide_shell_chat_composer.dart');
      expect(src.contains('_pickTemplate'), isFalse,
          reason: '模板入口已提为 chip，弹窗内不得残留第二入口');
      expect(src.contains("pick('template')"), isFalse,
          reason: '弹窗菜单项不再含 template');
      // 模式/模型两段仍在。
      expect(src.contains("pick('mode')"), isTrue);
      expect(src.contains("pick('model')"), isTrue);
      // onPickTemplate 参数已从设置 chip 摘除。
      expect(src.contains('onPickTemplate'), isFalse);
    });

    test('窄面板自适应：模板/设置 chip 收紧凑 + hint 让位', () {
      final build = readLib('ui/ide_shell_chat_build.dart');
      expect(build.contains('LayoutBuilder'), isTrue,
          reason: '操作行按可用宽度自适应');
      expect(build.contains('final narrow = constraints.maxWidth < 420'), isTrue,
          reason: '窄宽阈值 420');
      expect(build.contains('compact: narrow'), isTrue,
          reason: '模板/设置 chip 窄宽时收纯图标');
      expect(build.contains('if (!narrow)'), isTrue,
          reason: 'hint 窄宽时让位');
      final composer = readLib('ui/ide_shell_chat_composer.dart');
      expect(composer.contains('this.compact = false'), isTrue);
      expect(composer.contains("message: '模式：\$_modeLabel · 模型：\$_modelLabel'"),
          isTrue,
          reason: '紧凑态 tooltip 透出模式·模型当前值');
    });

    test('README 基线与实现一致（chip 口径）', () {
      final readme = File('README.md').readAsStringSync();
      final line = readme
          .split('\n')
          .firstWhere((l) => l.contains('模板') && l.contains('chip'));
      expect(line, contains('composer"模板" chip'));
      expect(line, contains('内置'));
      expect(line, contains('.my_ide/prompts/*.md'));
      expect(line, contains('{{input}}'));
    });
  });
}