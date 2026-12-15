part of 'browser_service.dart';

/// G4 堆内存快照对比。
/// 来源 https://chromedevtools.github.io/devtools-protocol/tot/HeapProfiler/ 。
extension BrowserServiceHeap on BrowserService {
  // 快照预算与基线字段移至主类 BrowserService（扩展不能声明实例字段，
  // 基线编译错误修复；语义不变）。

  Map<String, ({int count, int selfSize})>? get heapBaseline => _heapBaseline;

  void setHeapBaseline(Map<String, ({int count, int selfSize})> v) =>
      _heapBaseline = v;

  String get heapBaselineUrl => _heapBaselineUrl;

  set heapBaselineUrl(String v) => _heapBaselineUrl = v;

  void clearHeapBaseline() {
    _heapBaseline = null;
    _heapBaselineUrl = '';
  }

  /// G4 可选 GC（HeapProfiler.collectGarbage）：两快照之间清理临时对象，
  /// 减少对比噪声。传输错误同口径复位连接。
  Future<void> heapCollectGarbage() async {
    _ensureAlive();
    await _ensureCdp();
    try {
      await _cdp!.send('HeapProfiler.collectGarbage');
    } catch (e) {
      if (_isTransportError(e)) await _resetCdp();
      rethrow;
    }
  }

  /// 采一份堆快照并按类名聚合 selfSize/count（只回汇总，不落盘）。
  /// takeHeapSnapshot 返回 snapshotId，正文经 HeapProfiler.getHeapSnapshot
  /// 流句柄 IO.read 分片收（printToPDF 同口径有界），扫描器逐节点聚合，
  /// 不建全量节点/边结构防 OOM。
  Future<Map<String, ({int count, int selfSize})>> heapSnapshotSummary() async {
    _ensureAlive();
    await _ensureCdp();
    String snapshotId;
    try {
      final r = await _cdp!.send('HeapProfiler.takeHeapSnapshot', {
        'reportProgress': false,
      }, const Duration(seconds: 60));
      snapshotId = '${r['snapshotId'] ?? ''}';
      if (snapshotId.isEmpty) throw StateError('堆快照未返回 snapshotId');
    } catch (e) {
      if (_isTransportError(e)) await _resetCdp();
      rethrow;
    }
    final text = await _readHeapSnapshotText(snapshotId);
    return parseHeapSnapshotSummaryForTest(text);
  }

  /// 经流句柄分片收快照正文（base64 逐片解码累计，单次 utf8 解码防
  /// 分片劈开多字节字符），超预算即中止并回收句柄。
  Future<String> _readHeapSnapshotText(String snapshotId) async {
    String stream;
    // R20-C9：捕获发起流句柄时的连接——读流期间换连后 IO.read/IO.close
    // 发到新连接句柄无效，旧连接 Chrome 侧流句柄驻留泄漏。
    // A3-3/C21 同口径：takeHeapSnapshot（60s 预算）之后 reset 已把 _cdp
    // 置空，此处的 `streamCdp!` 裸解引用即 Null check operator 崩溃。
    // null 即抛可读的"连接已复位，请重试"，不走裸异常。
    final streamCdp = _cdp;
    if (streamCdp == null) throw StateError('浏览器连接已复位，请重试');
    try {
      final r = await streamCdp.send('HeapProfiler.getHeapSnapshot', {
        'snapshotId': snapshotId,
      }, const Duration(seconds: 30));
      stream = '${r['stream'] ?? ''}';
      if (stream.isEmpty) throw StateError('堆快照未返回流句柄');
    } catch (e) {
      if (_isTransportError(e)) await _resetCdp();
      rethrow;
    }
    final chunks = <int>[];
    var closed = false;
    Future<void> closeStream() async {
      if (closed) return;
      closed = true;
      try {
        await streamCdp.send('IO.close', {'handle': stream});
      } catch (_) {}
    }

    try {
      while (true) {
        final rr = await streamCdp
            .send('IO.read', {'handle': stream, 'maxSize': 1024 * 1024})
            .timeout(const Duration(seconds: 20));
        final b64 = '${rr['data'] ?? ''}';
        if (b64.isNotEmpty) {
          final List<int> part;
          try {
            part = base64Decode(b64);
          } on FormatException catch (e) {
            throw StateError('堆快照流数据损坏无法解码：$e');
          }
          // C3：追加前预判——此前 addAll 全量落地后才判 >budget，单片已超
          // 预算时那段字节仍整段驻留（utf8.decode 再翻一份），预算形同虚设。
          // 现先比 chunks.length + part.length，超限即抛，杜绝超预算驻留。
          // 异常类型/文案与调用方既有 catch 口径一致（StateError，
          // heapSnapshotSummary 上抛由工具层统一提示）。
          if (chunks.length + part.length > heapSnapshotMaxBytes) {
            throw StateError(
              '堆快照超出 ${_fmtHeapBytes(heapSnapshotMaxBytes)} 预算，已中止',
            );
          }
          chunks.addAll(part);
        }
        if (rr['eof'] == true) break;
      }
      return utf8.decode(chunks);
    } catch (e) {
      if (_isTransportError(e)) await _resetCdp();
      rethrow;
    } finally {
      await closeStream();
    }
  }

  static String _fmtHeapBytes(int b) {
    if (b.abs() >= 1024 * 1024) {
      return '${(b / 1024 / 1024).toStringAsFixed(1)}MB';
    }
    if (b.abs() >= 1024) return '${(b / 1024).toStringAsFixed(1)}KB';
    return '$b B';
  }
}

/// G4 解析：堆快照 JSON → 类名聚合表（count/selfSize）。
/// 扫描器只提取 snapshot(meta)/strings/nodes 三段，逐节点聚合为
/// 「类名 → (count, selfSize)」，不建全量节点/边结构（大快照防 OOM：
/// 全量 jsonDecode 数十万节点会数倍膨胀内存）。V8 快照 nodes 为扁平数组，
/// 字段布局见 snapshot.meta.node_fields；类名取 strings[nameIdx]（string
/// 型节点自身即内容，归并同名类'string'）。
Map<String, ({int count, int selfSize})> parseHeapSnapshotSummaryForTest(
  String text,
) {
  final ranges = _heapScanTopLevelRanges(text);
  // meta：node_fields/node_types（小对象，substring+jsonDecode 安全）。
  List<dynamic>? nodeFields;
  List<dynamic>? typeNames;
  final metaRange = ranges['snapshot'];
  if (metaRange != null) {
    try {
      // snapshot 值整体为 {"meta":{…},"nodes":N,…}（KB 级小对象，
      // substring+jsonDecode 安全；区间含花括号，勿再剥层）。
      final snap = jsonDecode(text.substring(metaRange.$1, metaRange.$2));
      final meta = snap is Map ? snap['meta'] : null;
      if (meta is Map) {
        nodeFields = meta['node_fields'] as List?;
        final types = meta['node_types'];
        if (types is List && types.isNotEmpty) typeNames = types.first as List?;
      }
    } catch (_) {}
  }
  final out = <String, ({int count, int selfSize})>{};
  final stringsRange = ranges['strings'];
  final strings = stringsRange == null
      ? const <String>[]
      : _heapScanStrings(text, stringsRange.$1 + 1, stringsRange.$2 - 1);
  final nodesRange = ranges['nodes'];
  if (nodesRange != null && nodeFields != null) {
    _heapScanNodes(
      text,
      nodesRange.$1 + 1,
      nodesRange.$2 - 1,
      strings: strings,
      nodeFields: nodeFields.map((e) => '$e').toList(),
      typeNames: typeNames?.map((e) => '$e').toList() ?? const [],
      out: out,
    );
  }
  return out;
}

/// 扫描顶层对象：key → 值区间 [start, end)（含括号）。带引号态跟踪，
/// 字符串值内的 `"nodes":[` 等字面量不会被误认键。
Map<String, (int, int)> _heapScanTopLevelRanges(String text) {
  final out = <String, (int, int)>{};
  var i = 0;
  while (i < text.length && text.codeUnitAt(i) != 0x7B) {
    i++;
  }
  if (i >= text.length) return out;
  i++;
  var expectingKey = true;
  var expectingValue = false;
  var keyStart = -1;
  var curKey = '';
  var inStr = false;
  var esc = false;
  while (i < text.length) {
    final c = text.codeUnitAt(i);
    if (inStr) {
      if (esc) {
        esc = false;
      } else if (c == 0x5C) {
        esc = true;
      } else if (c == 0x22) {
        inStr = false;
        if (expectingKey) {
          curKey = text.substring(keyStart + 1, i);
          expectingKey = false;
          expectingValue = false; // 等冒号
        }
      }
      i++;
      continue;
    }
    if (c == 0x22) {
      inStr = true;
      esc = false;
      if (expectingKey) keyStart = i;
      i++;
      continue;
    }
    if (expectingValue) {
      if (c == 0x7B || c == 0x5B) {
        // 值为对象/数组：记起点，扫到 depth 回 1 的闭括号。
        final open = c;
        final close = open == 0x7B ? 0x7D : 0x5D;
        var depth = 1;
        i++;
        final start = i;
        while (i < text.length && depth > 0) {
          final cc = text.codeUnitAt(i);
          if (inStr) {
            if (esc) {
              esc = false;
            } else if (cc == 0x5C) {
              esc = true;
            } else if (cc == 0x22) {
              inStr = false;
            }
          } else if (cc == 0x22) {
            inStr = true;
            esc = false;
          } else if (cc == open) {
            depth++;
          } else if (cc == close) {
            depth--;
            if (depth == 0) {
              out[curKey] = (start - 1, i + 1);
              expectingValue = false;
              expectingKey = true;
            }
          }
          i++;
        }
        continue;
      }
      // 标量值：扫到逗号/闭括号。
      while (i < text.length) {
        final cc = text.codeUnitAt(i);
        if (cc == 0x2C || cc == 0x7D) break;
        i++;
      }
      expectingValue = false;
      expectingKey = true;
      continue;
    }
    if (c == 0x3A && !expectingKey && curKey.isNotEmpty) {
      expectingValue = true;
    } else if (c == 0x2C && !inStr) {
      expectingKey = true;
    } else if (c == 0x7D) {
      break;
    }
    i++;
  }
  return out;
}

/// 扫 strings 扁平字符串数组（带转义解码，元素级解析不整段 substring）。
List<String> _heapScanStrings(String text, int start, int end) {
  final out = <String>[];
  final buf = StringBuffer();
  var inStr = false;
  var esc = false;
  var hexLeft = 0;
  var hexVal = 0;
  for (var i = start; i < end && i < text.length; i++) {
    final c = text[i];
    if (hexLeft > 0) {
      final v = int.tryParse(c, radix: 16);
      if (v == null) {
        hexLeft = 0;
        continue;
      }
      hexVal = hexVal * 16 + v;
      hexLeft--;
      if (hexLeft == 0) buf.writeCharCode(hexVal);
      continue;
    }
    if (esc) {
      esc = false;
      switch (c) {
        case 'n':
          buf.write('\n');
        case 't':
          buf.write('\t');
        case 'r':
          buf.write('\r');
        case 'b':
          buf.write('\b');
        case 'f':
          buf.write('\f');
        case 'u':
          hexLeft = 4;
          hexVal = 0;
        default:
          buf.write(c);
      }
      continue;
    }
    if (inStr) {
      if (c == r'\') {
        esc = true;
      } else if (c == '"') {
        inStr = false;
        out.add(buf.toString());
        buf.clear();
      } else {
        buf.write(c);
      }
      continue;
    }
    if (c == '"') {
      inStr = true;
      buf.clear();
    }
  }
  return out;
}

/// 扫 nodes 扁平数字数组：按 node_fields 步长切字段，逐节点聚合。
void _heapScanNodes(
  String text,
  int start,
  int end, {
  required List<String> strings,
  required List<String> nodeFields,
  required List<String> typeNames,
  required Map<String, ({int count, int selfSize})> out,
}) {
  final typeIdx = nodeFields.indexOf('type');
  final nameIdx = nodeFields.indexOf('name');
  final sizeIdx = nodeFields.indexOf('self_size');
  final stride = nodeFields.isEmpty ? 1 : nodeFields.length;
  var field = 0;
  var curType = '';
  var curName = -1;
  var curSize = 0;
  var numBuf = StringBuffer();

  void flushField() {
    if (numBuf.isEmpty) return;
    final v = int.tryParse(numBuf.toString()) ?? 0;
    numBuf.clear();
    if (field == typeIdx) {
      curType = (v >= 0 && v < typeNames.length) ? typeNames[v] : '$v';
    } else if (field == nameIdx) {
      curName = v;
    } else if (field == sizeIdx) {
      curSize = v;
    }
    field++;
    if (field == stride) {
      // 节点收口：类名（string 型节点归并 'string'，名字索引越界退类型名）。
      final cls = curType == 'string'
          ? 'string'
          : (curName >= 0 &&
                    curName < strings.length &&
                    strings[curName].isNotEmpty
                ? strings[curName]
                : (curType.isEmpty ? '?' : curType));
      final prev = out[cls];
      out[cls] = (
        count: (prev?.count ?? 0) + 1,
        selfSize: (prev?.selfSize ?? 0) + curSize,
      );
      field = 0;
      curType = '';
      curName = -1;
      curSize = 0;
    }
  }

  for (var i = start; i < end && i < text.length; i++) {
    final c = text.codeUnitAt(i);
    if ((c >= 0x30 && c <= 0x39) || c == 0x2D) {
      numBuf.writeCharCode(c);
    } else {
      flushField();
    }
  }
  flushField();
}

/// G4 纯函数：对比两份聚合表，按 selfSize 增长降序（含新增/收缩）。
List<({String cls, int countDelta, int sizeDelta})> diffHeapSummariesForTest(
  Map<String, ({int count, int selfSize})> base,
  Map<String, ({int count, int selfSize})> current,
) {
  final rows = <({String cls, int countDelta, int sizeDelta})>[];
  for (final k in {...base.keys, ...current.keys}) {
    final b = base[k];
    final c = current[k];
    final cd = (c?.count ?? 0) - (b?.count ?? 0);
    final sd = (c?.selfSize ?? 0) - (b?.selfSize ?? 0);
    if (cd == 0 && sd == 0) continue;
    rows.add((cls: k, countDelta: cd, sizeDelta: sd));
  }
  rows.sort((a, b) => b.sizeDelta.compareTo(a.sizeDelta));
  return rows;
}
