// D 组（D54-D59）缺陷修复回归：MCP OAuth URL 注入防护、schema 清洗保留
// array、托管策略 deny 竞态、cron 首拍槽位记账、卡片回灌 dispatch 接线、
// HTTP 超时孤儿响应排干。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_client.dart' show McpToolDef;
import 'package:my_ide/mcp/mcp_oauth.dart';

void main() {
  group('D54 OAuth URL 白名单 + Windows explorer 直开', () {
    test('非 http(s) scheme 被拒绝', () {
      for (final bad in [
        'javascript:alert(1)',
        'file:///etc/passwd',
        'data:text/html,x',
      ]) {
        expect(McpOAuthClient.isSafeBrowserUri(Uri.parse(bad)), isFalse,
            reason: '非 http(s) scheme 应拒绝：$bad');
      }
    });

    test('OAuth 多参数 URL（& 分隔符）放行——注入防护改由 explorer 规避',
        () {
      for (final ok in [
        'https://accounts.example.com/o/oauth2/auth?client_id=abc&state=x',
        'https://login.example.com/authorize?redirect_uri=https%3A%2F%2Fapp.test%2Fcb&scope=read',
      ]) {
        expect(McpOAuthClient.isSafeBrowserUri(Uri.parse(ok)), isTrue,
            reason: '多参数授权 URL 应放行：$ok');
      }
    });

    test('源码口径：Windows 打开改 explorer.exe，不再走 cmd start', () {
      final src =
          File('lib/mcp/mcp_oauth.dart').readAsStringSync();
      expect(src.contains("Process.run('explorer'"), isTrue,
          reason: 'D54：explorer 直开，cmd start 的 & 注入面消除');
      expect(src.contains("'/c', 'start'"), isFalse,
          reason: 'D54：cmd /c start 调用已移除');
    });

    test('正常 OAuth URL（含 percent-encoding）放行', () {
      for (final ok in [
        'https://accounts.example.com/o/oauth2/auth?client_id=abc&state=x',
        'http://127.0.0.1:8080/callback?code=123',
        'https://login.example.com/authorize?redirect_uri=https%3A%2F%2Fapp.test%2Fcb',
      ]) {
        expect(McpOAuthClient.isSafeBrowserUri(Uri.parse(ok)), isTrue,
            reason: '正常授权 URL 应放行：$ok');
      }
    });
  });

  group('D55 schema 清洗保留 array 类型', () {
    test('array+items 清洗后 type 仍为 array，items 递归清洗', () {
      final cleaned = McpToolDef.sanitizeInputSchema({
        'type': 'object',
        'properties': {
          'tags': {
            'type': 'array',
            'items': {'type': 'string', r'$ref': '#/x'},
          },
          'name': {'type': 'string'},
        },
        'required': ['tags', 'name'],
      });
      final props = cleaned['properties'] as Map;
      expect((props['tags'] as Map)['type'], 'array',
          reason: 'D55：数组参数不得被改写为 object');
      final items = (props['tags'] as Map)['items'] as Map;
      expect(items.containsKey(r'$ref'), isFalse,
          reason: r'items 内 $ref 仍被清洗');
      // required 过滤保持。
      expect((cleaned['required'] as List), containsAll(['tags', 'name']));
    });

    test(r'$ref/allOf/anyOf/oneOf 仍被移除（非法组合不致 LLM 400）', () {
      final cleaned = McpToolDef.sanitizeInputSchema({
        'type': 'object',
        r'$ref': '#/defs/x',
        'allOf': [{'type': 'object'}],
        'properties': {'a': {'type': 'string'}},
      });
      expect(cleaned.containsKey(r'$ref'), isFalse);
      expect(cleaned.containsKey('allOf'), isFalse);
    });

    test('深层嵌套（>3 层）items 降级为 string 不炸', () {
      final deep = <String, dynamic>{
        'type': 'array',
        'items': {
          'type': 'array',
          'items': {
            'type': 'array',
            'items': {'type': 'array'},
          },
        },
      };
      final cleaned = McpToolDef.sanitizeInputSchema({
        'type': 'object',
        'properties': {'deep': deep},
      });
      final props = cleaned['properties'] as Map;
      final deepItems = ((props['deep'] as Map)['items'] as Map);
      expect(deepItems['type'], 'array', reason: '第 1 层 array 保留');
      final inner = deepItems['items'] as Map;
      expect(inner['type'], 'array', reason: '第 2 层 array 保留');
      // depth>=3 的后代降级为 string。
      expect((inner['items'] as Map)['type'], 'string');
    });
  });

  group('D56/D57/D59 源码口径锚定', () {
    test('D56：连接前 await 策略重载 + 重载后复查在途 denied 连接', () {
      final src = File('lib/mcp/mcp_manager.dart').readAsStringSync();
      expect(src.contains('await _managedReload;'), isTrue,
          reason: 'D56：_connectInner 毒配置检查前等策略就绪');
      expect(src.contains('rejectionFor(entry.value.config.name)'), isTrue,
          reason: 'D56：策略重载后对在途会话复查 denied 并断开');
    });

    test('D57：cron 首拍槽位记为计划时刻（now+delay）', () {
      final src = File('lib/ai/cron_scheduler.dart').readAsStringSync();
      expect(
          src.contains('_scheduledSlot[job.id] = DateTime.now().add(delay);'),
          isTrue,
          reason: 'D57：首拍不双跑的关键记账修复');
    });

    test('D59：MCP/飞书/钉钉超时均持 future 排干孤儿响应', () {
      final proto =
          File('lib/mcp/mcp_client_protocol.dart').readAsStringSync();
      expect(proto.contains('_drainLateMcpResponse'), isTrue,
          reason: 'D59：MCP _rpc/_notify 排干迟到响应');
      final feishu = File('lib/ai/feishu_connector.dart').readAsStringSync();
      expect(feishu.contains('_drainLateFeishuResponse'), isTrue,
          reason: 'D59：飞书 _create/_reply 排干');
      final dt = File('lib/ai/dingtalk_connector.dart').readAsStringSync();
      expect(dt.contains('_drainLateResponse(respFuture);'), isTrue,
          reason: 'D59：钉钉 webhook 分片发送排干');
    });
  });
}
