import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode, ApprovalAction;
import 'package:my_ide/ai/agent_tools.dart';
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/workspace/workspace_search.dart';
import 'package:path/path.dart' as p;

/// B5/B10 回归：写类工具落盘成功统一失效搜索 10s 缓存（含 patch 的
/// 分发口单点），hitsSensitive 敏感路径名单扩充后命中不进缓存。
AiProviderConfig _provider() => AiProviderConfig(
  id: 't',
  name: 't',
  baseUrl: 'http://127.0.0.1',
  fullUrl: true,
);

void main() {
  late Directory workspace;
  late AgentTools tools;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('search-cache-');
    tools = AgentTools(rootPath: workspace.path);
  });

  tearDown(() async {
    WorkspaceSearch.clearRecentCache();
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  Future<void> populateCache() async {
    final s = await tools.execute('search_text', {'query': 'needle'});
    expect(s.ok, isTrue, reason: s.output);
    expect(WorkspaceSearch.recentCacheSizeForTest(), greaterThan(0),
        reason: '前置：命中结果进 10s 缓存');
  }

  group('B5 写路径统一失效搜索缓存', () {
    test('edit_file 落盘后缓存失效', () async {
      final f = File(p.join(workspace.path, 'a.txt'));
      await f.writeAsString('needle-here');
      await populateCache();
      final r = await tools.execute('edit_file', {
        'path': 'a.txt',
        'oldText': 'needle-here',
        'newText': 'needle-there',
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(WorkspaceSearch.recentCacheSizeForTest(), 0,
          reason: 'edit 写盘后必须失效缓存，否则 10s 内命中旧快照');
    });

    test('delete_file / move_file / copy_file 落盘后缓存失效', () async {
      await File(p.join(workspace.path, 'd.txt')).writeAsString('needle-d');
      await populateCache();
      final rd = await tools.execute('delete_file', {'path': 'd.txt'});
      expect(rd.ok, isTrue, reason: rd.output);
      expect(WorkspaceSearch.recentCacheSizeForTest(), 0);

      await File(p.join(workspace.path, 'm.txt')).writeAsString('needle-m');
      await populateCache();
      final rm = await tools.execute('move_file', {
        'from': 'm.txt',
        'to': 'm2.txt',
      });
      expect(rm.ok, isTrue, reason: rm.output);
      expect(WorkspaceSearch.recentCacheSizeForTest(), 0);

      final rc = await tools.execute('copy_file', {
        'from': 'm2.txt',
        'to': 'm3.txt',
      });
      expect(rc.ok, isTrue, reason: rc.output);
      expect(WorkspaceSearch.recentCacheSizeForTest(), 0);
    });

    test('apply_patch 经 ToolRegistry 提交后缓存失效（分发口单点）', () async {
      await File(p.join(workspace.path, 'p.txt')).writeAsString('needle-p');
      await populateCache();
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..approveCreateInside = ApprovalAction.ask;
      final future = reg.executeWithGuards(
        toolName: 'apply_patch',
        args: {
          'patches': [
            {'path': 'p.txt', 'oldText': 'needle-p', 'newText': 'patched-p'},
          ],
        },
        mode: AgentMode.agent,
        provider: _provider(),
        model: AiModelOption(id: 'm'),
        rootPath: workspace.path,
        sessionId: 'b5-patch',
      );
      for (var i = 0; i < 500 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull, reason: '补丁审批未在 5s 内弹出');
      gate.resolveApproval(true);
      final r = await future;
      expect(r, isNotNull);
      expect(r!.ok, isTrue, reason: r.output);
      expect(WorkspaceSearch.recentCacheSizeForTest(), 0,
          reason: 'patch 落盘后必须失效缓存（此前 _commitPatchOps 不清理）');
      await reg.dispose();
    });
  });

  group('B10 hitsSensitive 敏感路径名单', () {
    SearchFileGroup group(String rel) => SearchFileGroup(
      absolutePath: '/x/$rel',
      relativePath: rel,
      hits: [
        SearchHit(
          absolutePath: '/x/$rel',
          relativePath: rel,
          line: 0,
          column: 0,
          lineText: 'plain text',
          matchLength: 5,
        ),
      ],
    );

    test('.env* / .git/config / id_rsa* / credentials*.json 命中不进缓存', () {
      expect(WorkspaceSearch.hitsSensitive([group('.env.local')]), isTrue,
          reason: '.env* 变体此前漏检进缓存');
      expect(WorkspaceSearch.hitsSensitive([group('sub/.env')]), isTrue);
      expect(WorkspaceSearch.hitsSensitive([group('config/.git/config')]),
          isTrue,
          reason: '.git/config 此前漏检进缓存');
      expect(WorkspaceSearch.hitsSensitive([group('keys/id_rsa.pub')]), isTrue,
          reason: 'id_rsa* 此前漏检进缓存');
      expect(WorkspaceSearch.hitsSensitive([group('g/credentials.json')]),
          isTrue,
          reason: 'credentials*.json 此前漏检进缓存');
      // 既有口径保留。
      expect(WorkspaceSearch.hitsSensitive([group('a.pem')]), isTrue);
      expect(WorkspaceSearch.hitsSensitive([group('b.key')]), isTrue);
      expect(WorkspaceSearch.hitsSensitive([group('.ssh/config')]), isTrue);
      // 普通文件不误报。
      expect(WorkspaceSearch.hitsSensitive([group('lib/main.dart')]), isFalse);
      expect(WorkspaceSearch.hitsSensitive([group('env.d.ts')]), isFalse,
          reason: '.env 前缀不误伤 env.d.ts');
      expect(WorkspaceSearch.hitsSensitive([group('gitconfig.txt')]), isFalse,
          reason: '.git/config 精确匹配不误伤 gitconfig.txt');
    });
  });
}
