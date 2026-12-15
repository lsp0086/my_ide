import 'dart:convert';

import '../ai/chat_store.dart';
import '../ai/export_scrub.dart';
import '../diagnostics/app_logger.dart';

/// B11：会话轨迹回放 HTML 导出（OpenCode session.share 本地化口径，
/// 不建云服务——单文件自包含，断网双击可完整浏览）。
/// 结构：按轮（assistant 消息）折叠，工具调用入参/出参与子 Agent 摘要
/// 可展开，含耗时与终止原因。脱敏与去 token：全文本经
/// AppLogger.redactSensitiveText；token 计数不进回放（校验项）；内网
/// 主机/绝对用户路径以占位符替换。
String buildSessionReplayHtml(ChatSession session) {
  final rounds = <String>[];
  var turnNo = 0;
  for (final m in session.messages) {
    if (m.role == 'user') {
      final text = _sanitize(m.text);
      rounds.add(
        '<div class="round user"><div class="who">用户'
        '${_timeBadge(m.createdAt)}</div>'
        '<div class="body"><pre>${_esc(text)}</pre></div></div>',
      );
      continue;
    }
    turnNo++;
    final chips = <String>[];
    for (final c in m.commands) {
      final out = _sanitize(c.output);
      chips.add(
        '<details class="tool${c.ok ? '' : ' err'}">'
        '<summary>工具 <code>${_esc(c.command)}</code>'
        '${c.exitCode == null ? '' : ' · exit ${c.exitCode}'}'
        '${c.background ? ' · 后台' : ''}</summary>'
        '<pre>${_esc(out.isEmpty ? '（无输出）' : out)}</pre></details>',
      );
    }
    for (final s in m.subAgents) {
      // 结局标注：失败/超时/取消不再与正常完成同样式。
      final statusLabel = switch (s.status) {
        'failed' => ' · 失败',
        'timeout' => ' · 超时',
        'cancelled' => ' · 已取消',
        _ => s.done ? '' : ' · 未完成',
      };
      final errClass = s.done && s.status == 'done' ? '' : ' err';
      chips.add(
        '<details class="tool$errClass"><summary>子 Agent · '
        '${_esc(_oneLine(s.task))}$statusLabel'
        '</summary>'
        '<pre>${_esc(_sanitize(s.output.isEmpty ? s.thought : s.output))}</pre></details>',
      );
    }
    final thinking = (m.thinking ?? '').trim().isEmpty
        ? ''
        : '<details class="think"><summary>思考</summary>'
              '<pre>${_esc(_sanitize(m.thinking!.trim()))}</pre></details>';
    final body = _sanitize(m.text);
    final meta = <String>[
      if (m.durationMs != null) '耗时 ${_durationLabel(m.durationMs!)}',
      if (m.stopReason != null && m.stopReason!.isNotEmpty)
        '终止：${_esc(m.stopReason!)}',
      if (m.files.isNotEmpty) '改动 ${m.files.length} 文件',
    ].join(' · ');
    rounds.add(
      '<div class="round assistant"><div class="who">助手 · 第 $turnNo 轮'
      '${_timeBadge(m.createdAt)}'
      '${meta.isEmpty ? '' : '<span class="meta"> · $meta</span>'}</div>'
      '$thinking'
      '<div class="body"><pre>${_esc(body)}</pre></div>'
      '${chips.isEmpty ? '' : '<div class="tools">${chips.join()}</div>'}'
      '</div>',
    );
  }
  final title = _oneLine(
    session.title.trim().isNotEmpty
        ? session.title
        : (session.messages.isNotEmpty ? session.messages.first.text : '会话'),
  );
  return _html(title, rounds.join('\n'));
}

String _html(String title, String body) =>
    '''
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${_esc(title)} · 会话回放</title>
<style>
  :root { color-scheme: light dark; }
  body { margin: 0; background: #f6f7f9; color: #1d2129;
         font: 14px/1.65 -apple-system, "PingFang SC", "Segoe UI", sans-serif; }
  .wrap { max-width: 860px; margin: 0 auto; padding: 24px 16px 64px; }
  h1 { font-size: 18px; margin: 0 0 4px; }
  .sub { color: #6b7280; font-size: 12px; margin-bottom: 18px; }
  .round { background: #fff; border: 1px solid #e5e7eb; border-radius: 10px;
           padding: 12px 14px; margin: 10px 0; }
  .round.user { border-left: 3px solid #6366f1; }
  .round.assistant { border-left: 3px solid #10b981; }
  .who { font-weight: 600; font-size: 12px; color: #374151; margin-bottom: 6px; }
  .meta { color: #6b7280; font-weight: 400; }
  .badge { color: #9ca3af; font-weight: 400; margin-left: 6px; }
  pre { margin: 4px 0 0; white-space: pre-wrap; word-break: break-word;
        font: 13px/1.6 ui-monospace, Menlo, Consolas, monospace; }
  details { margin-top: 8px; border-top: 1px dashed #e5e7eb; padding-top: 8px; }
  summary { cursor: pointer; color: #2563eb; font-size: 12px; user-select: none; }
  details.tool.err > summary { color: #dc2626; }
  details.think > summary { color: #9ca3af; }
  code { background: #eef2ff; border-radius: 4px; padding: 1px 5px;
         font: 12px ui-monospace, Menlo, monospace; }
  @media (prefers-color-scheme: dark) {
    body { background: #111418; color: #d1d5db; }
    .round { background: #1a1f26; border-color: #2a3038; }
    .who { color: #cbd5e1; }
    code { background: #253046; }
    details { border-top-color: #2a3038; }
  }
</style>
</head>
<body>
<div class="wrap">
<h1>${_esc(title)}</h1>
<div class="sub">会话回放（本地导出）· ${_esc(_nowLabel())} · 内容已脱敏（token 计数与内网路径不进回放）</div>
$body
</div>
</body>
</html>
''';

/// 脱敏：秘密（密钥/内网地址等）→ redact；token 计数剥除（规则1 #15：
/// 与 markdown 导出共用 export_scrub 单点定义，两处口径不再分叉）；内网
/// 主机与用户绝对路径占位化。
String _sanitize(String raw) {
  var s = AppLogger.redactSensitiveText(raw);
  // 去 token 计数（校验：token 不出现在回放中）。
  s = stripExportTokenCounts(s);
  // 内网主机：带 scheme 的 URL 与裸 host:port（127.0.0.1/localhost/
  // 常见内网段）→ 占位。
  s = s.replaceAllMapped(
    RegExp(
      r"""https?://(?:127\.0\.0\.1|localhost|(?:10|192\.168|172\.(?:1[6-9]|2\d|3[01]))\.[\d.]+)(?::\d+)?[^\s"'<>]*""",
    ),
    (_) => '[内网地址已略]',
  );
  s = s.replaceAllMapped(
    RegExp(
      r"""\b(?:127\.0\.0\.1|localhost|10\.\d+\.\d+\.\d+|192\.168\.\d+\.\d+|172\.(?:1[6-9]|2\d|3[01])\.\d+)(?::\d+)?\b""",
    ),
    (_) => '[内网地址已略]',
  );
  // 用户绝对路径：/Users/<name>/… → ~/…（去用户名）。
  s = s.replaceAllMapped(RegExp(r"""/Users/[^/\s"'<>]+"""), (_) => '~');
  return s;
}

String _esc(String s) => const HtmlEscape().convert(s);

String _oneLine(String s) {
  final one = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return one.length <= 60 ? one : '${one.substring(0, 60)}…';
}

String _timeBadge(DateTime? at) =>
    at == null ? '' : '<span class="badge">${_esc(_fmt(at))}</span>';

String _fmt(DateTime t) =>
    '${t.year}-${t.month.toString().padLeft(2, '0')}-'
    '${t.day.toString().padLeft(2, '0')} '
    '${t.hour.toString().padLeft(2, '0')}:'
    '${t.minute.toString().padLeft(2, '0')}';

String _nowLabel() => _fmt(DateTime.now());

String _durationLabel(int ms) {
  if (ms < 1000) return '${ms}ms';
  final s = ms / 1000;
  if (s < 60) return '${s.toStringAsFixed(1)}s';
  final m = s ~/ 60;
  return '${m}m${(s - m * 60).round()}s';
}
