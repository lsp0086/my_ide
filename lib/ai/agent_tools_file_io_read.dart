part of 'agent_tools.dart';

/// 有界读域：读文件/锚点读/不匹配提示/最近行/裁剪

Future<List<int>> _readBounded(File file, int cap) async {
  final chunks = <int>[];
  var total = 0;
  await for (final part in file.openRead(0, cap + 1)) {
    chunks.addAll(part);
    total += part.length;
    if (total > cap) break;
  }
  return chunks;
}

extension AgentToolsFileIoReadExt on AgentTools {
  /// B1-1：去重缓存读取（实例字段，extension 方法访问）。
  (int, int, String)? _readDedupEntryFor(String key) =>
      _readDedupBySession[key];

  /// A7：写成功后按 abs 路径清除该文件全部会话去重条目（key 形状
  /// `sessionId|abs|offset|limit|anchor`，按 `|abs|` 片段匹配）。
  void _invalidateReadDedupFor(String absPath) {
    final needle = '|$absPath|';
    _readDedupBySession.removeWhere((key, _) => key.contains(needle));
  }

  /// B1-1：去重缓存登记（LinkedHashMap 有界 128，超限去最旧）。
  void _recordReadDedup(String key, int mtimeMs, int size, String fingerprint) {
    _readDedupBySession.remove(key);
    _readDedupBySession[key] = (mtimeMs, size, fingerprint);
    while (_readDedupBySession.length > 128) {
      _readDedupBySession.remove(_readDedupBySession.keys.first);
    }
  }

  /// artifacts 回读豁免：`.my_ide/artifacts/` 直下文件在读通道按区内放行。
  /// 超长命令输出落盘 artifacts 后 read_file 曾被敏感判定恒拒，回读闭环断裂。
  /// 命中且 realpath 归属复检通过返回解析后绝对路径，否则返回 null 走常规
  /// 判定（fail-closed：链接逃逸/越界/大小写伪装都不豁免；只读豁免，写侧
  /// 仍按原敏感规则拒绝）。
  String? resolveArtifactsReadPath(String rel) {
    final lowered = rel.replaceAll('\\', '/').toLowerCase();
    if (!lowered.startsWith('.my_ide/artifacts/')) return null;
    final root = p.normalize(rootPath);
    final artifactsDir = p.join(root, '.my_ide', 'artifacts');
    final abs = p.normalize(p.isAbsolute(rel) ? rel : p.join(root, rel));
    // 词法层先卡在 artifacts 目录内（防 ../ 回溯与绝对路径越界）。
    if (!p.isWithin(artifactsDir, abs)) return null;
    // realpath 归属复检：artifacts 目录或其父链被换成链接时，
    // 真实落点必须仍在 artifacts 真实目录内，否则不豁免。
    final real = WorkspaceFs.realpathOf(abs);
    final artifactsReal = WorkspaceFs.realpathOf(artifactsDir);
    if (real != artifactsReal && !p.isWithin(artifactsReal, real)) return null;
    return real;
  }

  Future<AgentToolResult> _read(
    Map<String, dynamic> args, {
    bool allowOutside = false,
    String sessionId = '',
  }) async {
    final rel = '${args['path'] ?? ''}';
    // 默认 2000 行，与 ToolArgs.validate 的钳制默认值一致：这里不能再是
    // 200，否则绕过校验层的调用（审批后回放、子 Agent 直调）仍只读前 200 行。
    final limit = (args['limit'] as num?)?.toInt() ?? 2000;
    final offset = (args['offset'] as num?)?.toInt() ?? 0;
    final anchor = (args['anchor'] as num?)?.toInt();
    try {
      // 回收站敏感豁免不可读：WorkspaceFs 对 .my_ide/trash/ 提前 return false 判 inside，
      // 但 trash 条目剥离前缀后可能是已删密钥（.env），直读即泄露。此处纵深补检。
      final trashStripped = _stripTrashPrefix(rel);
      if (trashStripped != null &&
          WorkspaceFs.isSensitiveRelative(trashStripped)) {
        return AgentToolResult(ok: false, output: '敏感路径拒绝读取：$rel');
      }
      // artifacts 回读豁免：命中（含 realpath 归属复检）按区内直读，
      // 不命中时敏感判定照旧；resolveInside 对 artifacts 恒判 sensitive，
      // 此前超长输出落盘后 read_file 恒拒，回读闭环断裂。
      final artifactsAbs = resolveArtifactsReadPath(rel);
      if (artifactsAbs == null &&
          allowOutside &&
          WorkspaceFs.isSensitiveRelative(rel)) {
        return AgentToolResult(ok: false, output: '敏感路径拒绝读取：$rel');
      }
      final abs =
          artifactsAbs ??
          (allowOutside ? _resolveApprovedRead(rel) : _resolve(rel));
      // 写后复核纵深（A6）：真实落点重查敏感——词法 rel 检查只看名义路径，
      // 链接目标在写前检查后被换至敏感文件时，realpath 落区外敏感区
      // 必须拒绝（保留写前快照由复核层 continue 实现，本层 fail-closed）。
      // artifacts 已放行路径（artifactsAbs 非空）豁免：其 realpath 已复检
      // 仍在 artifacts 目录内（resolveArtifactsReadPath）。
      if (artifactsAbs == null && _fs.zoneOf(abs) == FsZone.sensitive) {
        return AgentToolResult(ok: false, output: '真实落点在敏感区，拒绝读取：$rel');
      }
      final file = File(abs);
      if (!await file.exists()) {
        return AgentToolResult(ok: false, output: '文件不存在：$rel');
      }
      // 先判大小再读：此前 readAsBytes 全量进内存，GB 级文件直接 OOM。
      // B1：预检失败显式拒绝——此前 length() 抛错被 catch(_) 吞掉后继续
      // readAsBytes 全量读入，IO 异常即静默变全量读（fail-open）。
      // readAsBytes 改 openRead(0, cap+1) 有界读：最多多读 1 字节探测超限。
      const cap = 512 * 1024;
      int fileLen;
      try {
        fileLen = await file.length();
      } catch (e) {
        return AgentToolResult(ok: false, output: '文件大小探测失败，拒绝读取：$rel（$e）');
      }
      // B1-1：同会话同参重复读去重——mtime/size 均未变即返回"未变化"短
      // 标记（Cline v3.74 口径，来源见任务清单 B 组）。refresh=true 强制
      // 全文（上下文压缩后重取场景）。
      final dedupKey = '$sessionId|$abs|$offset|$limit|${args['anchor'] ?? ''}';
      final refresh = args['refresh'] == true;
      // 微秒精度：毫秒时间戳在同毫秒同大小改写时误命中“未变化”（外部
      // 进程/后台任务高频改写场景）。refresh/空会话不参与去重（下行）。
      int statMtimeUs = 0;
      if (!refresh && sessionId.isNotEmpty) {
        final stat = await file.stat();
        statMtimeUs = stat.modified.microsecondsSinceEpoch;
        final cached = _readDedupEntryFor(dedupKey);
        if (cached != null &&
            cached.$1 == statMtimeUs &&
            cached.$2 == stat.size) {
          return AgentToolResult(
            ok: true,
            output:
                '文件 $rel 未变化（与上次读取一致：mtime/大小相同，'
                '内容指纹 ${cached.$3}）。上下文压缩后看不到上次内容时，'
                '可带 refresh:true 重新获取全文。',
          );
        }
      }
      // 文档格式（pdf/docx/xlsx/pptx）：走有界文本抽取。二进制压缩后体积常
      // 远超 512KB，故上限放宽到 8MB；抽取输出另有字符上限，不会灌爆上下文。
      if (DocumentReader.isSupported(rel)) {
        const docCap = 8 * 1024 * 1024;
        if (fileLen > docCap) {
          return AgentToolResult(ok: false, output: '文档过大，拒绝读取：$rel');
        }
        final docBytes = Uint8List.fromList(await _readBounded(file, docCap));
        // B1：读后复检——预检后窗口内文档可能被追加增长，超限显式拒绝,
        // 与文本分支 :85 的二次校验对称，不做静默截断解析。
        if (docBytes.length > docCap) {
          return AgentToolResult(ok: false, output: '文档读取中增长超过 8MB，拒绝读取：$rel');
        }
        final doc = DocumentReader.extract(rel, docBytes);
        if (doc == null || !doc.hasText) {
          return AgentToolResult(
            ok: false,
            output: '无法提取文档文本：$rel（${doc?.note ?? '不支持的文档格式'}）',
          );
        }
        final note = doc.note.isEmpty ? '' : '，${doc.note}';
        final suffix = doc.truncated ? '（已截断至 ${doc.text.length} 字符）' : '';
        return AgentToolResult(
          ok: true,
          output: '文档 $rel（${doc.kind}$note）文本$suffix：\n${doc.text}',
        );
      }
      if (fileLen > cap) {
        return AgentToolResult(ok: false, output: '文件过大，拒绝读取：$rel');
      }
      // _readBounded 已由扩展静态成员改为同库顶层函数，直接调用即可。
      final bytes = await _readBounded(file, cap);
      if (bytes.length > cap) {
        return AgentToolResult(ok: false, output: '文件过大，拒绝读取：$rel');
      }
      final text = utf8.decode(bytes, allowMalformed: true);
      final lines = text.split('\n');
      // B1-1：登记去重缓存（内容指纹 + stat 身份），下次同参读命中即短标记。
      // refresh/空会话不登记：此前以 0 时间戳登记污染正常条目（同参下次
      // 读永不命中或误命中取决于外部分钟级 mtime，行为漂移）。
      if (!refresh && sessionId.isNotEmpty) {
        _recordReadDedup(
          dedupKey,
          statMtimeUs,
          fileLen,
          sha1.convert(utf8.encode(text)).toString().substring(0, 8),
        );
      }
      // B5 语义锚定：anchor 指定 0-based 行号时按缩进锚定返回包含该行的
      // 整个函数/类块（对齐 Roo Code read_file 语义锚定），比固定窗口切片
      // 少多轮往返；块上限 AgentTools.anchorMaxLines 防超大块灌爆上下文。
      if (anchor != null) {
        return _readAnchored(rel, lines, anchor, limit, offset: offset);
      }
      final start = offset.clamp(0, lines.length);
      final end = (start + limit).clamp(0, lines.length);
      // 单行长度钳制：512KB 内单行超长（压缩/打包/单行 JSON）此前整行
      // 回传灌爆上下文。>2000 字符截断并注明本行总长（对齐命令输出按行
      // 截断口径，只钳展示切片，行数统计不受影响）。
      // 输出预算：再按字符累积封顶，超出即截断并给 offset 续读指令。
      final cut = _clipReadSlice(lines, start, end);
      final shownEnd = cut.endExclusive > start ? cut.endExclusive - 1 : start;
      return AgentToolResult(
        ok: true,
        output:
            '文件 $rel 共 ${lines.length} 行，显示 $start-$shownEnd'
            '${_readBudgetNote(cut.clipped, cut.endExclusive)}：\n${cut.text}',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '读取失败：$e');
    }
  }

  /// B5：按 anchor 行缩进锚定函数/类块。目标行可为块内任意行（含空行——
  /// 向下找最近非空行定位所属块）。声明行判定：目标行本身以开括号结尾
  /// 视作声明；闭合一律向上找同缩进非闭合行；普通语句行向上找首个缩进
  /// 更小且以开括号结尾的声明行（跳过闭合同级行），找不到则以目标行为块。
  /// 块终点：从声明行向下，首个"同级闭合行"并入；首个"同级非闭合行"或
  /// "更浅缩进行"前一行为止。超 AgentTools.anchorMaxLines 截断并注明。
  AgentToolResult _readAnchored(
    String rel,
    List<String> lines,
    int anchor,
    int limit, {
    int offset = 0,
  }) {
    if (lines.isEmpty) {
      return AgentToolResult(ok: false, output: '文件为空：$rel');
    }
    // 第N轮：anchor 与 offset 同传时 offset 优先。此前 anchor 分支直接忽略
    // offset，退化窗口又固定以 anchor 为中心回到文件开头，回执却写着"用
    // offset 续读"——照着做的模型永远读不到后续行（build_rel14 真机自检
    // 实测：offset=100&limit=30 仍返回「显示 0-39」），把「读不到全文」的
    // 原始诉求重新变成死循环。
    if (offset > 0) {
      final start = offset.clamp(0, lines.length);
      final end = (start + limit).clamp(0, lines.length);
      final cut = _clipReadSlice(lines, start, end);
      final shownEnd = cut.endExclusive > start ? cut.endExclusive - 1 : start;
      return AgentToolResult(
        ok: true,
        output:
            '文件 $rel 共 ${lines.length} 行，显示 $start-$shownEnd'
            '${_readBudgetNote(cut.clipped, cut.endExclusive)}'
            '（本次按 offset 切片、未做 anchor=$anchor 锚定；要回到锚定块请不传 offset）：\n${cut.text}',
      );
    }
    if (anchor < 0 || anchor >= lines.length) {
      return AgentToolResult(
        ok: false,
        output: 'anchor 越界：$anchor（文件共 ${lines.length} 行）：$rel',
      );
    }
    // 空行归属：向下找最近非空行作为锚定目标；其后全空则向上找。
    var target = anchor;
    while (target < lines.length && lines[target].trim().isEmpty) {
      target++;
    }
    if (target >= lines.length) {
      target = anchor;
      while (target > 0 && lines[target].trim().isEmpty) {
        target--;
      }
    }
    final tIndent = AgentTools._indentWidth(lines[target]);
    final tTrim = lines[target].trim();
    final targetIsCloser =
        tTrim.startsWith('}') || tTrim.startsWith(')') || tTrim.startsWith(']');

    bool opensBlock(String l) {
      final tr = l.trimRight();
      if (tr.isEmpty) return false;
      final last = tr[tr.length - 1];
      return last == '{' || last == '(' || last == '[' || last == ':';
    }

    bool isCloser(String l) {
      final tr = l.trimLeft();
      return tr.startsWith('}') || tr.startsWith(')') || tr.startsWith(']');
    }

    // B5：注释行不参与块终止判定——与声明行同缩进的注释（如 Python
    // 列 0 注释）语法上仍属块，此前被当"同级非闭合行"拦腰截断。
    bool isCommentLine(String l) {
      final t = l.trimLeft();
      return t.startsWith('//') ||
          t.startsWith('#') ||
          t.startsWith('/*') ||
          t.startsWith('*');
    }

    // 定位包含 target 的声明行 decl。
    var decl = target;
    if (targetIsCloser) {
      // 闭合行：向上找首个同缩进非闭合行（闭合与声明间全部为更深缩进）。
      for (var i = target - 1; i >= 0; i--) {
        final l = lines[i];
        if (l.trim().isEmpty) continue;
        if (!isCloser(l) && AgentTools._indentWidth(l) == tIndent) {
          decl = i;
          break;
        }
        if (AgentTools._indentWidth(l) < tIndent) break;
      }
    } else if (!opensBlock(lines[target])) {
      // 普通语句行：向上找首个缩进更小且以开括号/冒号结尾的声明行。
      var found = false;
      for (var i = target - 1; i >= 0; i--) {
        final l = lines[i];
        if (l.trim().isEmpty) continue;
        final ii = AgentTools._indentWidth(l);
        if (ii < tIndent) {
          if (isCloser(l)) continue;
          if (opensBlock(l)) {
            decl = i;
            found = true;
          }
          break;
        }
      }
      if (!found) decl = target;
    }
    final declIndent = AgentTools._indentWidth(lines[decl]);
    // 块终点：向下首个同级闭合行并入；同级非闭合行/更浅行前一行为止。
    // B5：注释行跳过再判，不作为块终止（保持有界扫描）。
    var end = lines.length - 1;
    for (var i = decl + 1; i < lines.length; i++) {
      final l = lines[i];
      if (l.trim().isEmpty || isCommentLine(l)) continue;
      final ii = AgentTools._indentWidth(l);
      if (ii < declIndent) {
        end = i - 1;
        break;
      }
      if (ii == declIndent) {
        end = isCloser(l) ? i : i - 1;
        break;
      }
      end = i;
    }
    var start = decl;
    var truncatedNote = '';
    if (end - start + 1 > AgentTools.anchorMaxLines) {
      end = start + AgentTools.anchorMaxLines - 1;
      truncatedNote = '…（锚定块超 ${AgentTools.anchorMaxLines} 行已截断）';
    }
    // 无缩进结构退化：Markdown / 纯文本 / 顶层平铺语句里，锚定块的终止条件
    // 在「首个同级非闭合行」立刻成立，块退化成目标行本身（1 行）。模型据此
    // 判定"read_file 拿不到全文"而改用 cat——实测任务清单（Markdown）就是这样。
    // 块只有一行而文件有多行时，改为以 anchor 为中心的窗口切片。
    if (end == start && lines.length > 1) {
      final radius = limit < 40 ? 40 : limit;
      var wStart = start - radius ~/ 2;
      if (wStart < 0) wStart = 0;
      var wEnd = wStart + radius - 1;
      if (wEnd > lines.length - 1) wEnd = lines.length - 1;
      if (wEnd - wStart + 1 < radius && wStart > 0) {
        // 贴尾部时把窗口向前补满。
        wStart = wEnd - radius + 1;
        if (wStart < 0) wStart = 0;
      }
      final cutWindow = _clipReadSlice(lines, wStart, wEnd + 1);
      final cutEnd = cutWindow.endExclusive > wStart
          ? cutWindow.endExclusive - 1
          : wStart;
      return AgentToolResult(
        ok: true,
        output:
            '文件 $rel 共 ${lines.length} 行，显示 $wStart-$cutEnd'
            '${_readBudgetNote(cutWindow.clipped, cutWindow.endExclusive)}'
            '（anchor=$anchor 处没有可锚定的缩进块：Markdown / 纯文本 / 顶层'
            '平铺代码常见，已返回该行附近窗口；要更大范围传 limit，或按'
            '「显示 a-b」用 offset 续读——续读时不要再带 anchor）：\n${cutWindow.text}',
      );
    }
    // 单行长度钳制与常规切片同口径；锚定块同样受输出字符预算约束
    // （anchorMaxLines×单行 2000 字符最坏仍可几十万字符）。
    final cutBlock = _clipReadSlice(lines, start, end + 1);
    final blockEnd = cutBlock.endExclusive > start
        ? cutBlock.endExclusive - 1
        : start;
    final blockNote = cutBlock.clipped
        ? '…（锚定块超出单次输出 $kReadFileMaxOutputChars 字符预算已截断，'
              '用 offset=${cutBlock.endExclusive} 续读，续读时不要再带 anchor）'
        : truncatedNote;
    // limit 作为展示裁剪兜底：块行数超过 limit 时仍返回整块（锚定语义
    // 优先完整块），仅在超大块时由 AgentTools.anchorMaxLines 兜底。
    return AgentToolResult(
      ok: true,
      output:
          '文件 $rel 共 ${lines.length} 行，anchor=$anchor 缩进锚定块 '
          '$start-$blockEnd（${blockEnd - start + 1} 行，'
          '声明行缩进 $declIndent）：\n${cutBlock.text}$blockNote',
    );
  }

  /// edit 失败时的可粘贴提示：忽略空白后的首个差异行，帮助模型定位空格/缩进问题。
  /// R4-Ext1 SWE-agent ACI：失败返回行号+修复建议，不静默。
  String _mismatchHint(String content, String oldText) {
    try {
      final contentLines = content.split('\n');
      final oldLines = oldText.split('\n');
      final norm = contentLines.map((e) => e.trim()).toList();
      for (var i = 0; i < oldLines.length; i++) {
        final want = oldLines[i].trim();
        if (want.isEmpty) continue;
        final hit = norm.indexWhere((e) => e == want);
        if (hit < 0) {
          // ACI：给出近似行建议，模型可按建议重读定位。
          final near = _nearestLine(contentLines, want);
          final suggest = near == null
              ? ''
              : '最接近的是第 ${near + 1} 行「${_clip(contentLines[near])}」，请 read_file 确认后原样粘贴。';
          return '首个失配行（去空白后全文件无此行）：「${_clip(oldLines[i])}」。$suggest';
        }
        if (contentLines[hit] != oldLines[i]) {
          return '第 ${hit + 1} 行空白不一致，文件原文为「${_clip(contentLines[hit])}」请原样粘贴。';
        }
      }
    } catch (_) {}
    return '';
  }

  /// ACI 近似行：按词袋交集找最像的一行，无交集返回 null。
  int? _nearestLine(List<String> contentLines, String want) {
    final wantTokens = want
        .split(RegExp(r'\W+'))
        .where((e) => e.isNotEmpty)
        .toSet();
    if (wantTokens.isEmpty) return null;
    var best = -1;
    var bestScore = 0;
    for (var i = 0; i < contentLines.length; i++) {
      final lineTokens = contentLines[i]
          .split(RegExp(r'\W+'))
          .where((e) => e.isNotEmpty)
          .toSet();
      final score = wantTokens.intersection(lineTokens).length;
      if (score > bestScore) {
        bestScore = score;
        best = i;
      }
    }
    return bestScore > 0 ? best : null;
  }

  String _clip(String s, [int max = 80]) =>
      s.length <= max ? s : '${s.substring(0, max)}…';
}

/// B7：单行截断按码点（runes）切——substring 按 UTF-16 码元切会把
/// emoji/增补平面字符切成孤立代理（对齐 git_anchor 截断口径）；总长
/// 提示仍按字符（码元）数展示，行数统计不受影响。
String _clipSingleLine(String line) {
  if (line.length <= 2000) return line;
  return '${String.fromCharCodes(line.runes.take(2000))}'
      '…（本行超长已截断：总长 ${line.length} 字符）';
}

/// 单次 read_file 输出的字符预算。
///
/// 行数上限单独存在时并不约束输出体量：默认 2000 行 × 单行 2000 字符
/// 最坏可把整个 512KB 文件灌进一次上下文（十几万 token），一步就把窗口
/// 打满、下一步请求直接 400 或烧掉大量额度。这里按字符累积到预算即停，
/// 返回头写真实际区间与续读 offset，模型照「显示 a-b」继续读即可。
const int kReadFileMaxOutputChars = 40000;

/// 按字符预算切一段行：返回实际文本、真正消费到的结束下标（exclusive）
/// 与是否被预算截断。首行即使单行超预算也至少返回一行，避免死循环。
({String text, int endExclusive, bool clipped}) _clipReadSlice(
  List<String> lines,
  int start,
  int endExclusive,
) {
  final buf = StringBuffer();
  var i = start;
  while (i < endExclusive) {
    final line = _clipSingleLine(lines[i]);
    final cost = line.length + (i == start ? 0 : 1);
    if (i > start && buf.length + cost > kReadFileMaxOutputChars) break;
    if (i > start) buf.write('\n');
    buf.write(line);
    i++;
  }
  return (text: buf.toString(), endExclusive: i, clipped: i < endExclusive);
}

/// 预算截断时的返回头后缀（可复制的续读指令）。
String _readBudgetNote(bool clipped, int nextOffset) => clipped
    ? '（超出单次输出 $kReadFileMaxOutputChars 字符预算，已截断；'
          '用 offset=$nextOffset 续读）'
    : '';
