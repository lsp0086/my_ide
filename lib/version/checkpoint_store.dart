import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder, Int32List;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../diagnostics/app_logger.dart';
import '../diagnostics/telemetry.dart';
import '../fs/workspace_fs.dart';
import 'git_anchor.dart';
import 'git_worktree.dart';
import 'shadow_store.dart';
part 'checkpoint_store_manifest.dart';
part 'checkpoint_store_atomic.dart';
part 'checkpoint_store_blobs.dart';
part 'checkpoint_store_diffing.dart';
part 'checkpoint_store_restore.dart';
part 'checkpoint_store_revert.dart';
part 'checkpoint_store_models.dart';
part 'checkpoint_store_persist.dart';
part 'checkpoint_store_capture.dart';
part 'checkpoint_store_commit.dart';
part 'checkpoint_store_pending.dart';
part 'checkpoint_store_undo.dart';

/// 自研版本底层：工作区是唯一完整文本；版本库只记差量。
///
/// 目录结构：.my_ide/versions/
///   manifest.json
///   objects/blobs/ab/cdef...   仅二进制按 SHA1 存一份字节（文本不落 blob）
///   trees/id.json              每版只记 path → hash（身份，不含正文）
///   diffs/id.json              相对上一版的文件级 + 行级 unified diff
///
/// 文本恢复 = 按 diff 链重建；二进制恢复 = blob 字节。
/// 旧版 snapshots/id/ 与历史文本 blob 仍可读（兼容），新 checkpoint 不再写文本副本。
class CheckpointStore extends ChangeNotifier {
  /// R20-D6：提交期权限复原登记表——_replaceOver 逐条登记，提交收尾
  /// 单次批量 chmod（进程创建从 O(n) 降为 O(1)）。
  final List<(String, int)> _pendingChmods = [];

  /// R20-D6：批量执行登记的 chmod——按 mode 分组（chmod 一次只接受一个
  /// mode），同组文件合并为单次调用；恢复现场通常只有 2-3 种 mode，
  /// 进程创建从 O(n) 降为 O(distinct modes)。
  Future<void> _flushPendingChmods() async {
    if (_pendingChmods.isEmpty || Platform.isWindows) {
      _pendingChmods.clear();
      return;
    }
    final batch = List.of(_pendingChmods);
    _pendingChmods.clear();
    final byMode = <int, List<String>>{};
    for (final (path, mode) in batch) {
      byMode.putIfAbsent(mode, () => []).add(path);
    }
    try {
      for (final entry in byMode.entries) {
        // 每组一条命令；超大组按 1000 文件拆批防 ARG_MAX。
        final files = entry.value;
        for (var i = 0; i < files.length; i += 1000) {
          final slice = files.sublist(i, (i + 1000).clamp(0, files.length));
          // B10：改带 kill 的有界执行——裸 run+timeout 超时后子进程
          // 仍存活并挂住管道成孤儿；runProcessBounded 超时/超限即 SIGKILL，
          // 返回 null（chmod 本就是尽力而为，忽略结果语义不变）。
          await GitSnapshot.runProcessBounded('chmod', [
            entry.key.toRadixString(8),
            ...slice,
          ], timeout: const Duration(seconds: 10));
        }
      }
    } catch (_) {}
  }

  static bool Function(String rel)? debugFailBeforeRename;
  // B4 测试钩子：恢复落盘前复检环节注入外部改动（模拟复检→落盘窗口漂移），
  // 该窗口无法从测试外部定时命中，按 debugFailBeforeRename 同惯例注入。
  static Future<void> Function(String rel)? debugModifyBeforeRestoreApply;
  // R1-B2 测试钩子：rename 前漂移复检环节注入外部改动（模拟快照→rename
  // 提交窗漂移），同上惯例注入；漂移复检在其后执行，注入必被检出中止。
  static Future<void> Function(String rel)? debugModifyBeforeCommitRename;
  // S4-4 测试钩子：漂移复检（建保险→复检）窗口注入外部改动，验证中止前
  // redo 保险弹栈回收；窗口无法从测试外部定时命中，同上惯例注入。
  static Future<void> Function()? debugBeforeRestoreRecheck;
  // 测试钩子：redo 快照段逐文件读取前注入（复检→快照窗口无法定时命中，
  // 同上惯例），复现读 IO 异常场景。
  static Future<void> Function(String rel)? debugBeforeRedoSnapshotFile;
  // 测试钩子：checkpoint capture→materialize 窗口注入工作区改动（重读
  // 失配窗口无法定时命中，同上惯例）。
  static Future<void> Function()? debugBeforeCheckpointMaterialize;
  // 测试钩子：单文件回退同步删除分支漂移复检前注入（备份→删除窗口无法
  // 定时命中，同上惯例）。
  static Future<void> Function(String rel)? debugBeforeRevertSyncDelete;
  // C7 写分支补齐测试钩子：回退同步写分支漂移复检前注入（备份→落盘窗口
  // 无法定时命中，同上惯例），注入的未记录改动必被复检检出中止。
  static Future<void> Function(String rel)? debugBeforeRevertSyncWrite;

  /// B1：length 门与有界读之间 TOCTOU 注入钩子（测试）——本地文件系统无法
  /// 定时命中"门后涨大"窗口，capture/commit 两处有界读改造经此钩子在
  /// length 门通过后、读取前把目标追加到超限，验证 null→超大分档路径。
  static Future<void> Function(String rel)? debugModifyAfterLengthGateForTest;
  String? _rootPath;
  Directory? _versionsDir;

  /// A4-10：bindProject 时 versions 目录创建失败的可读错误——置 null
  /// 前留痕（AppLogger.warn 同步落盘），版本面板/调用方据此提示用户
  /// "版本库不可用及原因"，不再无声失效。成功绑定即清空。
  String? _versionsDirError;

  /// A4-10：版本库目录不可用的可见错误（null=可用或未绑定项目）。
  String? get versionsDirError => _versionsDirError;

  List<CheckpointInfo> _checkpoints = [];
  // R2-CK1：manifest成功加载标记——主备双坏时内存为空但磁盘tree/diff仍在，
  // 此时_gcOrphanArtifacts以live={}删光全库。未成功加载即不删。
  bool _manifestLoaded = false;
  final Map<String, List<FileChange>> _diffCache = {};
  final Map<String, Map<String, String>> _treeCache = {};
  // R9-缓存有界：长会话翻版本即 _diffCache/_treeCache 只增不收，
  // 此前无界。现超 64 条丢最旧，与 WorkspaceSearch 64 上限同口径。

  // ---- 未记录变更（git status 口径，见 checkpoint_store_pending.dart）----
  /// 工作区 ↔ 最新节点的净差异；同一文件永远只有一条。
  List<FileChange> _pendingChanges = const [];
  String? _pendingBaseId;
  bool _pendingScanning = false;
  /// 扫描请求在扫描期间到达——收尾后补扫一轮。
  bool _pendingDirty = false;
  /// 面板可见才扫（不可见时只置脏标）。
  bool _pendingEnabled = false;
  DateTime? _pendingLastScanAt;
  Timer? _pendingRecheckTimer;
  /// 在途扫描的完成信号（force 调用必须等它落地再扫）。
  Future<void>? _pendingInflight;
  static const _pendingMinInterval = Duration(milliseconds: 700);

  // ---- 外部改动自动记录（git 式：不用手动点「记录」）----
  /// 静默窗口：同一批外部改动（拖入/删除/外部编辑器保存/命令行）在这段
  /// 时间内连续触发时合并成一次记录，避免一个动作堆出多个节点。
  Timer? _autoRecordTimer;
  DateTime? _autoRecordDeadline;
  bool _autoRecordRunning = false;
  static const _autoRecordDelay = Duration(seconds: 2);

  bool _busy = false;

  /// B2-R1：manifest 落盘世代——每次 _saveManifest 自增。refresh 的
  /// _loadManifest 会以磁盘列表整体替换 _checkpoints；其「_busy 检查」
  /// 与「加载完成」之间存在窗口，checkpoint/drop/rename 可在窗口内
  /// 完整跑完（busy 已释放），磁盘读出的列表不含那次新节点，整体
  /// 覆盖会把它从内存冲掉，随后任何保存都把新节点从 manifest 抹去
  /// （tree/diff/blob 成孤儿，节点彻底消失）。refresh 捕获本世代，
  /// 加载后世代变了即放弃刷新，保住内存正确态。
  int _manifestSaveGen = 0;

  /// B7：本窗 locally 改过的节点 id（renameCheckpoint 登记）——保存合并
  /// 时这些 id 以内存为准（本窗改名刚落盘，磁盘快照还是旧值）；未登记
  /// 的共有 id 一律以磁盘为准（磁盘含他窗最新改名/元信息，本窗陈旧内存
  /// 不得回滚）。bindProject/refresh 重载后内存与磁盘同源，登记表清空。
  final Set<String> _locallyMutatedIds = <String>{};

  /// E12：单块回退最近一次结构化失败原因——大文件超限拒不小声，
  /// UI 据此透出"请改用整文件回退"而非无差别提示。成功路径即清空。
  String? _lastHunkRevertError;
  String? get lastHunkRevertError => _lastHunkRevertError;
  // B1：借位计数——仅保留 clearAll 的“删库后借位重入 bindProject 重绑”
  // 用途（undo.dart）；安全检查点改走私有 _checkpointBorrowed 借位入口，
  // 不再经本计数放开 _lockedForOthers（借位窗口曾放行第二路并发落盘）。
  int _busyBorrow = 0;

  /// B13：工作区快照条目上限——大仓此前每轮 checkpoint/restore 全量枚举
  /// +逐文件读，无界拖垮轮次耗时与内存。超限截断（与 AgentTools
  /// _snapshotWorkspace 5000 上限同口径）。
  static const captureMaxEntries = 5000;

  /// B13：条目上限的测试覆写——本地构造 5000+ 文件再全量 diff 代价过高，
  /// 测试注入小上限验证截断旗标与有界扫描；生产路径为 null 不生效。
  @visibleForTesting
  static int? debugCaptureMaxEntriesOverrideForTest;

  /// B13：最近一次 _captureWorkspace 是否截断。截断旗标可见性：生产侧打
  /// warn 日志 + 本测试 getter。截断哨兵不注入树表——树表经 _writeTree
  /// 持久化、_diffTrees/_materializeDiffs 按真实文件处理，注入哨兵键会
  /// 破坏版本链；复用 AgentTools.snapshotTruncatedKey 的"可见截断旗标"
  /// 口径改由本字段+日志呈现。
  bool _lastCaptureTruncated = false;

  /// B13：测试可见的截断旗标（最近一次 _captureWorkspace）。
  @visibleForTesting
  bool get debugLastCaptureTruncatedForTest => _lastCaptureTruncated;

  /// B1：对“其他调用方”是否处于锁定态——_busy 在途即锁定；唯一例外是
  /// clearAll 的 bindProject 重绑借位（_busyBorrow>0，A1）。安全检查点
  /// 借位不再经本口径放行，借位窗口内所有其他入口一律排队/拒绝。
  bool get _lockedForOthers => _busy && _busyBorrow == 0;
  // R2-06 restore 全局世代：restore 在途时 AgentTools 写盘侧排队等待，
  // 而非仅事后指纹中止。静态共享（单进程单工作区现状），旧世代晚到直接丢。
  // R3-1：实例世代——双窗口同进程开不同rootPath时，A restore推进全局
  // 世代会让B写盘误等/误放行。现实例计数为主，静态仅兼容观测（旧单测/全局探针）。
  static int _restoreGen = 0;

  /// D25：恢复轮父链门禁缓存（dir → 是否非链接）——_commitOps 开轮置空
  /// 表、收轮清空，_isSafeRestoreRel 只在该表非 null 时读/写缓存。
  static Map<String, bool>? _safeRestoreParentCache;
  int _restoreGenLocal = 0;
  int get restoreGen => _restoreGenLocal;

  /// B5：跨窗 restore 在途计数——双窗同 rootPath 时 busy 探针仅见本
  /// 实例，另一窗 restore 不拦本窗写盘。进入/退出成对增删，静态共享。
  static int _restoreInFlight = 0;
  static int get restoreInFlightGlobal => _restoreInFlight;
  void _bumpRestoreGen() {
    _restoreGenLocal++;
    _restoreGen++;
  }

  /// restore/redo/revert 进入：推进世代 + 登记全局在途（B5）。
  void _beginRestore() {
    _bumpRestoreGen();
    _restoreInFlight++;
  }

  /// restore/redo/revert 退出：推进世代放行排队者 + 注销全局在途（B5）。
  void _endRestore() {
    _bumpRestoreGen();
    if (_restoreInFlight > 0) _restoreInFlight--;
  }

  // drop 重入位：revertDropVersions 外层已占 _busy，内层 drop 借位重入，
  // 外部并发仍抛错。直接调 drop 此前无 guard 会与 checkpoint 交错丢 manifest。
  int _dropReentrancy = 0;
  final Random _rng = Random.secure();
  // Redo 栈：Restore 前把「目标 → 现场」的反向差量入栈，不保留完整文本。
  final List<List<FileChange>> _redoPatches = [];
  final List<String> _redoLabels = [];
  // D3-S2：每条 Redo 保险对应的"恢复后基线树指纹"——Redo 回放前复检，
  // 漂移即中止，防 restore 后用户/Agent 写入被 Redo 静默删除/内容错乱。
  final List<String> _redoBaseDigests = [];

  String? get rootPath => _rootPath;
  List<CheckpointInfo> get checkpoints => List.unmodifiable(_checkpoints);
  bool get busy => _busy;
  bool get canRedo => _redoPatches.isNotEmpty;
  List<String> get redoLabels => List.unmodifiable(_redoLabels);

  /// extension 分域拆分桥接：ChangeNotifier.notifyListeners 标注
  /// @protected/@visibleForTesting，extension 成员调用触发 lint；
  /// 分域 part 统一经此入口广播（与 notifyListeners 行为一致）。
  // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
  void notifyVersionChanged() {
    // 异步续体竞态守卫：bindProject/checkpoint 等在途 await 的续体可能在
    // dispose 后到站（widget 测试整树卸载、窗口关闭即摘store），此时广播
    // 会触发 ChangeNotifier debug 断言；静默收敛即可。
    if (_storeDisposed) return;
    notifyListeners();
  }

  bool _storeDisposed = false;

  @override
  void dispose() {
    _storeDisposed = true;
    _pendingRecheckTimer?.cancel();
    _pendingRecheckTimer = null;
    _autoRecordTimer?.cancel();
    _autoRecordTimer = null;
    super.dispose();
  }

  /// R3-04/B6：多窗口 manifest 互斥合并已下沉进 [_saveManifest]——
  /// 所有写路径（checkpoint/dropVersions/revertSingleFile/revertSingleHunk）
  /// 统一在保存前重读磁盘 manifest 与内存并集（内存优先），不再依赖个别
  /// 调用点记得先合并。
  /// B6：待删节点墓碑——dropVersions/revert* 摘除节点后、磁盘 manifest
  /// 尚未更新前调用保存时，合并不得把刚摘除的节点从磁盘并回来（否则
  /// 上限 GC 永不生效），故合并跳过本集合内的 id。
  Set<String> _pendingDropTombstones = const <String>{};

  /// 原子保存：tmp 写盘 + flush + rename，旧 manifest 留 .bak。
  /// 先写 `.new` 再 rename 成 `.bak`：copy 非原子，崩溃可双坏；
  /// `.new` 写坏只影响备份链，主文件仍可用。
  /// B6：保存前统一执行多窗口合并（原 _mergeManifestBeforeSave 下沉至此）——
  /// 重读磁盘 manifest，磁盘有而内存没有的节点（他窗新落盘）并入内存
  /// （内存优先：同 id 以内存版本为准；_pendingDropTombstones 内的本窗
  /// 待删节点跳过不并入），合并后再写回，所有写路径不再丢他窗节点。
  /// S4-5：进程内按路径串行链——同一路径的 manifest 保存严格串行，
  /// 消除同进程多 Store（双窗）读-改-写交错丢节点；跨进程互斥由文件锁承接。
  static final Map<String, Future<void>> _manifestSaveChain = {};

  /// S4-5：跨进程文件锁——`.my_ide/versions/manifest.lock` 上拿排它锁，
  /// 有竞争时轮询至 5s 后降级无锁保存（降级不阻塞主流程）。不用
  /// `lockSync(FileLock.blocking)`：blocking 无超时手段且会同步卡死
  /// UI isolate，与"5s 超时降级不阻塞"矛盾；非阻塞 exclusive 锁轮询
  /// 语义等同（flock 互斥）且可超时。
  static Future<RandomAccessFile?> _acquireManifestLock(
    Directory versions,
  ) async {
    RandomAccessFile? raf;
    try {
      final lockFile = File(p.join(versions.path, 'manifest.lock'));
      try {
        await lockFile.parent.create(recursive: true);
      } catch (_) {}
      raf = await lockFile.open(mode: FileMode.append);
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (true) {
        try {
          raf.lockSync(FileLock.exclusive);
          return raf;
        } catch (_) {}
        if (DateTime.now().isAfter(deadline)) {
          // R-LOCK-LEAK：超时降级前关闭已 open 的句柄——此前 return null
          // 直接返回，每次跨进程锁竞争超时都泄漏一个 RandomAccessFile，
          // 多窗口高频 manifest 写下属持续累积。
          try {
            await raf.close();
          } catch (_) {}
          return null;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    } catch (_) {
      try {
        await raf?.close();
      } catch (_) {}
      return null;
    }
  }

  /// R-ATOMIC-RETRY：rename 重试，不做非原子直写回退。
  static Future<void> _renameWithRetry(File tmp, File target) async {
    Object? lastError;
    const backoff = [
      Duration(milliseconds: 5),
      Duration(milliseconds: 25),
      Duration(milliseconds: 50),
    ];
    for (final wait in [...backoff, null]) {
      if (wait != null) {
        await Future<void>.delayed(wait);
      }
      try {
        await tmp.rename(target.path);
        return;
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError('原子 rename 重试失败（目标可能被占用）：${target.path}：$lastError');
  }

  /// Blob hash 门禁：sha1 hex 固定 40 位——此前允许 ≤128 位任意长度 hex，
  /// 非 sha1 形态的 forged hash（如 12/64/128 位）也能定位 blob 文件名
  /// （prefix+rest 两段拼接），crafted tree 可借非标长度制造同名歧义。
  /// 现固定 40 位（内容寻址 blob 的唯一合法形态），其余一律拒绝。
  static bool _isHexHash(String hash) =>
      hash.length == 40 && RegExp(r'^[0-9a-f]+$').hasMatch(hash);

  /// 版本 id 门禁：12 hex（兼容旧 snapshots 目录名），防 `../` 穿越。
  static bool _isSafeVersionId(String id) =>
      id.isNotEmpty && id.length <= 64 && RegExp(r'^[0-9a-f]+$').hasMatch(id);

  /// 版本上限：prefs versionMaxNodes，默认 100，钳制 20~500。
  static Future<int> versionMaxNodes() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getInt('versionMaxNodes') ?? 100).clamp(20, 500);
    } catch (_) {
      return 100;
    }
  }

  /// D3：AI 自动 checkpoint（写链单步 ai-edit-step + 轮末兜底 ai-edit）
  /// 开关的持久化键。D8 在设置页提供用户可见开关并写本键；D3 只读取，
  /// 不构建设置 UI。
  static const autoCheckpointPrefsKey = 'checkpointAutoEnabled';

  /// D3：自动 checkpoint 是否开启。键不存在（旧版本 / D8 尚未写入）或
  /// 读取失败时默认 true，保持既有“每次写盘落 ai-edit-step”行为；用户经
  /// D8 显式关闭后，AI 写链自动节点不再增长（手动版本与 user-edit /
  /// auto-backup / shadow 等显式或安全内部节点不受影响）。
  static Future<bool> autoCheckpointEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(autoCheckpointPrefsKey) ?? true;
    } catch (_) {
      return true;
    }
  }

  /// 外部改动自动记录开关的持久化键。默认开：拖入/删除/外部编辑器改写/
  /// 命令行改动在静默窗口后自动落一个 `auto-external` 节点，不需要用户
  /// 去版本面板点「记录」——git 也不管改动从哪来。关闭后这类改动只停在
  /// 「未记录变更」清单里，等手动记录或下一次 AI 轮末节点收录。
  static const autoRecordExternalPrefsKey = 'checkpointAutoRecordExternal';

  /// 外部改动是否自动记录。键不存在（旧版本）或读取失败时默认 true。
  static Future<bool> autoRecordExternalEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(autoRecordExternalPrefsKey) ?? true;
    } catch (_) {
      return true;
    }
  }

  /// 扫描工作区：文本只记 hash，二进制才写 blob。
  /// 快照忽略目录：与文件树/符号索引同口径，避免 node_modules 等大目录
  /// 全量扫描爆内存。此前只忽略 .my_ide/.git，200MB log 照样读。
  static const _snapshotSkipDirs = {
    '.my_ide',
    '.git',
    'node_modules',
    '.dart_tool',
    'build',
    'dist',
    'out',
    'coverage',
    '.next',
    'Pods',
    'DerivedData',
    '__pycache__',
    '.venv',
    'venv',
    'vendor',
    'target',
    // Flutter 每次 pub get / build 重写的生成目录（macos|ios/Flutter/
    // ephemeral）：此前漏在名单外，跑一次 `flutter pub get` 就在版本面板
    // 冒出一串 "macos/Flutter/ephemeral/…" 的变更文件，用户什么都没改。
    'ephemeral',
  };

  /// 快照忽略的生成文件（按文件名判，与目录名单同一目的）：Flutter 工具链
  /// 自己写的产物，进快照只会污染「变更文件」列表，回退也没有意义。
  static const _snapshotSkipFiles = {
    '.flutter-plugins-dependencies',
    '.flutter-plugins',
    '.packages',
  };

  static bool _isSnapshotSkipped(String rel) {
    // 与 AgentTools._snapshotSkipped 同口径：任一段命中即跳过，
    // 此前只看首段，`a/node_modules` 不跳过致快照口径不一致。
    for (final part in rel.split(RegExp(r'[/\\]'))) {
      if (_snapshotSkipDirs.contains(part)) return true;
    }
    return _snapshotSkipFiles.contains(p.basename(rel));
  }

  /// 工作区树指纹：restore 建保险前后比对，漂移即中止避免丢写。
  /// key 排序后拼 `path=hash` 再 sha1，避免 map 迭代序抖动。
  static String _treeDigest(Map<String, String> tree) {
    final keys = tree.keys.toList()..sort();
    final buf = StringBuffer()
      ..write(keys.length)
      ..write('\n');
    for (final k in keys) {
      buf.write(k);
      buf.write('=');
      buf.write(tree[k]);
      buf.write('\n');
    }
    return sha1.convert(utf8.encode(buf.toString())).toString();
  }

  /// R2-06 写盘侧排队：AgentTools 写盘前调此等待在途 restore。
  /// R2-02 稳静窗口防间隙醒早：busy+gen双条件不足——restore1结束
  /// （busy=false, gen已推进）到restore2开始（busy=true）存在间隙，
  /// 只看“busy=false且gen推进”仍在间隙醒早。现要求busy=false持续
  /// 稳静200ms才放行；新restore在窗口内启动即重新等待。
  /// 无在途（busy=false）直接返回。
  /// B7：enterGen 死参落地——[enterGen] 为写盘侧进入时记录的世代，
  /// 醒后比对：进入后世代已推进（审批/排队窗口内发生过 restore）或
  /// 等待期间任何世代推进（restore 开始/结束都 bump，瞬时完成整个
  /// 生命周期时 50ms 轮询可能漏采 busy 变化）都重置稳静窗口重等，
  /// 消除死参语义缺口。
  static Future<void> waitForNoRestore({
    required int enterGen,
    required bool Function() restoreBusy,
    // B5：世代探针与 [enterGen] 同源（生产传实例 restoreGen，双窗实例
    // 世代分叉时静态 currentRestoreGen 与实例 enterGen 混比会让 fast-path
    // 恒失效、每写白等 200ms）；缺省回落静态口径（旧测试/全局探针）。
    int Function()? restoreGen,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final genNow = restoreGen ?? () => currentRestoreGen;
    // B5：busy 并列全局在途——两窗同 rootPath 时另一窗 restore 亦须拦截。
    bool busyNow() => restoreBusy() || _restoreInFlight > 0;
    if (!busyNow() && genNow() == enterGen) return;
    final deadline = DateTime.now().add(timeout);
    DateTime? quietSince;
    var lastGen = enterGen;
    while (true) {
      if (!DateTime.now().isBefore(deadline)) {
        throw StateError('等待恢复完成超时');
      }
      final nowGen = genNow();
      if (busyNow() || nowGen != lastGen) {
        lastGen = nowGen;
        quietSince = null;
      } else {
        quietSince ??= DateTime.now();
        if (DateTime.now().difference(quietSince) >=
            const Duration(milliseconds: 200)) {
          return;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// 当前 restore 世代：写盘侧进入时记录，调 waitForNoRestore 等推进。
  static int get currentRestoreGen => _restoreGen;

  /// B6：有界读文件——openRead(0, cap+1)，读入超过 [cap] 返回 null。
  /// 恢复链此前两处"length 判定→readAsBytes/readAsString 全量读"之间存在
  /// TOCTOU 窗口（读前文件被涨大即全量进内存）。提前 break 由 await-for
  /// 自动取消订阅，FD 不泄漏；openRead 的 IO 错误原样上抛（调用方按原
  /// 读失败口径处理）。
  static Future<List<int>?> readFileBounded(File file, int cap) async {
    final chunks = <int>[];
    var total = 0;
    await for (final part in file.openRead(0, cap + 1)) {
      chunks.addAll(part);
      total += part.length;
      if (total > cap) return null;
    }
    return chunks;
  }

  /// 同步有界读字节：单 FD readSync(cap+1)，读满 cap+1 即超限返回 null。
  /// 同一打开句柄上完成"判大+读"消除了 length 预检与 readAsBytesSync 之间
  /// 的 TOCTOU 窗口；FD 在 finally 关闭。文件缺失/IO 错误原样上抛（与
  /// readAsBytesSync 同口径，调用方按原 try/catch 处理）。
  static List<int>? readBytesBoundedSync(File file, int cap) {
    RandomAccessFile? raf;
    try {
      raf = file.openSync();
      final bytes = raf.readSync(cap + 1);
      if (bytes.length > cap) return null;
      return bytes;
    } finally {
      raf?.closeSync();
    }
  }

  /// 同步有界读文本：[readBytesBoundedSync] + 严格 utf8 解码（与
  /// readAsStringSync 解码口径一致，解码错误原样上抛由调用方 catch）。
  static String? readTextBoundedSync(File file, int cap) {
    final bytes = readBytesBoundedSync(file, cap);
    if (bytes == null) return null;
    return utf8.decode(bytes);
  }

  /// B3：元数据有界读——manifest/redo/diff/journal 等 JSON 元数据读取统一
  /// 走本入口（cap 8MB）：超限或读失败返回 null，调用方按损坏丢弃、走
  /// 既有损坏分支（主备双坏影子重建、journal 清除、按无差量处理等），
  /// 不再 readAsString 无上限全量进内存。
  static Future<String?> readMetadataBounded(File file) async {
    try {
      final bytes = await readFileBounded(file, 8 * 1024 * 1024);
      if (bytes == null) return null;
      return utf8.decode(bytes);
    } catch (_) {
      return null;
    }
  }

  /// B1-10：解析 unified diff 为 hunk 列表。
  ///
  /// 无生产调用方（仅 diff_view 之外的单测与 hunk 勾选测试共用同一份
  /// 口径，两侧下标不错位），按仓库既有标注先例（本文件 140/151 行
  /// debugCaptureMaxEntriesOverrideForTest/debugLastCaptureTruncatedForTest）
  /// 标 @visibleForTesting；R21-D13：原 ForTest 后缀名保留（测试引用面
  /// 大，转正收益低），改以规范 annotation 声明测试可见身份。
  ///
  /// 口径与 [_lineDiffText] 生成侧、diff_view 分组一致：
  /// - `@@ -a,b +c,d @@` 可解析即开新块（与 diff_view 按头分块同序）；
  /// - `\ No newline` 标记行不占行；hunk 体内仅 `@@` 收块（B4：体内
  ///   `---xxx`/`+++yyy` 是删除/新增行的行原文，不再当文件头断块），
  ///   meta 头（diff/index/---/+++）仅 hunk 体外由外层循环跳过——与
  ///   diff_view A16「meta 头只在 hunk 体前匹配」同口径；
  /// - 中部裸空行按空上下文行进块（R4-A2 同口径），仅 split 产生的
  ///   末尾空串（diff 以换行收尾）被忽略；
  /// - 头不可信（手拼/截断/行号溢出）跳过该块，不抛错、不编造行号。
  @visibleForTesting
  static List<DiffHunk> parseDiffHunksForTest(String diff) {
    final hunks = <DiffHunk>[];
    if (diff.isEmpty) return hunks;
    final lines = diff.split('\n');
    // 与 diff_view._parseUnifiedDiff 同一套头正则（计数可省略，省略按 1 行计）。
    final head = RegExp(r'@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@');
    var i = 0;
    while (i < lines.length) {
      final raw = lines[i];
      if (raw.isEmpty || !raw.startsWith('@@')) {
        i++;
        continue;
      }
      final m = head.firstMatch(raw);
      final oldStart = m == null ? null : int.tryParse(m.group(1)!);
      final newStart = m == null ? null : int.tryParse(m.group(3)!);
      if (m == null || oldStart == null || newStart == null) {
        // 头解析失败：块跳过（行号不可信，套用只会写坏文件）。
        i++;
        continue;
      }
      final body = <String>[];
      i++;
      while (i < lines.length) {
        final line = lines[i];
        // B4：体内仅 @@ 断块——内容行必带 ' '/'+'/'-' 前缀，`---xxx`/
        // `+++yyy`（markdown 分隔线、引用等行原文）此前被当 `---`/`+++`
        // 文件头整体断块截断；裸 `@@` 行只可能是新 hunk 头。
        if (line.startsWith('@@')) {
          break;
        }
        if (line.startsWith('\\')) {
          // “\ No newline at end of file” 标记行：不占行。
          i++;
          continue;
        }
        if (line.isEmpty) {
          // 中部裸空行即空上下文行；末尾换行产物（split 产生的空串）忽略。
          if (i == lines.length - 1) break;
          body.add(' ');
          i++;
          continue;
        }
        body.add(line);
        i++;
      }
      hunks.add(DiffHunk.build(oldStart, newStart, body));
    }
    return hunks;
  }

  /// hunk 定位容错窗口：头行号与既有写法不一致（外部 diff / 上下文行被
  /// 邻居块吃掉）时在期望位置附近就近找锚，仍找不到即放弃该块。
  static const _hunkFuzzWindow = 64;

  /// B1-10：按用户勾选应用部分 hunk，返回应用后的完整文件内容。
  ///
  /// - 空勾选 → 原样返回 [baseContent]（等价"全部拒绝"，不写坏文件）；
  /// - 非法/越界下标忽略，只按升序应用合法勾选，任何情况下都不抛错
  ///   （UI 可直接调用）；
  /// - 逐块以「旧侧行集（上下文+删除）」在期望位置（hunk 头 oldStart
  ///   叠加已应用块的净行数漂移）做精确匹配，失败则在 ±[_hunkFuzzWindow]
  ///   行内就近查找，再失败即保守跳过本块（不写坏其余块）；
  /// - 只按 '\n' 拆分/拼接，不改写行内容：字节级等于各接受 hunk 顺序
  ///   应用的结果（CRLF、无末行换行、空文件均原样保持）。
  /// R21-D13：无生产调用方（仅测试与 hunk 勾选 UI 的单测共用），按同文件
  /// 既有先例标 @visibleForTesting（与 parseDiffHunksForTest 同口径；
  /// ForTest 后缀名保留，测试引用面大）。
  @visibleForTesting
  static String applySelectedHunksForTest(
    String baseContent,
    List<DiffHunk> hunks,
    Set<int> acceptedIndexes,
  ) {
    if (hunks.isEmpty || acceptedIndexes.isEmpty) return baseContent;
    final picked =
        acceptedIndexes.where((i) => i >= 0 && i < hunks.length).toList()
          ..sort();
    if (picked.isEmpty) return baseContent;
    final lines = baseContent.split('\n');
    // 已应用块的净行数变化：后续 hunk 的头行号是旧文件坐标，需叠加漂移。
    var drift = 0;
    for (final index in picked) {
      final hunk = hunks[index];
      final oldLines = hunk.oldLines;
      final newLines = hunk.newLines;
      // hunk 头 → 0 基下标；纯插入块（oldCount==0）插在 oldStart 之后。
      var expect =
          (hunk.oldCount == 0 ? hunk.oldStart : hunk.oldStart - 1) + drift;
      if (expect < 0) expect = 0;
      if (expect > lines.length) expect = lines.length;
      final at = _locateHunkBlock(lines, oldLines, expect);
      // 定位失败：保守跳过本块，继续处理后续块（不抛错到 UI 外）。
      if (at < 0) continue;
      lines.replaceRange(at, at + oldLines.length, newLines);
      drift += newLines.length - oldLines.length;
    }
    return lines.join('\n');
  }

  /// 在 [lines] 里定位 hunk 旧侧行集 [oldLines]：先按期望下标精确比对，
  /// 失败则在 ±窗口内就近查找；找不到返回 -1（调用方跳过该块）。
  /// 纯插入块（[oldLines] 为空）无锚可比，直接回期望下标（已由调用方钳制）。
  static int _locateHunkBlock(
    List<String> lines,
    List<String> oldLines,
    int expect,
  ) {
    if (oldLines.isEmpty) return expect;
    bool matchAt(int at) {
      if (at < 0 || at + oldLines.length > lines.length) return false;
      for (var k = 0; k < oldLines.length; k++) {
        if (lines[at + k] != oldLines[k]) return false;
      }
      return true;
    }

    if (matchAt(expect)) return expect;
    for (var d = 1; d <= _hunkFuzzWindow; d++) {
      if (matchAt(expect - d)) return expect - d;
      if (matchAt(expect + d)) return expect + d;
    }
    return -1;
  }
}

class CheckpointScope extends InheritedNotifier<CheckpointStore> {
  const CheckpointScope({
    super.key,
    required CheckpointStore store,
    required super.child,
  }) : super(notifier: store);

  static CheckpointStore of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<CheckpointScope>();
    assert(scope != null, 'CheckpointScope not found');
    return scope!.notifier!;
  }

  /// B3：可空查找——编辑器保存路径等非强制场景（无 CheckpointScope 的
  /// 旧测试/独立预览页）按 null 放行，不触发 of() 的 assert。
  static CheckpointStore? maybeOf(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<CheckpointScope>();
    return scope?.notifier;
  }
}
