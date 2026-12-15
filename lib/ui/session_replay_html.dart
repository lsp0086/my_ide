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

/// D6：浏览器录制回放加载器（自包含内联，无外链资源）。
///
/// 会话回放 HTML 导出后是单文件、file:// 双击打开；浏览器禁止页面 fetch
/// 同目录本地 JSON（CORS），故用文件选择/拖放（FileReader）加载
/// `.my_ide/browser_replays/<spawnId>.json`。解析标准 rrweb 事件数组
/// （或含 events 数组的对象），渲染摘要 + 事件时间线。回放文件内容来自
/// 页面侧（不可信），一律 createElement+textContent 渲染，不进 innerHTML。
const String _browserReplayLoaderHtml = r"""
<section class="rrweb-card">
<style>
  .rrweb-card { background:#fff; border:1px solid #e5e7eb; border-radius:10px; padding:12px 14px; margin:18px 0 10px; }
  .rrweb-card h2 { font-size:15px; margin:0 0 4px; }
  .rrweb-card .rrweb-sub { color:#6b7280; font-size:12px; margin:0 0 10px; }
  .rrweb-drop { display:block; border:1.5px dashed #c7d2fe; border-radius:8px; padding:16px; text-align:center; color:#4338ca; font-size:13px; cursor:pointer; user-select:none; transition:background .15s,border-color .15s; }
  .rrweb-drop.over { background:#eef2ff; border-color:#6366f1; }
  .rrweb-status { margin-top:8px; font-size:12px; color:#6b7280; word-break:break-all; }
  .rrweb-status.err { color:#dc2626; }
  .rrweb-summary { margin-top:10px; font-size:12px; color:#374151; background:#f9fafb; border:1px solid #e5e7eb; border-radius:8px; padding:8px 10px; word-break:break-all; }
  .rrweb-timeline { list-style:none; margin:10px 0 0; padding:0; max-height:360px; overflow:auto; border:1px solid #e5e7eb; border-radius:8px; }
  .rrweb-timeline li { padding:6px 10px; border-bottom:1px solid #f1f5f9; font:12px/1.5 ui-monospace,Menlo,Consolas,monospace; }
  .rrweb-timeline li:last-child { border-bottom:0; }
  .rrweb-timeline .t { color:#9ca3af; margin-right:8px; }
  .rrweb-timeline .ty { display:inline-block; min-width:130px; color:#2563eb; }
  .rrweb-timeline .d { color:#374151; word-break:break-all; }
  @media (prefers-color-scheme: dark) {
    .rrweb-card { background:#1a1f26; border-color:#2a3038; }
    .rrweb-card h2 { color:#e5e7eb; }
    .rrweb-summary { background:#111418; border-color:#2a3038; color:#cbd5e1; }
    .rrweb-timeline { border-color:#2a3038; }
    .rrweb-timeline li { border-bottom-color:#232a33; }
    .rrweb-timeline .d { color:#cbd5e1; }
  }
</style>
<h2>浏览器录制回放（rrweb）</h2>
<p class="rrweb-sub">加载 <code>.my_ide/browser_replays/&lt;spawnId&gt;.json</code> 事件文件：点击选择或把文件拖到下方（仅本地解析，不上传）。</p>
<label class="rrweb-drop" id="rrweb-drop" for="rrweb-file">
  <input type="file" id="rrweb-file" accept=".json,application/json" hidden>
  <span>选择 / 拖入 browser_replays 的 .json 回放文件</span>
</label>
<div class="rrweb-status" id="rrweb-status"></div>
<div class="rrweb-summary" id="rrweb-summary" hidden></div>
<ol class="rrweb-timeline" id="rrweb-timeline" hidden></ol>
<script>
(function () {
  var input = document.getElementById('rrweb-file');
  var drop = document.getElementById('rrweb-drop');
  var statusEl = document.getElementById('rrweb-status');
  var summaryEl = document.getElementById('rrweb-summary');
  var listEl = document.getElementById('rrweb-timeline');
  if (!input || !drop || !statusEl || !summaryEl || !listEl) return;
  var TYPE_NAMES = {0:'DomContentLoaded',1:'Load',2:'FullSnapshot',3:'IncrementalSnapshot',4:'Meta',5:'Custom',6:'Plugin'};
  var SOURCE_NAMES = {0:'Mutation',1:'MouseMove',2:'MouseInteraction',3:'Scroll',4:'ViewportResize',5:'Input',6:'TouchMove',7:'MediaInteraction',8:'StyleSheetRule',9:'CanvasMutation',10:'Font',11:'Log',12:'Drag',13:'StyleDeclaration',14:'Selection',15:'AdoptedStyleSheet',16:'CustomElement',17:'PointerInteraction'};
  var MAX_ROWS = 500;
  function el(tag, cls, text) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text != null) n.textContent = text;
    return n;
  }
  function safeJson(o) {
    try { return JSON.stringify(o); } catch (e) { return String(o); }
  }
  function typeName(t) {
    var n = TYPE_NAMES[t];
    return n ? (t + ' ' + n) : ('type ' + t);
  }
  function relTime(ts, base) {
    var d = (typeof ts === 'number' ? ts : 0) - base;
    if (!isFinite(d) || d < 0) d = 0;
    if (d < 1000) return '+' + d + 'ms';
    return '+' + (d / 1000).toFixed(2) + 's';
  }
  function describe(ev) {
    var d = ev && ev.data;
    if (!d) return '';
    if (ev.type === 4) return 'href=' + (d.href || '') + ' ' + (d.width || 0) + 'x' + (d.height || 0);
    if (ev.type === 5) return 'tag=' + (d.tag || '') + (d.payload ? ' ' + safeJson(d.payload) : '');
    if (ev.type === 2) return 'full snapshot';
    if (ev.type === 3) return SOURCE_NAMES[d.source] != null ? SOURCE_NAMES[d.source] : ('source ' + d.source);
    return safeJson(d);
  }
  function render(events, fileName) {
    statusEl.textContent = '已加载：' + fileName + '（' + events.length + ' 个事件）';
    statusEl.className = 'rrweb-status';
    var base = events[0] && typeof events[0].timestamp === 'number' ? events[0].timestamp : 0;
    var last = events[events.length - 1];
    var span = last && typeof last.timestamp === 'number' ? last.timestamp - base : 0;
    var href = '';
    for (var i = 0; i < events.length; i++) {
      if (events[i] && events[i].type === 4 && events[i].data && events[i].data.href) { href = events[i].data.href; break; }
    }
    summaryEl.hidden = false;
    summaryEl.textContent = '';
    summaryEl.appendChild(el('b', null, '文件：'));
    summaryEl.appendChild(document.createTextNode(fileName + '　'));
    summaryEl.appendChild(el('b', null, '事件数：'));
    summaryEl.appendChild(document.createTextNode(String(events.length) + '　'));
    summaryEl.appendChild(el('b', null, '时长：'));
    summaryEl.appendChild(document.createTextNode((span / 1000).toFixed(2) + 's'));
    if (href) {
      summaryEl.appendChild(document.createTextNode('　'));
      summaryEl.appendChild(el('b', null, '起始页：'));
      summaryEl.appendChild(document.createTextNode(href));
    }
    listEl.hidden = false;
    listEl.textContent = '';
    var rows = Math.min(events.length, MAX_ROWS);
    for (var j = 0; j < rows; j++) {
      var ev = events[j] || {};
      var li = el('li');
      li.appendChild(el('span', 't', relTime(ev.timestamp, base)));
      li.appendChild(el('span', 'ty', typeName(ev.type)));
      li.appendChild(el('span', 'd', describe(ev)));
      listEl.appendChild(li);
    }
    if (events.length > rows) {
      listEl.appendChild(el('li', null, '… 仅显示前 ' + MAX_ROWS + ' / ' + events.length + ' 个事件'));
    }
  }
  function fail(msg) {
    statusEl.textContent = msg;
    statusEl.className = 'rrweb-status err';
    summaryEl.hidden = true;
    listEl.hidden = true;
  }
  function handleFile(file) {
    if (!file) return;
    statusEl.className = 'rrweb-status';
    statusEl.textContent = '读取中：' + file.name;
    var reader = new FileReader();
    reader.onload = function () {
      var data;
      try { data = JSON.parse(String(reader.result)); }
      catch (e) { fail('JSON 解析失败：' + e); return; }
      var events = null;
      if (Array.isArray(data)) events = data;
      else if (data && Array.isArray(data.events)) events = data.events;
      if (!events || !events.length) {
        fail('未识别的回放文件：应为 rrweb 事件数组（或含 events 数组的对象），且非空。');
        return;
      }
      render(events, file.name);
    };
    reader.onerror = function () { fail('读取文件失败'); };
    reader.readAsText(file);
  }
  input.addEventListener('change', function () {
    handleFile(input.files && input.files[0]);
  });
  ['dragenter', 'dragover'].forEach(function (ev) {
    drop.addEventListener(ev, function (e) { e.preventDefault(); drop.classList.add('over'); });
  });
  ['dragleave', 'drop'].forEach(function (ev) {
    drop.addEventListener(ev, function (e) { e.preventDefault(); drop.classList.remove('over'); });
  });
  drop.addEventListener('drop', function (e) {
    var f = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
    handleFile(f);
  });
})();
</script>
</section>
""";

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
$_browserReplayLoaderHtml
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
