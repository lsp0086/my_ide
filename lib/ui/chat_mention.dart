import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../ai/at_mentions.dart';
import '../theme/app_colors.dart';
import '../workspace/workspace_controller.dart';

/// @ 提及补全（参考 Trae「Use @ to reference files or folders」）：
/// 输入命中行首/空白后的 `@kind` 前缀时弹候选，选定后把 `@kind 参数`
/// 写进输入框——发送侧由 parseAtMentions/resolveAtMentions 解析展开
/// （lib/ai/at_mentions.dart），本文件只负责输入侧的候选与插入。

/// 8 种提及 kind id（与 listChips 同源，小写）。
final List<String> mentionKindIds = <String>[
  for (final c in listChips())
    c.id,
];

/// 输入框中的 @ 提及上下文：@token 起点 + 已输入 kind 文本 +
/// 是否已用空白/冒号分隔参数 + 参数字串。
class MentionContext {
  const MentionContext({
    required this.tokenStart,
    required this.kindText,
    required this.hasSeparator,
    required this.argQuery,
  });

  /// '@' 在全文中的起点（替换插入时左边界）。
  final int tokenStart;

  /// 已输入的 kind 文本（chip 模式可能是前缀；argument 模式为完整 kind）。
  final String kindText;

  /// kind 与参数是否已用空白/冒号分隔（false=chip 选择模式）。
  final bool hasSeparator;

  /// 分隔符之后的参数字串（路径片段/URL/skill 名等）。
  final String argQuery;
}

/// @ 提及上下文正则：行首/空白边界（S2-11 同口径，词中 @ 不触发）+
/// kind 文本 + 可选分隔符与参数字串（整体第二捕获组），锚定到光标。
///
/// 分隔符与参数合并为单捕获组而非「可选组内嵌捕获」：Dart 引擎对
/// 可匹配空串的捕获组会标记为未参与（'@file ' 尾随空格场景 group
/// 返回 null），单组形态以 tail 是否为空区分 chip/argument 模式。
final RegExp _mentionContextPattern = RegExp(
  r'(?:^|(?<=[\s\u3000]))@([a-zA-Z]*)((?:[ \t:：][^\n@]*)?)$',
);

/// 解析光标处的 @ 提及上下文；非提及/前缀非法/argument 模式 kind
/// 不合法时返回 null（不弹窗）。
MentionContext? parseMentionContext(String text, int cursor) {
  if (cursor < 0 || cursor > text.length) return null;
  final before = text.substring(0, cursor);
  final m = _mentionContextPattern.firstMatch(before);
  if (m == null) return null;
  final kindText = m.group(1) ?? '';
  // tail 含分隔符（空白/冒号）即 argument 模式；首字符为分隔符，去掉后
  // 即参数字串（'@file ' → ''；'@file lib/a' → 'lib/a'）。
  final tail = m.group(2) ?? '';
  if (tail.isEmpty) {
    // chip 模式：kind 文本须是某个 kind 名的前缀（空前缀=全量）。
    final lower = kindText.toLowerCase();
    if (!mentionKindIds.any((id) => id.startsWith(lower))) return null;
    return MentionContext(
      tokenStart: m.start,
      kindText: kindText,
      hasSeparator: false,
      argQuery: '',
    );
  }
  // argument 模式：kind 须恰为 8 种之一。
  if (!mentionKindIds.contains(kindText.toLowerCase())) return null;
  return MentionContext(
    tokenStart: m.start,
    kindText: kindText.toLowerCase(),
    hasSeparator: true,
    argQuery: tail.substring(1).trim(),
  );
}

/// 单条候选：chip（kind 选择）或路径（文件/目录）。
class MentionCandidate {
  const MentionCandidate({
    required this.id,
    required this.label,
    required this.hint,
    required this.insertText,
    this.keepOpen = false,
  });

  final String id;
  final String label;

  /// 副标题说明（路径候选为空，不占位）。
  final String hint;

  /// 确认后写入输入框的文本（替换整个 @token 范围）。
  final String insertText;

  /// 确认后弹窗保持打开进入 argument 模式（仅 file/folder chip）。
  final bool keepOpen;
}

/// chip 模式候选：listChips() 按已输入前缀过滤（小写不敏感）。
List<MentionCandidate> mentionChipCandidates(String kindPrefix) {
  final lower = kindPrefix.toLowerCase();
  return <MentionCandidate>[
    for (final c in listChips())
      if (c.id.startsWith(lower))
        MentionCandidate(
          id: c.id,
          label: c.label,
          hint: c.hint,
          insertText: '${c.label} ',
          // file/folder chip 确认后进入 argument 模式续选路径。
          keepOpen: c.id == 'file' || c.id == 'folder',
        ),
  ];
}

/// argument 模式候选入口：file/folder 出路径候选，其余 kind 无候选
/// 列表（参数手输，发送侧同口径解析）。
List<MentionCandidate> mentionCandidatesFor(
  MentionContext ctx, {
  required List<WorkspaceFile> tree,
  required String rootPath,
}) {
  if (!ctx.hasSeparator) return mentionChipCandidates(ctx.kindText);
  final kind = ctx.kindText.toLowerCase();
  if (kind == 'file' || kind == 'folder') {
    return mentionPathCandidates(
      tree: tree,
      rootPath: rootPath,
      directories: kind == 'folder',
      query: ctx.argQuery,
    );
  }
  return const <MentionCandidate>[];
}

/// argument 模式文件/目录候选：扁平化内存文件树（与资源管理器同一语料；
/// 懒加载未展开的子目录不在内——资源管理器展开即扩大候选覆盖）。
/// 相对路径子串匹配（大小写不敏感），按深度再按路径排序，封顶 [limit]
/// 条；点开头的隐藏文件/目录跳过。
List<MentionCandidate> mentionPathCandidates({
  required List<WorkspaceFile> tree,
  required String rootPath,
  required bool directories,
  required String query,
  int limit = 8,
}) {
  final q = query.trim().toLowerCase();
  final matches = <({int depth, String rel})>[];
  const collectCap = 200;

  void walk(List<WorkspaceFile> nodes, int depth) {
    for (final node in nodes) {
      if (matches.length >= collectCap) return;
      // 根节点自身不作候选，但必须继续递归其子树。
      final isRoot = node.path == rootPath;
      final base = p.basename(node.path);
      if (!isRoot &&
          !base.startsWith('.') &&
          node.isDirectory == directories) {
        // Windows 下 p.relative 产出反斜杠分隔；提及候选路径统一归一为 /
        // （与插入侧/匹配口径一致，避免插入文本带 \）。
        final rel =
            p.relative(node.path, from: rootPath).replaceAll(r'\', '/');
        if (q.isEmpty || rel.toLowerCase().contains(q)) {
          matches.add((depth: depth, rel: rel));
        }
      }
      if (node.isDirectory) walk(node.children, depth + 1);
    }
  }

  walk(tree, 0);
  matches.sort((a, b) {
    final d = a.depth.compareTo(b.depth);
    return d != 0 ? d : a.rel.compareTo(b.rel);
  });
  final kindLabel = directories ? 'folder' : 'file';
  return <MentionCandidate>[
    for (final m in matches.take(limit))
      MentionCandidate(
        id: m.rel,
        label: m.rel,
        hint: '',
        insertText: '@$kindLabel ${m.rel}',
      ),
  ];
}

/// @ 提及候选弹层（composer 上方）：chip 列表或路径候选。
/// 键盘选择态由宿主维护（↑↓/Enter/Tab/Esc），点选直接确认。
class ChatMentionPopup extends StatefulWidget {
  const ChatMentionPopup({
    super.key,
    required this.candidates,
    required this.selected,
    required this.onPick,
  });

  final List<MentionCandidate> candidates;
  final int selected;
  final ValueChanged<int> onPick;

  @override
  State<ChatMentionPopup> createState() => _ChatMentionPopupState();
}

class _ChatMentionPopupState extends State<ChatMentionPopup> {
  int _hover = -1;

  IconData _iconFor(MentionCandidate c) {
    if (c.insertText.startsWith('@folder ')) return Icons.folder_rounded;
    if (c.insertText.startsWith('@file ')) {
      return Icons.insert_drive_file_rounded;
    }
    switch (c.id) {
      case 'folder':
        return Icons.folder_rounded;
      case 'problems':
        return Icons.bug_report_rounded;
      case 'symbol':
        return Icons.functions_rounded;
      case 'diff':
        return Icons.merge_type_rounded;
      case 'terminal':
        return Icons.terminal_rounded;
      case 'url':
        return Icons.link_rounded;
      case 'skill':
        return Icons.extension_rounded;
      default:
        return Icons.insert_drive_file_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final items = widget.candidates;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      // 8 条候选全显不滚动（弹层在矮视口下仍被聊天区挤压，保守封顶）。
      constraints: const BoxConstraints(maxHeight: 260),
      decoration: BoxDecoration(
        color: colors.panelElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.borderStrong),
      ),
      child: ListView.builder(
        // 按内容高收缩、受 maxHeight:260 封顶：候选仅 1-2 条时不再恒撑 260
        // 留大片空白；超过上限（8 条/路径候选）仍内部滚动。
        shrinkWrap: true,
        padding: const EdgeInsets.symmetric(vertical: 4),
        itemCount: items.length,
        itemBuilder: (context, i) {
          final c = items[i];
          final active = i == widget.selected || i == _hover;
          return MouseRegion(
            onEnter: (_) => setState(() => _hover = i),
            onExit: (_) => setState(() => _hover = -1),
            child: GestureDetector(
              onTap: () => widget.onPick(i),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                color: active
                    ? colors.accentSoft.withValues(alpha: 0.55)
                    : Colors.transparent,
                child: Row(
                  children: [
                    Icon(
                      _iconFor(c),
                      size: 14,
                      color: active ? colors.accent : colors.textMuted,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        c.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: active
                              ? colors.accent
                              : colors.textPrimary,
                          fontSize: 12.5,
                          fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                        ),
                      ),
                    ),
                    if (c.hint.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          c.hint,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: colors.textMuted,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}