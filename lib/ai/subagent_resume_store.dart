import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// D2：子 Agent 续跑快照（OpenHands 事件流可恢复口径，
/// https://github.com/All-Hands-AI/OpenHands 的 agent 会话持久化 +
/// 按 id 续跑思路的本地轻量对标）。
///
/// 与 [SubagentResearchStore] 的分工：调研留痕只存 spawnId/任务/摘要
/// （给父 Agent「同任务别再重烧 token」做引用判定），本存储存的是
/// **完整消息轨迹**——spawn 结算后按 spawnId 落一份有界快照到
/// `<root>/.my_ide/subagent_resume/<sha1(spawnId)>.json`，供
/// `poll_task(taskId=<spawnId>, resume=true)` 取回上下文。
///
/// 取回路径**不调模型**：只读盘渲染，因此同一 spawnId 反复 resume
/// 不会重复计 token（校验口径）。用途是父 Agent 在结果已被消费/被池
/// 驱逐/进程重启后仍能拿回子 Agent 的工作现场，而不是重新派生一个
/// 从零读文件的子 Agent。
class SubagentResumeSnapshot {
  SubagentResumeSnapshot({
    required this.spawnId,
    required this.sessionId,
    required this.task,
    required this.mode,
    this.files = const [],
    this.status = 'ok',
    this.summary = '',
    this.transcript = const [],
    required this.settledAtMs,
  });

  final String spawnId;
  final String sessionId;
  final String task;
  final String mode;
  final List<String> files;

  /// ok | failed | cancelled | timeout（与调研留痕同口径）。
  final String status;
  final String summary;

  /// 消息轨迹（已裁剪：只留 role/content，尾部有界）。
  final List<Map<String, dynamic>> transcript;
  final int settledAtMs;

  Map<String, dynamic> toJson() => {
    'spawnId': spawnId,
    'sessionId': sessionId,
    'task': task,
    'mode': mode,
    'files': files,
    'status': status,
    'summary': summary,
    'transcript': transcript,
    'settledAtMs': settledAtMs,
  };

  static SubagentResumeSnapshot? fromJson(Map<String, dynamic> json) {
    final spawnId = '${json['spawnId'] ?? ''}';
    if (spawnId.isEmpty) return null;
    final rawTranscript = json['transcript'];
    final transcript = <Map<String, dynamic>>[];
    if (rawTranscript is List) {
      for (final item in rawTranscript) {
        if (item is! Map) continue;
        final role = '${item['role'] ?? ''}';
        if (role.isEmpty) continue;
        transcript.add({'role': role, 'content': item['content'] ?? ''});
      }
    }
    final rawFiles = json['files'];
    return SubagentResumeSnapshot(
      spawnId: spawnId,
      sessionId: '${json['sessionId'] ?? ''}',
      task: '${json['task'] ?? ''}',
      mode: '${json['mode'] ?? 'research'}',
      files: rawFiles is List
          ? rawFiles.map((e) => '$e').toList(growable: false)
          : const [],
      status: '${json['status'] ?? 'ok'}',
      summary: '${json['summary'] ?? ''}',
      transcript: transcript,
      settledAtMs: (json['settledAtMs'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 落盘/读取实现：按 spawnId 一文件，写入原子（tmp + rename），
/// 目录内文件数有界 FIFO 逐出最旧。
class SubagentResumeStore {
  SubagentResumeStore._(this.rootPath);

  /// 单文件消息轨迹条数上限（只保留尾部；系统提示 + 任务恒在最前，
  /// 裁剪从头部丢最旧的，保证终答与最近工具结果不丢）。
  static const int maxTranscriptMessages = 40;

  /// 单条消息内容上限（超长截断，防一条巨型工具输出撑爆文件）。
  static const int maxMessageChars = 4000;

  /// 摘要/任务上限。
  static const int maxSummaryChars = 4000;
  static const int maxTaskChars = 2000;

  /// 目录内快照文件数上限——超限按修改时间逐出最旧。
  static const int maxSnapshots = 64;

  /// 规则1 #6：有界读上限（与调研留痕 _readBoundedForUi 同口径）。
  static const int maxFileBytes = 2 * 1024 * 1024;

  /// 渲染给父 Agent 的续跑上下文总上限（字符）——超限即截断轨迹。
  static const int maxRenderChars = 24000;

  final String rootPath;

  /// 进程内按 rootPath 取同一实例（测试可经 [debugDropCacheForTest] 清理）。
  static final Map<String, SubagentResumeStore> _byRoot = {};

  static SubagentResumeStore forRoot(String rootPath) {
    final key = rootPath.trim();
    final existing = _byRoot[key];
    if (existing != null) return existing;
    final store = SubagentResumeStore._(key);
    _byRoot[key] = store;
    return store;
  }

  /// 测试可见：清理 root 级缓存。
  static void debugDropCacheForTest(String rootPath) =>
      _byRoot.remove(rootPath.trim());

  File? _fileFor(String spawnId) {
    if (rootPath.isEmpty || spawnId.isEmpty) return null;
    final hex = sha1.convert(utf8.encode(spawnId)).toString();
    return File(p.join(rootPath, '.my_ide', 'subagent_resume', '$hex.json'));
  }

  /// 轨迹裁剪（纯函数，测试可见）：只留 role/content，按上限从头部丢。
  static List<Map<String, dynamic>> clipTranscriptForTest(
    Iterable<Map<String, dynamic>> messages,
  ) {
    final out = <Map<String, dynamic>>[];
    for (final m in messages) {
      final role = '${m['role'] ?? ''}';
      if (role.isEmpty) continue;
      out.add({'role': role, 'content': _clipContent(m['content'])});
    }
    if (out.length <= maxTranscriptMessages) return out;
    return out.sublist(out.length - maxTranscriptMessages);
  }

  static String _clipContent(dynamic content) {
    final s = content is String ? content : jsonEncode(content ?? '');
    if (s.length <= maxMessageChars) return s;
    return '${s.substring(0, maxMessageChars)}…（截断，原 ${s.length} 字符）';
  }

  /// 落一份续跑快照（失败不抛：续跑是增强路径，不得阻断结算链）。
  Future<void> write(SubagentResumeSnapshot snapshot) async {
    final f = _fileFor(snapshot.spawnId);
    if (f == null) return;
    try {
      await f.parent.create(recursive: true);
      final payload = jsonEncode(snapshot.toJson());
      final tmp = File(
        '${f.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
      );
      await tmp.writeAsString(payload, flush: true);
      await tmp.rename(f.path);
      await _evictOverflow();
    } catch (_) {
      // 落盘失败：父 Agent 侧 resume 退化为"无快照"，不影响既有流程。
    }
  }

  /// 目录内快照有界：超 [maxSnapshots] 按修改时间逐出最旧。
  Future<void> _evictOverflow() async {
    final dir = _fileFor('x')?.parent;
    if (dir == null) return;
    final files = dir.listSync().whereType<File>().toList()
      ..sort((a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()));
    for (var i = 0; i < files.length - maxSnapshots && i >= 0; i++) {
      try {
        await files[i].delete();
      } catch (_) {}
    }
  }

  /// 按 spawnId 读快照（缺失/损坏/超限返回 null）。
  static Future<SubagentResumeSnapshot?> read(
    String rootPath,
    String spawnId,
  ) async {
    final f = forRoot(rootPath)._fileFor(spawnId);
    if (f == null) return null;
    try {
      if (!await f.exists()) return null;
      final chunks = BytesBuilder();
      var total = 0;
      await for (final part in f.openRead(0, maxFileBytes + 1)) {
        chunks.add(part);
        total += part.length;
        if (total > maxFileBytes) return null;
      }
      final decoded = jsonDecode(utf8.decode(chunks.takeBytes()));
      if (decoded is! Map) return null;
      return SubagentResumeSnapshot.fromJson(
        Map<String, dynamic>.from(decoded),
      );
    } catch (_) {
      return null;
    }
  }

  /// 渲染续跑上下文：任务 + 模式 + 文件 + 状态 + 消息轨迹。
  /// 父 Agent 拿到即可直接续用，不需重新派生子 Agent。
  ///
  /// 总输出另有界 [maxRenderChars]：轨迹条数×单条上限最大可达十余万字符，
  /// 不封顶会把父会话上下文一次撑爆。
  static String render(SubagentResumeSnapshot snap) {
    final buf = StringBuffer()
      ..writeln('【子 Agent 续跑上下文 ${snap.spawnId}】')
      ..writeln('状态：${snap.status}｜模式：${snap.mode}')
      ..writeln('任务：${_clip(snap.task, maxTaskChars)}');
    if (snap.files.isNotEmpty) {
      buf.writeln('文件：${snap.files.take(20).join(', ')}');
    }
    buf.writeln('--- 消息轨迹（${snap.transcript.length} 条）---');
    for (final m in snap.transcript) {
      if (buf.length >= maxRenderChars) {
        buf.writeln('…（轨迹过长已截断，完整快照见 .my_ide/subagent_resume）');
        break;
      }
      buf.writeln('[${m['role']}] ${m['content']}');
    }
    if (snap.summary.isNotEmpty && buf.length < maxRenderChars) {
      buf.writeln('--- 摘要 ---');
      buf.writeln(_clip(snap.summary, maxSummaryChars));
    }
    return buf.toString();
  }

  static String _clip(String s, int max) {
    final t = s.trim();
    if (t.length <= max) return t;
    return '${t.substring(0, max)}…（截断，原 ${t.length} 字符）';
  }
}
