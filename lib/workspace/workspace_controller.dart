import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../ai/document_reader.dart';
import '../diagnostics/app_logger.dart';
import '../diagnostics/telemetry.dart';
import '../fs/workspace_fs.dart';
import '../settings/settings_store.dart';
// B7：文件树 git 着色改走 GitSnapshot.runProcessBounded 有界执行（只读复用）。
import '../version/checkpoint_store.dart' show CheckpointStore, GitSnapshot;
part 'workspace_controller_models.dart';
part 'workspace_controller_conflict.dart';
part 'workspace_controller_drafts.dart';
part 'workspace_controller_session.dart';
part 'workspace_controller_workspace.dart';
part 'workspace_controller_watch.dart';
part 'workspace_controller_locks.dart';
part 'workspace_controller_tree.dart';
part 'workspace_controller_files.dart';
part 'workspace_controller_tabs.dart';
part 'workspace_controller_filekind.dart';

class WorkspaceController extends ChangeNotifier {
  static final Random _rng = Random.secure();
  bool _disposed = false;
  String? _rootPath;

  /// F7 多根工作区：附加根（≤4）。随项目持久化到 `.my_ide/session.json`
  /// （与 tabs 同口径），切换项目即清空、再从新项目 session 恢复其自有
  /// 附加根。参与文件操作与审批（经 WorkspaceFs 注册表收敛）；内容寻址
  /// 快照/checkpoint、项目锁、语义索引、Git 锚点仍只锚主根。
  final List<String> _additionalRoots = <String>[];

  /// F7：附加根展示名（键=归一化路径）。未设置时回退目录 basename。
  final Map<String, String> _additionalRootNames = <String, String>{};

  /// 当前已注册到 WorkspaceFs 附加根注册表的主根键（注销用）。
  String? _registeredFsRootKey;

  /// 当前附加根列表（只读视图，主根优先渲染，附加根并列其后）。
  List<String> get additionalRoots => List.unmodifiable(_additionalRoots);

  /// F7：附加根展示名（资源管理器节点标题）。无记录回退 basename。
  String displayNameOfAdditionalRoot(String path) {
    final n = p.normalize(path.trim());
    return _additionalRootNames[n] ?? p.basename(n);
  }

  /// 把当前附加根注册到 WorkspaceFs（键=归一化主根）；切根/清空时注销旧键。
  void _syncFsAdditionalRoots() {
    final cur = _rootPath == null ? null : p.normalize(_rootPath!);
    final old = _registeredFsRootKey;
    if (old != null && old != cur) {
      WorkspaceFs.setAdditionalRoots(old, const []);
    }
    _registeredFsRootKey = cur;
    if (cur != null) {
      WorkspaceFs.setAdditionalRoots(cur, _additionalRoots);
    }
  }

  /// 添加附加根：校验存在/去重/嵌套/上限，通过后注册、持久化并刷新树。
  /// [displayName] 为资源管理器节点标题（空则回退目录 basename）。
  /// 注意：附加根仅参与文件操作与审批，快照/checkpoint/项目锁仍只锚主根。
  /// 返回错误文案；成功返回 null。
  Future<String?> addAdditionalRoot(String path, {String? displayName}) async {
    final root = _rootPath;
    if (root == null) return '未打开项目';
    if (_additionalRoots.length >= WorkspaceFs.maxAdditionalRoots) {
      return '附加根最多 ${WorkspaceFs.maxAdditionalRoots} 个';
    }
    final err = WorkspaceFs.validateAdditionalRoot(
      path,
      root,
      _additionalRoots,
    );
    if (err != null) return err;
    final normalized = p.normalize(path.trim());
    _additionalRoots.add(normalized);
    final name = displayName?.trim() ?? '';
    if (name.isEmpty) {
      _additionalRootNames.remove(normalized);
    } else {
      _additionalRootNames[normalized] = name;
    }
    _syncFsAdditionalRoots();
    await loadTree();
    scheduleSessionPersist();
    return null;
  }

  /// 移除附加根（不删磁盘内容），关闭其下标签并刷新树。
  Future<void> removeAdditionalRoot(String path) async {
    final target = p.normalize(path.trim());
    if (!_additionalRoots.remove(target)) return;
    _additionalRootNames.remove(target);
    final toClose = _tabs
        .where((t) => t.path == target || p.isWithin(target, t.path))
        .map((t) => t.path)
        .toList();
    for (final tab in toClose) {
      closeTab(tab);
      _dirtyPaths.remove(tab);
      _draftBuffers.remove(tab);
      // B42：同 deletePaths——附加根移除的标签冲突标记一并清，
      // 防同名路径重建后外部变更检测/自动保存永久失效。
      _conflictPaths.remove(tab);
      unawaited(clearDraftSidecar(tab));
    }
    for (final path in List.of(_conflictPaths)) {
      if (path == target || p.isWithin(target, path)) {
        _conflictPaths.remove(path);
      }
    }
    _syncFsAdditionalRoots();
    // 乐观收回：点"移除附加根"必须当场从树里消失，而不是等 loadTree
    // 目录重扫回来（大目录重扫有几百 ms，用户在右键菜单点了却没反应）。
    // 先摘顶级节点并 notify，loadTree 完成后以磁盘真实结果收敛。
    final pruned = [
      for (final node in _tree)
        if (!(p.normalize(node.path) == target)) node,
    ];
    if (pruned.length != _tree.length) {
      _tree = pruned;
      notifyWorkspaceChanged();
    }
    await loadTree();
    scheduleSessionPersist();
  }

  /// 路径所属根（词法，主根优先，其次附加根）；不在任何根内返回 null。
  String? _containingRootOf(String abs) {
    final root = _rootPath;
    if (root == null) return null;
    return WorkspaceFs.containingRootOf(abs, root);
  }

  /// realpath 围栏（主根+附加根任一命中即区内；探测异常按区外）。
  bool _insideAnyRootAfterRealpath(String abs) {
    final root = _rootPath;
    if (root == null) return false;
    return WorkspaceFs.insideAnyRootReal(abs, root);
  }

  List<WorkspaceFile> _tree = const [];

  /// 树内容签名（路径 + 展开态 + 截断提示）：watch burst / 文件操作会高频
  /// 走 loadTree，内容没变时据此跳过 notify，避免整棵文件树无谓重绘
  /// （用户看到的"文件列表一直在闪，像在刷新"）。
  String _lastTreeSignature = '';

  /// H18：文件树 git 状态着色数据源（键=归一化绝对路径，仅文件）。
  /// extension（workspace_controller_tree）不能声明实例字段，托管在主类。
  final Map<String, GitTreeStatus> _gitStatusByPath = {};
  bool _gitStatusRefreshing = false;
  final List<OpenEditorTab> _tabs = [];

  /// ⇧⌘T「重新打开已关闭的标签」的关闭栈（栈顶最近关闭，仅文本标签）。
  final List<String> _recentlyClosedPaths = [];
  String? _activePath;
  String? _selectedPath;
  bool _loadingTree = false;
  bool _pickingFolder = false;
  String? _treeError;
  int _openGeneration = 0;

  /// D4：loadTree 在途序号——await 间隙切项目/重复加载后，旧在途结果
  /// 按序号失配丢弃（写回与在途标记清理同口径）。
  int _treeLoadSeq = 0;
  final Set<String> _dirtyPaths = <String>{};

  /// 外部写入（AI/回退）后递增，驱动已打开编辑器重新读盘。
  int _contentEpoch = 0;
  final Map<String, int> _pathContentEpoch = <String, int>{};

  /// 已知磁盘 mtime（微秒），用于切回应用时检测外部覆盖。
  /// 微秒精度：毫秒截断下同毫秒同大小改写漏检（与 AgentTools 快照对齐）。
  /// D16：字段名同步为 Us——存微秒值此前叫 _diskMtimeMs，易诱导后续按
  /// 毫秒实现比较致外部覆盖检测失效。
  final Map<String, int> _diskMtimeUs = <String, int>{};
  bool _scanningExternal = false;

  /// R-WATCH-DIRTY：burst 扫描期间到达的事件置位，finally 里补一次处理。
  bool _watchDirtyDuringScan = false;

  /// 当前窗口持有的项目锁路径（`.my_ide/project.lock`）。
  String? _heldLockPath;
  StreamSubscription<FileSystemEvent>? _watchSub;
  Timer? _watchDebounce;

  /// 脏冲突：磁盘已变但本地有未保存缓冲，等待用户抉择，不静默覆盖。
  final Set<String> _conflictPaths = <String>{};

  /// 覆盖确认：冲突选"保留本地"后，下次手动保存前再确认一次
  /// （选对话框和按保存可能隔很久，避免用户忘记而覆盖磁盘改动）。
  final Set<String> _overwriteConfirmPending = <String>{};

  /// 外部冲突回调（UI 侧弹窗抉择）。参数为绝对路径列表。
  void Function(List<String> conflicts)? onExternalConflict;

  String? get rootPath => _rootPath;
  bool get hasWorkspace => _rootPath != null;
  List<WorkspaceFile> get tree => _tree;
  List<OpenEditorTab> get tabs => List.unmodifiable(_tabs);
  String? get activePath => _activePath;
  String? get selectedPath => _selectedPath;
  bool get loadingTree => _loadingTree;
  bool get pickingFolder => _pickingFolder;
  String? get treeError => _treeError;

  /// 每次成功 openFolder 递增，便于同路径重开时强制重新绑定对话/版本。
  int get openGeneration => _openGeneration;
  int get contentEpoch => _contentEpoch;
  bool isDirty(String path) => _dirtyPaths.contains(path);

  /// 某路径的内容世代；外部改写后递增，编辑器用它决定是否 reload。
  int contentEpochOf(String path) => _pathContentEpoch[path] ?? 0;

  /// 编辑器落盘回调注册：CodeEditorPane 挂载时注册，卸载时注销。
  /// 发送前 saveAll 靠它把已挂载编辑器的未保存内容落盘。
  final Map<String, Future<bool> Function()> _saveHandlers = {};

  /// S5：卸载时暂存的未保存缓冲。编辑器切走 tab（pane 卸载）时若有
  /// 未保存内容，缓冲随 controller 一起销毁；暂存到这里后，
  /// 下次挂载 _load 优先恢复，避免"显示脏但内容已是磁盘版"的不一致。
  /// 进程内有效；崩溃丢失由周期自动保存兜底。
  final Map<String, String> _draftBuffers = {};

  /// R17-05（A4-9）：侧车草稿大小上限——读回侧超过即判损坏不载入，
  /// 防半写/截断的坏稿进编辑器（对齐 lsp_client 16MB 档位）。
  static const int _draftSidecarMaxBytes = 16 * 1024 * 1024;

  bool _savingAll = false;

  bool _autosaving = false;

  Timer? _autosaveTimer;

  // ── 会话恢复（W3）：打开的标签随工作区持久化到 .my_ide/session.json ──
  Timer? _sessionSaveDebounce;

  /// 标签集合/激活态变化后防抖落盘，重启打开同一项目时恢复。

  @override
  void dispose() {
    _disposed = true;
    _autosaveTimer?.cancel();
    _autosaveTimer = null;
    _sessionSaveDebounce?.cancel();
    _sessionSaveDebounce = null;
    // E1：dispose 同步清保存回调——旧项目的编辑器闭包随控制器一并废弃，
    // 残留会让 saveAll/autosave 误调已销毁窗口的保存链（与 closeWorkspace
    // 对齐）。
    _saveHandlers.clear();
    _stopWatch();
    // 窗口销毁时尽量释放项目锁，避免其它窗口永久打不开。
    final closing = _rootPath;
    if (closing != null) {
      _ProcessProjectLocks.release(closing, this);
    }
    // F7：注销本窗口主根的附加根注册，防静态注册表残留影响后续窗口。
    final registered = _registeredFsRootKey;
    if (registered != null) {
      WorkspaceFs.setAdditionalRoots(registered, const []);
      _registeredFsRootKey = null;
    }
    unawaited(_releaseProjectLock());
    super.dispose();
  }

  /// 分域 part 桥接：extension 内不可直接调用受 @protected 的 notifyListeners。
  void notifyWorkspaceChanged() => notifyListeners();

  /// 外部变更可靠通道：Directory.watch 递归监听 + mtime 二次确认。
  /// 只做"发现"，落盘抉择仍走 mtime 对比；.my_ide 自写目录直接忽略防回环。
  /// E8-WATCH-HEALTH：watch error 不再静默吞——错误即重建监听 + 全量
  /// mtime 重扫兜底（来源 Zed #38109 外部改动失步问题
  /// https://github.com/zed-industries/zed/issues/38109 ，采纳错误重建与
  /// 轮询兜底、不采纳其 pollwatcher 常态化轮询）；重建退避 2s/10s/30s 封顶。
  int _watchRestartAttempts = 0;

  /// watch burst 处理完成后通知 UI 做 drift 快照。
  /// checkpoint() 无变化返回 null，天然去重，高频调用安全；
  /// `.my_ide` 自写目录已被忽略，无回环。
  VoidCallback? onWorkspaceBurst;

  /// R17-04（A4-5）：空锁/脏内容被视为"陈旧"的时间窗——create(exclusive)
  /// 成功后 tmp+rename 写 pid 前崩溃会残留空 project.lock，mtime 超过本
  /// 窗口（10s，远超正常亚秒级写 pid 耗时）即判定为陈旧锁，允许覆盖写
  /// pid；窗口内仍视为"对端创建中"保守拒绝。
  static const Duration _emptyLockStaleWindow = Duration(seconds: 10);

  /// R17-04（A4-5）：空锁陈旧判定纯函数（可注入 now 便于测试）——
  /// 锁文件 ownerPid 解析失败时由 _acquireProjectLock 调用。
  @visibleForTesting
  static bool isEmptyLockStale(DateTime mtime, {DateTime? now}) {
    final t = now ?? DateTime.now();
    return t.difference(mtime) > _emptyLockStaleWindow;
  }

  /// D4 测试缝：loadTree 读取目录前钩子（默认 null 零开销）——挂起该
  /// Future 即可模拟慢 _readDirectory，制造"切项目后旧结果才回来"的
  /// 竞态窗口，验证旧在途结果被丢弃。
  @visibleForTesting
  Future<void> Function()? debugTreeReadGate;

  int? _pendingRevealLine;
  int? _pendingRevealColumn;
  String? _pendingRevealPath;

  /// 页面标签页固定路径：同一时刻一个"当前页面"标签，Agent 每次打开即更新它。
  static const browserTabPath = 'browser:page';

  static FileKind detectFileKind(String name, {String? path}) {
    final ext = p.extension(name).toLowerCase();
    if (ext == '.svg') return FileKind.svg;
    if (_imageExtensions.contains(ext)) return FileKind.image;
    if (_textExtensions.contains(ext)) return FileKind.text;
    // 文档格式（pdf/docx/xlsx/pptx/odf/rtf）与旧版/专有办公格式（doc/xls/ppt、
    // iWork、WPS）：归文档预览壳——能抽取则只读文本/排版，不能抽取则给外部打开出口。
    if (DocumentReader.isSupported(name) ||
        DocumentReader.isExternalOpenExt(name)) {
      return FileKind.document;
    }
    if (path != null && looksLikeTextFile(path)) return FileKind.text;
    return FileKind.unsupported;
  }

  /// 通过采样内容判断文件是否可作为文本打开。
  static bool looksLikeTextFile(String path, {int sampleSize = 8192}) {
    try {
      final file = File(path);
      if (!file.existsSync()) return false;

      final length = file.lengthSync();
      if (length == 0) return true;

      final raf = file.openSync();
      try {
        final count = length < sampleSize ? length : sampleSize;
        final bytes = raf.readSync(count);
        if (bytes.isEmpty) return true;

        // UTF-8 / UTF-16 BOM
        if (bytes.length >= 3 &&
            bytes[0] == 0xEF &&
            bytes[1] == 0xBB &&
            bytes[2] == 0xBF) {
          return true;
        }
        if (bytes.length >= 2 &&
            ((bytes[0] == 0xFF && bytes[1] == 0xFE) ||
                (bytes[0] == 0xFE && bytes[1] == 0xFF))) {
          return true;
        }

        var nullCount = 0;
        var controlCount = 0;
        for (final b in bytes) {
          if (b == 0) {
            nullCount++;
            continue;
          }
          final isAllowedControl = b == 9 || b == 10 || b == 13;
          if (b < 32 && !isAllowedControl) {
            controlCount++;
          }
        }

        if (nullCount > bytes.length * 0.01) return false;
        if (controlCount > bytes.length * 0.02) return false;
        return _isValidUtf8(bytes);
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      return false;
    }
  }

  /// 大仓上限：prefs `workspaceMaxFiles`，默认 8000；测试可覆盖。
  int? maxFilesOverrideForTest;
}
