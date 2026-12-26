// UI polish 源码锁定回归：版本面板卸载断流/弹窗宽度钳制、文件预览大小门禁、
// 设置与重命名弹窗取色/宽度、悬浮窗 mounted 守卫/错误条/气泡宽度比、聊天确认与
// webdav 弹窗高度约束可滚动、代码块高亮记忆、问题面板分组计数、控制台清空撤销入口。
// 均为源码结构断言锁定修复点防回退。按功能域从自检回归集归位（原 B5/C1-C5/D2/D4-D7/E1-E4）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String src(String path) => File(path).readAsStringSync();

void main() {
  group('版本面板与文件预览', () {
    test('AI 拟名流式卸载即断 + 恢复弹窗宽度钳制', () {
      final vp = src('lib/ui/version_panel.dart');
      expect(vp.contains('if (!mounted) break;'), isTrue,
          reason: '拟名流式须卸载即断');
      expect(vp.contains('maxWidth: 460'), isTrue, reason: '恢复弹窗宽度钳制');
    });

    test('图片/SVG 64MB 与文本 8MB 预览门禁', () {
      final fp = src('lib/ui/file_preview.dart');
      expect(fp.contains('_previewMaxImageBytes = 64 * 1024 * 1024'), isTrue);
      expect(
          '图片过大'.allMatches(fp).length + 'SVG 过大'.allMatches(fp).length,
          greaterThanOrEqualTo(2));
      expect('8 * 1024 * 1024'.allMatches(fp).length, greaterThanOrEqualTo(3),
          reason: 'markdown 兜底 + source 兜底 + 文档预览 cap');
    });
  });

  group('设置/会话弹窗', () {
    test('MCP 导入弹窗宽度钳制 + 重命名弹窗颜色在 builder 内取', () {
      final mcp = src('lib/ui/mcp_settings_panel.dart');
      expect(mcp.contains('maxWidth: 520'), isTrue, reason: '导入弹窗宽度钳制');
      final sessions = src('lib/ui/ide_shell_chat_sessions.dart');
      expect(sessions.contains('final colors = IdeColors.of(ctx);'), isTrue,
          reason: '重命名弹窗颜色须在 builder 内取');
    });
  });

  group('悬浮窗与聊天输入', () {
    test('帧末滚动回调 mounted 守卫', () {
      final float = src('lib/ui/ide_shell_float_chat.dart');
      expect(float.contains('if (!mounted) return;\n        _scrollToBottom();'),
          isTrue, reason: '帧末滚动回调须 mounted 守卫');
    });

    test('发送入口/finally 两路守卫 + 错误条有界 + 气泡宽度比 0.86', () {
      final s = src('lib/ui/ide_shell_float_chat.dart');
      expect(s.contains('D6（2026-12-22 轮）：帧末回调补 mounted'), isTrue);
      expect('if (!mounted) return;'.allMatches(s).length,
          greaterThanOrEqualTo(2),
          reason: '发送入口 + finally 两路守卫');
      expect(s.contains('maxLines: 3'), isTrue, reason: '错误条有界');
      expect(s.contains('E1（2026-12-22 轮）'), isTrue);
      expect('widthFactor: 0.86'.allMatches(s).length, greaterThanOrEqualTo(2),
          reason: '用户/助手两侧同口径宽度比');
    });

    test('确认/冲突两弹窗高度约束 + 可滚动', () {
      final s = src('lib/ui/ide_shell_chat_composer.dart');
      expect('maxHeight: 420'.allMatches(s).length, greaterThanOrEqualTo(2),
          reason: '确认/冲突两弹窗均须高度约束');
      expect(s.contains('SingleChildScrollView'), isTrue);
    });

    test('webdav 审批弹窗高度约束可滚动', () {
      final s = src('lib/ui/webdav_panel.dart');
      expect(s.contains('maxHeight: 320'), isTrue);
    });
  });

  group('代码块/问题面板/底部停靠', () {
    test('代码块高亮单条记忆', () {
      final s = src('lib/ui/chat_code_block.dart');
      expect(s.contains('_highlightMemo'), isTrue);
    });

    test('问题面板分组头 info/hint 计数', () {
      final s = src('lib/ui/problems_panel.dart');
      expect(s.contains('countParts'), isTrue);
      expect(s.contains('infos'), isTrue);
      expect(s.contains('hints'), isTrue);
    });

    test('控制台清空 IconButton + 撤销接线', () {
      final s = src('lib/ui/ide_shell_bottom_dock.dart');
      expect(s.contains('Icons.delete_sweep_rounded'), isTrue);
      expect(s.contains('clearAndSnapshot'), isTrue);
      expect(s.contains('restoreAll'), isTrue);
    });
  });
}
