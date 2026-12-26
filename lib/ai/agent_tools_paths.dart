part of 'agent_tools.dart';

/// 路径解析/区外安全/读前写门禁
extension AgentToolsPaths on AgentTools {
  /// 会话内工具步进 +1，返回当前步号（read-before-write 窗口用）。
  int _nextToolStep(String sessionId) {
    final n = (_toolStepBySession[sessionId] ?? 0) + 1;
    _toolStepBySession[sessionId] = n;
    return n;
  }
  /// 登记本会话已知内容基线（成功读/写后调用），path 归一为绝对路径。
  void _noteKnownPath(String sessionId, String path) {
    final rel = path.trim();
    if (rel.isEmpty) return;
    final abs = p.normalize(p.isAbsolute(rel) ? rel : p.join(rootPath, rel));
    _readKnownAt.putIfAbsent(sessionId, () => {})[abs] =
        _toolStepBySession[sessionId] ?? 0;
  }
  /// 是否需先读后写：目标已存在且本会话最近窗口内无成功读/写记录。
  bool _needsReadBeforeWrite(String sessionId, String path) {
    final rel = path.trim();
    if (rel.isEmpty) return false;
    final abs = p.normalize(p.isAbsolute(rel) ? rel : p.join(rootPath, rel));
    if (!File(abs).existsSync()) return false;
    final at = _readKnownAt[sessionId]?[abs];
    if (at == null) return true;
    final now = _toolStepBySession[sessionId] ?? 0;
    return now - at > AgentTools.readBeforeWriteWindow;
  }
  String _resolve(String relPath) {
    return _fs.resolveInside(relPath);
  }
  String _resolveApprovedRead(String rawPath) {
    return _fs.resolveApprovedRead(rawPath);
  }
  String _resolveAny(String rawPath) {
    // 审批外写同样做敏感检查：此前仅 normalize 无敏感名单，
    // 审批后写入全依赖调用方，.ssh/.git/hooks 可直写。
    // 返回 realpath 解析后路径：此前返回 normalize 原路径，
    // 区内 `link->/tmp` 父目录外链会被 File 跟随写到区外。
    final normalized = p.normalize(
      p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
    );
    final zone = _fs.zoneOf(normalized);
    if (zone == FsZone.sensitive) {
      throw FsDeniedException(rawPath, zone);
    }
    return WorkspaceFs.realpathOf(normalized);
  }
  bool _isOutsideAfterRealpath(String rawPath) {
    try {
      final abs = p.normalize(
        p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
      );
      // F7 多根：主根与附加根任一命中即区内（realpath fail-closed 收敛在
      // insideAnyRootReal），附加根路径不再误判区外拒写。
      return !WorkspaceFs.insideAnyRootReal(abs, rootPath);
    } catch (_) {
      // R11R3：fail-closed——realpath 探测抛错（EPERM/IO异常）时此前
      // 直接 return false 默认放行，越界写绕过门禁。本路径调用方语义均为
      // "true 即拒绝写入"，误报只多一次拒绝不丢数据。
      return true;
    }
  }
  /// 写侧链接检查：_resolve 返回 realpath 后再查永远为 false，
  /// 必须查归一化原路径是否为链接本身。读侧允许跟随，写侧直接拒。
  /// 中间段同样检查：`root/dangling->/tmp/nonexist` 悬空链上建 `dangling/a` 时，
  /// _realpathOr 越过悬空段返回区内路径，此前终点/父链检查双双放行，
  /// 后续 create(recursive:true) 会跟随悬空链写到区外。
  /// R1-T7：区内别名（alias->同区real）允许写——此前终点是链接即全拒，
  /// R1-08内部别名写被误拒。真逃逸由realpath区外判+复检兜底：
  /// 别名解析仍在区内即放行，解析到区外即拒。
  bool _isWriteLinkTarget(String rawPath) {
    // 与 WorkspaceFs.isWriteLink 同口径：词法 root 基准逐段查，
    // 避免 realpath 把 root 下外链段提前展开导致提前退出漏检。
    // F7 多根：附加根路径以所属附加根为基准查父链，与主根同深度覆盖。
    final abs = p.normalize(
      p.isAbsolute(rawPath) ? rawPath : p.join(rootPath, rawPath),
    );
    final baseRoot =
        WorkspaceFs.containingRootOf(abs, rootPath) ?? rootPath;
    try {
      if (FileSystemEntity.typeSync(abs, followLinks: false) !=
          FileSystemEntityType.link) {
        return WorkspaceFs.isWriteLink(abs, baseRoot);
      }
      // 终点本身是链接：解析后仍在所属根内即内部别名，放行；
      // 解析到根外/解析失败即逃逸，拒绝。
      // B3：终点判收敛到多根口径——"主根alias→附加根"时 real 落在
      // 附加根内而不在 baseRoot(主根) 内，旧判误拒合法区内别名写
      //（与 _isOutsideAfterRealpath 的 insideAnyRootReal 口径分裂）。
      // realpath 落在任一注册根（主根+附加根）内即放行，真逃逸仍拒。
      final real = WorkspaceFs.realpathOf(abs);
      if (WorkspaceFs.insideAnyRootReal(real, rootPath)) return false;
      return true;
    } catch (_) {
      return true;
    }
  }
  /// 落盘前二次复检：create 与落盘之间父目录可被换成外链，
  /// 与 _commitPatchOps.recheckTarget 同口径，抛错即中止落盘。
  /// B1：[allowOutside] 审批后的区外写跳过"区内归属"复检——审批即授权，
  /// 此前 _write/_edit 无条件复检致区外写恒失败（批了也失败），与
  /// _move/_makeDir/补丁侧的 allowOutside 豁免对齐；链接检查保留。
  void _recheckWriteTarget(String rel, String abs, {bool allowOutside = false}) {
    if (_isWriteLinkTarget(rel)) {
      throw StateError('$rel 为符号链接，拒绝修改避免写到区外');
    }
    // A6（2026-12-22）：回收站写侧门禁——WorkspaceFs._isSensitiveRel 对
    // .my_ide/trash/ 豁免判 inside（恢复/回收站专用通道需要），但写入口
    // 此前未落实「Agent 写入口永拒」注释承诺：auto 档 write/edit/patch/
    // move/copy 可静默覆写用户回收站条目。读侧纵深补检与 trashRestore
    // 专用通道不受影响（不走本复检）。
    if (WorkspaceFs.isTrashRelative(rel) || WorkspaceFs.isTrashRelative(abs)) {
      throw StateError('$rel 位于回收站（.my_ide/trash/），拒绝写入');
    }
    if (allowOutside) return;
    // F7 多根：归属复检收敛到 insideAnyRootReal——附加根内目标不再被
    // 误判"解析到工作区外"。
    if (!WorkspaceFs.insideAnyRootReal(
      p.normalize(p.isAbsolute(abs) ? abs : p.join(rootPath, abs)),
      rootPath,
    )) {
      throw StateError('$rel 解析到工作区外，拒绝修改避免写到区外');
    }
  }
  /// B2：大小预检统一探测——length() 抛错原样上抛（旧 5 处 catch(_) 吞错后
  /// 继续无界全量读，IO 异常即静默 fail-open）。调用方 catch 后显式拒绝，
  /// 与已修 _read 的 fail-closed 口径一致。测试经
  /// AgentTools.debugFileLengthProbeForTest 注入抛错桩。
  Future<int> _probeFileLength(File file) async {
    final probe = AgentTools.debugFileLengthProbeForTest;
    if (probe != null) return probe(file);
    return file.length();
  }
  /// 回收站路径剥离 `<stamp>_<pid-rand>[_<n>]_<原名>` 前缀：
  /// 统一走 WorkspaceFs 单一来源解析（A2-4 同口径），供 _read 纵深补检。
  /// 非 trash 路径返回 null。
  String? _stripTrashPrefix(String rel) {
    final norm = rel.replaceAll('\\', '/');
    final idx = norm.indexOf('.my_ide/trash/');
    if (idx < 0) return null;
    final entry = norm.substring(idx + '.my_ide/trash/'.length);
    final base = entry.split('/').last;
    return WorkspaceFs.trashStripOriginalName(base);
  }
}

/// B1：有界读文本——openRead(0, cap+1)，读入超过 [cap] 返回 null。
/// 与 CheckpointStore.readFileBounded 同口径："length 判定→readAsString
/// 全量读"之间存在 TOCTOU（读前文件被外部涨大即全量进内存 OOM）。
/// openRead 的 IO 错误原样上抛（调用方按原读失败口径处理）；
/// utf8 解码失败同样上抛（与 readAsString 一致，由调用方 catch）。
Future<String?> _readBoundedText(File file, int cap) async {
  final chunks = BytesBuilder();
  var total = 0;
  await for (final part in file.openRead(0, cap + 1)) {
    chunks.add(part);
    total += part.length;
    if (total > cap) return null;
  }
  return utf8.decode(chunks.takeBytes());
}

/// A1（2026-12-22）：有界读字节——与 [_readBoundedText] 同口径，
/// openRead(0, cap+1)，读入超过 [cap] 返回 null（调用方跳过/按超限处理）。
Future<Uint8List?> _readBoundedBytes(File file, int cap) async {
  final chunks = BytesBuilder();
  var total = 0;
  await for (final part in file.openRead(0, cap + 1)) {
    chunks.add(part);
    total += part.length;
    if (total > cap) return null;
  }
  return chunks.takeBytes();
}

/// R21-D11（#11）：真实文件身份判定——两条路径是否指向同一文件。
///
/// 替代此前的"非 Linux 平台整体小写化归一"口径：case-sensitive 卷
/// （Linux ext4、macOS APFS 大小写敏感卷）上 a.dart 与 A.dart 是两个
/// 真实文件，小写归一会把合法补丁/写锁误判为同一文件而拒绝。
///
/// 判定口径：
/// - 规范化后字面相同必然同一文件；
/// - 优先 FileSystemEntity.identical（POSIX inode / Windows file index
///   系统层比对）：case-insensitive 卷上 a.dart/A.dart 判同（保留原
///   R3-05 防同补丁双 op 互盖的保护），case-sensitive 卷判不同
///   （#11 修复点）；
/// - id 不可得（文件不存在/IO 异常）时回退实时类型探测：两个不同大小写
///   路径分别真实存在即不同文件；存在性不一致（只一路存在）不可能是
///   同一文件；两路都不存在（create 场景）无法证同亦判不同——
///   case-insensitive 卷别名互盖的罕见残留由提交期 create 存在性复检与
///   乐观锁兜底（响亮失败并回滚，不静默错贴；误拒合法补丁更不可接受）。
Future<bool> sameFileIdentity(String a, String b) async {
  final na = p.normalize(a);
  final nb = p.normalize(b);
  if (na == nb) return true;
  // 优先 FileSystemEntity.identical（系统层 inode/file index 比对，dart:io
  // FileStat 不暴露 id）：case-insensitive 卷上 a.dart/A.dart 判同（保留
  // 原 R3-05 防同补丁双 op 互盖的保护），case-sensitive 卷判不同。
  try {
    return await FileSystemEntity.identical(na, nb);
  } catch (_) {}
  // B4：identical 抛错（权限受限卷/IO 异常）时回退到路径规范化 + 大小写
  // 归一的保守判同：仅当规范化路径相等才判同，避免权限受限卷上合法补丁
  // 被误拒；不同路径仍判不同（fail-closed 兜底由上层内容比对承担）。
  return p.normalize(na).toLowerCase() == p.normalize(nb).toLowerCase();
}
