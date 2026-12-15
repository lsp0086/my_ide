part of 'agent_browser_tools.dart';

/// G1/G4 诊断采集工具：代码覆盖率（Profiler+CSS 域）与堆内存快照对比
/// （HeapProfiler 域）。只读观测口径（无页面状态写入，任务书：G1/G4 只读），
/// 走只读通道；工具自身再过 blocked 门禁（与 _trace 同口径）。
extension AgentBrowserToolsDiag on AgentBrowserTools {
  /// G1：browser_coverage——JS/CSS 代码覆盖率。
  /// 复现路径：action=start → 页面操作 → action=stop，输出未执行函数清单
  /// （url+函数名+行区间）与未使用 CSS 规则汇总。来源
  /// https://chromedevtools.github.io/devtools-protocol/tot/Profiler/
  /// + https://playwright.dev/docs/api/class-coverage 。
  Future<AgentToolResult> _coverage(Map<String, dynamic> args) async {
    final action = '${args['action'] ?? ''}'.trim().toLowerCase();
    if (action != 'start' && action != 'stop') {
      return AgentToolResult(
        ok: false,
        output: 'browser_coverage 缺少/非法 action（start/stop）',
      );
    }
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    try {
      final msg = action == 'start'
          ? await service.coverageStart()
          : await service.coverageStop();
      return _untrusted('browser_coverage', msg);
    } catch (e) {
      return AgentToolResult(ok: false, output: '覆盖率采集失败：$e');
    }
  }

  /// G4：browser_heap_diff——堆内存快照对比。首次调用记基线，再次调用
  /// 采新快照输出增长 TopN（按类名聚合 selfSize/count，降序）；reset=true
  /// 清基线重新记录。来源
  /// https://chromedevtools.github.io/devtools-protocol/tot/HeapProfiler/ 。
  Future<AgentToolResult> _heapDiff(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    // topN 有界 1~20（任务书：对比输出有界 20 项），默认 20。
    final topN = ((args['topN'] as num?)?.toInt() ?? 20).clamp(1, 20);
    if (args['reset'] == true) {
      service.clearHeapBaseline();
      return _untrusted(
        'browser_heap_diff',
        '已清除堆快照基线（下次调用重新记录）',
      );
    }
    // B11：基线 URL 校验——同连接导航后基线与当前页不可比（伪差值）。
    if (service.heapBaseline != null &&
        service.heapBaselineUrl.isNotEmpty &&
        service.heapBaselineUrl != service.currentUrl) {
      final before = service.heapBaselineUrl;
      service.clearHeapBaseline();
      return _untrusted(
        'browser_heap_diff',
        '堆基线已失效（记录于 $before，当前页 ${service.currentUrl}）：'
        '跨页对比无意义，已清除基线，下次调用重新记录',
      );
    }
    try {
      final base = service.heapBaseline;
      // 中间可选 GC（任务书：两快照之间 HeapProfiler.collectGarbage，
      // 清临时对象噪声；基线未记录时无"中间"语义，跳过）。
      if (args['gc'] == true && base != null) {
        await service.heapCollectGarbage();
      }
      final summary = await service.heapSnapshotSummary();
      if (base == null) {
        service.setHeapBaseline(summary);
        service.heapBaselineUrl = service.currentUrl;
        var objects = 0;
        var size = 0;
        for (final e in summary.values) {
          objects += e.count;
          size += e.selfSize;
        }
        return _untrusted(
          'browser_heap_diff',
          '堆快照基线已记录：${summary.length} 类，对象 $objects 个，'
          'selfSize 合计 ${_fmtHeapBytes(size)}。'
          '执行页面操作后再次调用 browser_heap_diff 输出增长对比',
        );
      }
      final rows = diffHeapSummariesForTest(base, summary);
      // 对比后基线滚动到最新快照（下次对比以本次为基准）。
      service.setHeapBaseline(summary);
      service.heapBaselineUrl = service.currentUrl;
      if (rows.isEmpty) {
        return _untrusted('browser_heap_diff', '堆对比：无变化');
      }
      final take = rows.length > topN ? topN : rows.length;
      final buf = StringBuffer(
        '堆内存变化 Top$take（按 selfSize 增长降序，基线 ${base.length} 类'
        '→ 当前 ${summary.length} 类）：\n',
      );
      for (final r in rows.take(topN)) {
        buf.writeln(
          '- ${r.cls}：selfSize ${r.sizeDelta >= 0 ? '+' : ''}${_fmtHeapBytes(r.sizeDelta)}'
          '（${r.countDelta >= 0 ? '+' : ''}${r.countDelta} 对象）',
        );
      }
      return _untrusted('browser_heap_diff', buf.toString());
    } catch (e) {
      return AgentToolResult(ok: false, output: '堆快照采集失败：$e');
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
