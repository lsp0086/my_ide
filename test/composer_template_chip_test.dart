import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 模板入口口径定档回归（2026-12-03 反转定档）：
/// 用户反馈"模版配置不应占用输入行横向空间"——模板入口从输入区独立
/// chip 收回「设置弹窗」（模式/模型/模板三段式，与模式·模型同口径的
/// 小弹层，非大设置菜单）。
/// 校验口径（源码契约 + 基线一致性）：
/// 1. 输入区不再渲染 _ComposerTemplateChip（组件已删除，无残留）；
/// 2. 设置弹窗含模板项（pick('template') → _pickTemplate → onPickTemplate）；
/// 3. 选中模板即 onPickTemplate 渲染插入输入框（render 契约保留）；
/// 4. README 基线描述与实现一致（设置弹窗内模板 + 内置/项目 + {{input}}）。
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

  group('模板入口口径（设置弹窗内，不占输入行横向空间）', () {
    test('输入区不再有模板 chip（组件与挂载均已移除）', () {
      final src = readLib('ui/ide_shell_chat_build.dart');
      expect(src.contains('class _ComposerTemplateChip'), isFalse,
          reason: '模板 chip 组件已删除');
      expect(src.contains('_ComposerTemplateChip('), isFalse,
          reason: 'composer 行不得再挂载模板 chip');
      // 操作行只留：增强 / 撤销 / 设置（模式·模型·模板）/ 语音 / 发送。
      expect(src.contains('_ComposerSettingsChip('), isTrue,
          reason: '设置 chip 仍在输入行');
    });

    test('设置弹窗含模板项与二级模板菜单', () {
      final src = readLib('ui/ide_shell_chat_composer.dart');
      expect(src.contains("pick('template')"), isTrue,
          reason: '弹窗菜单项含 template');
      expect(src.contains('_pickTemplate'), isTrue,
          reason: '弹窗内含二级模板菜单方法');
      expect(src.contains('onPickTemplate'), isTrue,
          reason: '设置 chip 透出模板选中回调');
      expect(src.contains('PromptTemplateStore.builtins'), isTrue,
          reason: '模板菜单列内置 + 项目模板');
      expect(src.contains('PromptTemplateStore.loadProject'), isTrue,
          reason: '模板菜单加载项目 .my_ide/prompts/*.md');
      // 模式/模型两段仍在。
      expect(src.contains("pick('mode')"), isTrue);
      expect(src.contains("pick('model')"), isTrue);
    });

    test('onPickTemplate 契约：选中模板即渲染插入当前输入', () {
      final build = readLib('ui/ide_shell_chat_build.dart');
      final pickSeg = build.substring(build.indexOf('onPickTemplate:'));
      expect(pickSeg.contains('tpl.render(cur)'), isTrue,
          reason: '选中模板后 render 到输入框（{{input}} 渲染）');
    });

    test('窄面板自适应：设置 chip 收紧凑 + hint 让位', () {
      final build = readLib('ui/ide_shell_chat_build.dart');
      expect(build.contains('LayoutBuilder'), isTrue,
          reason: '操作行按可用宽度自适应');
      expect(build.contains('final narrow = constraints.maxWidth < 420'), isTrue,
          reason: '窄宽阈值 420');
      expect(build.contains('compact: narrow'), isTrue,
          reason: '设置 chip 窄宽时收纯图标');
      expect(build.contains('if (!narrow)'), isTrue,
          reason: 'hint 窄宽时让位');
      final composer = readLib('ui/ide_shell_chat_composer.dart');
      expect(composer.contains('this.compact = false'), isTrue);
      expect(composer.contains("message: '模式：\$_modeLabel · 模型：\$_modelLabel'"),
          isTrue,
          reason: '紧凑态 tooltip 透出模式·模型当前值');
    });

    test('README 基线与实现一致（设置弹窗内模板项口径）', () {
      final readme = File('README.md').readAsStringSync();
      final line = readme
          .split('\n')
          .firstWhere((l) => l.contains('模板') && l.contains('my_ide/prompts'));
      expect(line, contains('composer 设置弹窗内「模板」项'));
      expect(line, contains('内置'));
      expect(line, contains('.my_ide/prompts/*.md'));
      expect(line, contains('{{input}}'));
    });
  });
}