// B8 可配置 Agent 档案回归：.my_ide/agents/*.yaml 两级加载（项目覆盖全局、
// 损坏文件跳过）、执行层白名单兜底拦截（Ask 档写/命令被拒且说明原因）、
// fileRegex 文件范围生效、切回默认恢复。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_profile_yaml.dart';
import 'package:my_ide/ai/agent_profiles.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode;
import 'package:my_ide/ai/agent_tools.dart' show AgentToolResult;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:path/path.dart' as p;

AiProviderConfig _provider() => AiProviderConfig(
      id: 'p1',
      name: 'P1',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'm1');

void main() {
  late Directory workspace;
  late Directory home;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('b8-profile-ws-');
    home = await Directory.systemTemp.createTemp('b8-profile-home-');
  });

  tearDown(() async {
    if (await workspace.exists()) await workspace.delete(recursive: true);
    if (await home.exists()) await home.delete(recursive: true);
  });

  Future<void> writeProfile(
    Directory base,
    String name,
    String content,
  ) async {
    final dir = Directory(p.join(base.path, '.my_ide', 'agents'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, name)).writeAsString(content);
  }

  group('AgentProfileYamls 两级加载', () {
    test('slug/label/角色提示/工具组/readonly 预设/fileRegex/绑定模型解析', () async {
      await writeProfile(
        workspace,
        'reviewer.yaml',
        'slug: reviewer\n'
            'label: 评审\n'
            'description: 专注于代码评审：只读分析并给出意见。\n'
            'tools: [read_file, list_files, search_text, git_diff]\n'
            'fileRegex: \'^lib/.*\\.dart\$\'\n'
            'model: p1/m1\n'
            'steps: 30\n'
            'budget: 400000\n',
      );
      final loaded = await AgentProfileYamls.load(
        workspaceRoot: workspace.path,
        homeDir: home.path,
      );
      expect(loaded.profiles, hasLength(1));
      final pf = loaded.profiles.first;
      expect(pf.id, 'reviewer');
      expect(pf.label, '评审');
      expect(pf.systemPrompt, contains('代码评审'));
      expect(pf.allowedTools, containsAll(['read_file', 'git_diff']));
      expect(pf.allowedTools, isNot(contains('write_file')));
      expect(pf.fileRegex, '^lib/.*\\.dart\$');
      expect(loaded.bindings['reviewer']?.providerId, 'p1');
      expect(loaded.bindings['reviewer']?.modelId, 'm1');
      expect(pf.recommendedSteps, 30);
      expect(pf.recommendedBudget, 400000);
    });

    test('tools: readonly 预设映射为只读集', () async {
      await writeProfile(
        workspace,
        'ask2.yaml',
        'slug: ask2\nlabel: 问答2\ndescription: 只读问答\ntools: readonly\n',
      );
      final loaded = await AgentProfileYamls.load(
        workspaceRoot: workspace.path,
        homeDir: home.path,
      );
      expect(loaded.profiles.first.allowedTools, AgentProfile.readOnlyTools);
    });

    test('项目同名 slug 覆盖全局；缺 workspace 时只读全局', () async {
      await writeProfile(
        home,
        'shared.yaml',
        'slug: shared\nlabel: 全局版\ndescription: 全局\n',
      );
      final globalOnly = await AgentProfileYamls.load(
        workspaceRoot: null,
        homeDir: home.path,
      );
      expect(globalOnly.profiles.single.label, '全局版');
      await writeProfile(
        workspace,
        'shared.yaml',
        'slug: shared\nlabel: 项目版\ndescription: 项目\n',
      );
      final both = await AgentProfileYamls.load(
        workspaceRoot: workspace.path,
        homeDir: home.path,
      );
      final shared = both.profiles.where((e) => e.id == 'shared').toList();
      expect(shared, hasLength(1), reason: '同名 slug 项目覆盖全局');
      expect(shared.single.label, '项目版');
    });

    test('损坏 yaml 跳过不致命，其余档照常加载', () async {
      await writeProfile(workspace, 'bad.yaml', 'slug: [broken\n:::');
      await writeProfile(
        workspace,
        'good.yaml',
        'slug: good\nlabel: 好\ndescription: ok\n',
      );
      final loaded = await AgentProfileYamls.load(
        workspaceRoot: workspace.path,
        homeDir: home.path,
      );
      expect(loaded.profiles.single.id, 'good');
    });

    test('注册后 byId 命中，清空即切回默认', () async {
      await writeProfile(
        workspace,
        'custom.yaml',
        'slug: custom\nlabel: 自定义\ndescription: x\n',
      );
      final loaded = await AgentProfileYamls.load(
        workspaceRoot: workspace.path,
        homeDir: home.path,
      );
      AgentProfiles.replaceCustomProfiles(loaded.profiles);
      expect(AgentProfiles.byId('custom'), isNotNull);
      expect(AgentProfiles.all.map((e) => e.id), contains('custom'));
      AgentProfiles.replaceCustomProfiles(const []);
      expect(AgentProfiles.byId('custom'), isNull);
      expect(AgentProfiles.byId('code'), isNotNull, reason: '内置档不受影响');
    });
  });

  group('执行层档位策略', () {
    ToolRegistry buildRegistry() => ToolRegistry(gate: ApprovalGate());

    Future<AgentToolResult?> run(
      ToolRegistry registry,
      String tool,
      Map<String, dynamic> args,
    ) => registry.executeWithGuards(
          toolName: tool,
          args: args,
          mode: AgentMode.agent,
          provider: _provider(),
          model: _model(),
          rootPath: workspace.path,
          sessionId: 'b8-exec',
        );

    test('Ask 档（只读白名单）执行层拦截 write_file 且拒信说明档位', () async {
      final registry = buildRegistry();
      registry
        ..profileAllowedTools = AgentProfile.readOnlyTools
        ..profileLabel = '问答';
      final r = await run(registry, 'write_file', {
        'path': 'a.txt',
        'content': 'x',
      });
      expect(r, isNotNull);
      expect(r!.ok, isFalse);
      expect(r.output, contains('问答'));
      expect(r.output, contains('白名单'));
      expect(r.output, contains('write_file'));
    });

    test('Ask 档同样拦截 run_command（执行层兜底）', () async {
      final registry = buildRegistry();
      registry
        ..profileAllowedTools = AgentProfile.readOnlyTools
        ..profileLabel = '问答';
      final r = await run(registry, 'run_command', {'command': 'echo hi'});
      expect(r, isNotNull);
      expect(r!.ok, isFalse);
      expect(r.output, contains('run_command'));
    });

    test('switch_mode 豁免白名单（防锁死）', () async {
      final registry = buildRegistry();
      registry.profileAllowedTools = AgentProfile.readOnlyTools;
      // switch_mode 不在只读集，但必须放行到分发层（无 runner 回调时的
      // 快速报错恰好证明通过了档位白名单层，而非被档位拒绝）。
      final r = await run(registry, 'switch_mode', {
        'target': 'agent',
        'reason': 'test',
      });
      expect(r, isNotNull);
      // 到达分发层（参数级报错）即证明未被档位白名单拒绝。
      expect(r!.output, contains('switch_mode'));
      expect(r.output, isNot(contains('白名单不含')));
    });

    test('fileRegex：范围外写拒绝并说明，范围内目标不被档位层拦截', () async {
      final registry = buildRegistry();
      registry
        ..profileFileRegexRaw = '^lib/.*\\.dart\$'
        ..profileLabel = '受限';
      final blocked = await run(registry, 'write_file', {
        'path': 'README.md',
        'content': 'x',
      });
      expect(blocked, isNotNull);
      expect(blocked!.ok, isFalse);
      expect(blocked.output, contains('文件范围'));
      expect(blocked.output, contains('README.md'));
      // 范围内：档位层放行——用只读 list_files 探测（写路径会进审批
      // 挂起，读工具快速返回；断言输出不含档位拒绝文案）。
      final allowed = await run(registry, 'list_files', {
        'path': 'lib',
      });
      expect(allowed, isNotNull);
      expect(allowed!.output, isNot(contains('文件范围限定')));
    });

    test('move_file 双端都受范围约束（from 范围外同样拒绝）', () async {
      final registry = buildRegistry();
      registry
        ..profileFileRegexRaw = '^lib/'
        ..profileLabel = '受限';
      final r = await run(registry, 'move_file', {
        'from': 'notes.txt',
        'to': 'lib/moved.txt',
      });
      expect(r!.ok, isFalse);
      expect(r.output, contains('notes.txt'));
    });

    test('fileRegex 非法正则降级为不限制（不阻断主流程）', () async {
      final registry = buildRegistry();
      registry
        ..profileFileRegexRaw = '([unclosed'
        ..profileLabel = '受限';
      expect(registry.profilePathAllowedForTest('anything.txt'), isTrue);
      expect(registry.profileFileRegexRaw, isNull,
          reason: '解析失败清空，等价不限制');
    });

    test('切回默认：白名单与范围清空后写不再被档位层拦截', () async {
      final registry = buildRegistry();
      registry
        ..profileAllowedTools = AgentProfile.readOnlyTools
        ..profileFileRegexRaw = '^lib/'
        ..profileLabel = '问答';
      // 切回默认档（code：无白名单无范围）。
      final codeProfile = AgentProfiles.byId('code')!;
      registry
        ..profileAllowedTools = codeProfile.allowedTools
        ..profileFileRegexRaw = codeProfile.fileRegex
        ..profileLabel = codeProfile.label;
      // 用只读 list_files 探测放行（写路径会进审批挂起）。
      final r = await run(registry, 'list_files', {
        'path': '.',
      });
      expect(r, isNotNull);
      expect(r!.output, isNot(contains('白名单不含')));
      expect(r.output, isNot(contains('文件范围限定')));
    });
  });
}
