import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../diagnostics/app_logger.dart';
import '../utils/async_pool.dart';
import '../version/checkpoint_store.dart' show CheckpointStore;
import 'export_scrub.dart';
import 'remote_channel.dart' show clipRunes;
// 子 Agent 步骤轨迹：嵌套记录按步落盘（Trae 子任务步骤清单口径）。
import 'subagent_step.dart';

part 'chat_store_models.dart';
part 'chat_store_assets.dart';
part 'chat_store_lifecycle.dart';
part 'chat_store_turn.dart';
part 'chat_store_revert.dart';
part 'chat_store_search.dart';

class ChatStore extends ChangeNotifier {
  /// A20 测试钩子：memory 写任务 gate——非空时任务起跑即挂起（模拟在途
  /// 慢写占住目录 key 队头），测试控制释放后继续。
  @visibleForTesting
  static Future<void>? debugMemoryWriteGateForTest;

  /// A20 测试钩子：memory 写任务已入队起跑信号（置位后 clearAll 的删除
  /// 必然排队其后的确定性依据）。
  @visibleForTesting
  static bool debugMemoryWriteStartedForTest = false;

  final List<ChatSession> _sessions = [];
  String? _activeId;
  String? _projectRoot;
  int _loadGeneration = 0;
  String? _lastSaveError;
  bool _dirty = false;

  /// 会话列表是否正在从磁盘载入。启动/切项目时首帧往往还没有任何会话，
  /// UI 若只按"没有 current"渲染就会闪一段纯空白；用它驱动骨架与
  /// 「正在加载对话…」，加载完成（或提前 return）立刻复位。
  bool _loadingSessions = false;
  // R1-A7：按会话跟踪未落盘——flushUnsaved 多会话场景下，此前单会话
  // 成功即洗掉全局 _dirty/_lastSaveError，排在失败会话之后重写的成功
  // 会话会把失败横幅与重试标记一起清掉（失败会话从此无人重试）。
  // 成功仅在"再无未落盘会话"时收敛全局旗标。
  final Set<String> _unsavedSessionIds = {};
  // R9：会话删除通知钩子——AgentRunner 挂载后在此登记 dropSessionState，
  // deleteChat/clearChats/clearAll/loadForProject 切项目时同步清运行时残留
  // （Runner 侧排队桶/流式态/命令轨迹、Gate 审批队列/信任桶、Registry 分账）。
  // 钩子一律 try/catch 包裹，清理失败不阻断删除主流程。
  final List<Future<void> Function(String sessionId)> _sessionDropHooks = [];

  /// A4：项目关闭/切换钩子（摘除 AgentRunner 工具缓存）。
  final List<Future<void> Function(String rootPath)> _workspaceDropHooks = [];

  // dispose 后守卫：解锁触发的自动补载是 fire-and-forget 异步，
  // 可能与 store 释放竞速，notifyListeners 不得在 dispose 后调用。
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  /// 运行锁：AgentRunner.run() 起止之间锁定会话，防回退/删除与
  /// 运行中遍历（预算计算/responseId 反查）竞争导致长度突变或索引越界。
  /// UI 层已有 runner.running 守卫，此处为 store 侧强制防线。
  /// runner 自身写压缩需放行：加 [internal] 旁路。
  final Set<String> _lockedSessions = {};
  void lockSession(String sessionId) => _lockedSessions.add(sessionId);

  /// 运行锁期间收到过的切项目/关项目请求：最后一个锁释放后需补载的目标根。
  /// 此前锁定期间 loadForProject 只更新 _projectRoot 不动会话列表，
  /// 内存（旧项目会话）与 _projectRoot（新项目）错位，_save 会把旧项目
  /// 会话写进新项目 .my_ide/chats，跨项目污染。
  String? _pendingReloadRoot;
  void unlockSession(String sessionId) {
    _lockedSessions.remove(sessionId);
    // 最后一个运行锁释放且有挂起的切项目请求：自动补载目标项目。
    if (_lockedSessions.isEmpty && _pendingReloadRoot != null) {
      final root = _pendingReloadRoot;
      _pendingReloadRoot = null;
      if (root != _projectRoot) {
        // A17：补载是“尽力而为”的后台动作，此处 await 不接异常会变成
        // 未捕获异步错误（unlockSession 本身是同步 void）。失败静默降级，
        // 用户手动重开项目仍可恢复。
        unawaited(
          loadForProject(root).catchError((Object e, StackTrace st) {
            AppLogger.instance.error('chat', '切项目补载失败', e);
            _lastSaveError = '切项目补载失败：$e';
            notifyListeners();
          }),
        );
      }
    }
  }

  bool isSessionLocked(String sessionId) => _lockedSessions.contains(sessionId);

  /// P2-#4：跨 Runner 同会话在途声明（远控 Runner 与主窗口 Runner 共享
  /// 本 ChatStore/审批门，但 AgentRunner._runningSessions 仅实例内互斥，
  /// 两个入口可对同一会话并发跑回合、消息交错）。在途声明下沉到共享层：
  /// 两个 Runner 都在 run() 开跑前 tryAcquire、回合结束/异常/取消的
  /// finally 里 releaseSession；拿不到声明的第二入口直接拒绝开跑
  /// （AgentRunner 落"该会话正在另一入口执行"明确文案）。
  /// 与 _lockedSessions（回退/删除防竞争锁）分工不同：本集合只表达
  /// "这个会话正被某个入口跑回合"，不参与 reload 补载语义。
  final Set<String> _sessionInFlight = {};

  /// 尝试声明会话在途：成功返回 true（调用方持有该声明，必须成对调用
  /// [releaseSession]）；已被另一入口持有返回 false（拒绝开跑）。
  /// 空 sessionId 直接放行不登记（旧单测/兜底路径不因此被拒）。
  bool tryAcquireSession(String sessionId) {
    if (sessionId.isEmpty) return true;
    if (_sessionInFlight.contains(sessionId)) return false;
    _sessionInFlight.add(sessionId);
    return true;
  }

  /// 释放会话在途声明（幂等：未持有/重复释放均为无操作，finally 三路径
  /// 正常结束/异常/取消都能安全调用，不因异常路径泄漏声明）。
  void releaseSession(String sessionId) {
    if (sessionId.isEmpty) return;
    _sessionInFlight.remove(sessionId);
  }

  /// 会话是否正被某入口跑回合（UI 启用态/续跑入口判据用）。
  bool isSessionInFlight(String sessionId) =>
      sessionId.isNotEmpty && _sessionInFlight.contains(sessionId);

  String? get projectRoot => _projectRoot;

  /// B21：聊天图片解析小容量 LRU——每条消息渲染/每步历史回填都读盘+base64，
  /// 同一会话反复解码代价高。键含 path+mtime+size，文件变更自然失效。
  static const _imageCacheCapacity = 32;
  final Map<String, String> _imageDataUrlCache = {};

  /// 解析图片引用为 dataUrl：`asset:` 走磁盘读文件，新 dataUrl 直接透传。
  /// 文件缺失返回 null，调用方跳过该图不中断整轮。
  Future<String?> resolveChatImage(String ref) async {
    final trimmed = ref.trim();
    if (trimmed.isEmpty) return null;
    if (!trimmed.startsWith('asset:')) return trimmed;
    final root = _projectRoot;
    if (root == null) return null;
    final rel = trimmed.substring('asset:'.length).trim();
    // B11：规范化 + isWithin 门禁 + 拒 symlink，不只拦 `..`。
    if (rel.isEmpty) return null;
    final normRel = p.normalize(rel).replaceAll('\\', '/');
    if (!normRel.startsWith('chat_assets/')) return null;
    try {
      final base = p.normalize(p.join(root, '.my_ide'));
      final abs = p.normalize(p.join(base, rel));
      if (abs != base && !p.isWithin(base, abs)) return null;
      if (FileSystemEntity.typeSync(abs, followLinks: false) ==
          FileSystemEntityType.link) {
        return null;
      }
      final file = File(abs);
      if (!await file.exists()) return null;
      final st = await file.stat();
      final cacheKey = '$abs|${st.modified.millisecondsSinceEpoch}|${st.size}';
      final cached = _imageDataUrlCache.remove(cacheKey);
      if (cached != null) {
        _imageDataUrlCache[cacheKey] = cached;
        return cached;
      }
      // A4（2026-12-22）：length 预检与读取之间 TOCTOU 收口——改有界读
      //（8MB 口径不变，超限返回 null 跳过）。
      final bounded = await CheckpointStore.readFileBounded(file, 8 * 1024 * 1024);
      if (bounded == null) return null;
      final bytes = Uint8List.fromList(bounded);
      final mime = _guessImageMime(rel, bytes);
      final dataUrl = 'data:$mime;base64,${base64Encode(bytes)}';
      if (_imageDataUrlCache.length >= _imageCacheCapacity) {
        _imageDataUrlCache.remove(_imageDataUrlCache.keys.first);
      }
      _imageDataUrlCache[cacheKey] = dataUrl;
      return dataUrl;
    } catch (_) {
      return null;
    }
  }

  /// 批量解析图片引用，缺失/超限的图直接丢弃（至少保留文本不中断）。
  Future<List<String>> resolveChatImages(List<String> refs) async {
    final out = <String>[];
    for (final ref in refs) {
      final url = await resolveChatImage(ref);
      if (url != null && url.isNotEmpty) out.add(url);
    }
    return out;
  }

  /// R8-A1 魔数双认（测试可见）：后缀可伪造，mime 必须与文件头一致。
  static bool imageMagicMatchesForTest(String mime, List<int> bytes) =>
      _imageMagicMatches(mime, bytes);


  /// G2-7（对齐 OpenHands archive）：会话列表默认过滤已归档会话，
  /// 现有调用点（会话 Tab/列表/远控 /sessions）无需改动即隐藏归档条目。
  List<ChatSession> get sessions =>
      List.unmodifiable(_sessions.where((s) => !s.archived));

  /// 已归档会话快照：供“显示已归档”切换与恢复入口。
  List<ChatSession> get archivedSessions =>
      List.unmodifiable(_sessions.where((s) => s.archived));

  String? get lastSaveError => _lastSaveError;
  bool get dirty => _dirty;

  bool get loadingSessions => _loadingSessions;
  ChatSession? get active {
    for (final s in _sessions) {
      if (s.id == _activeId) return s;
    }
    return null;
  }


  /// LLM 自动标题占位：首句截断 20 字；模型生成由 Runner 首轮后调用，失败回退。
  static String generateTitle(String text) {
    final first = text
        .split('\n')
        .firstWhere((l) => l.trim().isNotEmpty, orElse: () => '')
        .trim();
    if (first.isEmpty) return '新对话';
    const max = 20;
    // D6-L15：截断改按 rune——substring 按 UTF-16 码元切，emoji/生僻字
    // 标题落边界即被拦腰切成乱码（C10 口径，applyGeneratedTitle 已如此）。
    return first.runes.length > max ? '${clipRunes(first, max)}…' : first;
  }


  }
