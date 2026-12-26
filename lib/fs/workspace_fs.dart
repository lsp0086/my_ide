import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../settings/settings_store.dart';
part 'workspace_fs_models.dart';
part 'workspace_fs_realpath.dart';
part 'workspace_fs_redirect.dart';
part 'workspace_fs_whitelist.dart';
part 'workspace_fs_lex.dart';
part 'workspace_fs_sandbox.dart';
part 'workspace_fs_egress.dart';

/// 统一文件门禁：基准 = 当前工作区根目录。
/// - 区内：可读可写，直放
/// - 区外：默认拒绝，需要走审批由调用方弹窗
/// - 系统敏感路径：即使在区内也拒绝（防 Agent 写出 .ssh、git hooks 等逃逸）
///
/// F7 多根工作区：附加根（additional roots，≤4）经 [setAdditionalRoots]
/// 按主根注册后，zoneOf 把附加根内路径同样判"区内"，文件工具读/写/删/
/// 补丁、命令白名单与审批分区即统一纳入（一处收敛）。
/// 边界口径：内容寻址快照/checkpoint、项目锁、语义索引、Git 锚点不读
/// 此注册表，仍只锚主根；附加根只参与文件操作与审批，不参与快照。
class WorkspaceFs {
  WorkspaceFs({required this.rootPath});

  final String rootPath;

  /// 附加根注册表：键 = 归一化主根，值 = 归一化附加根列表。
  /// 按主根隔离：多窗口同进程各自项目互不串（与 _ProcessProjectLocks 同思路）。
  static final Map<String, List<String>> _additionalRootsByRoot = {};

  /// 附加根数量上限（VS Code 无硬限，此处从审批/树规模收敛取 4）。
  static const int maxAdditionalRoots = 4;

  /// 注册/注销（传空列表即注销）附加根。路径按归一化收口。
  static void setAdditionalRoots(String rootPath, List<String> roots) {
    final key = p.normalize(rootPath);
    final clean = <String>[
      for (final r in roots)
        if (p.normalize(r).isNotEmpty) p.normalize(r),
    ];
    if (clean.isEmpty) {
      _additionalRootsByRoot.remove(key);
    } else {
      _additionalRootsByRoot[key] = List.unmodifiable(clean);
    }
  }

  /// 附加根候选校验：必须为已存在的绝对路径文件夹；与主根/既有附加根
  /// 重复或嵌套（互为父子，含 symlink 解析后）一律拒绝不归一，防同一
  /// 物理目录双计入审批与树。合法返回 null，非法返回错误文案。
  static String? validateAdditionalRoot(
    String raw,
    String mainRoot,
    List<String> existing,
  ) {
    final cand = p.normalize(raw.trim());
    if (cand.isEmpty || !p.isAbsolute(cand)) {
      return '附加根必须为已存在的文件夹绝对路径';
    }
    if (FileSystemEntity.typeSync(cand, followLinks: true) !=
        FileSystemEntityType.directory) {
      return '附加根文件夹不存在：$cand';
    }
    final main = p.normalize(mainRoot);
    final candReal = _realpathOr(cand);
    final mainReal = _realpathOr(main);
    String? hitMain() =>
        '附加根与主根重复或互为嵌套，已拒绝：$cand';
    if (p.equals(cand, main) ||
        p.isWithin(main, cand) ||
        p.isWithin(cand, main)) {
      return hitMain();
    }
    if (p.equals(candReal, mainReal) ||
        p.isWithin(mainReal, candReal) ||
        p.isWithin(candReal, mainReal)) {
      return '附加根与主根重复或互为嵌套（symlink 解析后），已拒绝：$cand';
    }
    for (final e in existing) {
      final en = p.normalize(e);
      if (p.equals(cand, en) ||
          p.isWithin(en, cand) ||
          p.isWithin(cand, en)) {
        return '附加根与既有附加根重复或互为嵌套，已拒绝：$cand';
      }
      final eReal = _realpathOr(en);
      if (p.equals(candReal, eReal) ||
          p.isWithin(eReal, candReal) ||
          p.isWithin(candReal, eReal)) {
        return '附加根与既有附加根重复或互为嵌套（symlink 解析后），已拒绝：$cand';
      }
    }
    return null;
  }

  /// B10：主根的附加根列表（注册表只读副本）——沙箱写授权需与审批
  /// "区内"口径一致：附加根内路径同样判区内（zoneOf/insideAnyRootReal），
  /// Landlock/Seatbelt 规则集缺附加根变体时命令对附加根写/删被内核
  /// deny-by-default 拒绝（功能性遗漏）。
  static List<String> additionalRootsOf(String mainRoot) => List.unmodifiable(
    _additionalRootsByRoot[p.normalize(mainRoot)] ?? const <String>[],
  );

  /// realpath 归属判定：主根或任一附加根命中即区内；探测异常按区外
  /// （fail-closed）。写侧复检与控制器围栏复用同一收敛。
  static bool insideAnyRootReal(String abs, String mainRoot) {
    try {
      final real = _realpathOr(p.normalize(abs));
      final mainReal = _realpathOr(p.normalize(mainRoot));
      if (real == mainReal || p.isWithin(mainReal, real)) return true;
      for (final extra in _additionalRootsByRoot[p.normalize(mainRoot)] ??
          const <String>[]) {
        final extraReal = _realpathOr(p.normalize(extra));
        if (real == extraReal || p.isWithin(extraReal, real)) return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 路径所属根（词法）：主根优先，其次附加根；区外返回 null。
  /// 供敏感相对路径计算与链接父链检查选定基准根。
  static String? containingRootOf(String abs, String mainRoot) {
    final n = p.normalize(abs);
    final main = p.normalize(mainRoot);
    if (n == main || p.isWithin(main, n)) return main;
    for (final extra in _additionalRootsByRoot[p.normalize(mainRoot)] ??
        const <String>[]) {
      final e = p.normalize(extra);
      if (n == e || p.isWithin(e, n)) return e;
    }
    return null;
  }

  /// 归一化并判定路径位置：解析 symlink（realpath），防 `../` + 链接逃逸。
  FsZone zoneOf(String rawPath) {
    var abs = p.normalize(
      p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
    );
    // 解析 symlink：文件/父目录存在时用 realpath，否则回退归一化路径。
    // R-深路径 fail-closed：32 层内找不到存在父目录（或探测异常）时词法
    // 回退不可信——真实根（symlink/短路径解析后）可能不在词法前缀下，
    // 此前 Linux CI（/tmp 无链接）暴露 abs 恰落 realpath root 内被判
    // inside。现未完整解析即按区外处理（与 isWriteLink 超限拒绝同口径）。
    final checked = _realpathOrChecked(abs);
    if (!checked.$2) return FsZone.outside;
    abs = checked.$1;
    final root = _realpathOr(p.normalize(rootPath));
    if (abs == root || p.isWithin(root, abs)) {
      final rel = p.relative(abs, from: root);
      if (_isSensitiveRel(rel)) return FsZone.sensitive;
      return FsZone.inside;
    }
    // F7 多根：主根未命中再查附加根（realpath 对比），敏感相对路径
    // 按附加根自身计算——附加根内 .ssh/.git hooks 等同样判 sensitive。
    for (final extra in _additionalRootsByRoot[p.normalize(rootPath)] ??
        const <String>[]) {
      final extraReal = _realpathOr(p.normalize(extra));
      if (abs == extraReal || p.isWithin(extraReal, abs)) {
        final rel = p.relative(abs, from: extraReal);
        if (_isSensitiveRel(rel)) return FsZone.sensitive;
        return FsZone.inside;
      }
    }
    return FsZone.outside;
  }

  /// 存在则解析符号链接得到真实路径；不存在则逐级向上找存在的父目录解析后拼接。
  /// 公开给 AgentTools 审批后写侧复用：返回 realpath，
  /// 避免校验用 realpath、落盘用 normalize 原路径的分离窗口。
  static String realpathOf(String abs) => _realpathOr(abs);

  /// B14：realpath + 解析成败二元组——canonicalFileKey 用 resolved==false
  /// 给键加 unresolved: 前缀（解析失败按词法路径退化的语义显式化，
  /// 防两个都解析失败的别名在同一命名空间撞键）。
  static (String, bool) realpathOfChecked(String abs) =>
      _realpathOrChecked(abs);

  /// 终点/父链链接检查（写侧用）：任一段为链接即真，读侧允许跟随不受影响。
  /// R2-02：fail-closed + root 基准 realpath。此前任意异常 return false
  /// （EPERM/ENOENT 默认放行），且 root 用 normalize（root 本身为链接时
  /// isWithin 误判）。现：终点探测异常按"可疑"返回 true；root 先 realpath，
  /// 失败回退 normalize（root 不存在时仍可判定，不直接放行全树）。
  /// E1（F7 多根）：父链上界取"主根 + 全部附加根"并集（词法 + realpath
  /// 双基准，与 insideAnyRootReal 同源）——此前只以主根为界，附加根内路径
  /// 首轮迭代即判"不在主根跨度内"而 break，附加根自身/中间链接段永不检测
  /// （/extra/a→/etc 可写穿）。根集合包住任一附加根后，链上外联段与主根
  /// 内路径同样逐段复查。
  static bool isWriteLink(String abs, String root) {
    // 悬空/不存在终点同样要判父链：`root/sub->outside` 外链上建
    // `sub/evil.txt` 时，终点 evil.txt 不存在、父段 sub 是链接，
    // 必须沿父链逐段查到 root，不能因终点缺失提前返回 false。
    final absNorm = p.normalize(abs);
    var sawError = false;
    try {
      if (FileSystemEntity.typeSync(absNorm, followLinks: false) ==
          FileSystemEntityType.link) {
        return true;
      }
    } catch (_) {
      sawError = true;
    }
    try {
      // 父链逐段查：dir 从终点父目录起，首段即可能是外链本身；
      // root 基准用 normalize 词法比对，避免 realpath 把 root 下的
      // 外联段提前展开导致循环提前退出漏检。
      var dir = p.dirname(absNorm);
      final rootLex = p.normalize(root);
      var rootReal = rootLex;
      try {
        rootReal = _realpathOr(rootLex);
      } catch (_) {
        rootReal = rootLex;
      }
      // E1：根边界集合——主根 + 该主根注册的全部附加根（词法与 realpath
      // 双基准；realpath 探测失败回退词法，与单根旧口径一致）。
      final bounds = <(String, String)>[(rootLex, rootReal)];
      for (final extra in _additionalRootsByRoot[rootLex] ?? const <String>[]) {
        final lex = p.normalize(extra);
        var real = lex;
        try {
          real = _realpathOr(lex);
        } catch (_) {
          real = lex;
        }
        bounds.add((lex, real));
      }
      // 走到任一根本身即停（根自身不查，与旧单根口径一致）。
      bool atAnyRoot(String candidate) {
        for (final (lex, real) in bounds) {
          if (candidate == lex || candidate == real) return true;
        }
        return false;
      }
      // 任一根跨度内（根在 candidate 下方）或其上方仍算链上段，继续上溯；
      // 全部根的跨度之外即出界，停。
      bool withinAnyRootSpan(String candidate) {
        for (final (lex, _) in bounds) {
          if (p.isWithin(lex, candidate) || p.isWithin(candidate, lex)) {
            return true;
          }
        }
        return false;
      }
      for (var i = 0; i < 32; i++) {
        // A23：冗余析取支删除——`dir == rootLex` 在首个析取支命中即 break，
        // 否定支内的重复比较恒不可达（E1 起该判定收敛进 atAnyRoot）。
        if (atAnyRoot(dir) || !withinAnyRootSpan(dir)) break;
        if (i == 31) {
          // 超深嵌套 fail-closed：循环上限耗尽仍未走到 root，路径异常深，
          // 按可疑返回 true（多一次拒绝，不丢数据）。
          // 来源 SymJack 审批所见非所得 fail-closed 口径。
          return true;
        }
        try {
          if (FileSystemEntity.typeSync(dir, followLinks: false) ==
              FileSystemEntityType.link) {
            return true;
          }
        } catch (_) {
          sawError = true;
          break;
        }
        final parent = p.dirname(dir);
        if (parent == dir) break;
        dir = parent;
      }
    } catch (_) {
      sawError = true;
    }
    // 探测异常 fail-closed：此前 return false 默认放行，EPERM/悬空链
    // 可绕过写侧链接门禁。调用方均为"返回 true 即拒绝写入"，误报只多一次
    // 拒绝，不丢数据（与 SymJack 审批所见非所得口径对齐）。
    return sawError;
  }

  static String _realpathOr(String abs) => _realpathOrChecked(abs).$1;

  String resolveApprovedRead(String rawPath) {
    final abs = p.normalize(
      p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
    );
    return _realpathOr(abs);
  }

  String resolveInside(String rawPath) {
    final zone = zoneOf(rawPath);
    if (zone != FsZone.inside) {
      throw FsDeniedException(rawPath, zone);
    }
    // 检查与使用同一路径：zoneOf 已做 realpath 校验，此处返回解析后路径，
    // 此前返回未解析的 normalize 路径，校验与落盘分离有 TOCTOU 窗口。
    final abs = p.normalize(
      p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
    );
    return _realpathOr(abs);
  }


  /// B12：测试专用加固写入口——生产零调用且未来调用方会绕开
  /// AgentTools 的写锁/审批/乐观锁，@visibleForTesting 让分析器拦截
  /// 生产误用；围栏/原子回退语义的回归测试（S4-8/T4/T5）继续以它为载体。
  @visibleForTesting
  Future<void> writeText(String rawPath, String content) async {
    // 内部直调入口同样复检链接：此前仅 resolveInside，无终点/父链复检，
    // 直调悬空链可跟随到区外。调用方仍以 AgentTools 为主入口。
    final zoneAbs = p.normalize(
      p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
    );
    if (WorkspaceFs.isWriteLink(zoneAbs, rootPath)) {
      throw FsDeniedException(rawPath, FsZone.sensitive);
    }
    final abs = resolveInside(rawPath);
    final real = _realpathOr(abs);
    final root = _realpathOr(p.normalize(rootPath));
    if (real != root && !p.isWithin(root, real)) {
      throw FsDeniedException(rawPath, FsZone.outside);
    }
    final file = File(abs);
    // 写前预检再建目录：与 AgentTools._write 同口径，先复检再 create，
    // 否则跟随被替换父链在区外建目录（TOCTOU 双检）。
    final realBefore = _realpathOr(abs);
    if (realBefore != root && !p.isWithin(root, realBefore)) {
      throw FsDeniedException(rawPath, FsZone.outside);
    }
    if (WorkspaceFs.isWriteLink(
      p.normalize(p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath)),
      rootPath,
    )) {
      throw FsDeniedException(rawPath, FsZone.sensitive);
    }
    await file.parent.create(recursive: true);
    // R4-1：新建目录归属复检——create 跟随被换父链在区外建目录时，
    // 不能只靠后续中止rename了事，已建区外目录/tmp 即残留垃圾。现复检父目录
    // real归属，区外即尝试删刚建目录后中止。
    final realParent = _realpathOr(file.parent.path);
    if (realParent != root && !p.isWithin(root, realParent)) {
      // R16R1：区外建目录只中止不删除——此前尝试删区外目录，非空抛错被吞、
      // 为空误删区外空目录。写区隔离只保证不写穿，不清理区外。
      throw FsDeniedException(rawPath, FsZone.outside);
    }
    // 落盘前二次复检：create(recursive:true) 会跟随检查后被替换的父目录外链，
    // 此前一次前检后直接落盘有 TOCTOU 窗口（与 AgentTools._recheckWriteTarget 同口径）。
    final realAfter = _realpathOr(abs);
    if (realAfter != root && !p.isWithin(root, realAfter)) {
      throw FsDeniedException(rawPath, FsZone.outside);
    }
    if (WorkspaceFs.isWriteLink(
      p.normalize(p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath)),
      rootPath,
    )) {
      throw FsDeniedException(rawPath, FsZone.sensitive);
    }
    // 原子写：唯一 tmp+flush+rename，与编辑器/checkpoint 同口径，不留半写文件。
    // nonce 用 Random.secure：micros+hashCode&0xffff 仅 16bit 且非稳定，
    // 并发同微秒可同名互盖。
    // TOCTOU 收口：tmp 建在目标父目录内，rename 同目录原子；
    // rename 前再做一次 realpath+链接双检，父链在写 tmp 期间被换即中止。
    final nonce =
        '${DateTime.now().microsecondsSinceEpoch}-${_random.nextInt(1 << 32).toRadixString(36)}';
    final tmp = File('${file.path}.$nonce.tmp');
    try {
      await tmp.writeAsString(content, flush: true);
      // R4-1：tmp归属复检——写tmp期间父链被换时tmp已落在区外，
      // finally只删tmp相对路径（跟随新链可能删错位置）。现复检tmp父目录
      // real归属，区外即按tmp绝对路径删除后中止。
      final realTmpParent = _realpathOr(tmp.parent.path);
      if (realTmpParent != root && !p.isWithin(root, realTmpParent)) {
        try {
          await tmp.delete();
        } catch (_) {}
        throw FsDeniedException(rawPath, FsZone.outside);
      }
      final realRename = _realpathOr(abs);
      if (realRename != root && !p.isWithin(root, realRename)) {
        throw FsDeniedException(rawPath, FsZone.outside);
      }
      if (WorkspaceFs.isWriteLink(
        p.normalize(
          p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
        ),
        rootPath,
      )) {
        throw FsDeniedException(rawPath, FsZone.sensitive);
      }
      try {
        await tmp.rename(file.path);
      } catch (_) {
        // R15R4：回退前重复检——rename 失败窗口父链可被替换，
        // 此前直接 writeAsString 写旧 file.path 即写穿。回退前重做
        // realpath+链接双检，不通过即中止。
        final realFallback = _realpathOr(abs);
        if (realFallback != root && !p.isWithin(root, realFallback)) {
          throw FsDeniedException(rawPath, FsZone.outside);
        }
        if (WorkspaceFs.isWriteLink(
          p.normalize(
            p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
          ),
          rootPath,
        )) {
          throw FsDeniedException(rawPath, FsZone.sensitive);
        }
        // S4-8：回退不直写——file.writeAsString 按路径重新解析落盘
        // （file.path 在复检后仍可能被换链写穿）且非原子（崩溃留半写）。
        // 复用已归属复检的 tmp 二次 rename 原子落地；仍失败异常上抛
        // （finally 删 tmp），不静默降级丢内容。
        await tmp.rename(file.path);
      }
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }


  static bool isSensitiveRelative(String rel) => _isSensitiveRel(rel);

  /// A6（2026-12-22）：路径是否落在回收站 `.my_ide/trash/` 下（词法判定，
  /// 反斜杠归一后子串匹配）。_isSensitiveRel 对 trash 豁免判 inside 是
  /// 恢复/回收站专用通道需要，但 Agent 写入口须永拒——写侧复检
  /// （_recheckWriteTarget / 补丁 recheckTarget）共用本判定。
  static bool isTrashRelative(String path) {
    final lower = path.replaceAll('\\', '/').toLowerCase();
    return lower.contains('/.my_ide/trash/') ||
        lower.startsWith('.my_ide/trash/');
  }

  /// A2-4：回收站条目名剥离 `<stamp>_<pid-rand>[_<n>]_<原名>` 前缀，
  /// 返回原名候选（单一来源：isSensitiveTrashEntry / trashRestore /
  /// _read 纵深补检三处共用，不再各自维护第二份解析）。
  /// 新格式判别收紧为 pid-rand 严格结构 `^\d+-[0-9a-z]+$`（pid-随机段），
  /// 此前仅判 parts[1] 含 '-'：旧格式 `<stamp>_<原名>` 的原名首段含 '-'
  /// （如 `.ssh-x_config`）被误判为新格式，剥错恢复名并漏敏感复检。
  static String trashStripOriginalName(String entryName) {
    final lower = entryName.replaceAll('\\', '/').toLowerCase();
    final parts = lower.split('_');
    if (parts.length <= 1) return lower;
    // A18：首段须为时间戳（≥10 位纯数字，epoch 秒/毫秒量级）才认前缀
    // ——原名以"纯数字+下划线"开头（123_x.txt）此前被当旧格式
    // `<stamp>_<原名>` 误剥成 x.txt。非时间戳首段 = 无可识别回收站前缀，
    // 整名即原名。
    if (!RegExp(r'^\d{10,}$').hasMatch(parts[0])) return lower;
    if (RegExp(r'^\d+-[0-9a-z]+$').hasMatch(parts[1])) {
      // 新格式 `<stamp>_<pid-rand>[_<n>]_<原名>`（n 为纯数字碰撞计数）。
      if (parts.length >= 4 && RegExp(r'^\d+$').hasMatch(parts[2])) {
        return parts.sublist(3).join('_');
      }
      return parts.sublist(2).join('_');
    }
    if (parts.length >= 3 && RegExp(r'^\d+$').hasMatch(parts[1])) {
      // 旧格式 `<stamp>_<n>_<原名>`。
      return parts.sublist(2).join('_');
    }
    // 旧格式 `<stamp>_<原名>`（原名可含下划线/连字符）。
    return parts.sublist(1).join('_');
  }

  /// 回收站条目名剥离前缀后复检敏感：trash 包裹不能成为敏感绕过通道。
  /// 调用方在 trashRestore 时使用。
  static bool isSensitiveTrashEntry(String entryName) {
    // A18 收紧 trashStripOriginalName（只认时间戳前缀）后，敏感复检不能
    // 同步收紧——回收站条目是"改名的敏感文件"防线，判定口径宁误拦勿漏放
    // （与恢复名解析"宁不剥防误还原"有意反向）：短数字前缀（旧计数格式
    // `123_id_rsa`）也试剥一层复检。
    final lower = entryName.replaceAll('\\', '/').toLowerCase();
    // C7（2026-12-22 轮）：同一输入连续调用两次纯冗余（含正则），提局部变量单次调用。
    final stripped = trashStripOriginalName(lower);
    final candidates = <String>{if (stripped != lower) stripped};
    final loose = RegExp(r'^\d+_(.+)$').firstMatch(lower);
    if (loose != null) {
      final rest = loose.group(1)!;
      candidates.add(rest);
      final parts = rest.split('_');
      if (parts.length >= 2 && RegExp(r'^\d+-[0-9a-z]+$').hasMatch(parts[0])) {
        // 新格式 `<pid-rand>[_<n>]_<原名>`。
        if (parts.length >= 3 && RegExp(r'^\d+$').hasMatch(parts[1])) {
          candidates.add(parts.sublist(2).join('_'));
        }
        candidates.add(parts.sublist(1).join('_'));
      } else if (parts.length >= 2 && RegExp(r'^\d+$').hasMatch(parts[0])) {
        // 旧格式 `<n>_<原名>`。
        candidates.add(parts.sublist(1).join('_'));
      }
    }
    for (final c in candidates) {
      if (c.isNotEmpty && _isSensitiveRel(c)) return true;
    }
    return false;
  }
}


/// 命令沙箱判定：基准同样是工作区。项目内唯一入口，
/// AgentTools 必须委托到这里，禁止再维护第二份黑白名单。
/// - 白名单只读命令：直放
/// - 高危：直接拒绝
/// - 其余：需审批（弹窗显示完整命令+工作区）
class CommandPolicy {
  /// 子串黑名单已升级为词法级判定：先分词（去引号/展开 ${IFS}/$VAR/反引号/转义），
  /// 再按首命令与危险模式判定，`rm${IFS}-rf`、`python -c`、`Remove-Item` 等不再绕过。
  static const _dangerousFirst = [
    'mkfs',
    'dd',
    'shutdown',
    'reboot',
    'halt',
    'poweroff',
    'remove-item',
    'del',
    'rd',
    'format',
  ];

  static const _dangerousSubstrings = [
    ':(){',
    '> /dev/',
    // B15：'chmod -R 777 /' 经 _normalize 小写化后与 'chmod -r 777 /' 完全
    // 重复、恒不可达，已删除其一（保留小写口径）。
    'chmod -r 777 /',
  ];

  /// G6-R2：shell 包装首词集合——`bash -c`/`sh -c` 内嵌载荷段递归判定用。
  static const _shellWrapperFirst = {
    'sh',
    'bash',
    'zsh',
    'dash',
    'ksh',
    'ash',
  };

  static bool isDangerous(String command) {
    return judge(command) == CommandVerdict.deny;
  }

  static bool isSafe(String command, {required String rootPath}) {
    return safeInvocation(command, rootPath: rootPath) != null;
  }

  static CommandVerdict judge(String command, {String? rootPath}) {
    // 多行命令一律走审批：_normalize 会压缩换行，不能让 `echo ok\ntouch x`
    // 这类换行拼接绕过直放检查。
    if (command.contains('\n') || command.contains('\r')) {
      if (_isDangerousTokens(_tokenize(_normalize(command)))) {
        return CommandVerdict.deny;
      }
      return CommandVerdict.approve;
    }
    final normalized = _normalize(command);
    if (normalized.isEmpty) return CommandVerdict.deny;
    if (_dangerousSubstrings.any(normalized.contains)) {
      return CommandVerdict.deny;
    }
    final tokens = _tokenize(normalized);
    if (tokens.isEmpty) return CommandVerdict.deny;
    if (_isDangerousTokens(tokens)) return CommandVerdict.deny;
    // A7 重定向落点分区判定（按原文解析，_normalize 小写化会破坏路径）：
    // 敏感落点直接拒绝（与文件写 B1 敏感永拒同口径）；含 $/通配/波浪号的
    // 落点真实写入位置无法静态判定，维持审批；区外落点交人工确认，不静默放行。
    if (rootPath != null) {
      final split = _splitRedirects(command);
      if (split.targets.isNotEmpty) {
        final fs = WorkspaceFs(rootPath: rootPath);
        for (final t in split.targets) {
          if (!_isPlainRedirectTarget(t)) return CommandVerdict.approve;
          if (fs.zoneOf(t) == FsZone.sensitive) return CommandVerdict.deny;
          if (!_isDevNullTarget(t) && fs.zoneOf(t) != FsZone.inside) {
            return CommandVerdict.approve;
          }
        }
      }
    }
    if (rootPath != null &&
        safeInvocation(command, rootPath: rootPath) != null) {
      return CommandVerdict.allow;
    }
    // 只读白名单之外一律转人工（auto 档不是第二个「全部允许」）：静态规则
    // 无法证明"只读且落点全在区内"的命令（未知可执行、区外路径、元字符拼接、
    // 词表未覆盖的写动作）都不静默放行。真正的全放行只由用户显式开启的
    // 「全部允许」总闸负责（执行侧另有 paramRisk/denylist/egress 纵深）。
    // 不可逆破坏已在上方 deny 硬封。
    if (_isSideEffectTokens(tokens)) return CommandVerdict.approve;
    return CommandVerdict.approve;
  }

  /// 静态模糊项：judge 落到兜底 allow，但既不命中只读白名单、也不命中
  /// 明确高危副作用词表——规则层无法定性（可能是无害浏览/分析，也可能是
  /// 词表未覆盖的写/外联动作）。auto 直放前可由 LLM 再做一次后台分类；
  /// 明确只读白名单与明确高危副作用都不属于模糊项，不浪费评分调用。
  static bool isUncertain(String command, {String? rootPath}) {
    if (rootPath == null) return false;
    if (judge(command, rootPath: rootPath) != CommandVerdict.allow) return false;
    final tokens = _tokenize(_normalize(command));
    if (tokens.isEmpty) return false;
    if (_isSideEffectTokens(tokens)) return false;
    return safeInvocation(command, rootPath: rootPath) == null;
  }

  /// A7 解析命令字符串中输出重定向落点（`>` `>>` `2>` `1>` `&>` `<>`）。
  /// 引号内/反斜杠转义的 `>` 不算（`echo "a > b"` 不误报）；`2>&1` 这类
  /// fd 复制无文件落点；`<<`/`<<<` 的定界符不是文件；数字前缀仅在全数字
  /// 词紧贴 `>` 时视为 fd 描述符（`2>f` 是流重定向，`-2`、`2 > f` 是普通
  /// 参数）。返回落点原文（去引号去转义，保留 `$VAR`/通配等展开痕迹）。
  ///
  /// B9：生产路径（judge 的重定向落点分区判定）直接走 [_splitRedirects]，
  /// 本包装仅剩回归测试引用（command_policy_test 的解析语义断言集，
  /// 为安全判定核心口径保留）——故按测试 API 标注，勿在生产代码新增调用。
  @visibleForTesting
  static List<String> parseRedirectTargets(String command) =>
      _splitRedirects(command).targets;


  /// 仅返回无需人工审批的命令。任何展开、复合语句、未闭合引号或工作区外
  /// 路径都会返回 null，调用方必须转入逐次审批。
  /// A7：区内重定向例外——落点全部为干净区内路径时放行（与文件写区内
  /// 档位同口径），但返回的 invocation 带 redirectCommand，执行方必须
  /// 经 shell 以原文执行（argv 直跑会丢重定向语义）。区外/敏感/含展开的
  /// 落点仍返回 null 走审批或拒绝。
  static SafeCommandInvocation? safeInvocation(
    String command, {
    required String rootPath,
  }) {
    // 多行命令一律不直放：_normalize 会把换行压缩成空格，
    // `echo ok\ntouch x` 会被洗成干净 argv 误放行。
    if (command.contains('\n') || command.contains('\r')) return null;
    final split = _splitRedirects(command);
    if (split.hasRedirect) {
      final fs = WorkspaceFs(rootPath: rootPath);
      for (final t in split.targets) {
        if (!_isPlainRedirectTarget(t)) return null;
        if (_isDevNullTarget(t)) continue; // 丢弃到空设备，无持久化副作用
        if (fs.zoneOf(t) != FsZone.inside) return null;
      }
    }
    // awk/sed 的程序体若**未加引号**出现花括号（`awk {print} f`），shell 侧语义
    // 无法静态确认：argv 分词会剥掉引号，事后看不出引用形态，故在原文层面先拦。
    // 加引号的写法（`awk '{print}' f`、`awk "{print}" f`）不受影响。
    final bare = split.hasRedirect ? split.remainder : command;
    if (RegExp(r'(?:^|[|;&(]\s*)(?:awk|sed)\b[^"\x27]*[{}]').hasMatch(bare)) {
      return null;
    }
    final core = _safeInvocationCore(
      bare,
      rootPath: rootPath,
    );
    if (core != null) {
      if (!split.hasRedirect) return core;
      return SafeCommandInvocation(
        core.executable,
        core.arguments,
        redirectCommand: command,
      );
    }
    // 复合命令（; | && ||）：逐段只读白名单判定，全段只读才整体直放；
    // 任一段写/危险/区外/展开/命令替换返回 null 走审批或拒绝。
    return _compoundReadOnlyInvocation(command, rootPath: rootPath);
  }



  /// 沙箱模式判定：仅 local/docker 两种取值，其它回退 local。
  /// prefs agentSandboxMode == 'docker' 时 run_command 走 docker 包裹执行。
  static bool sandboxMode(String? raw) =>
      (raw ?? '').trim().toLowerCase() == 'docker';


  /// 命令（含链式/管道段、sudo/env 前缀）任一位置命中网络外联命令即提级：
  /// `npm test; curl ...` 藏段同样命中（分词口径与 _isDangerousTokens 对齐）。
  static bool networkEscalate(String command) {
    final tokens = _tokenize(_normalize(command));
    return tokens.any(_networkEscalateCommands.contains);
  }

  // ---------------------------------------------------------------------------
  // H3：命令级网络出口策略（allow/deny 域名列表，deny 优先；两表均空 =
  // 不限制保持现状）。解析/匹配实现在 workspace_fs_egress.dart；此处提供
  // prefs 读取（60s 进程缓存，对齐 prefsSecondReviewCached）与预检入口。
  // ---------------------------------------------------------------------------

  /// H3：出口策略 prefs 键（settings_store.agentEgressAllow/Deny 同 key）。
  static const egressAllowPrefKey = 'agentEgressAllow';
  static const egressDenyPrefKey = 'agentEgressDeny';

  static EgressPolicy? _egressCache;
  static DateTime _egressCacheAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// H3：出口策略读取。失败按未配置处理——出口策略是用户主动配置的收紧
  /// 项，prefs 读取失败不应把整个命令通道锁死（沙箱档仍兜底）。
  static Future<EgressPolicy> egressPolicyCached() async {
    final cached = _egressCache;
    if (cached != null &&
        DateTime.now().difference(_egressCacheAt) <
            const Duration(seconds: 60)) {
      return cached;
    }
    EgressPolicy value;
    try {
      final prefs = await SharedPreferences.getInstance();
      value = EgressPolicy.parse(
        prefs.getString(egressAllowPrefKey) ?? '',
        prefs.getString(egressDenyPrefKey) ?? '',
      );
    } catch (_) {
      value = EgressPolicy.unconfigured;
    }
    _egressCache = value;
    _egressCacheAt = DateTime.now();
    return value;
  }

  /// 清除缓存（设置页改 allow/deny 列表时调用，避免 60s 陈旧）。
  static void invalidateEgressPolicyCache() {
    _egressCache = null;
  }

  /// H3：命令出口预检（纯函数）：deny 命中即拒（优先于 allow）；allow
  /// 非空且目标不在 allow 即拒；未配置或命令无静态可识别网络目标 → 放行。
  static EgressVerdict checkEgress(String command, EgressPolicy policy) {
    if (!policy.configured) return EgressVerdict.allowed;
    final targets = extractEgressHosts(command);
    if (targets.isEmpty) return EgressVerdict.allowed;
    for (final t in targets) {
      if (policy.denyMatches(t)) {
        return EgressVerdict._(
          true,
          '命中网络出口策略 deny 列表：$t（agentEgressDeny，deny 优先）',
        );
      }
    }
    if (policy.allow.isNotEmpty) {
      for (final t in targets) {
        if (!policy.allowMatches(t)) {
          return EgressVerdict._(
            true,
            '不在网络出口策略 allow 白名单：$t（agentEgressAllow 配置后仅放行列表内域名）',
          );
        }
      }
    }
    return EgressVerdict.allowed;
  }


  /// R1-9（采纳 Roo/Aider 参数级风险评分
  /// https://github.com/RooCodeInc/Roo-Code、https://github.com/Aider-AI/aider）：
  /// 即便首词白名单/已信任，参数含下列高危模式即强制升级 ask，
  /// 并置空 trustKey 不提供"本轮都允许"直放通道：
  /// - 家目录/访问根：`~/`、`$HOME`、`${HOME}` 参数
  /// - 递归强删旗标：`-rf`/`-fr`/`-Rf`（含组合如 `-rfv`）
  /// - rm 根路径：`rm /`、`rm /*`
  /// - 远程管道执行：`curl|wget ... | sh|bash|zsh`
  static bool paramRisk(String command) {
    final normalized = _normalize(command);
    if (normalized.isEmpty) return false;
    // $HOME/${HOME} 展开落点不可静态判定：_tokenize 为防绕过会先把 $VAR
    // 残留剥成空格，token 层永远看不到，须在归一化串上直接判。
    if (normalized.contains(r'$home') || normalized.contains(r'${home}')) {
      return true;
    }
    final tokens = _tokenize(normalized);
    for (final t in tokens) {
      // 家目录展开：真实落点不可静态判定，提级人工确认。
      if (t.startsWith('~/') || t == '~') {
        return true;
      }
      // 递归+强制组合旗标（-rf/-fr/-Rf/-rfv 等）。
      if (t.startsWith('-') &&
          t.length >= 3 &&
          (t.contains('rf') || t.contains('fr'))) {
        return true;
      }
    }
    // rm 直接作用于根：`rm /`/`rm /*`（分词后按词判定）。
    final firstRm = tokens.indexOf('rm');
    if (firstRm >= 0) {
      for (var i = firstRm + 1; i < tokens.length; i++) {
        final t = tokens[i];
        if (t == '/' || t == '/*') return true;
        if (t == ';' || t == '|' || t == '&&' || t == '||') break;
      }
    }
    // curl|wget 远程脚本管道即执行。
    if (RegExp(
      r'\b(?:curl|wget)\b[^|;]*\|\s*(?:sudo\s+)?(?:sh|bash|zsh)\b',
    ).hasMatch(normalized)) {
      return true;
    }
    return false;
  }

  /// 高危二次复核开关：默认关闭（fail-closed，无值/异常即 false）。
  static Future<bool> prefsSecondReview() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool('securitySecondReview') == true;
    } catch (_) {
      return false;
    }
  }

  /// B18：securitySecondReview 的进程内缓存（TTL 60s）——此前每次高危命令
  /// 判定都读一次 prefs，高频命令调用下反复 IO。读取失败时 prefsSecondReview
  /// 返回 false（fail-closed 方向不变），缓存同样仅存 60s。
  static bool? _secondReviewCache;
  static DateTime _secondReviewCacheAt = DateTime.fromMillisecondsSinceEpoch(0);

  static Future<bool> prefsSecondReviewCached() async {
    final cached = _secondReviewCache;
    if (cached != null &&
        DateTime.now().difference(_secondReviewCacheAt) <
            const Duration(seconds: 60)) {
      return cached;
    }
    final value = await prefsSecondReview();
    _secondReviewCache = value;
    _secondReviewCacheAt = DateTime.now();
    return value;
  }

  /// 清除缓存（设置页改开关时调用，避免 60s 陈旧）。
  static void invalidateSecondReviewCache() {
    _secondReviewCache = null;
  }

  /// 高危二次复核判定：judge 为 approve，或命中网络提级，或含高危子串
  /// （git push / reset --hard / clean -fd / docker run|build / rm -rf /
  /// chmod -R / mkfs / dd / shutdown）任一即 true；纯白名单 allow 且不含
  /// 上述即 false。
  /// D6：rootPath 必须透传 judge——此前 judge(command) 无 rootPath，白名单
  /// 直放分支（rootPath != null && safeInvocation）不可达，ls/git status 也
  /// 返回 approve，"仅高危二次复核"退化为全量复核（securitySecondReview
  /// 开启后所有命令都二次弹审）。
  static bool needsSecondReview(String command, {String? rootPath}) {
    try {
      if (judge(command, rootPath: rootPath) == CommandVerdict.approve) {
        return true;
      }
    } catch (_) {
      // judge 异常按可疑处理，交由调用方提级（fail-closed）。
      return true;
    }
    try {
      if (networkEscalate(command)) return true;
    } catch (_) {}
    final lower = command.toLowerCase();
    if (lower.contains('git push') ||
        lower.contains('reset --hard') ||
        lower.contains('clean -fd') ||
        lower.contains('clean -df') ||
        lower.contains('docker run') ||
        lower.contains('docker build') ||
        lower.contains('rm -rf') ||
        lower.contains('rm -fr') ||
        lower.contains('chmod -r') ||
        lower.contains('mkfs') ||
        lower.contains('shutdown')) {
      return true;
    }
    // dd 单独按词边界判定：裸子串 'dd' 误伤过高（如 'add'）。
    if (RegExp(r'(^|[\s;|&`"\x27])dd([\s;|&]|$)').hasMatch(lower)) return true;
    return false;
  }

  /// docker 包裹：在只读 ubuntu 容器内执行 [command]，工作区挂到 /work。
  /// 高危命令不包裹——调用方必须先走 judge 拒绝。
  /// 用户映射：优先 DOCKER_UID/GID 环境变量，否则去掉硬编码，
  /// 用当前进程 uid/gid（Platform 无 uid 时回退 1000）；
  /// /tmp 用 tmpfs，避免只读根下写临时文件失败。

  static List<String> dockerWrap(
    String command,
    String root, {
    int? uid,
    int? gid,
    String? image,
  }) {
    final mountRoot = p.normalize(p.absolute(root));
    if (mountRoot.contains('\u0000') ||
        mountRoot.contains(',') ||
        mountRoot.contains('\n') ||
        mountRoot.contains('\r')) {
      throw ArgumentError('Docker 工作区路径包含非法字符');
    }
    const fallbackUid = '1000';
    const fallbackGid = '1000';
    final resolvedUid =
        '${uid ?? int.tryParse(Platform.environment['DOCKER_UID'] ?? '') ?? _processUid() ?? fallbackUid}';
    final resolvedGid =
        '${gid ?? int.tryParse(Platform.environment['DOCKER_GID'] ?? '') ?? _processGid() ?? fallbackGid}';
    // R3-1：镜像可配——此前硬编码ubuntu，无cache主机即整单失败。
    // 规则1 #16：显式参数 > 设置页 dockerImage > DOCKER_IMAGE 环境变量，
    // 非法值回退 ubuntu，不抛错阻断调用方。
    final resolvedImage = _sanitizeDockerImage(
      image ??
          SettingsStore.maybeInstance?.dockerImage ??
          Platform.environment['DOCKER_IMAGE'],
    );
    return [
      'docker',
      'run',
      '--rm',
      '--network',
      'none',
      '--read-only',
      '--pids-limit',
      '256',
      '--memory',
      '512m',
      '--cpus',
      '1.0',
      '--cap-drop',
      'ALL',
      '--security-opt',
      'no-new-privileges:true',
      '--user',
      '$resolvedUid:$resolvedGid',
      '--tmpfs',
      '/tmp:rw,noexec,nosuid,size=128m',
      '--mount',
      'type=bind,source=$mountRoot,target=/work,readonly=false',
      '-w',
      '/work',
      resolvedImage,
      'bash',
      '-c',
      command,
    ];
  }


  /// shell 通道命中 IDE 自身状态库即拒绝：与文件工具 sensitive 永拒对齐，
  /// 封 run_command/terminal_write 经重定向/rm 删除 .my_ide 版本库的旁路
  /// （此前只给命令摘要弹窗，需用户肉眼发现，长命令中段易漏）。
  /// 判定走裸文本子串（.my_ide/ 或 .my_ide 结尾/引号包裹），宁可误拦走人工改名，
  /// 不放过 `rm -rf .my_ide` / `> .my_ide/versions/manifest.json`。
  /// R2-SEC1：shell展开/通配按可疑拒绝——`$(...)`/反引号/`${IFS}`/
  /// 通配`*?[]`/变量`$x`可绕过静态子串（如.rm -rf .my_${IFS}ide运行时展开）。
  static bool hitsIdeStateDir(String command) {
    // R2-SEC1：展开/通配可疑即拒——`$(`/反引号/`${}`/`$VAR`/`*?[]`
    // 与 .my_ide 同现时运行时可展开命中（如 `.my_${IFS}ide`），静态无法
    // 证明展开后不命中，宁可误拦走审批/改名。
    // R-IDEWORD：状态目录固定为 `.my_ide`（带点前缀），裸 `my_ide` 不参与
    // 匹配——否则自身项目目录（如 `cd .../my_ide`）会被误判成状态库；
    // `my_identifier.txt` 这类含同名片段的文件名同样不误伤。
    final lower = command.toLowerCase();
    final hasStateRef = lower.contains('.my_ide');
    if (hasStateRef) {
      if (lower.contains(r'$(') ||
          lower.contains('`') ||
          lower.contains(r'${') ||
          RegExp(r'\$[a-zA-Z_]').hasMatch(command) ||
          lower.contains('*') ||
          lower.contains('?') ||
          lower.contains('[')) {
        return true;
      }
    }
    // 先解一层引号包裹：`".my_ide"`/`'.my_ide'` 去引号后同样命中，
    // 此前仅裸文本匹配，引号包裹+后缀可绕过。
    final s = command
        .replaceAll('\\', '/')
        .toLowerCase()
        .replaceAll('"', '')
        .replaceAll("'", '');
    // 分段匹配：`rm -rf .my_ide && echo ok` 中段同样命中，
    // 此前仅匹配 `.my_ide/`/结尾/引号，中段+后缀命令可绕过。
    if (RegExp(
      r'(^|[\s\/;|&()\[\]{}=:,])\.my_ide($|[\s\/;|&()\[\]{}"\x27:,])',
    ).hasMatch(s)) {
      return true;
    }
    return s.contains('.my_ide/') ||
        s.contains('.my_ide"') ||
        s.contains(".my_ide'") ||
        RegExp(r'\.my_ide\s*$').hasMatch(s);
  }

}

