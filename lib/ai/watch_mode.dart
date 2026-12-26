import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../diagnostics/app_logger.dart';
import '../version/checkpoint_store.dart' show CheckpointStore;
import 'external_content.dart' show wrapUntrustedToolOutput;

/// B2（Aider watch-files 口径，https://aider.chat/docs/usage/watch.html）：
/// Watch 模式——监视工作区内文件修改，识别文件内的 AI 触发注释：
/// `// AI! 任务` / `# AI! 任务`（执行）/ `// AI? 问题` / `# AI? 问题`（答疑）。
/// 触发即把指令文本入会话并从文件中移除该触发注释行（防重复触发）。
/// 默认关（用户显式开启，设置键 `agent.watchMode`，B1）。
/// B1 补齐 Aider 式语义：注释前缀不敏感（`--`/`;`/`%`/`<!--` 等按文件
/// 类型均可）；入站文本与远控入站同口径包 UNTRUSTED_DATA 围栏；
/// `AI?` 仅提问不写盘（入站文本带提问语义、无写盘指令）；
/// 同一行同时含 AI! 与 AI? 按 AI!（写）优先；入会话上下文附
/// 注释所在行号附近内容（路径 + 行号 + 附近代码行）。

/// 单次扫描结果：触发模式、指令文本、移除触发注释后的文件内容、行号、
/// 触发行附近代码（B1：入会话上下文附注释所在行号附近内容）。
typedef WatchAiScan = ({String mode, String task, String cleaned, int line, String context});

/// B1：纯分发结果（输入文本行列表 → 触发语义）。
/// trigger：'edit'（AI!，可写）/ 'ask'（AI?，仅提问）/ null（无触发）。
typedef WatchAiDispatch = ({String path, String? trigger, String prompt, int lineNo});

/// 纯扫描逻辑（单测直调）。
class WatchAiComment {
  /// B1：触发注释行匹配——注释前缀不敏感：`//` `#` `--` `;` `%` `*`
  /// `/*` `'` `<!--` `~` 等常见注释符均可（按文件类型择用），后跟
  /// AI!/AI? 触发标记与非空指令文本。空 `AI!` 不触发（防误伤）。
  /// 同一行同时含 AI! 与 AI? 按 AI!（写）优先：两段式匹配先试 AI!，
  /// 未命中再试 AI?（单正则首个命中会被行内更早的 AI? 抢占）。
  static const String _prefix = r"^\s*(?://+|#+|--+|;+|%+|\*+|/\*|'+|<!--|~+)\s*";
  // Dart 字符串拼接：${_prefix} 注入公共前缀；\\S/\$ 保持正则语义。
  static final RegExp _bangPattern = RegExp('${_prefix}AI![ \\t]+(\\S.*)\$');
  static final RegExp _questionPattern = RegExp('${_prefix}AI\\?[ \\t]+(\\S.*)\$');

  /// 触发行附近上下文行数（前后各取，B1：入会话附附近内容）。
  static const int contextLines = 3;
  /// 上下文总长上界（防超长行撑爆入站提示）。
  static const int contextMaxChars = 800;

  /// 匹配单行：返回 (mode, task)，无触发返回 null。AI! 优先于 AI?。
  static (String, String)? matchLine(String line) {
    final bang = _bangPattern.firstMatch(line);
    if (bang != null) {
      final task = (bang.group(1) ?? '').trim();
      if (task.isNotEmpty) return ('AI!', task);
    }
    final q = _questionPattern.firstMatch(line);
    if (q != null) {
      final rest = (q.group(1) ?? '').trim();
      // B1：同一行同时含 AI! 与 AI? 按 AI!（写）优先——AI? 在前时只要
      // 行内还出现 AI! 字样（含行尾）即按写模式处理，指令取 AI! 标记之后
      // 的文本；其后为空时回退整段去标记文本，仍为空（如 `// AI? AI!`）
      // 视同空指令不触发。
      if (rest.contains('AI!')) {
        final after = rest.substring(rest.indexOf('AI!') + 3).trim();
        final task = after.isNotEmpty
            ? after
            : rest.replaceAll('AI!', ' ').replaceAll(RegExp(r'[ \t]+'), ' ').trim();
        if (task.isEmpty) return null;
        return ('AI!', task);
      }
      if (rest.isNotEmpty) return ('AI?', rest);
    }
    return null;
  }

  /// B1：纯分发函数——输入文本行列表，返回首个触发的语义结构
  ///（trigger: 'edit'|'ask'|null；prompt 指令；lineNo 1 基行号；path 回传
  /// 调用方给定的路径，无触发时 trigger 为 null）。多行文件取首个命中行；
  /// 同一行同时含 AI! 与 AI? 按 AI!（写）优先。
  static WatchAiDispatch dispatch(List<String> lines, {String path = ''}) {
    for (var i = 0; i < lines.length; i++) {
      final m = matchLine(lines[i]);
      if (m == null) continue;
      return (
        path: path,
        trigger: m.$1 == 'AI!' ? 'edit' : 'ask',
        prompt: m.$2,
        lineNo: i + 1,
      );
    }
    return (path: path, trigger: null, prompt: '', lineNo: 0);
  }

  /// B1：watch 开关门禁（宿主 _syncWatchMode 直调）——开关关闭或未开
  /// 项目（root 为空）均不挂 watcher，零触发。
  static bool shouldStartWatcher({required bool enabled, String? rootPath}) =>
      enabled && rootPath != null;

  /// 是否触发路径可扫描：排除版本库/配置目录与隐藏文件。
  static bool isScannablePath(String rootPath, String absPath) {
    if (!p.isWithin(rootPath, absPath)) return false;
    final rel = p.relative(absPath, from: rootPath);
    for (final seg in rel.split(p.separator)) {
      if (seg == '.my_ide' || seg == '.git') return false;
    }
    final base = p.basename(absPath);
    if (base.startsWith('.')) return false;
    return true;
  }

  /// 扫描文件内容：返回首个触发注释（无触发/指令为空返回 null——
  /// 空 `AI!` 不触发，防普通代码里 "AI" 字样误伤）。
  static WatchAiScan? scan(String content) {
    final lines = content.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final m = matchLine(lines[i]);
      if (m == null) continue;
      final cleaned = [...lines]..removeAt(i);
      return (
        mode: m.$1,
        task: m.$2,
        cleaned: cleaned.join('\n'),
        line: i + 1,
        context: contextAround(lines, i),
      );
    }
    return null;
  }

  /// B1：触发行附近内容（前后各 [contextLines] 行，不含触发行自身；
  /// 总长超 [contextMaxChars] 截断加省略号）。
  static String contextAround(List<String> lines, int lineIndex) {
    final start = (lineIndex - contextLines).clamp(0, lines.length);
    final end = (lineIndex + contextLines + 1).clamp(0, lines.length);
    final buf = StringBuffer();
    for (var i = start; i < end; i++) {
      if (i == lineIndex) continue;
      buf.writeln(lines[i]);
    }
    var text = buf.toString().trimRight();
    if (text.length > contextMaxChars) {
      text = '${text.substring(0, contextMaxChars)}…';
    }
    return text;
  }
}

/// 文件内 AI 触发（宿主据此入会话：AI! 执行 / AI? 答疑）。
class WatchAiTrigger {
  const WatchAiTrigger({
    required this.mode,
    required this.task,
    required this.filePath,
    required this.line,
    this.context = '',
  });

  final String mode; // 'AI!' 执行 / 'AI?' 答疑
  final String task;
  final String filePath;
  final int line;

  /// B1：触发行附近代码（前后各 3 行，入会话上下文用）。
  final String context;

  /// B1：会话模式语义——'edit' 走 Agent（可写），'ask' 走 Plan（只读，
  /// 复用现有 Plan 门禁：读工具可用、写类工具在 Runner 层拒绝）。
  String get sessionModeIntent => mode == 'AI?' ? 'ask' : 'edit';

  /// 入会话文本：含来源文件与行号定位 + 附近代码 + 模式语义。
  /// B1：与远控入站同口径——文件注释与附近代码可能是第三方仓库预埋的
  /// 外部数据（不可信），统一包 UNTRUSTED_DATA 围栏后走既有入站路由；
  /// `AI?` 仅提问不写盘：文本明确"仅答疑，不改动文件"，不含写盘指令。
  String queuedText() {
    final intent = mode == 'AI!'
        ? '请按注释指令执行任务'
        : '请回答注释中的问题（仅答疑，不改动文件）';
    final ctx = context.trim().isEmpty ? '' : '\n附近代码：\n$context';
    return wrapUntrustedToolOutput(
      source: 'watch:$filePath:$line',
      body: '【Watch 模式】$intent。来源：$filePath:$line\n指令：$task$ctx',
    );
  }
}

/// Watch 模式服务：Directory.watch 递归监听 modify 事件，防抖扫描，
/// 触发即回写移除注释并通知宿主。测试经 [handleEventForTest] 直灌路径
///（不起真实 Directory.watch）。
class WatchModeService {
  WatchModeService({
    required this.rootPath,
    required this.onTrigger,
    this.debounce = const Duration(milliseconds: 300),
    // F4：防抖最大等待——高频 modify 事件每到一个都重置防抖计时，纯
    // 防抖下扫描被无限顺延；自首个挂起事件起超过 maxWait 强制冲刷。
    this.maxWait = const Duration(seconds: 3),
    this.maxFileBytes = 1 << 20,
  });

  final String rootPath;
  final void Function(WatchAiTrigger trigger) onTrigger;
  final Duration debounce;

  /// F4：自首个挂起事件起的最长等待，到点强制冲刷（默认 3s）。
  final Duration maxWait;
  final int maxFileBytes;

  StreamSubscription<FileSystemEvent>? _sub;
  Timer? _debounce;
  // F4：首个挂起事件时刻（冲刷/停止时清空）——maxWait 强制冲刷的基点。
  DateTime? _pendingSince;
  final Set<String> _pendingPaths = {};
  bool _disposed = false;

  /// 已触发过的"路径:行:任务"指纹——防同一次编辑（多事件 burst）重复
  /// 触发；用户再改文件会因注释已被移除而内容不同，不会误拦新指令。
  final Set<String> _firedFingerprints = {};
  // A9：系统自回写 cleaned 文本指纹（路径->内容哈希）——自清洁保存触发
  // 文件事件时 scan==null，但不应注销指纹（同 burst 防重复依赖它）。
  final Map<String, String> _selfCleanedByPath = {};

  bool get running => _sub != null;

  void start() {
    if (_sub != null || _disposed) return;
    try {
      _sub = Directory(rootPath)
          .watch(recursive: true, events: FileSystemEvent.modify)
          .listen(
        (e) => _onEventPath(e.path),
        onError: (_) {},
      );
    } catch (_) {
      _sub = null;
    }
  }

  Future<void> stop() async {
    _debounce?.cancel();
    _debounce = null;
    _pendingPaths.clear();
    _pendingSince = null;
    final s = _sub;
    _sub = null;
    try {
      await s?.cancel();
    } catch (_) {}
  }

  void dispose() {
    _disposed = true;
    unawaited(stop());
  }

  void _onEventPath(String path) {
    if (!p.isWithin(rootPath, path)) return;
    if (!WatchAiComment.isScannablePath(rootPath, path)) return;
    _pendingPaths.add(path);
    // F4：记录首个挂起事件时刻；防抖重置后的等待不超过 maxWait——
    // 软截止（末次事件 + debounce）与硬截止（首事件 + maxWait）取更早。
    _pendingSince ??= DateTime.now();
    final since = _pendingSince!;
    _debounce?.cancel();
    final softDeadline = DateTime.now().add(debounce);
    final hardDeadline = since.add(maxWait);
    var wait = (softDeadline.isBefore(hardDeadline)
            ? softDeadline
            : hardDeadline)
        .difference(DateTime.now());
    if (wait.isNegative) wait = Duration.zero;
    // A28：防抖回调链改异步（_processPending 内逐路径 await 异步 IO），
    // 回调自身同步触发 async 函数即可。
    _debounce = Timer(wait, () {
      unawaited(_processPending());
    });
  }

  Future<void> _processPending() async {
    if (_disposed) return;
    _pendingSince = null;
    final paths = List.of(_pendingPaths);
    _pendingPaths.clear();
    for (final path in paths) {
      // A9：逐路径复检已释放——dispose 后在途清单不得续扫续投递。
      if (_disposed) return;
      await _scanAndFire(path);
    }
  }

  Future<void> _scanAndFire(String path) async {
    File file;
    try {
      file = File(path);
      // A6：符号链接跳过——readAsString 跟随链接、tmp+rename 覆盖链接
      // 本身：链接可把区外文件内容读进 prompt（触发上下文外泄），回写
      // 也会穿透/替换链接。与 agent_templates 模板、tool_registry_mcp
      // artifacts 拒链接同口径，链接路径不读不回写直接跳过。
      if (FileSystemEntity.isLinkSync(path)) return;
      // A28：扫描/读取逐路径异步——防抖回调在 UI isolate 上执行，
      // existsSync/lengthSync/readAsStringSync 同步盘 IO 会卡 UI（与
      // A15 口径一致：context_compactor/agent_runner 同因改异步）。
      if (!await file.exists()) return;
      // 有界读（单 openRead 句柄内判大+读）：预检后裸 readAsString 的
      // TOCTOU 窗口内文件被涨大即全量进内存；null=超 1MB 直接跳过。
      final bytes0 = await CheckpointStore.readFileBounded(file, maxFileBytes);
      if (bytes0 == null) return;
      final content = utf8.decode(bytes0);
      final scan = WatchAiComment.scan(content);
      if (scan == null) {
        // A9：无触发注释时注销历史指纹（用户删后原样重加可再触发）；
        // 但系统自回写 cleaned 的保存（内容哈希命中）保留指纹，防同
        // burst 重复事件在自清洁后二次触发。
        final cleanedHash = '$path:${content.hashCode}';
        if (_selfCleanedByPath[path] == cleanedHash) {
          _selfCleanedByPath.remove(path);
          return;
        }
        _firedFingerprints.removeWhere((fp) => fp.startsWith('$path:'));
        return;
      }
      final fp = '$path:${scan.line}:${scan.task}';
      if (!_firedFingerprints.add(fp)) return;
      _boundFingerprints();
      // A4：TOCTOU 复检 + 原子回写——
      // 1) 读-写窗口内用户/编辑器保存会丢用户改动（直接覆盖旧快照）：
      //    写前重读比对，内容漂移即放弃本次移除并回退指纹（放行后续
      //    事件重新触发）。
      // 2) 直写用户源码文件非原子，崩溃/掉电留半截源文件：走
      //    tmp+rename 原子替换（writeAsString/rename 异步版）。
      try {
        // 二读同样有界：此前完全无门禁，两读之间文件被换成超大文件即
        // 全量进内存；null（超限/换链异常）按内容漂移处理回退指纹。
        final latestBytes =
            await CheckpointStore.readFileBounded(file, maxFileBytes);
        if (latestBytes == null || utf8.decode(latestBytes) != content) {
          _firedFingerprints.remove(fp);
          return;
        }
        final tmp = File('${file.path}.aiwatch.tmp');
        await tmp.writeAsString(scan.cleaned, flush: true);
        await tmp.rename(file.path);
        // A9：登记自清洁内容哈希——后续自清洁事件 scan==null 时保留指纹。
        _selfCleanedByPath[path] = '$path:${scan.cleaned.hashCode}';
      } catch (e) {
        // F3：回写失败（tmp 落盘/rename 异常）回滚指纹并留痕——指纹在
        // 回写前登记，失败被吞后同指令后续保存被去重永久拦截，触发
        // 注释滞留文件再也触发不了。回滚后下次保存可重试。
        _firedFingerprints.remove(fp);
        AppLogger.instance.warn('watch', '触发注释回写失败：$path', e);
      }
      if (_disposed) return;
      onTrigger(
        WatchAiTrigger(
          mode: scan.mode,
          task: scan.task,
          filePath: p.relative(path, from: rootPath),
          line: scan.line,
          // B1：入会话上下文附触发行附近代码。
          context: scan.context,
        ),
      );
    } catch (_) {
      return;
    }
  }

  /// A4：指纹集上界（FIFO）——`_firedFingerprints` 含完整任务文本且
  /// 此前永不清理，长期开启 watch 微泄漏；超 [_fingerprintCap] 淘汰最旧。
  static const int _fingerprintCap = 512;

  void _boundFingerprints() {
    while (_firedFingerprints.length > _fingerprintCap) {
      _firedFingerprints.remove(_firedFingerprints.first);
    }
  }

  /// 测试钩子：直灌修改事件路径（绕过 Directory.watch）。
  @visibleForTesting
  void handleEventForTest(String path) {
    _onEventPath(path);
  }

  /// 测试钩子：立即处理挂起路径（跳过防抖计时器）。A28：处理链异步化，
  /// 返回 Future 供测试 await 到触发回写完成。
  @visibleForTesting
  Future<void> processPendingForTest() => _processPending();
}
