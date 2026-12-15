part of 'browser_service.dart';

/// G1 代码覆盖率（JS/CSS）。
/// 来源 https://chromedevtools.github.io/devtools-protocol/tot/Profiler/
/// 与 https://chromedevtools.github.io/devtools-protocol/tot/CSS/；
/// 采集口径对标 Playwright coverage
/// https://playwright.dev/docs/api/class-coverage 。
extension BrowserServiceCoverage on BrowserService {
  /// 开启采集：Profiler 精确覆盖（callCount+detailed，产出每函数调用计数）
  /// + CSS 样式使用统计（startStyleSheetUsage，较新内核命令，不支持时
  /// 优雅降级只记提示，不阻断 JS 采集）。
  Future<String> coverageStart() async {
    _ensureAlive();
    await _ensureCdp();
    try {
      await _cdp!.send('Profiler.enable');
      await _cdp!.send('Profiler.startPreciseCoverage', {
        'callCount': true,
        'detailed': true,
      });
    } catch (e) {
      if (_isTransportError(e)) await _resetCdp();
      rethrow;
    }
    _coverageActive = true;
    _cssStyleSheetUrls.clear();
    _cssUsageUnsupported = false;
    var cssNote = '';
    try {
      await _cdp!.send('CSS.enable');
      await _cdp!.send('CSS.startStyleSheetUsage');
    } catch (e) {
      // 老内核不支持：优雅降级（错误口径与现有工具一致——透出原文供排查）。
      if (_isTransportError(e)) await _resetCdp();
      _cssUsageUnsupported = true;
      // 任务书口径：-32601（域/方法不存在）等内核不支持场景给出降级提示，
      // 不阻断 JS 采集（错误原文缀尾供排查）。
      cssNote = '（当前浏览器不支持 CSS 覆盖率，仅返回 JS 结果：$e）';
    }
    return 'JS/CSS 覆盖率采集中$cssNote（结束调用 action=stop）';
  }

  /// 结束采集并出报告：JS 取 takePreciseCoverage 汇总未执行函数清单
  /// （url+函数名+行区间，行号经 Debugger.getScriptSource 换算，取源失败
  /// 退回字节 offset）；CSS 取 stopStyleSheetUsage 未用规则按样式表聚合。
  Future<String> coverageStop() async {
    _ensureAlive();
    await _ensureCdp();
    final js = await _collectJsCoverage();
    if (_cssUsageUnsupported) {
      return '$js\n当前浏览器不支持 CSS 覆盖率，仅返回 JS 结果'
          '（内核无 CSS.startStyleSheetUsage），无 CSS 报告';
    }
    final css = await _collectCssUsage();
    return '$js$css';
  }

  /// JS 覆盖率汇总：未执行函数=该函数全部 range count==0（从未调用）。
  Future<String> _collectJsCoverage() async {
    List<Map<String, dynamic>> scripts;
    try {
      final r = await _cdp!.send('Profiler.takePreciseCoverage');
      scripts =
          (r['result'] as List?)
              ?.whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList() ??
          const [];
    } catch (e) {
      // B2：take 失败同样收尾（复位标志 + 尽力停域），不再残留采集中态。
      _coverageActive = false;
      try {
        await _cdp!.send('Profiler.stopPreciseCoverage');
      } catch (_) {}
      try {
        await _cdp!.send('Profiler.disable');
      } catch (_) {}
      if (_isTransportError(e)) await _resetCdp();
      rethrow;
    }
    // B2：stop/disable 任一失败不跳过复位（此前串行 await 抛错残留）。
    try {
      await _cdp!.send('Profiler.stopPreciseCoverage');
    } catch (_) {}
    try {
      await _cdp!.send('Profiler.disable');
    } catch (_) {}
    _coverageActive = false;
    if (scripts.isEmpty) {
      return 'JS 覆盖率：无数据（连接可能已复位或未采集到脚本）';
    }
    // 聚合未执行函数，按脚本分组（脚本数 ≤30、函数 ≤50 防刷屏）。
    final byScript = <String, List<({String name, int start, int end})>>{};
    // 输出键 → scriptId（同键首见为准，供取源换算行号）。
    final scriptIds = <String, String>{};
    for (final s in scripts) {
      final url = '${s['url'] ?? ''}';
      final sid = '${s['scriptId'] ?? ''}';
      final key = url.isNotEmpty
          ? url
          : (sid.isEmpty ? '（未知脚本）' : 'scriptId=$sid');
      if (sid.isNotEmpty && !scriptIds.containsKey(key)) {
        scriptIds[key] = sid;
      }
      final fns = s['functions'];
      if (fns is! List) continue;
      for (final f in fns.whereType<Map>()) {
        final ranges = f['ranges'];
        if (ranges is! List || ranges.isEmpty) continue;
        var called = false;
        for (final rg in ranges.whereType<Map>()) {
          if ((rg['count'] as num? ?? 0) > 0) {
            called = true;
            break;
          }
        }
        if (called) continue;
        final first = ranges.first;
        final entry = (
          name: '${f['functionName'] ?? ''}',
          start: (first['startOffset'] as num?)?.toInt() ?? 0,
          end: (first['endOffset'] as num?)?.toInt() ?? 0,
        );
        (byScript[key] ??= []).add(entry);
      }
    }
    if (byScript.isEmpty) return 'JS 覆盖率：无未执行函数';
    final flat = byScript.entries
        .expand((e) => e.value.map((f) => (url: e.key, fn: f)))
        .toList();
    const maxFns = 50;
    final lines = <String>[];
    var shown = 0;
    final sources = <String, String>{};
    for (final item in flat) {
      if (shown >= maxFns) break;
      shown++;
      // 行号换算：按 scriptId 取源（每脚本只取一次，失败退回 offset）。
      var where = 'offset ${item.fn.start}-${item.fn.end}';
      final sid = scriptIds[item.url];
      if (sid != null && sid.isNotEmpty) {
        var src = sources[sid];
        if (src == null) {
          src = await _scriptSource(sid);
          sources[sid] = src ?? '';
        }
        if (src != null && src.isNotEmpty) {
          where =
              'L${_offsetToLine(src, item.fn.start) + 1}-L${_offsetToLine(src, item.fn.end) + 1}';
        }
      }
      final name = item.fn.name.isEmpty ? '（匿名函数）' : item.fn.name;
      lines.add('- ${item.url} $name $where');
    }
    final more = flat.length > shown ? '（其余 ${flat.length - shown} 个略）' : '';
    return 'JS 覆盖率（未执行函数 ${flat.length} 个）${more.isEmpty ? '' : more}：\n${lines.join('\n')}';
  }

  /// 取脚本源（有界 2MB；失败返回 null 不阻断清单输出）。
  Future<String?> _scriptSource(String scriptId) async {
    try {
      try {
        await _cdp!.send('Debugger.enable');
      } catch (_) {}
      final r = await _cdp!.send('Debugger.getScriptSource', {
        'scriptId': scriptId,
      });
      final src = r['scriptSource'];
      if (src is! String) return null;
      return src.length > 2 * 1024 * 1024
          ? src.substring(0, 2 * 1024 * 1024)
          : src;
    } catch (_) {
      return null;
    }
  }

  /// 字节 offset → 0-based 行号（纯函数，测试可见钩子见 ForTest 同名）。
  static int _offsetToLine(String src, int offset) {
    if (offset <= 0) return 0;
    if (offset > src.length) offset = src.length;
    var line = 0;
    for (var i = 0; i < offset; i++) {
      if (src.codeUnitAt(i) == 0x0A) line++;
    }
    return line;
  }

  /// 测试可见：offset→行号换算（0-based）。
  static int coverageOffsetToLineForTest(String src, int offset) =>
      _offsetToLine(src, offset);

  /// CSS 样式使用统计汇总：未用规则按样式表聚合（url 取 styleSheetAdded
  /// 登记表，缺失退回 styleSheetId）。
  Future<String> _collectCssUsage() async {
    List<Map<String, dynamic>> rules;
    try {
      final r = await _cdp!.send('CSS.stopStyleSheetUsage');
      try {
        await _cdp!.send('CSS.disable');
      } catch (_) {}
      rules =
          (r['ruleUsage'] as List?)
              ?.whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList() ??
          const [];
    } catch (e) {
      try {
        await _cdp!.send('CSS.disable');
      } catch (_) {}
      if (_isTransportError(e)) await _resetCdp();
      return '\nCSS 覆盖率读取失败：$e';
    }
    if (rules.isEmpty) {
      return '\nCSS 覆盖率：无规则使用数据（可能未加载样式表或内核未产出统计）';
    }
    final total = <String, int>{};
    final unused = <String, int>{};
    final samples = <String, List<String>>{};
    for (final ru in rules) {
      final sid = '${ru['styleSheetId'] ?? ''}';
      if (sid.isEmpty) continue;
      total[sid] = (total[sid] ?? 0) + 1;
      if (ru['used'] == true) continue;
      unused[sid] = (unused[sid] ?? 0) + 1;
      final rg = ru['range'];
      if (rg is Map && (samples[sid]?.length ?? 0) < 5) {
        (samples[sid] ??= []).add(
          'L${((rg['startLine'] as num?)?.toInt() ?? 0) + 1}'
          'C${((rg['startColumn'] as num?)?.toInt() ?? 0) + 1}',
        );
      }
    }
    if (total.isEmpty) return '\nCSS 覆盖率：无规则使用数据';
    final buf = StringBuffer('\nCSS 覆盖率：\n');
    for (final sid in total.keys) {
      final url = _cssStyleSheetUrls[sid];
      final show = (url == null || url.isEmpty) ? 'styleSheetId=$sid' : url;
      final s = samples[sid];
      buf.writeln(
        '- $show 未使用 ${unused[sid] ?? 0}/${total[sid]} 条规则'
        '${(s == null || s.isEmpty) ? '' : '（如 ${s.join(', ')}）'}',
      );
    }
    return buf.toString();
  }
}
