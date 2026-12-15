// B10/B11/B12 展示层回归：账本日费用访问器、回放 HTML 脱敏与去 token、
// 一键增强接线（源码口径：无工具纯文本调用 + 撤销快照）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/usage_ledger.dart';
import 'package:my_ide/ui/session_replay_html.dart';
import 'package:shared_preferences/shared_preferences.dart';

ChatSession _session() {
  final user = ChatMessage(
    role: 'user',
    text:
        '帮我重构 lib/a.dart，先看 127.0.0.1:8080 的 mock 服务和 /Users/bob/secrets.txt 配置',
    createdAt: DateTime(2026, 11, 19, 10, 0),
  );
  final assistant = ChatMessage(
    role: 'assistant',
    text: '已完成重构 ↑1.2k tokens ↓300 tokens 完成。',
    thinking: '先读文件再改',
    promptTokens: 1200,
    completionTokens: 300,
    durationMs: 65000,
    stopReason: '完成',
    files: ['lib/a.dart'],
    createdAt: DateTime(2026, 11, 19, 10, 2),
    commands: [
      CommandRecord(
        command: 'flutter analyze',
        output: 'No issues found! (http://127.0.0.1:9/ok /Users/bob/x.dart)',
        exitCode: 0,
        ok: true,
      ),
    ],
    subAgents: [
      SubAgentRecord(
        task: '只读调研 a.dart',
        thought: '读取',
        output: '调研完成：共 3 处可收敛',
        done: true,
      ),
      // 失败结局：回放同样要能看出不是正常完成。
      SubAgentRecord(task: '写入 b.dart', output: 'boom', status: 'failed'),
    ],
  );
  return ChatSession(
    id: 'b11-session',
    title: '重构会话',
    messages: [user, assistant],
  );
}

void main() {
  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('B10 账本日费用访问器', () {
    test('dayKeysSorted 升序、costOfDay 逐日取值（无记录为 0）', () {
      final ledger = UsageLedger();
      ledger.record(
        provider: 'p1',
        model: 'm1',
        promptTokens: 1000,
        completionTokens: 0,
        pricePer1K: 0.25,
        at: DateTime(2026, 11, 18, 9),
      );
      ledger.record(
        provider: 'p1',
        model: 'm1',
        promptTokens: 1000,
        completionTokens: 1000,
        pricePer1K: 0.875,
        at: DateTime(2026, 11, 19, 9),
      );
      final keys = ledger.dayKeysSorted;
      expect(keys.length, 2);
      expect(keys.first, UsageLedger.dayKey(DateTime(2026, 11, 18, 9)));
      expect(keys.last, UsageLedger.dayKey(DateTime(2026, 11, 19, 9)));
      expect(ledger.costOfDay(keys.first), closeTo(0.25, 1e-9));
      expect(ledger.costOfDay(keys.last), closeTo(1.75, 1e-9));
      expect(ledger.costOfDay('__nope__'), 0);
      expect(ledger.totalCost, closeTo(2.0, 1e-9));
    });
  });

  group('B11 回放 HTML', () {
    test('按轮折叠/工具与子Agent可展开/含耗时与终止原因', () {
      final html = buildSessionReplayHtml(_session());
      expect(html, contains('<!doctype html>'));
      expect(html, contains('重构会话'));
      expect(html, contains('用户'));
      expect(html, contains('助手 · 第 1 轮'));
      expect(html, contains('耗时 1m5s'), reason: '65000ms 格式化为 1m5s');
      expect(html, contains('终止：完成'));
      expect(html, contains('<details class="tool"'));
      expect(html, contains('flutter analyze'));
      expect(html, contains('子 Agent · 只读调研 a.dart'));
      // 失败结局如实标注，不伪装成正常完成。
      expect(html, contains('子 Agent · 写入 b.dart · 失败'));
      expect(html, contains('思考'));
    });

    test('脱敏：token 计数不出现、内网地址与用户绝对路径占位化', () {
      final html = buildSessionReplayHtml(_session());
      // 去 token：正文里的 token 计数被替换。
      expect(html.contains('1.2k tokens'), isFalse);
      expect(html, contains('[tokens 已略]'));
      // token 字段数值不进回放。
      expect(html.contains('>1200<'), isFalse);
      // 内网地址占位。
      expect(html.contains('127.0.0.1:8080'), isFalse);
      expect(html, contains('[内网地址已略]'));
      // 用户绝对路径占位（去用户名）。
      expect(html.contains('/Users/bob'), isFalse);
      // 单文件自包含：无外链资源。
      expect(html.contains('src="http'), isFalse);
      expect(html.contains('href="http'), isFalse);
    });
  });

  group('B12 一键增强接线（源码口径）', () {
    test('增强走无工具纯文本调用且带撤销快照', () {
      final src = File('lib/ui/ide_shell_chat.dart').readAsStringSync();
      expect(src.contains('_enhancePrompt'), isTrue);
      expect(src.contains('_undoEnhancePrompt'), isTrue);
      // 不触发任何文件/命令工具：调用不带 tools 参数（.streamChat(
      // 跨行书写，取其后首个右括号片段核对）。
      final idx = src.indexOf('.streamChat(');
      expect(idx, greaterThan(0));
      final call = src.substring(idx, src.indexOf(')', idx) + 1);
      expect(call.contains('tools'), isFalse, reason: '增强请求不得携带工具');
      // 撤销快照：增强成功保留原草稿。
      expect(src.contains('_undoDraft = prevDraft'), isTrue);
      // 再次增强前清掉旧快照：否则期间编辑过的新内容会被「撤销」换回更早文本。
      final enhanceIdx = src.indexOf('final prevDraft = _controller.text;');
      expect(enhanceIdx, greaterThan(0));
      final startSeg = src.substring(
        enhanceIdx,
        src.indexOf('try {', enhanceIdx),
      );
      expect(startSeg.contains('_undoDraft = null'), isTrue);
      // 失败不丢草稿：仅 toast 不改控制器。
      expect(src.contains('增强失败，草稿未改动'), isTrue);
    });

    test('composer 含增强按钮与撤销 chip（源码口径）', () {
      final src = File('lib/ui/ide_shell_chat_build.dart').readAsStringSync();
      expect(src.contains('auto_awesome_rounded'), isTrue);
      expect(src.contains('_ComposerUndoChip'), isTrue);
      expect(src.contains('ListenableBuilder'), isTrue);
    });
  });
}
