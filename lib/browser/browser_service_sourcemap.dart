part of 'browser_service.dart';

/// 迭代规则3 F6：source-map 栈映射（browser_console mapStack）。
/// - Debugger.scriptParsed 事件缓存 url → sourceMappingURL（有界 300）；
/// - .map 抓取复用 fetch 门禁口径（rejectLiteral + rejectResolved，同
///   fetch_url SSRF 门禁；私网/回环/非标准端口默认拒）；
/// - VLQ 解析纯 Dart 自实现（无第三方依赖）；
/// - 任一步失败 fail-soft 回退原始栈（调用方拿原 message）。

/// VLQ 段：生成位置（genLine/genCol 均 0-based）→ 源位置（srcIdx 源文件
/// 下标 + srcLine/srcCol 0-based）。
class SrcMapSeg {
  const SrcMapSeg({
    required this.genLine,
    required this.genCol,
    required this.srcIdx,
    required this.srcLine,
    required this.srcCol,
  });
  final int genLine;
  final int genCol;
  final int srcIdx;
  final int srcLine;
  final int srcCol;
}

const String _srcMapB64Chars =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

/// 单段 VLQ 解码：从 [i] 起读一个 VLQ 值，返回 (value, nextIndex)。
/// 迭代规则3 F6（纯函数，测试可见）。
(int, int) decodeVlqForTest(String s, int i) {
  var result = 0;
  var shift = 0;
  while (i < s.length) {
    final idx = _srcMapB64Chars.indexOf(s[i]);
    if (idx < 0) throw FormatException('VLQ 非法字符：${s[i]}');
    i++;
    final cont = idx & 32 != 0;
    result += (idx & 31) << shift;
    if (!cont) break;
    shift += 5;
    if (shift > 40) throw FormatException('VLQ 过长');
  }
  final negative = result & 1 != 0;
  result >>= 1;
  return (negative ? -result : result, i);
}

/// 解析 source map `mappings` 串（迭代规则3 F6，测试可见）：按 `;` 分生成行、
/// 按 `,` 分段，逐段相对值累加还原绝对行列。无源信息段（仅 1 字段）跳过。
List<SrcMapSeg> decodeSourceMapMappingsForTest(String mappings) {
  final segs = <SrcMapSeg>[];
  var genCol = 0;
  var srcIdx = 0;
  var srcLine = 0;
  var srcCol = 0;
  final lines = mappings.split(';');
  for (var li = 0; li < lines.length; li++) {
    genCol = 0;
    if (lines[li].isEmpty) continue;
    for (final raw in lines[li].split(',')) {
      final segStr = raw.trim();
      if (segStr.isEmpty) continue;
      var i = 0;
      final fields = <int>[];
      while (i < segStr.length) {
        final (v, next) = decodeVlqForTest(segStr, i);
        fields.add(v);
        i = next;
      }
      if (fields.isEmpty) continue;
      genCol += fields[0];
      if (fields.length >= 4) {
        srcIdx += fields[1];
        srcLine += fields[2];
        srcCol += fields[3];
        segs.add(
          SrcMapSeg(
            genLine: li,
            genCol: genCol,
            srcIdx: srcIdx,
            srcLine: srcLine,
            srcCol: srcCol,
          ),
        );
      }
    }
  }
  return segs;
}

/// 栈帧位置 → 源文件位置（迭代规则3 F6，测试可见）：同生成行取 genCol <= col
/// 的最近段，无命中回退该行首段；无该行段返回 null（fail-soft 由调用方回退）。
/// 输出 1-based「源文件:行:列」。
String? sourceMapOriginalPosForTest({
  required String mapJson,
  required int line,
  int col = 0,
}) {
  final decoded = jsonDecode(mapJson);
  if (decoded is! Map) return null;
  final sources = decoded['sources'];
  if (sources is! List || sources.isEmpty) return null;
  final mappings = '${decoded['mappings'] ?? ''}';
  if (mappings.isEmpty) return null;
  final segs = decodeSourceMapMappingsForTest(mappings);
  if (segs.isEmpty) return null;
  SrcMapSeg? best;
  for (final s in segs) {
    if (s.genLine != line) continue;
    if (s.genCol <= col) {
      if (best == null || s.genCol > best.genCol) best = s;
    }
  }
  best ??= _firstSegOnLine(segs, line);
  if (best == null) return null;
  final src = '${sources[best.srcIdx.clamp(0, sources.length - 1)]}';
  if (src.isEmpty) return null;
  return '$src:${best.srcLine + 1}:${best.srcCol + 1}';
}

SrcMapSeg? _firstSegOnLine(List<SrcMapSeg> segs, int line) {
  for (final s in segs) {
    if (s.genLine == line) return s;
  }
  return null;
}

extension BrowserServiceSourceMap on BrowserService {
  /// F6：scriptParsed 缓存登记（事件分支同源，测试可注入）。
  void registerScriptSourceMapForTest(String url, String sourceMapURL) {
    final u = url.trim();
    final m = sourceMapURL.trim();
    if (u.isEmpty || m.isEmpty) return;
    if (_scriptSourceMapUrls.length >= 300) {
      _scriptSourceMapUrls.remove(_scriptSourceMapUrls.keys.first);
    }
    _scriptSourceMapUrls[u] = m;
  }

  String? scriptSourceMapUrlOf(String url) => _scriptSourceMapUrls[url.trim()];

  /// F6：按 fetch 门禁口径抓取 .map 文本（rejectLiteral + rejectResolved
  /// 双闸，与 fetch_url SSRF 口径同源；私网/回环/非标准端口/非 http(s) 默认拒）。
  /// 2MB 尺寸预算 + 5s 超时，失败返回 null（fail-soft）。
  Future<String?> fetchTextForSourceMap(String url) async {
    final raw = url.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return null;
    }
    final whyLiteral = fetchPolicy.rejectLiteral(uri);
    if (whyLiteral != null) return null;
    String? whyResolved;
    try {
      whyResolved = await fetchPolicy.rejectResolved(uri);
    } catch (_) {
      return null;
    }
    if (whyResolved != null) return null;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client
          .openUrl('GET', uri)
          .timeout(const Duration(seconds: 5));
      final resp = await req.close().timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) return null;
      final chunks = <int>[];
      await for (final chunk in resp) {
        chunks.addAll(chunk);
        if (chunks.length > 2 * 1024 * 1024) {
          // 超预算即断连放弃（finally 强制 close 兜底）。
          return null;
        }
      }
      return utf8.decode(chunks, allowMalformed: true);
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// F6：栈映射（browser_console mapStack 通道）——对 message 中的
  /// 「  at 函数 url:行」帧（最多前 3 个带 http(s) URL 的帧）按 scriptParsed
  /// 缓存解析 sourceMappingURL，抓取 .map 后 VLQ 映射回源文件行列，命中帧
  /// 追加「 → original: 源文件:行:列」。任一步失败该帧保持原样（fail-soft），
  /// 全部未命中返回原文。.map 文本按调用内缓存去重（同 URL 只抓一次）。
  Future<String> remapStackViaSourceMap(String message) async {
    final frameRe = RegExp(
      r'^  at (.+) (\S+?):(\d+)(?::(\d+))?\s*$',
      multiLine: true,
    );
    final lines = message.split('\n');
    final mapTextCache = <String, String?>{};
    var changed = false;
    var mapped = 0;
    for (var i = 0; i < lines.length && mapped < 3; i++) {
      final m = frameRe.firstMatch(lines[i]);
      if (m == null) continue;
      final url = m.group(2) ?? '';
      if (!url.startsWith('http://') && !url.startsWith('https://')) continue;
      mapped++;
      String? mapUrl = scriptSourceMapUrlOf(url);
      // scriptParsed 的 url 可能与堆栈帧 url 差异仅在 hash 段——去 hash 重试一次。
      final hashIdx = url.indexOf('#');
      if (mapUrl == null && hashIdx > 0) {
        mapUrl = scriptSourceMapUrlOf(url.substring(0, hashIdx));
      }
      if (mapUrl == null || mapUrl.isEmpty) continue;
      String? mapText;
      if (mapTextCache.containsKey(mapUrl)) {
        mapText = mapTextCache[mapUrl];
      } else {
        mapText = await fetchTextForSourceMap(mapUrl);
        mapTextCache[mapUrl] = mapText;
      }
      if (mapText == null || mapText.isEmpty) continue;
      final line0 = int.tryParse(m.group(3) ?? '') ?? -1;
      if (line0 < 0) continue;
      // CDP Runtime.CallFrame 行/列均为 0-based；缺列的旧事件回退 0。
      final col0 = int.tryParse(m.group(4) ?? '') ?? 0;
      String? orig;
      try {
        orig = sourceMapOriginalPosForTest(
          mapJson: mapText,
          line: line0,
          col: col0,
        );
      } catch (_) {
        orig = null;
      }
      if (orig == null) continue;
      lines[i] = '${lines[i]} → original: $orig';
      changed = true;
    }
    return changed ? lines.join('\n') : message;
  }
}
