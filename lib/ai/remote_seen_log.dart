import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../diagnostics/app_logger.dart';
import '../version/checkpoint_store.dart' show CheckpointStore;

/// 规则1 #14：远程入站两层去重的落盘层。
///
/// 背景：飞书/钉钉连接器的 `_seen` 内存 Set 有界（500 条 FIFO 逐出），
/// 极端延迟的旧 msgId 重投在逐出后会被再次派发（重复跑 Agent 回合/
/// 重复决议审批）。落盘层把"已派发"的 id 记进
/// `<root>/.my_ide/remote-seen.jsonl`，启动时加载，重投命中已见即丢弃。
///
/// 口径：
/// - 只在**派发成功后**追加（`add`）——派发失败路径连接器侧已从内存
///   集合摘除，不写落盘，重投/重启后仍可再次派发（不丢消息）；
/// - 内存集合与文件双有界：`maxEntries`（默认 5000）条，环形逐出最旧；
///   追加累计满一轮即整文件重写收敛（tmp + rename 原子替换），防无界
///   增长；
/// - 写盘 fire-and-forget 且串行化（单事件循环内按序），失败仅记日志
///   （内存层仍是主判据，落盘是兜底第二层）；
/// - 损坏行（超长/不可解码）跳过，不阻断加载。
class RemoteSeenLog {
  RemoteSeenLog(this.file, {this.maxEntries = 5000});

  /// 去重日志文件（jsonl：一行一个 msgId/回调键）。
  final File file;

  /// 保留的最大条数（内存集合与文件同一上限；环形逐出最旧）。
  final int maxEntries;

  final Set<String> _seen = {};
  bool _loaded = false;
  int _sinceCompact = 0;
  // 写盘串行链：append/compact 都排在同一条链上，防乱序覆盖。
  Future<void> _writeChain = Future<void>.value();

  /// 当前已登记的条数（内存口径）。
  int get length => _seen.length;

  /// 是否已登记（内存集合为唯一判据；未加载时按空集处理）。
  bool contains(String key) => key.isNotEmpty && _seen.contains(key);

  /// 启动时加载落盘日志（幂等；失败按空集处理，回退内存-only 语义）。
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      if (!await file.exists()) return;
      // 有界读：.my_ide/remote-seen.jsonl 在工作区内可被植入巨型文件，此前
      // readAsLines 全量进内存；超 2MB 按空集处理（错误回执+人工重发兜底）。
      final bytes =
          await CheckpointStore.readFileBounded(file, 2 * 1024 * 1024);
      if (bytes == null) {
        AppLogger.instance.warn(
            'remote', '去重日志超 2MB 拒读（按空集处理）：${file.path}');
        return;
      }
      final kept = utf8
          .decode(bytes, allowMalformed: true)
          .split('\n')
          .where((l) => l.trim().isNotEmpty)
          .toList();
      // 只保留最近 maxEntries 条（文件可能因崩溃残留多一轮）。
      final tail = kept.length > maxEntries
          ? kept.sublist(kept.length - maxEntries)
          : kept;
      for (final line in tail) {
        final key = line.trim();
        // 单行有界：脏行/异常长行跳过（msgId 正常 < 200 字符）。
        if (key.isEmpty || key.length > 512) continue;
        _seen.add(key);
      }
      while (_seen.length > maxEntries) {
        _seen.remove(_seen.first);
      }
      AppLogger.instance.info(
        'remote', '去重日志已加载 ${_seen.length} 条：${file.path}');
    } catch (e) {
      AppLogger.instance.warn('remote', '去重日志加载失败（按空集处理）：$e');
    }
  }

  /// 登记一条已派发键（内存即时生效；落盘 fire-and-forget）。
  /// C2：回滚登记（派发/处理失败路径）——内存摘除 + 落盘整文件重写收敛，
  /// 重启后 load 不再把该键当已见（否则失败消息重启即被两层去重挡在门外，
  /// 而水位已推进/落盘，消息永久丢失）。重写走 _compact 同一条串行写链。
  void remove(String key) {
    if (key.isEmpty) return;
    if (!_seen.remove(key)) return;
    _enqueueWrite(_compact);
  }

  void add(String key) {
    if (key.isEmpty) return;
    if (!_seen.add(key)) return;
    while (_seen.length > maxEntries) {
      _seen.remove(_seen.first);
    }
    _sinceCompact++;
    if (_sinceCompact >= maxEntries) {
      // 满一轮：整文件重写收敛到内存集合（有界环形）。
      _sinceCompact = 0;
      _enqueueWrite(_compact);
    } else {
      _enqueueWrite(() => _appendLine(key));
    }
  }

  /// 等待在途写盘完成（测试/关停前收敛用）。
  Future<void> flush() async {
    await _writeChain;
  }

  void _enqueueWrite(Future<void> Function() op) {
    final next = _writeChain.then((_) => op());
    // 链上错误只由当前 op 内部吞并记日志；这里保证链不断。
    _writeChain = next.catchError((_) {});
  }

  Future<void> _appendLine(String key) async {
    try {
      await file.parent.create(recursive: true);
      await file.writeAsString('$key\n', mode: FileMode.append, flush: true);
    } catch (e) {
      AppLogger.instance.warn('remote', '去重日志追加失败：$e');
    }
  }

  /// 整文件重写：tmp 写盘 + rename 原子替换（与会话落盘同口径）。
  Future<void> _compact() async {
    try {
      await file.parent.create(recursive: true);
      final tmp = File('${file.path}.compact.tmp');
      await tmp.writeAsString('${_seen.join('\n')}\n', flush: true);
      await tmp.rename(file.path);
    } catch (e) {
      AppLogger.instance.warn('remote', '去重日志收敛失败：$e');
    }
  }
}