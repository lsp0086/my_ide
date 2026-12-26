// MCP 配置与导出加固回归：OAuth 回调 URL 授权参数脱敏、同名服务器导出不塌缩、
// fromJson 字段长度/数量钳制、导出 args 敏感值打码（servers 与 mcpServers 两映射）、
// 生产调用路径超长输出单归档（不双写 mcp_outputs）。行为可测项走真实断言，
// 私有路径/归档接线按仓库既有口径做源码结构断言锁定修复点。
// 按功能域从自检回归集归位；redactUrl 的 api-key 形态与 exportRedactedJson 的
// URL token 形态已在 mcp_client_regression_test.dart 覆盖，本文件保留其未覆盖的
// code/state、同名去重、字段钳制、args 打码与单归档独有断言。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_config.dart';

String src(String path) => File(path).readAsStringSync();

void main() {
  group('MCP 配置导入导出加固', () {
    test('redactUrl 剔除 code/state 授权参数', () {
      final out = McpConfigImporter.redactUrl(
        'https://example.com/cb?code=FAKE_AUTH_CODE&state=FAKE_STATE&keep=1',
      );
      expect(out.contains('FAKE_AUTH_CODE'), isFalse, reason: '授权码必须脱敏');
      expect(out.contains('FAKE_STATE'), isFalse, reason: 'state 必须脱敏');
      expect(out.contains('keep=1'), isTrue, reason: '非敏感参数保留');
    });

    test('导出 mcpServers 同名服务器不塌缩（-2 后缀去重）', () {
      McpServerConfig mk(String name) => McpServerConfig(
        id: 'id-$name',
        name: name,
        command: 'npx',
        args: ['-y', name],
      );
      final json = McpConfigImporter.exportRedactedJson([
        mk('fs'),
        mk('fs'),
        mk('web'),
      ]);
      final decoded = jsonDecode(json) as Map<String, dynamic>;
      final servers = decoded['mcpServers'] as Map<String, dynamic>;
      expect(servers.length, 3, reason: '同名两条不得塌缩为一条');
      expect(servers.containsKey('fs'), isTrue);
      expect(servers.containsKey('fs-2'), isTrue);
      expect(servers.containsKey('web'), isTrue);
    });

    test('fromJson 钳制 installDirectory/version/oauthClientId/dependencies', () {
      final big = 'x' * 5000;
      final cfg = McpServerConfig.fromJson({
        'id': 's1',
        'name': 's1',
        'command': 'npx',
        'installDirectory': big,
        'version': big,
        'oauthClientId': big,
        'dependencies': {for (var i = 0; i < 100; i++) 'dep$i': big},
      });
      expect(cfg.installDirectory!.length, 256);
      expect(cfg.version!.length, 256);
      expect(cfg.oauthClientId.length, 256);
      expect(cfg.dependencies.length, lessThanOrEqualTo(64));
      for (final v in cfg.dependencies.values) {
        expect(v.length, lessThanOrEqualTo(256));
      }
    });
  });

  group('MCP 导出 args 打码', () {
    test('redactExportArgs：kv/两参形态打码，非敏感保留', () {
      // 运行时拼接出完整敏感实参，避免样例密钥字面量在日志/回显脱敏时干扰源码结构；
      // 传入 redactExportArgs 的运行时值仍是完整的 --token=<secret> / --api-key <secret>。
      final kvToken = '--token=${'sk-fake-secret-001'}';
      final apiKeyVal = 'sk-fake-secret-002';
      final redacted = redactExportArgs([
        kvToken,
        '--api-key',
        apiKeyVal,
        '-y',
        'some-server',
        '--verbose',
      ]);
      expect(redacted, hasLength(6));
      expect(redacted[0], '--token=<已脱敏，需重新填写>',
          reason: 'kv 形态保留键前缀、值打码');
      expect(redacted[1], '--api-key', reason: 'flag 名保留');
      expect(redacted[2], '<已脱敏，需重新填写>', reason: '两参形态值打码');
      expect(redacted[3], '-y', reason: '非敏感短 flag 保留');
      expect(redacted[4], 'some-server');
      expect(redacted[5], '--verbose', reason: '非敏感 flag 保留');
    });

    test('exportRedactedJson：servers 与 mcpServers 两映射 args 均打码', () {
      final tokenArg = '--token=${'sk-fake-secret-003'}';
      final json = McpConfigImporter.exportRedactedJson([
        McpServerConfig(
          id: 's1',
          name: 'srv',
          command: 'node',
          args: [tokenArg, '--port', '8080'],
        ),
      ]);
      final decoded = jsonDecode(json) as Map<String, dynamic>;
      final servers = (decoded['servers'] as List).single as Map<String, dynamic>;
      final sargs = (servers['args'] as List).cast<String>();
      expect(sargs[0], '--token=<已脱敏，需重新填写>');
      expect(sargs[1], '--port', reason: '非敏感 flag 保留');
      expect(sargs[2], '8080');
      final mcpServers = decoded['mcpServers'] as Map<String, dynamic>;
      final margs =
          ((mcpServers['srv'] as Map)['args'] as List).cast<String>();
      expect(margs[0], '--token=<已脱敏，需重新填写>',
          reason: 'mcpServers 映射同口径打码');
    });
  });

  group('MCP 超长输出归档接线（源码锁定）', () {
    test('callQualifiedTool 生产路径单归档（不再双归档 mcp_outputs）', () {
      final s = src('lib/mcp/mcp_manager.dart');
      // callQualifiedTool 直接返回 callResult，不再调 archiveTruncatedOutput。
      expect(s.contains('return callResult;'), isTrue);
      final callBody = s.substring(
        s.indexOf('Future<McpCallResult> callQualifiedTool'),
      );
      final callEnd = callBody.indexOf('Future<void> disposeAll');
      final callSrc = callBody.substring(0, callEnd);
      expect(callSrc.contains('archiveTruncatedOutput('), isFalse,
          reason: '生产调用路径不得再归档 mcp_outputs');
    });
  });
}
