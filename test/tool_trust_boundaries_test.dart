import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/mcp/mcp_config.dart';
import 'package:my_ide/mcp/mcp_sampling.dart';
import 'package:my_ide/skills/skill_manager.dart';

/// 本轮信任边界与数值口径回归（自检审计闭环）：
/// - ToolArgs：poll_task.wait 双形态、browser_wait 事件档、必填对齐、
///   整数口径、复合类型拒绝、坐标空间、触摸/窗口上限、spawn 结构；
/// - 注册表：高危/技能风险表补齐、纯 diff 路径提取、规则总量与 glob 缓存；
/// - MCP 配置：数字安全解析、逐条跳过、url scheme 收口；
/// - Skill 清单与 schema 对齐（103）。

String readLibFile(String rel) => File('lib/$rel').readAsStringSync();

void main() {
  group('poll_task.wait 双形态归一', () {
    test('wait:true 与 wait:1 均归一为等待；缺省 waitSeconds=30', () {
      final t = ToolArgs.validate('poll_task', {'taskId': 'x', 'wait': true});
      expect(t.ok, isTrue, reason: t.error);
      expect(t.args['wait'], isTrue);
      expect(t.args['waitSeconds'], 30);

      final n = ToolArgs.validate('poll_task', {'taskId': 'x', 'wait': 5});
      expect(n.ok, isTrue, reason: n.error);
      expect(n.args['wait'], isTrue);
      expect(n.args['waitSeconds'], 5);

      final bad = ToolArgs.validate('poll_task', {'taskId': 'x', 'wait': 'yes'});
      expect(bad.ok, isFalse);
    });
  });

  group('browser_wait 事件档', () {
    test('waitMode 单独合法，枚举非法与组合冲突被拒', () {
      final ok = ToolArgs.validate('browser_wait', {
        'waitMode': 'request',
        'urlPattern': 'api',
      });
      expect(ok.ok, isTrue, reason: ok.error);

      final badMode = ToolArgs.validate('browser_wait', {'waitMode': 'nope'});
      expect(badMode.ok, isFalse);

      final conflict = ToolArgs.validate('browser_wait', {
        'waitMode': 'request',
        'selector': '#a',
      });
      expect(conflict.ok, isFalse);
    });
  });

  group('必填对齐 schema', () {
    test('read_media path 必填；lsp line/character 必填；显式空 newText 放行', () {
      expect(ToolArgs.validate('read_media', {}).ok, isFalse);
      expect(
        ToolArgs.validate('read_media', {'path': 'a.png'}).ok,
        isTrue,
      );
      expect(
        ToolArgs.validate('lsp_definition', {'path': 'a.dart'}).ok,
        isFalse,
      );
      expect(
        ToolArgs.validate('lsp_definition', {
          'path': 'a.dart',
          'line': 0,
          'character': 0,
        }).ok,
        isTrue,
      );
      // edit_file：缺失 newText 拒，显式空串（合法删除）放行。
      expect(
        ToolArgs.validate('edit_file', {'path': 'a', 'oldText': 'x'}).ok,
        isFalse,
      );
      expect(
        ToolArgs.validate('edit_file', {
          'path': 'a',
          'oldText': 'x',
          'newText': '',
        }).ok,
        isTrue,
      );
    });
  });

  group('整数与标量口径', () {
    test('boundedInt 非整数拒绝；复合类型冒充字符串拒绝', () {
      final f = ToolArgs.validate('read_file', {
        'path': 'a.txt',
        'offset': 1.5,
      });
      expect(f.ok, isFalse);
      final c = ToolArgs.validate('read_file', {
        'path': {'evil': 1},
      });
      expect(c.ok, isFalse);
    });
  });

  group('coordinate_space 枚举', () {
    test('pixels/normalized 合法归一，非法值拒绝，batch 子动作逐项校验', () {
      final ok = ToolArgs.validate('computer_click', {
        'x': 10,
        'y': 10,
        'coordinate_space': 'Pixels',
      });
      expect(ok.ok, isTrue, reason: ok.error);
      expect(ok.args['coordinate_space'], 'pixels');

      final bad = ToolArgs.validate('computer_click', {
        'x': 10,
        'y': 10,
        'coordinate_space': 'pixel',
      });
      expect(bad.ok, isFalse);

      final batch = ToolArgs.validate('computer_batch', {
        'actions': [
          {
            'name': 'computer_click',
            'args': {'x': 1, 'y': 2, 'coordinate_space': 'pixel'},
          },
        ],
      });
      expect(batch.ok, isFalse);
    });
  });

  group('触摸/窗口数值上限', () {
    test('极大坐标在校验层拒绝', () {
      final t = ToolArgs.validate('browser_touch', {
        'action': 'tap',
        'x': 99999,
        'y': 10,
      });
      expect(t.ok, isFalse);
      final w = ToolArgs.validate('browser_window', {'width': 99999});
      expect(w.ok, isFalse);
      final okW = ToolArgs.validate('browser_window', {'width': 800});
      expect(okW.ok, isTrue, reason: okW.error);
    });
  });

  group('apply_patch 纯 diff 路径与体积', () {
    test('diff 头路径参与区外/受保护判定；超长 diff 拒绝', () {
      final src = readLibFile('ai/tool_registry.dart');
      expect(src.contains("RegExp("), isTrue);
      expect(src.contains("head != '/dev/null'"), isTrue);
      expect(src.contains("if (toolName == 'apply_patch') return _patchPaths(args);"), isTrue);
      // 纯 diff 形态经 _patchPaths 提取（源码口径：diff 头解析在 _patchPaths 内）。
      final args = ToolArgs.validate('apply_patch', {
        'patches': [
          {
            'diff': '--- a/package.json\n+++ b/package.json\n@@ -1 +1 @@\n-a\n+b\n',
          },
        ],
      });
      expect(args.ok, isTrue, reason: args.error);
      final huge = ToolArgs.validate('apply_patch', {
        'patches': [
          {'path': 'a.txt', 'diff': 'x' * 100001},
        ],
      });
      expect(huge.ok, isFalse);
    });
  });

  group('注册表风险表补齐', () {
    test('highRisk 与 skillRisk 含本轮补齐成员', () {
      for (final name in [
        'browser_open',
        'browser_scroll',
        'browser_hover',
        'browser_dialog',
      ]) {
        expect(ToolRegistry.isHighRiskToolForTest(name), isTrue, reason: name);
      }
      for (final name in [
        'browser_attach',
        'browser_trace',
        'browser_highlight',
        'browser_record',
        'browser_route',
        'browser_cookies',
        'browser_permissions',
        'browser_storage_import',
      ]) {
        expect(
          ToolRegistry.isSkillRiskToolForTest(name),
          isTrue,
          reason: name,
        );
      }
      final summary = ToolRegistry.browserOpenSummary({
        'url': 'https://example.com',
        'initScript': 'evil()',
        'certBypass': true,
      });
      expect(summary.contains('initScript'), isTrue);
      expect(summary.contains('certBypass'), isTrue);
    });
  });

  group('spawn_subagent 结构', () {
    test('inherit_context/mode/files 类型非法被拒', () {
      expect(
        ToolArgs.validate('spawn_subagent', {
          'task': 'x',
          'inherit_context': 'true',
        }).ok,
        isFalse,
      );
      expect(
        ToolArgs.validate('spawn_subagent', {'task': 'x', 'mode': 3}).ok,
        isFalse,
      );
      expect(
        ToolArgs.validate('spawn_subagent', {'task': 'x', 'files': 'a'}).ok,
        isFalse,
      );
      expect(
        ToolArgs.validate('spawn_subagent', {'task': 'x'}).ok,
        isTrue,
      );
    });
  });

  group('MCP 配置安全解析', () {
    test('毒数字回落默认，url 非 http(s) 置空', () {
      final cfg = McpServerConfig.fromJson({
        'id': 's1',
        'transport': 'http',
        'url': 'file:///etc/passwd',
        'timeoutSeconds': '45',
        'maxTools': 1e999,
      });
      expect(cfg.timeoutSeconds, 45);
      expect(cfg.maxTools, 40);
      expect(cfg.url, isEmpty);

      final ok = McpServerConfig.fromJson({
        'id': 's2',
        'transport': 'http',
        'url': 'http://127.0.0.1:8080/mcp',
        'timeoutSeconds': 9999,
      });
      expect(ok.url, 'http://127.0.0.1:8080/mcp');
      expect(ok.timeoutSeconds, 300);
    });
  });

  group('Skill 清单对齐', () {
    test('knownToolNames 103 项含本轮补齐 16 项', () {
      expect(SkillManager.knownToolNames.length, 103);
      for (final name in [
        'browser_cookies',
        'browser_storage_export',
        'mcp_output_read',
        'request_manual_command',
        'set_goal',
        'switch_mode',
        'web_search',
      ]) {
        expect(SkillManager.knownToolNames.contains(name), isTrue, reason: name);
      }
    });
  });

  group('规则总量与 glob 缓存', () {
    test('超长 pattern 丢弃；大列表截断 1000', () {
      final long = AutoApprovalRule.fromJson({
        'tool': 'run_command',
        'pattern': 'x' * 5000,
        'action': 'auto',
      });
      expect(long, isNull);
      final rules = AutoApprovalRule.parseList(
        '[${List.generate(1500, (i) => '{"tool":"t$i","pattern":"p","action":"auto"}').join(',')}]',
      );
      expect(rules.length, 1000);
    });
  });

  group('采样输入有界', () {
    test('常量存在且有界', () {
      expect(McpSamplingBridge.maxInputMessages, 50);
      expect(McpSamplingBridge.maxInputCharsPerMessage, 16 * 1024);
      expect(McpSamplingBridge.maxSystemPromptChars, 8 * 1024);
    });
  });

  group('写链头上限钩子', () {
    test('默认 120s', () {
      expect(AgentTools.writeChainHeadCapForTest.inSeconds, 120);
    });
  });
}
