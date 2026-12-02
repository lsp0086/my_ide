import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_client.dart';
import 'package:my_ide/ai/agent_runner.dart';
import 'package:my_ide/ai/chat_store.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/skills/skill_manager.dart';
import 'package:my_ide/skills/skill_model.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

AiProviderConfig _provider() => AiProviderConfig(
  id: 'test-provider',
  name: 'Test',
  baseUrl: 'http://127.0.0.1',
  fullUrl: true,
);

/// 记录请求并回复固定文本的假客户端。
class _RecordingClient extends AgentClient {
  _RecordingClient();

  final List<List<Map<String, dynamic>>> requests = [];

  @override
  Stream<AgentStreamEvent> streamChatWithTools({
    required AiProviderConfig provider,
    required AiModelOption model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    bool toolChoiceAuto = true,
    String? previousResponseId,
    String sessionId = '',
    int? maxTokens,
  }) async* {
    requests.add([for (final m in messages) Map<String, dynamic>.from(m)]);
    yield AgentStreamEvent(content: '已执行 skill');
    yield AgentStreamEvent(done: true, terminated: true);
  }
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  group('B11 params frontmatter 解析', () {
    test('required/default/description 结构化解析；标量值容忍为 description', () {
      final parsed = SkillMdParser.parse(
        '---\nname: deploy-check\ndescription: 部署检查\n'
        'params:\n'
        '  env:\n    description: 目标环境\n    required: true\n'
        '  region:\n    description: 区域\n    default: cn-north\n'
        '  note: 仅描述\n---\n\n正文\n',
        directoryName: 'deploy-check',
      );
      expect(parsed.params.length, 3);
      expect(parsed.params['env']!.required, isTrue);
      expect(parsed.params['env']!.description, '目标环境');
      expect(parsed.params['env']!.defaultValue, isNull);
      expect(parsed.params['region']!.required, isFalse);
      expect(parsed.params['region']!.defaultValue, 'cn-north');
      expect(parsed.params['note']!.description, '仅描述');
      expect(parsed.params['note']!.required, isFalse);
    });

    test('无 params 声明 → 空 map（行为不变）', () {
      final parsed = SkillMdParser.parse(
        '---\nname: plain\ndescription: 无参数\n---\n\n正文\n',
        directoryName: 'plain',
      );
      expect(parsed.params, isEmpty);
    });
  });

  group('B11 参数解析与渲染', () {
    test('parseArgs：key=value 与 --key=value；自由文本 token 忽略', () {
      expect(SkillParams.parseArgs('env=prod region=cn-north'), {
        'env': 'prod',
        'region': 'cn-north',
      });
      expect(SkillParams.parseArgs('--env=prod 帮我检查'), {
        'env': 'prod',
      });
      expect(SkillParams.parseArgs(''), isEmpty);
      expect(SkillParams.parseArgs('自由文本 无等号'), isEmpty);
    });

    test('render：实参注入 {{key}}/{{params.key}}，缺省用 default', () {
      final params = {
        'env': const SkillParam(name: 'env', required: true),
        'region': const SkillParam(
          name: 'region',
          defaultValue: 'cn-north',
        ),
      };
      final out = SkillParams.render(
        body: '部署到 {{env}}（{{params.env}}），区域 {{region}}，'
            '未声明 {{unknown}} 保留',
        params: params,
        args: {'env': 'prod'},
      );
      expect(out, contains('部署到 prod（prod）'));
      expect(out, contains('区域 cn-north'));
      expect(out, contains('{{unknown}}'));
    });

    test('缺必填参数抛 SkillParamException 且报错含参数名', () {
      final params = {
        'env': const SkillParam(name: 'env', required: true),
        'ticket': const SkillParam(name: 'ticket', required: true),
      };
      expect(
        () => SkillParams.render(
          body: '部署 {{env}} {{ticket}}',
          params: params,
          args: {'env': 'prod'},
        ),
        throwsA(
          isA<SkillParamException>().having(
            (e) => '$e',
            'message',
            contains('ticket'),
          ),
        ),
      );
    });
  });

  group('B11 硬路由带参注入（cron prompt 同链）', () {
    late Directory root;
    late _RecordingClient client;
    late AgentRunner runner;
    late ChatStore chats;
    late String sid;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('b11-skill-');
      final skillDir = Directory(p.join(root.path, '.my_ide', 'skills', 'deploy-check'));
      await skillDir.create(recursive: true);
      await File(p.join(skillDir.path, 'SKILL.md')).writeAsString(
        '---\nname: deploy-check\ndescription: 部署检查\n'
        'params:\n  env:\n    description: 目标环境\n    required: true\n---\n\n'
        '部署检查：环境 {{env}}\n',
      );
      final skillDir2 = Directory(p.join(root.path, '.my_ide', 'skills', 'greet'));
      await skillDir2.create(recursive: true);
      await File(p.join(skillDir2.path, 'SKILL.md')).writeAsString(
        '---\nname: greet\ndescription: 问候\n'
        'params:\n  name:\n    description: 名字\n    required: true\n'
        '  tone:\n    default: 正式\n---\n\n向 {{name}} 问好（{{tone}}）\n',
      );
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      client = _RecordingClient();
      chats = ChatStore();
      final cps = CheckpointStore();
      runner = AgentRunner(chats: chats, checkpoints: cps, client: client);
      await SkillManager.instance.ensureLoaded(workspaceRoot: root.path);
      addTearDown(() async {
        runner.dispose();
        cps.dispose();
        chats.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      await chats.loadForProject(root.path);
      await chats.newChat();
      sid = chats.active!.id;
    });

    test('带参触发：渲染后的实参注入模型请求', () async {
      // cron 场景同链：prompt = '/deploy-check env=prod'。
      await runner.run(
        sessionId: sid,
        userText: '/deploy-check env=prod',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: root.path,
      );
      expect(client.requests, hasLength(1));
      final all = client.requests.first
          .map((m) => '${m['content']}')
          .join('\n');
      expect(all, contains('【已自动加载 Skill：deploy-check】'));
      expect(all, contains('部署检查：环境 prod'));
      expect(all, isNot(contains('{{env}}')));
    });

    test('缺必填参数：显式报错进请求而非占位符原文', () async {
      await runner.run(
        sessionId: sid,
        userText: '/deploy-check',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: root.path,
      );
      final all = client.requests.first
          .map((m) => '${m['content']}')
          .join('\n');
      expect(all, contains('【skill 参数错误】'));
      expect(all, contains('缺少必填参数：env'));
      expect(all, contains('用法：/deploy-check'));
      expect(all, isNot(contains('部署检查：环境 {{env}}')));
    });

    test('可选参数缺省用默认值', () async {
      await runner.run(
        sessionId: sid,
        userText: '/greet name=小明',
        provider: _provider(),
        model: AiModelOption(id: 'test-model'),
        rootPath: root.path,
      );
      final all = client.requests.first
          .map((m) => '${m['content']}')
          .join('\n');
      expect(all, contains('向 小明 问好（正式）'));
    });
  });
}
