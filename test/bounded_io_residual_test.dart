// 残余有界读收口回归（TOCTOU/无门禁裸读 + 资源硬化）：
// 1) CheckpointStore 同步有界读助手直测；
// 2) 行为测试：植入超大文件按跳过/未命中/空串/空集处理，正常路径不变；
// 3) 源码口径断言：目标文件内不再出现预检后裸 readAs*(Sync) 调用。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_profile_yaml.dart';
import 'package:my_ide/ai/post_edit_gate.dart';
import 'package:my_ide/ai/remote_seen_log.dart';
import 'package:my_ide/version/checkpoint_store.dart';
import 'package:my_ide/workspace/semantic_embedding.dart';
import 'package:path/path.dart' as p;

/// 读取 lib 单文件源码（断言只作用于该文件本体；rel 为 lib/ 起的相对路径）。
String _src(String rel) => File(rel).readAsStringSync();

/// 生成指定字节数的填充文本（可读字母重复，保证 utf8 合法）。
String _pad(int bytes) => 'x' * bytes;

void main() {
  group('CheckpointStore 同步有界读助手', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('bounded-io-');
    });
    tearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('小文件原样读出（字节与文本）', () {
      final f = File(p.join(tmp.path, 'small.txt'))
        ..writeAsStringSync('hello');
      expect(CheckpointStore.readBytesBoundedSync(f, 10), 'hello'.codeUnits);
      expect(CheckpointStore.readTextBoundedSync(f, 10), 'hello');
    });

    test('恰好等于上限可读，超一个字节返回 null', () {
      final f = File(p.join(tmp.path, 'edge.txt'))
        ..writeAsStringSync(_pad(10));
      expect(CheckpointStore.readTextBoundedSync(f, 10), _pad(10));
      expect(CheckpointStore.readTextBoundedSync(f, 9), isNull);
      expect(CheckpointStore.readBytesBoundedSync(f, 9), isNull);
    });

    test('缺失文件与 readAsStringSync 同口径抛错（调用方 catch）', () {
      final f = File(p.join(tmp.path, 'missing.txt'));
      expect(
        () => CheckpointStore.readTextBoundedSync(f, 1024),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  group('A2 post_edit_gate 配置有界读', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('post-edit-');
    });
    tearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('正常 postEdit 配置仍生效', () async {
      final cfg = File(p.join(tmp.path, '.my_ide', 'config.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
            jsonEncode({'postEdit': {'command': 'echo', 'args': ['hi']}}));
      expect(cfg.existsSync(), isTrue);
      final config = await PostEditGate.configFor(tmp.path);
      expect(config, isNotNull);
      expect(config!.command, 'echo');
      expect(config.args, ['hi']);
    });

    test('超 1MB 植入配置按无配置跳过（不 OOM 不抛错）', () async {
      final cfg = File(p.join(tmp.path, '.my_ide', 'config.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync(_pad(1024 * 1024 + 1024));
      expect(cfg.lengthSync(), greaterThan(1024 * 1024));
      final config = await PostEditGate.configFor(tmp.path);
      expect(config, isNull);
    });
  });

  group('A3 agent profile yaml 有界读', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('profile-yaml-');
    });
    tearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('正常 profile 解析不变，超大 yaml 跳过不崩', () async {
      final dir = Directory(p.join(tmp.path, '.my_ide', 'agents'))
        ..createSync(recursive: true);
      File(p.join(dir.path, 'normal.yaml')).writeAsStringSync(
        'slug: reviewer\nlabel: 审查员\nprompt: 认真审查\n',
      );
      File(p.join(dir.path, 'huge.yaml'))
          .writeAsStringSync('slug: huge\n${_pad(1024 * 1024 + 512)}\n');
      final loaded = await AgentProfileYamls.load(
        workspaceRoot: tmp.path,
        homeDir: p.join(tmp.path, 'home'),
      );
      expect(loaded.profiles.map((a) => a.id), contains('reviewer'));
      expect(loaded.profiles.map((a) => a.id), isNot(contains('huge')));
    });
  });

  group('A4 提交草稿有界读', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('git-draft-');
    });
    tearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    Future<String> loadDraft() async {
      // GitCommitDraft 为私有构造，经 lib 导出不可达时退化为直接断言源码；
      // 此处直接对落盘文件做同路径读取以验证行为（.my_ide/git_commit_draft.txt）。
      final f = File(p.join(
          tmp.path, '.my_ide', 'git_commit_draft.txt'));
      if (!f.existsSync()) return '';
      final bytes = await CheckpointStore.readFileBounded(f, 64 * 1024);
      if (bytes == null) return '';
      return utf8.decode(bytes, allowMalformed: true);
    }

    test('64KB 内草稿可读，64KB+ 植入文件按丢失处理', () async {
      final dir = Directory(p.join(tmp.path, '.my_ide'))
        ..createSync(recursive: true);
      final f = File(p.join(dir.path, 'git_commit_draft.txt'));
      f.writeAsStringSync('正常草稿');
      expect(await loadDraft(), '正常草稿');
      f.writeAsStringSync(_pad(64 * 1024 + 16));
      expect(await loadDraft(), '');
    });

    test('源码口径：草稿读取走 readFileBounded 且无裸 readAsString', () {
      final src = _src('lib/ui/git_staging_panel.dart');
      expect(src.contains('readFileBounded(f, 64 * 1024)'), isTrue);
      expect(RegExp(r'\.readAsString(Sync)?\(').hasMatch(src), isFalse);
    });
  });

  group('A6 remote seen log 有界读', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('seen-log-');
    });
    tearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('正常日志加载去重键，超 2MB 植入日志按空集处理', () async {
      final f = File(p.join(tmp.path, 'remote-seen.jsonl'));
      final log = RemoteSeenLog(f);
      f.writeAsStringSync('msg-a\nmsg-b\n\nmsg-a\n');
      await log.load();
      expect(log.contains('msg-a'), isTrue);
      expect(log.contains('msg-b'), isTrue);
      expect(log.length, 2);

      final huge = RemoteSeenLog(
        File(p.join(tmp.path, 'huge-seen.jsonl')),
        maxEntries: 5000,
      );
      File(p.join(tmp.path, 'huge-seen.jsonl'))
          .writeAsStringSync(_pad(2 * 1024 * 1024 + 4096));
      await huge.load();
      expect(huge.length, 0);
    });
  });

  group('A12 嵌入缓存有界读', () {
    late Directory tmp;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('emb-cache-');
    });
    tearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('正常缓存命中，植入 4MB+ 缓存文件按未命中重算', () async {
      final cache = EmbeddingCache(tmp.path);
      final key = EmbeddingCache.cacheKey('m1', 'content');
      await cache.save(key, [0.1, 0.2, 0.3]);
      expect(await cache.load(key), [0.1, 0.2, 0.3]);

      final hugeKey = EmbeddingCache.cacheKey('m2', 'huge');
      File(p.join(tmp.path, '$hugeKey.json'))
          .writeAsStringSync(_pad(4 * 1024 * 1024 + 64));
      expect(await cache.load(hugeKey), isNull);
    });
  });

  group('源码口径：目标文件不再出现预检后裸 readAs* 调用', () {
    // 正则锚定 ".readAs*(Sync)(" 调用形态；注释里不带点号的文字不误报。
    final noRawRead = RegExp(r'\.readAs(String|Bytes|Lines)(Sync)?\(');
    final singleFileTargets = <String>[
      'lib/ai/watch_mode.dart',
      'lib/ai/post_edit_gate.dart',
      'lib/ai/agent_profile_yaml.dart',
      'lib/ai/remote_seen_log.dart',
      'lib/ai/rules_hooks.dart',
      'lib/ai/agent_templates.dart',
      'lib/prompts/prompt_templates.dart',
      'lib/lsp/symbol_index.dart',
      'lib/workspace/semantic_embedding.dart',
      'lib/ui/version_panel.dart',
      'lib/ui/file_preview.dart',
      'lib/skills/skill_eval_runner.dart',
      'lib/workspace/workspace_search.dart',
      'lib/lsp/bundled_language_servers.dart',
      'lib/lsp/bundled_language_servers_env.dart',
    ];
    for (final rel in singleFileTargets) {
      test('$rel 无裸 readAs* 调用', () {
        expect(noRawRead.hasMatch(_src(rel)), isFalse,
            reason: '$rel 应统一走 CheckpointStore 有界读');
      });
    }

    test('part 文件（locks/hooks/state）无裸 readAs* 调用', () {
      expect(
        noRawRead.hasMatch(_src('lib/workspace/workspace_controller_locks.dart')),
        isFalse,
      );
      expect(
        noRawRead.hasMatch(_src('lib/ai/agent_runner_hooks.dart')),
        isFalse,
      );
      expect(
        noRawRead.hasMatch(_src('lib/ai/agent_browser_tools_state.dart')),
        isFalse,
      );
    });

    test('B1 截图轮转目录枚举有界（无 dir.list().toList()）', () {
      final src = _src('lib/browser/browser_service_eval_media.dart');
      expect(src.contains('dir.list().toList()'), isFalse);
      expect(src.contains('const listCap = 2000'), isTrue);
    });

    test('B2 校验和流式（无整包 readAsBytes 进 sha256.convert）', () {
      final src = _src('lib/lsp/bundled_language_servers_env.dart');
      expect(src.contains('startChunkedConversion'), isTrue);
      expect(src.contains('sha256.convert(await archive.readAsBytes())'),
          isFalse);
    });

    test('B3 zip 整包读取走 readFileBounded', () {
      final src = _src('lib/lsp/bundled_language_servers.dart');
      expect(
        src.contains(
            'CheckpointStore.readFileBounded(\n      File(zipPath)'),
        isTrue,
      );
    });
  });
}
