import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

class _DiffLine {
  _DiffLine({
    required this.kind,
    required this.text,
    this.oldNo,
    this.newNo,
    this.unparsed = false,
  });

  /// 'meta' | 'hunk' | 'add' | 'del' | 'ctx'
  final String kind;
  final String text;
  final int? oldNo;
  final int? newNo;

  /// R-HUNK-UNPARSED：hunk 头解析失败（行号不可信）。
  final bool unparsed;
}

class _ChangeHunk {
  _ChangeHunk({required this.index, required this.start, required this.end});

  final int index;
  final int start;
  final int end; // exclusive
}

List<_DiffLine> _parseUnifiedDiff(String diff) {
  final out = <_DiffLine>[];
  var oldNo = 0;
  var newNo = 0;
  // A16：hunk 体状态——meta 头（diff/index/---/+++）仅首个 hunk 前匹配。
  var inHunk = false;
  final lines = diff.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final raw = lines[i];
    // R4-A2 裸空行判定：仅末尾换行产生的空串跳过；中部裸空行按空
    // 上下文推进（git diff 空上下文行虽为单空格前缀，但截断/手拼
    // diff 中部裸空即空行内容，此前一律跳过致后续行号全错位）。
    // 末尾判定：i 为最后一行且为空即换行产物。
    if (raw.isEmpty) {
      final isTrailing = i == lines.length - 1;
      if (isTrailing) continue;
      out.add(_DiffLine(kind: 'ctx', text: '', oldNo: oldNo, newNo: newNo));
      oldNo++;
      newNo++;
      continue;
    }
    if (raw.startsWith('@@')) {
      final m = RegExp(
        r'@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@',
      ).firstMatch(raw);
      if (m != null) {
        oldNo = int.parse(m.group(1)!);
        newNo = int.parse(m.group(2)!);
      } else {
        // R-HUNK-UNPARSED：hunk 头解析失败标记不可信——截断/手拼 diff 中
        // 行号沿用旧值继续累加会整体错位；标记后调用方可显示原始头
        // 而非误导性行号。
        out.add(_DiffLine(kind: 'hunk', text: raw, unparsed: true));
        inHunk = true;
        continue;
      }
      out.add(_DiffLine(kind: 'hunk', text: raw));
      inHunk = true;
      continue;
    }
    // A16：meta 头只在首个 hunk 之前匹配——hunk 体内删除/新增行的原文
    // 以 `-`/`+` 开头（markdown `---` 分隔线、YAML/注释）时 diff 行呈
    // `---xxx`/`+++xxx`，此前被 meta 分支整体吞掉：该行不渲染、行号
    // 不推进，后续所有行号整体错位。进 hunk 体后一律先消费 +/- 标记。
    if (!inHunk &&
        (raw.startsWith('diff ') ||
            raw.startsWith('index ') ||
            raw.startsWith('---') ||
            raw.startsWith('+++'))) {
      out.add(_DiffLine(kind: 'meta', text: raw));
      continue;
    }
    if (raw.startsWith('\\')) {
      // “\ No newline at end of file” 标记行：既不渲染也不推进行号，
      // 否则会占一行 ctx 且让后续行号整体偏移。
      continue;
    }
    if (raw.startsWith('+')) {
      out.add(
        _DiffLine(
          kind: 'add',
          text: raw.length > 1 ? raw.substring(1) : '',
          newNo: newNo,
        ),
      );
      newNo++;
      continue;
    }
    if (raw.startsWith('-')) {
      out.add(
        _DiffLine(
          kind: 'del',
          text: raw.length > 1 ? raw.substring(1) : '',
          oldNo: oldNo,
        ),
      );
      oldNo++;
      continue;
    }
    final text = raw.startsWith(' ') ? raw.substring(1) : raw;
    out.add(_DiffLine(kind: 'ctx', text: text, oldNo: oldNo, newNo: newNo));
    oldNo++;
    newNo++;
  }
  return out;
}

/// 从 diff 里取展示用文件路径：优先 `+++ b/x`，其次 `--- a/x`，都没有返回空串。
String _diffFilePath(List<_DiffLine> lines) {
  String pick(String prefix) {
    for (final line in lines) {
      if (line.kind != 'meta') continue;
      final text = line.text;
      if (text.startsWith(prefix)) return text.substring(prefix.length).trim();
    }
    return '';
  }

  var path = pick('+++ ');
  if (path.isEmpty) path = pick('--- ');
  if (path.startsWith('b/') || path.startsWith('a/')) path = path.substring(2);
  return path;
}

List<_ChangeHunk> _groupChangeHunks(List<_DiffLine> lines) {
  final hunks = <_ChangeHunk>[];
  var i = 0;
  while (i < lines.length) {
    final kind = lines[i].kind;
    if (kind != 'add' && kind != 'del') {
      i++;
      continue;
    }
    final start = i;
    // 与 diff 生成一致：<7 行 ctx 的相邻变更在同一块里，
    // 此前遇到一行 ctx 就分块，hunkIndex 与 checkpoint_store 侧错位。
    while (i < lines.length) {
      final k = lines[i].kind;
      if (k == 'add' || k == 'del') {
        i++;
        continue;
      }
      if (k == 'ctx') {
        var look = i;
        var ctx = 0;
        while (look < lines.length && lines[look].kind == 'ctx') {
          ctx++;
          look++;
        }
        if (ctx < 7 &&
            look < lines.length &&
            (lines[look].kind == 'add' || lines[look].kind == 'del')) {
          i = look;
          continue;
        }
      }
      break;
    }
    hunks.add(_ChangeHunk(index: hunks.length, start: start, end: i));
  }
  return hunks;
}

/// GitHub review 风格 unified diff：红绿行纯展示。
/// [diff] 支持带 meta 头的标准 unified diff，也支持裸 hunk 体（首行 `@@`）。
/// [dense] 供审批卡等窄容器：行高与字号收紧（仍保留 GitHub 双行号列，只是更窄）。
/// 查看节点进入不需要气泡；不回退即视为接受，回退走对话回退入口。
/// 对话入口如需单块回退，置 showRevertBubble=true，会在每个变更块右下角挂红色 N。
/// [showHunkNav] 多编辑跳转（Trae multiEdit edit_jump 口径）：变更块 ≥2 时
/// 右上角给「上一处/下一处」导航徽标，循环跳转各变更块首行。
/// [showFileHeader] GitHub 文件头：顶部一行「路径 + 新增/删除条数」，替代逐行
/// 打印 `diff/index/---/+++` 的旧 meta 行（调用方已有标题时置 false）。
/// 渲染口径固定为 GitHub review：左旧行号 / 右新行号 / 标记列 / 代码列，
/// 增行绿、删行红、hunk 头单独色带。
class DiffView extends StatefulWidget {
  const DiffView({
    super.key,
    required this.diff,
    this.showRevertBubble = false,
    this.onRevertHunk,
    this.revertingIndex,
    this.dense = false,
    this.showHunkNav = false,
    this.showFileHeader = true,
  });

  final String diff;
  final bool showRevertBubble;
  final ValueChanged<int>? onRevertHunk;
  final int? revertingIndex;

  /// 紧凑模式（审批卡 140px 窗口）：小字号 + 窄行号列，信息密度更高。
  final bool dense;

  /// 多编辑跳转导航（见类注释）；仅变更块 ≥2 时渲染。
  final bool showHunkNav;

  /// 是否渲染 GitHub 文件头（路径 + 增删条数）。
  final bool showFileHeader;

  /// 给定 diff 里是否有真实增删行（只有 `---/+++` 文件头时为 false）。
  static bool hasChanges(String diff) {
    for (final line in _parseUnifiedDiff(diff)) {
      if (line.kind == 'add' || line.kind == 'del') return true;
    }
    return false;
  }

  @override
  State<DiffView> createState() => _DiffViewState();
}

class _DiffViewState extends State<DiffView> {
  final ScrollController _scrollCtl = ScrollController();
  final GlobalKey _surfaceKey = GlobalKey();

  /// 各变更块首行的定位 key（每次 build 按 hunks 重建；跳转时读取最近一次）。
  List<GlobalKey> _hunkKeys = const [];

  /// 当前导航到的变更块序号（0 基）。
  int _currentHunk = 0;

  /// 行索引 → 列表可见位置（meta 行已折叠，两者不再相等）。
  Map<int, int> _displayPosOfLine = const {};

  /// 列表首行是否为文件头（估算偏移要把它算进去）。
  bool _hasHeaderRow = true;

  @override
  void didUpdateWidget(covariant DiffView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // diff 内容更换（切文件/新一轮）：导航归零。
    if (oldWidget.diff != widget.diff) _currentHunk = 0;
  }

  @override
  void dispose() {
    _scrollCtl.dispose();
    super.dispose();
  }

  // 行高估算（非 dense：12px × 1.55 ≈ 18.6，取 20 略留余量——阶段一定位
  // 宁低勿高，保证目标行进入视口被构建，阶段二 key 精调才抓得到）。
  static const double _rowHeight = 20;

  // 回退气泡估算高（内容 ~27 + 外层 padding 10）。
  static const double _bubbleHeight = 37;

  /// 阶段一：按行数估算目标偏移（目标行可能尚未构建，无法实测）。
  double _estimateHunkOffset(int hunkIndex, List<_ChangeHunk> hunks) {
    final h = hunks[hunkIndex];
    // meta 行已折叠成一行文件头，按「可见位置」估算而非原始行索引。
    final visible = _displayPosOfLine[h.start] ?? h.start;
    var offset = visible * _rowHeight + (_hasHeaderRow ? 24 : 0);
    if (widget.showRevertBubble) {
      var bubbles = 0;
      for (final other in hunks) {
        if (other.end - 1 < h.start) bubbles++;
      }
      offset += bubbles * _bubbleHeight;
    }
    return offset;
  }

  /// 循环跳转到第 [index] 个变更块：先估算跳入视口邻域，帧末目标行构建后
  /// 用 key 实测精确对齐（未构建则停在估算位，用户可继续手动微调）。
  void _jumpToHunk(int index, List<_ChangeHunk> hunks) {
    setState(() => _currentHunk = index);
    if (!_scrollCtl.hasClients || index >= hunks.length) return;
    final pos = _scrollCtl.position;
    final estimated = _estimateHunkOffset(index, hunks);
    _scrollCtl.jumpTo(
      estimated.clamp(pos.minScrollExtent, pos.maxScrollExtent),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _fineTuneHunk(index));
  }

  /// 阶段二：目标行已构建时按 key 全局坐标精调，使变更块首行贴视口顶。
  void _fineTuneHunk(int index) {
    if (!mounted) return;
    if (index >= _hunkKeys.length) return;
    final ctx = _hunkKeys[index].currentContext;
    final surfaceCtx = _surfaceKey.currentContext;
    if (ctx == null || surfaceCtx == null) return;
    final box = ctx.findRenderObject() as RenderBox?;
    final surface = surfaceCtx.findRenderObject() as RenderBox?;
    if (box == null ||
        surface == null ||
        !box.attached ||
        !surface.attached ||
        !_scrollCtl.hasClients) {
      return;
    }
    final pos = _scrollCtl.position;
    final delta =
        box.localToGlobal(Offset.zero).dy -
        surface.localToGlobal(Offset.zero).dy;
    _scrollCtl.animateTo(
      (_scrollCtl.offset + delta - 8).clamp(
        pos.minScrollExtent,
        pos.maxScrollExtent,
      ),
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // F13：前景色改派生语义色（statusOk/statusError 已按亮暗两套取值，
    // 与主题令牌同源随主题走）；背景仍按亮暗对取色后叠透明度（diff 底色
    // 需要低饱和弱化，语义实色直铺会刺眼）。此前前景全部硬编码 hex，
    // 自定义/后续调色下与主题脱节。
    // 第6轮-D11：diff 四色统一走 IdeDiffColors 单一定义处。
    final dp = IdeDiffColors.of(context, colors);
    final addFg = dp.addFg;
    final delFg = dp.delFg;
    final addBg = dp.addBg;
    final delBg = dp.delBg;
    final hunkBg = dp.hunkBg;
    final metaFg = dp.metaFg;
    final gutterBg = dp.gutterBg;
    final gutterFg = dp.gutterFg;

    final lines = _parseUnifiedDiff(widget.diff);
    // hunks 常算（O(行) 开销可忽略）：回退气泡与多编辑跳转共用。
    final hunks = _groupChangeHunks(lines);
    final hunkEndAt = <int, _ChangeHunk>{for (final h in hunks) h.end - 1: h};
    final hunkStartAt = <int, int>{for (final h in hunks) h.start: h.index};
    final showNav = widget.showHunkNav && hunks.length >= 2;
    // 变更块首行定位 key（跳转阶段二实测用）；每次 build 重建，
    // 跳转回调读取最近一次构建的列表。
    _hunkKeys = showNav
        ? <GlobalKey>[
            for (final h in hunks) GlobalKey(debugLabel: 'hunk${h.index}'),
          ]
        : const [];

    // GitHub 口径：文件头（diff/index/---/+++）不再逐行占位，改由列表首行的
    // 「路径 + 增删条数」承载；正文只留 hunk 头与增删/上下文行。此前 dense
    // 模式把新旧行号合成一列，用户看不出「改的是哪几行、改动落在哪一侧」。
    final displayIdx = <int>[
      for (var i = 0; i < lines.length; i++)
        if (lines[i].kind != 'meta') i,
    ];
    _displayPosOfLine = <int, int>{
      for (var d = 0; d < displayIdx.length; d++) displayIdx[d]: d,
    };
    var adds = 0;
    var dels = 0;
    for (final line in lines) {
      if (line.kind == 'add') adds++;
      if (line.kind == 'del') dels++;
    }
    // 裸 hunk 体（审批卡）没有 ---/+++ 头，文件头退化成「改动 + 统计」。
    final filePath = _diffFilePath(lines);
    final headerLabel = filePath.isEmpty ? '改动' : filePath;
    final hasBody = adds > 0 || dels > 0;
    _hasHeaderRow = widget.showFileHeader;
    final headOffset = widget.showFileHeader ? 1 : 0;

    Widget headerRow() => Container(
      key: const ValueKey('diffFileHeader'),
      padding: EdgeInsets.symmetric(
        horizontal: widget.dense ? 8 : 10,
        vertical: widget.dense ? 3 : 4,
      ),
      decoration: BoxDecoration(
        color: gutterBg.withValues(alpha: 0.35),
        border: Border(bottom: BorderSide(color: colors.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              headerLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: metaFg,
                fontSize: widget.dense ? 10 : 11,
                height: 1.3,
                fontFamily: 'Menlo',
              ),
            ),
          ),
          if (hasBody) ...[
            const SizedBox(width: 8),
            Text(
              '+$adds',
              style: TextStyle(
                color: addFg,
                fontSize: widget.dense ? 10 : 11,
                height: 1.3,
                fontFamily: 'Menlo',
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '-$dels',
              style: TextStyle(
                color: delFg,
                fontSize: widget.dense ? 10 : 11,
                height: 1.3,
                fontFamily: 'Menlo',
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ],
      ),
    );

    /// 无实际增删（只被重写了一遍同样内容）：不给空荡荡的红绿区，直接说明。
    Widget noChangeRow() => Padding(
      key: const ValueKey('diffNoChange'),
      padding: const EdgeInsets.all(8),
      child: Text(
        '该文件本轮被重写过，但内容和版本快照一致：没有实际增删。',
        style: TextStyle(
          color: colors.textMuted,
          fontSize: widget.dense ? 10 : 11,
        ),
      ),
    );

    Widget lineRow(_DiffLine line) {
      Color? bg;
      Color fg = colors.textPrimary;
      String mark = ' ';
      switch (line.kind) {
        case 'add':
          bg = addBg;
          fg = addFg;
          mark = '+';
          break;
        case 'del':
          bg = delBg;
          fg = delFg;
          mark = '-';
          break;
        case 'hunk':
          bg = hunkBg;
          fg = colors.textMuted;
          break;
        default:
          break;
      }
      if (line.kind == 'hunk') {
        // GitHub 的 `@@ -a,b +c,d @@` 单独一条色带，不带行号列。
        return Container(
          color: bg,
          width: double.infinity,
          padding: EdgeInsets.symmetric(
            horizontal: widget.dense ? 8 : 10,
            vertical: widget.dense ? 1 : 2,
          ),
          child: SelectableText(
            line.text,
            style: TextStyle(
              color: fg,
              fontSize: widget.dense ? 10 : 11,
              height: widget.dense ? 1.4 : 1.55,
              fontFamily: 'Menlo',
            ),
          ),
        );
      }
      final gutterW = widget.dense ? 30.0 : 38.0;
      TextStyle gutterStyle() => TextStyle(
        color: gutterFg,
        fontSize: widget.dense ? 10 : 11,
        height: widget.dense ? 1.4 : 1.55,
        fontFamily: 'Menlo',
      );
      // GitHub 双行号：左旧右新，未参与的一侧留空；行号底色比行底色淡一档。
      return Container(
        color: bg,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: gutterW,
              color: gutterBg.withValues(alpha: 0.55),
              padding: const EdgeInsets.only(right: 5),
              child: Text(
                line.oldNo?.toString() ?? '',
                textAlign: TextAlign.right,
                style: gutterStyle(),
              ),
            ),
            Container(
              width: gutterW,
              color: gutterBg.withValues(alpha: 0.55),
              padding: const EdgeInsets.only(right: 5),
              child: Text(
                line.newNo?.toString() ?? '',
                textAlign: TextAlign.right,
                style: gutterStyle(),
              ),
            ),
            SizedBox(
              width: widget.dense ? 14 : 18,
              child: Text(
                mark,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: fg,
                  fontSize: widget.dense ? 11 : 12,
                  height: widget.dense ? 1.4 : 1.55,
                  fontFamily: 'Menlo',
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            Expanded(
              child: SelectableText(
                line.text.isEmpty ? ' ' : line.text,
                style: TextStyle(
                  color: fg,
                  fontSize: widget.dense ? 11 : 12,
                  height: widget.dense ? 1.4 : 1.55,
                  fontFamily: 'Menlo',
                ),
              ),
            ),
          ],
        ),
      );
    }

    final itemCount = headOffset + (hasBody ? displayIdx.length : 1);
    return Container(
      key: _surfaceKey,
      color: colors.panelElevated,
      child: Stack(
        children: [
          Positioned.fill(
            child: ListView.builder(
              controller: _scrollCtl,
              padding: EdgeInsets.zero,
              itemCount: itemCount,
              itemBuilder: (context, index) {
                if (widget.showFileHeader && index == 0) return headerRow();
                if (!hasBody) return noChangeRow();
                final lineIndex = displayIdx[index - headOffset];
                final line = lines[lineIndex];
                final hunkEnd = hunkEndAt[lineIndex];
                Widget row = lineRow(line);
                // 变更块首行挂定位 key（多编辑跳转阶段二实测用）。
                final startIdx = showNav ? hunkStartAt[lineIndex] : null;
                if (startIdx != null && startIdx < _hunkKeys.length) {
                  row = KeyedSubtree(key: _hunkKeys[startIdx], child: row);
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    row,
                    // 对话差异页：每个变更块结束后在右侧下方挂红色 N，点击回退该块。
                    if (widget.showRevertBubble && hunkEnd != null)
                      Align(
                        alignment: Alignment.centerRight,
                        child: Padding(
                          padding: const EdgeInsets.only(
                            right: 12,
                            top: 2,
                            bottom: 8,
                          ),
                          child: _RevertBubble(
                            busy: widget.revertingIndex == hunkEnd.index,
                            onTap:
                                widget.onRevertHunk == null ||
                                    widget.revertingIndex != null
                                ? null
                                : () => widget.onRevertHunk!(hunkEnd.index),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
          // 多编辑跳转导航（Trae edit_jump 口径）：上一处/下一处循环。
          if (showNav)
            Positioned(
              right: 8,
              top: 8,
              child: _HunkNavBadge(
                current: _currentHunk + 1,
                total: hunks.length,
                onPrev: () => _jumpToHunk(
                  (_currentHunk - 1 + hunks.length) % hunks.length,
                  hunks,
                ),
                onNext: () =>
                    _jumpToHunk((_currentHunk + 1) % hunks.length, hunks),
              ),
            ),
        ],
      ),
    );

  }
}

/// 多编辑跳转导航徽标：「上一处变更 / 当前序号 / 下一处变更」。
class _HunkNavBadge extends StatelessWidget {
  const _HunkNavBadge({
    required this.current,
    required this.total,
    required this.onPrev,
    required this.onNext,
  });

  final int current;
  final int total;
  final VoidCallback onPrev;
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      decoration: BoxDecoration(
        color: colors.panelElevated.withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.borderStrong),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _navButton(context, Icons.keyboard_arrow_up_rounded, '上一处变更', onPrev),
          Text(
            '$current/$total',
            style: TextStyle(
              color: colors.textSecondary,
              fontSize: 11,
              fontFamily: 'Menlo',
            ),
          ),
          _navButton(
            context,
            Icons.keyboard_arrow_down_rounded,
            '下一处变更',
            onNext,
          ),
        ],
      ),
    );
  }

  Widget _navButton(
    BuildContext context,
    IconData icon,
    String tip,
    VoidCallback onTap,
  ) {
    final colors = IdeColors.of(context);
    return Tooltip(
      message: tip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Icon(icon, size: 16, color: colors.textSecondary),
        ),
      ),
    );
  }
}

/// 红色 N 回退气泡：圆角矩形 + 顶部箭头一次成形，N 代表回退该变更块。
class _RevertBubble extends StatefulWidget {
  const _RevertBubble({this.onTap, this.busy = false});

  final VoidCallback? onTap;
  final bool busy;

  @override
  State<_RevertBubble> createState() => _RevertBubbleState();
}

class _RevertBubbleState extends State<_RevertBubble> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    // E9 源码口径锚点：气泡基色取 IdeColors.danger（不得硬编码红）。
    final color = IdeColors.of(context).danger;
    // U5.5：hover 提亮一档——danger 主题色向白混合 15% 派生亮色
    // （无独立 hover 令牌，取值随主题 danger 联动）。
    final hoverColor = Color.lerp(color, Colors.white, 0.15)!;
    final colors = IdeColors.of(context);
    return Tooltip(
      message: '回退此块',
      // U5.5：气泡包 MouseRegion 点击指针 + hover 提亮，可点性可感知。
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: CustomPaint(
            painter: _IntegratedBubblePainter(_hover ? hoverColor : color),
            child: Container(
              padding: const EdgeInsets.fromLTRB(9, 10, 9, 5),
              // U5.5：转圈与字母 N 前景改 onDanger 配对色，不再裸 Colors.white。
              child: widget.busy
                  ? SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: colors.onDanger,
                      ),
                    )
                  : Text(
                      'N',
                      style: TextStyle(
                        color: colors.onDanger,
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        height: 1.1,
                        fontFamily: 'Menlo',
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class _IntegratedBubblePainter extends CustomPainter {
  _IntegratedBubblePainter(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const arrowH = 6.0;
    const arrowW = 10.0;
    const radius = 8.0;
    final paint = Paint()..color = color;
    final body = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, arrowH, size.width, size.height - arrowH),
      const Radius.circular(radius),
    );
    // 箭头靠右，指向它所属的变更块。
    final ax = size.width - 16;
    final path = Path()
      ..addRRect(body)
      ..moveTo(ax - arrowW / 2, arrowH + 1)
      ..lineTo(ax, 0)
      ..lineTo(ax + arrowW / 2, arrowH + 1)
      ..close();
    canvas.drawShadow(path, color.withValues(alpha: 0.35), 6, true);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _IntegratedBubblePainter oldDelegate) =>
      oldDelegate.color != color;
}

class DiffDialog extends StatelessWidget {
  const DiffDialog({super.key, required this.title, required this.diff});

  final String title;
  final String diff;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final lines = _parseUnifiedDiff(diff);
    final adds = lines.where((e) => e.kind == 'add').length;
    final dels = lines.where((e) => e.kind == 'del').length;
    // 随屏自适应：小窗口下按屏幕 90% 缩，避免固定 900×600 溢出。
    final screenSize = MediaQuery.sizeOf(context);
    return Dialog(
      backgroundColor: colors.panel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: SizedBox(
        width: math.min(900.0, screenSize.width * 0.9),
        height: math.min(600.0, screenSize.height * 0.9),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: colors.border)),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.difference_rounded,
                    size: 16,
                    color: colors.accent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  _StatChip(
                    label: '+$adds',
                    // E14：语义状态色随亮暗主题切换（上方 diff 底色亮暗对为
                    // 豁免点，保留原样）。
                    color: colors.statusOk,
                  ),
                  const SizedBox(width: 6),
                  _StatChip(label: '-$dels', color: colors.statusError),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 17,
                      semanticLabel: '关闭',
                      color: colors.textMuted,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: DiffView(
                diff: diff,
                showHunkNav: true,
                // 对话框顶部已有文件名与 +/- 统计，不重复文件头。
                showFileHeader: false,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatChip extends StatelessWidget {
  const _StatChip({required this.label, required this.color});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w700,
          fontFamily: 'Menlo',
        ),
      ),
    );
  }
}
