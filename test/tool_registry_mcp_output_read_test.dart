// A2：MCP 超长输出续读死路回归——截断注记此前指引 "mcp_read_output"，
// 该名全库无 dispatch/schema，模型照注记调用恒被"未知工具"拒收；真可用
// 的是只读直达分支的 mcp_output_read。本文件锁定：
// 1) archiveTruncatedOutput 注记文本指向 mcp_output_read；
// 2) mcp_output_read 已注册进 schema（path 必填，offset/limit 可选）；
// 3) 闭环：截断注记 → 模型按注记调 mcp_output_read → 读到后续页。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode;
import 'package:my_ide/ai/agent_tool_schemas.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/mcp/mcp_client.dart' show McpCallResult;
import 'package:my_ide/mcp/mcp_manager.dart';
import 'package:path/path.dart' as p;
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/safe_delete.dart';

AiProviderConfig _provider() => AiProviderConfig(
      id: 'a2',
      name: 'a2',
      baseUrl: 'http://127.0.0.1',
      fullUrl: true,
    );

AiModelOption _model() => AiModelOption(id: 'm');

void main() {
  group('A2 mcp_output_read 续读闭环', () {
    test('截断注记指向 mcp_output_read（旧名 mcp_read_output 已不可达）', () async {
      final dir = await Directory.systemTemp.createTemp('a2-note-');
      McpManager.mcpOutputsDirOverrideForTest = dir;
      addTearDown(() {
        McpManager.mcpOutputsDirOverrideForTest = null;
        try {
          safeDeleteDirSync(dir);
        } catch (_) {}
      });
      final archived = await McpManager.archiveTruncatedOutput(
        sessionId: 's-a2-note',
        toolName: 'mcp__srv__echo',
        result: McpCallResult(
          ok: true,
          output: 'x' * 100,
          fullOutput: 'y' * 100,
        ),
      );
      expect(archived, isNotNull, reason: 'fullOutput 非空应落盘并生成注记');
      expect(archived!.note, contains('mcp_output_read'),
          reason: 'A2 修复前注记写 mcp_read_output（无 dispatch/schema，死路）');
      expect(archived.note, isNot(contains('mcp_read_output')));
      expect(archived.note, contains('offset/limit'));
    });

    test('mcp_output_read 注册进 schema：path 必填，offset/limit 可选', () {
      final schemas = AgentToolSchemas.base();
      final fn = schemas
          .map((e) => Map<String, dynamic>.from(e))
          .map((e) => Map<String, dynamic>.from(e['function'] as Map))
          .firstWhere((f) => f['name'] == 'mcp_output_read', orElse: () => {});
      expect(fn, isNotEmpty,
          reason: 'A2 修复前 mcp_output_read 无 schema，模型不可见');
      final params = Map<String, dynamic>.from(fn['parameters'] as Map);
      final props = Map<String, dynamic>.from(params['properties'] as Map);
      final required =
          (params['required'] as List?)?.cast<String>() ?? const <String>[];
      expect(required, contains('path'));
      expect(props.keys, containsAll(['path', 'offset', 'limit']));
      // 与工具层/参数钳制一致：limit 单页上限 65536。
      expect('${props['limit']['description']}', contains('65536'));
      // ToolArgs 分支同源存在（此前 default 判未知工具）。
      expect(ToolArgs.validate('mcp_output_read', {'path': 'a.txt'}).ok, isTrue);
      expect(ToolArgs.validate('mcp_output_read', const {}).ok, isFalse,
          reason: 'path 必填');
    });

    test('B2 artifacts 目录被替换为符号链接时拒绝读取', () async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate);
      final root = await Directory.systemTemp.createTemp('b2-symlink-');
      final outside = await Directory.systemTemp.createTemp('b2-outside-');
      addTearDown(() async {
        await reg.dispose();
        gate.dispose();
        try {
          await root.delete(recursive: true);
        } catch (_) {}
        try {
          await outside.delete(recursive: true);
        } catch (_) {}
      });
      // 工作区外放一个“artifact”，再把 .my_ide/artifacts 指向它。
      await File(p.join(outside.path, 'leak.txt')).writeAsString('secret');
      await Directory(p.join(root.path, '.my_ide')).create(recursive: true);
      await Link(p.join(root.path, '.my_ide', 'artifacts')).create(outside.path);

      final r = await reg.executeWithGuards(
        toolName: 'mcp_output_read',
        args: {'path': '.my_ide/artifacts/leak.txt'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-b2',
      );
      expect(r?.ok, isFalse, reason: 'B2：父目录符号链接必须 fail-closed');
      expect(r?.output ?? '', isNot(contains('secret')));
    });

    test('闭环：按截断注记调 mcp_output_read 分页读完全文', () async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate);
      final root = await Directory.systemTemp.createTemp('a2-loop-');
      addTearDown(() async {
        await reg.dispose();
        gate.dispose();
        try {
          if (await root.exists()) await root.delete(recursive: true);
        } catch (_) {}
      });
      // 落一份 45000 字符的 artifact：默认单页 20000，必须两次续读。
      final artDir = Directory(p.join(root.path, '.my_ide', 'artifacts'));
      await artDir.create(recursive: true);
      final full = List<String>.generate(45000, (i) => '${i % 10}').join();
      await File(p.join(artDir.path, 'mcp-echo.txt')).writeAsString(full);
      const rel = '.my_ide/artifacts/mcp-echo.txt';

      // 模型照注记首调：不传 offset（默认 0）。
      final p1 = await reg.executeWithGuards(
        toolName: 'mcp_output_read',
        args: {'path': rel},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a2-loop',
      );
      expect(p1?.ok, isTrue, reason: p1?.output);
      expect(p1?.output, contains('[artifact 分页]'));
      expect(p1?.output, contains('全文共 45000 字符'));
      expect(p1?.output, contains('剩余 25000 字符'));
      // 首页即正文前 20000 字符（模型无需 read_file 整读）。
      expect(p1?.output, contains(full.substring(0, 1000)));
      // 注记提示下一页 offset：模型按提示递进（照 note 文案闭环）。
      expect(p1?.output, contains('再次调用 mcp_output_read'));
      expect(p1?.output, contains('offset=20000'));

      final p2 = await reg.executeWithGuards(
        toolName: 'mcp_output_read',
        args: {'path': rel, 'offset': 20000},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a2-loop',
      );
      expect(p2?.ok, isTrue, reason: p2?.output);
      expect(p2?.output, contains('剩余 5000 字符'));
      expect(p2?.output, contains('offset=40000'));
      expect(p2?.output, contains(full.substring(20000, 20100)));
      // 第三页（offset=40000）：收尾到末尾。
      final p3 = await reg.executeWithGuards(
        toolName: 'mcp_output_read',
        args: {'path': rel, 'offset': 40000},
        mode: AgentMode.agent,
        provider: _provider(),
        model: _model(),
        rootPath: root.path,
        sessionId: 's-a2-loop',
      );
      expect(p3?.ok, isTrue, reason: p3?.output);
      expect(p3?.output, contains('已到末尾'));
      expect(p3?.output, contains(full.substring(44000)));
    });
  });
}