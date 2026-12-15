// 聊天内容里的文件引用高亮 + 点击跳转（参考 Trae/Cursor 的聊天文件链接）。
//
// 助手正文/流式尾段/悬浮窗三处 MarkdownBody 是主力渲染通道，本文件把文本中
// 「工作区里真实存在」的文件路径候选改写为自定义 scheme 的 Markdown 链接
// （[`lib/a.dart`](myide-open:...)），由 MarkdownBody.onTapLink 命中后
// openChatFileLink 打开并定位行列。设计口径：
//
// - 只在文件确实存在时才链接（「能找到才可点」）：找不到的路径保持纯文本，
//   不给错误可点 affordance，也避免模型编造路径变成死链。
// - 反引号候选保留反引号：链接文本内是 code 元素，底色高亮不变，只加下划线
//   与链接色提示可点。
// - 支持「路径:行」/「路径:行:列」（1 基，编辑器 consumeReveal 是 0 基，转换
//   在打开侧做）。
// - 围栏代码块（``` / ~~~）整块跳过；URL、邮箱、版本号、Markdown 链接目标
//   等不误链（lookbehind + 已知扩展名白名单双闸）。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../workspace/workspace_controller.dart';

/// onTapLink 前缀：命中即分流到聊天文件打开逻辑，其余 href 不处理
/// （与接入前行为一致：普通链接本来就不可点）。
const String chatFileLinkScheme = 'myide-open';

/// 已知代码/配置文件扩展名白名单（小写）。裸路径/@引用必须落在此表内才成为
/// 候选——挡住 "e.g"、"flutter.dev"、"example.com" 这类非文件词。
const Set<String> _kKnownFileExtensions = <String>{
  // 语言
  'dart', 'js', 'mjs', 'cjs', 'ts', 'tsx', 'jsx', 'vue', 'svelte', 'py', 'rb',
  'php', 'java', 'kt', 'kts', 'scala', 'groovy', 'gradle', 'swift', 'm', 'mm',
  'c', 'h', 'cc', 'cpp', 'cxx', 'hpp', 'hh', 'cs', 'fs', 'go', 'rs', 'lua',
  'pl', 'r', 'jl', 'ex', 'exs', 'erl', 'hs', 'ml', 'elm', 'clj', 'sql', 'sh',
  'bash', 'zsh', 'bat', 'cmd', 'ps1',
  // Web/配置/文档
  'html', 'htm', 'css', 'scss', 'sass', 'less', 'json', 'jsonc', 'yaml', 'yml',
  'toml', 'ini', 'cfg', 'properties', 'txt', 'md', 'mdx', 'markdown', 'rst',
  'tex', 'xml', 'proto', 'graphql', 'gql', 'tf', 'tfvars', 'hcl', 'cmake', 'mk',
  'lock', 'patch', 'diff', 'log', 'plist', 'entitlements', 'xcconfig',
};

/// 围栏代码块起止行（行首 ≤3 空格 + ≥3 个反引号/波浪号）。
final RegExp _kFenceLine = RegExp(r'^\s{0,3}(`{3,}|~{3,})');

/// 反引号代码跨度候选：`...`。整组保留反引号，链接文本内含 code 元素。
final RegExp _kBacktickRef = RegExp(r'`([^`\n]+)`');

/// @引用/裸路径合并候选（单次替换，避免二次替换扫到已生成的链接）：
/// - 前缀：`@` 或 `@file ` / `@file:`（与 at_mentions.dart 文件类同写法）。
/// - 路径：可选前导 `/`，若干 `目录/` 段 + 末段名 + ≥1 个 `.扩展` 段
///   （贪心吃满多段扩展名，回调只认最后一段）。
/// - 可选 `:行[:列]`（带 `(?!\w)` 边界，行号后紧跟字母/下划线不吞）。
/// lookbehind 排除单词字符/`.`/`/`/`@`/`-`/括号/反引号：挡 URL 尾部
/// （`//` 后的 host/path）、邮箱局部、Markdown 链接文本与目标、以及反引号
/// 跨度已生成链接内的路径。
final RegExp _kPathRef = RegExp(
  r'(?<![\w/.@\-\[\(\]`])'
  r'(?<prefix>@(?:file[: ]\s*)?)?'
  r'(?<path>/?(?:[A-Za-z0-9_\-]+/)*[A-Za-z0-9_\-]+(?:\.[A-Za-z0-9_\-]+)+)'
  r'(?::(?<line>\d+)(?::(?<col>\d+))?)?'
  r'(?![\w])',
);

/// 解析成功的文件引用（未做任何路径解析，仅为展示原文 + 行列号）。
class ChatFileLink {
  const ChatFileLink({required this.path, this.line = 0, this.column = 0});

  /// 消息里出现的原始路径（相对或绝对）。
  final String path;

  /// 1 基行号；0 表示未提供。
  final int line;

  /// 1 基列号；0 表示未提供。
  final int column;
}

/// 从 href 解析聊天文件链接；非本 scheme 返回 null（调用方按普通链接忽略）。
ChatFileLink? parseChatFileLink(String? href) {
  if (href == null || !href.startsWith(chatFileLinkScheme)) return null;
  var body = href.substring(chatFileLinkScheme.length);
  if (!body.startsWith(':')) return null;
  body = body.substring(1);
  var line = 0;
  var column = 0;
  final queryAt = body.indexOf('?');
  if (queryAt >= 0) {
    final query = body.substring(queryAt + 1);
    body = body.substring(0, queryAt);
    for (final pair in query.split('&')) {
      final kv = pair.split('=');
      if (kv.length != 2) continue;
      final value = int.tryParse(kv[1]);
      if (value == null || value <= 0) continue;
      if (kv[0] == 'line') line = value;
      if (kv[0] == 'column') column = value;
    }
  }
  if (body.isEmpty) return null;
  return ChatFileLink(
    path: Uri.decodeComponent(body),
    line: line,
    column: column,
  );
}

/// 把聊天 Markdown 文本中的文件引用改写为可点击链接。
///
/// [rootPath] 为工作区根（无工作区传 null：绝对路径仍可判在，相对路径一律
/// 不链）。[fileExists] 仅供测试注入判定，省略时按 [rootPath] 走真实
/// 磁盘判定（同步 exists + 拒目录）。
String linkifyChatFileRefs(
  String markdown, {
  String? rootPath,
  bool Function(String token)? fileExists,
}) {
  if (markdown.isEmpty) return markdown;
  final exists = fileExists ?? (token) => _existsOnDisk(rootPath, token);
  if (!markdown.contains('.') && !markdown.contains('`')) {
    return markdown; // 无点无反引号不可能有路径候选，零成本早退。
  }

  String encodeHref(ChatFileLink link) {
    final query = StringBuffer();
    if (link.line > 0) {
      query.write('line=${link.line}');
      if (link.column > 0) query.write('&column=${link.column}');
    }
    final q = query.toString();
    return '$chatFileLinkScheme:${Uri.encodeComponent(link.path)}'
        '${q.isEmpty ? '' : '?$q'}';
  }

  String wrap(String display, ChatFileLink ref) =>
      '[${_escapeLinkText(display)}](${encodeHref(ref)})';

  final out = <String>[];
  var inFence = false;
  for (final line in markdown.split('\n')) {
    if (_kFenceLine.hasMatch(line)) {
      // 围栏起止行一律原样；配对严格匹配同字符同长度对聊天内容过剩，取反即可。
      inFence = !inFence;
      out.add(line);
      continue;
    }
    if (inFence || !line.contains('.') && !line.contains('`')) {
      out.add(line);
      continue;
    }
    var result = line;
    // 本行反引号代码跨度（`...`）区间。多词命令 span（如 `python3 hello.py`）
    // 内部的文件路径前面是空格而非开反引号，单字符 lookbehind 挡不住；若让裸
    // 路径趟把它包成 [..](myide-open:..)，注入的链接语法会落在代码 span 内，
    // Markdown 把整段当字面文本渲染，括号与 URL 直接泄漏上屏。跨度内一律跳过，
    // 整段留给后面的反引号趟处理。
    final codeSpans = <List<int>>[
      for (final sm in _kBacktickRef.allMatches(line))
        <int>[sm.start, sm.end],
    ];
    bool inCodeSpan(int pos) {
      for (final r in codeSpans) {
        if (pos >= r[0] && pos < r[1]) return true;
      }
      return false;
    }

    // 先 @引用/裸路径合并候选（行列号由正则分组带出，不经 token 二次解析）；
    // lookbehind 挡反引号，反引号跨度内的路径留给下一趟，不会提前半段链接。
    result = result.replaceAllMapped(_kPathRef, (match) {
      // replaceAllMapped 给的是 Match，命名分组要落到 RegExpMatch。
      final m = match as RegExpMatch;
      if (inCodeSpan(m.start)) return m.group(0)!;
      final ref = _parseRef(
        m.namedGroup('path') ?? '',
        line: int.tryParse(m.namedGroup('line') ?? '') ?? 0,
        column: int.tryParse(m.namedGroup('col') ?? '') ?? 0,
      );
      if (ref == null || !exists(ref.path)) return m.group(0)!;
      return wrap(m.group(0)!, ref);
    });
    // 再反引号：链接文本内是 code 元素（底色高亮保留）。必须放在合并候选
    // 之后——反引号产出含 percent-encoded href（%2F 等），若先跑，合并
    // 候选的 lookbehind 不含 '%'，会把 href 中间段当裸路径二次包装成嵌套
    // 链接；放最后则 href 不再被任何一趟扫到（Display 与 href 均无
    // 反引号，反引号正则可配对性不受影响）。
    result = result.replaceAllMapped(_kBacktickRef, (m) {
      final inner = m.group(1) ?? '';
      final ref = _parseRef(inner);
      if (ref == null || !exists(ref.path)) return m.group(0)!;
      return wrap('`$inner`', ref);
    });
    out.add(result);
  }
  return out.join('\n');
}

/// 候选 token → 引用（扩展名白名单 + 行号解析）；不合格返回 null（保持纯文本）。
/// [line]/[column] 为调用方已解析出的行列号（正则分组带出），token 内仍带
/// `:行[:列]` 后缀时（反引号候选）以 token 内的为准。
ChatFileLink? _parseRef(String token, {int line = 0, int column = 0}) {
  var path = token.trim();
  if (path.isEmpty || path.length > 200) return null;
  // 剥离尾部的 :行[:列]（裸路径候选的正则已分组带出，反引号候选在 token 内）。
  final suffix = RegExp(r':(\d+)(?::(\d+))?$').firstMatch(path);
  if (suffix != null && suffix.start > 0) {
    line = int.parse(suffix.group(1)!);
    final col = suffix.group(2);
    if (col != null) column = int.parse(col);
    path = path.substring(0, suffix.start);
  }
  final dot = path.lastIndexOf('.');
  final slash = path.lastIndexOf('/');
  if (dot <= 0 || dot < slash) return null; // 扩展名须在末段名内。
  final ext = path.substring(dot + 1).toLowerCase();
  if (!_kKnownFileExtensions.contains(ext)) return null;
  return ChatFileLink(path: path, line: line, column: column);
}

/// 生产判定：绝对路径直接查；相对路径按根拼到绝对路径后查。拒目录。
bool _existsOnDisk(String? rootPath, String token) {
  final abs = _absolutize(rootPath, token);
  if (abs == null) return false;
  final file = File(abs);
  if (!file.existsSync()) return false;
  return !FileSystemEntity.isDirectorySync(abs);
}

/// 面板内三处 MarkdownBody 共用的根路径取值（无工作区返回 null）。
String? chatFileLinkRootPath(BuildContext context) =>
    WorkspaceScope.maybeOf(context)?.rootPath;

String? _absolutize(String? rootPath, String token) {
  if (token.isEmpty) return null;
  if (p.isAbsolute(token)) return p.normalize(token);
  if (rootPath == null || rootPath.isEmpty) return null;
  return p.normalize(p.join(rootPath, token));
}

/// [MarkdownBody.onTapLink] 入口：命中本 scheme 即打开并定位行列；
/// 文件在渲染后消失（外部删除等）给一次性 SnackBar 提示，不静默失败。
void openChatFileLink(BuildContext context, String? href) {
  final link = parseChatFileLink(href);
  if (link == null) return;
  final workspace = WorkspaceScope.maybeOf(context);
  if (workspace == null) return;
  final abs = _absolutize(workspace.rootPath, link.path);
  if (abs == null ||
      !File(abs).existsSync() ||
      FileSystemEntity.isDirectorySync(abs)) {
    _hint(context, '找不到文件：${link.path}');
    return;
  }
  if (link.line <= 0) {
    workspace.openFile(abs);
    return;
  }
  // 消息里的行/列是 1 基口径，编辑器 consumeReveal 是 0 基。
  workspace.openFileAt(
    abs,
    line: link.line - 1,
    character: link.column > 0 ? link.column - 1 : 0,
  );
}

void _hint(BuildContext context, String message) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(message, style: const TextStyle(fontSize: 12)),
        duration: const Duration(seconds: 2),
      ),
    );
}

/// Markdown 链接文本转义：`[`/`]`/`\` 会破坏 `[文本](目标)` 边界，
/// 转义后仍按原字符渲染。
String _escapeLinkText(String text) =>
    text.replaceAll('\\', '\\\\').replaceAll('[', '\\[').replaceAll(']', '\\]');
