part of 'browser_service.dart';

// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member

/// 实例方法（原类内主体）：存活守卫、健康探测、trace 收集、加载失败事件等。
extension BrowserServiceInstance on BrowserService {
  void _ensureAlive() {
    if (_disposed) throw StateError('浏览器服务已释放，请重建实例');
  }

  Future<void> setCpuThrottling(double rate) async {
    _ensureAlive();
    await _ensureCdp();
    await _cdp!.emulateCpuThrottling(rate);
  }

  /// B2/B3/B8 模拟增强：offline 断网、时区/语言覆盖、触屏模拟。
  /// 均走 CDP Emulation/Network 域；参数范围由工具层校验。

  Future<void> setOffline(bool offline) async {
    _ensureAlive();
    await _ensureCdp();
    await _cdp!.setOffline(offline);
    _offline = offline;
  }

  Future<void> setTimezoneOverride(String? timezoneId) async {
    _ensureAlive();
    await _ensureCdp();
    await _cdp!.setTimezoneOverride(timezoneId);
    _timezone = (timezoneId == null || timezoneId.isEmpty) ? null : timezoneId;
  }

  /// C1 测试钩子：注入 Tracing.dataCollected 事件体（params 同 CDP 口径）。
  /// A3-10：钩子与生产事件路径同口径加 _tracingEnabled 门——此前钩子直灌，
  /// traceEnd 之后的迟到注入会混进下次 trace 的事件缓冲（测试钩子即漏洞）。

  void traceCollectForTest(Map<String, dynamic> params) {
    if (!_tracingEnabled) return;
    _collectTraceEvents(params);
  }

  /// C1（测试可见）：Network.loadingFailed 直灌（默认上下文）。
  @visibleForTesting
  void loadingFailedForTest(Map<String, dynamic> params) {
    _onLoadingFailed(
      params,
      pageUrl: _currentUrl,
      sessionUrlKnown: false,
      client: _cdp,
      clientGen: _serviceGen,
    );
  }

  // ── C3 HTTP Basic 认证（Fetch 域按 origin 限定拦截）──────────────────

  Future<String> setDownloadDir(String path) async {
    _ensureAlive();
    final dir = path.trim();
    if (dir.isEmpty) throw StateError('下载目录不能为空');
    if (dir.length > 240) throw StateError('下载目录过长（>240）');
    final depth = p.split(dir).where((s) => s.isNotEmpty && s != '.').length;
    if (depth > 8) throw StateError('下载目录层级过深（>8）');
    // R3-B11：service 层同口径 zone 门禁（AgentBrowserTools 已知 root 时也拦，
    // 此处兜底防直调 service）；fail-closed：判定异常按拒绝。
    final dlRoot = workspaceRoot;
    if (dlRoot != null && dlRoot.isNotEmpty) {
      try {
        if (WorkspaceFs(rootPath: dlRoot).zoneOf(dir) != FsZone.inside) {
          throw StateError('下载目录命中工作区外/敏感路径，已拒绝：$dir');
        }
      } catch (e) {
        if (e is StateError) rethrow;
        throw StateError('下载目录校验失败，已拒绝：$dir');
      }
    }
    await _ensureCdp();
    try {
      Object? pageErr;
      try {
        await _cdp!.send('Page.setDownloadBehavior', {
          'behavior': 'allow',
          'downloadPath': dir,
          'eventsEnabled': true,
        });
      } catch (e) {
        pageErr = e;
      }
      if (pageErr != null) {
        // 回落 Browser 级（作用域宽，但老内核/跨 tab 兜底必须保留）。
        await _cdp!.send('Browser.setDownloadBehavior', {
          'behavior': 'allow',
          'downloadPath': dir,
          'eventsEnabled': true,
        });
      }
      // R6-03：Download域订阅——progress事件此前未enable，老内核无事件。
      // 失败吞掉退化为仅接管目录，progress记账按有事件口径。
      try {
        await _cdp!.send('Browser.enable');
      } catch (_) {}
      _downloadDir = dir;
      return 'download dir: $dir';
    } catch (e) {
      if (_isTransportError(e)) await _resetCdp();
      rethrow;
    }
  }

  // —— B6：请求路由/改写（Fetch 域 route/mock，对标 Playwright page.route） ——

  /// B6 路由规则（最多 32 条，超出拒绝最旧前的入队）：
  /// pattern 为 URL 通配（* 结尾或包含匹配子串）；action：
  /// fulfill=mock 响应 / abort=阻断 / headers=继续并追加请求头。

  /// B2-1 测试钩子：当前 ref 表只读视图。
  @visibleForTesting
  Map<String, String> snapshotRefsForTest() => Map.unmodifiable(_refIndex);

  /// B2-1 测试钩子：当前 ref 表的 DOM 签名。
  @visibleForTesting
  String snapshotRefSigForTest() => _refSig;

  /// B2-5 测试钩子：最近一次定位命中路径。
  @visibleForTesting
  String lastLocatorViaForTest() => _lastLocatorVia;

  /// B2-5：CSS 选择器失败时的兜底候选序列（纯函数，测试可见）。
  /// 1) 前缀形态（role=/text=/xpath）原样优先——调用方已显式指定策略；
  /// 2) tag 隐式 role（`#id`/`.class` 只作限定，取主干 tag 映射 role）；
  /// 3) id/class 标识符文本化（submit-order → text=submit-order →
  ///    text=submit order）。候选命一中即用，via 注明真实命中路径，
  ///    调用方不得假设"选择器命中"。

  Future<({double x, double y, String via})?> _pierceLocatorPoint(
    String selector,
  ) async {
    for (final spec in locatorFallbackCandidatesForTest(selector)) {
      try {
        final r = await _cdp!.evaluate(locatorPointJsForTest(spec));
        final pt = parseLocatorPointForTest(_unwrapEvaluateValue(r));
        if (pt != null) return pt;
      } catch (_) {}
    }
    return null;
  }

  // ── B2-7：network store → HAR 1.2 标准导出（纯读侧）─────────────────────

  /// B2-7 HAR 序列化纯函数（测试可见）：全量请求表 → HAR 1.2 log 结构
  /// （DevTools Export HAR 口径，https://developer.chrome.google.cn/docs/devtools/network/reference）。
  /// Chrome Network 面板 import 必需字段：log.version/creator/entries[]；
  /// entries[].request.url/method、response.status、startedDateTime、time 齐备
  /// 即可完整显示时序。逐阶段计时（dns/connect/ssl）本实现不采集，按 HAR
  /// 约定置 -1（DevTools 显示为不可用而非 0 误导）。
}

// ── D6：OpenHands 式浏览器录制回放（rrweb 事件落盘）─────────────────────
// browser_record start/stop 在工具层驱动本扩展的 start/end；产物为标准
// rrweb 事件数组（[{"type":4,...}, ...]），写到工作区
// `.my_ide/browser_replays/<spawnId>.json`，可被现有会话回放 HTML 的内置
// 加载器直接加载（文件选择/拖放，本地解析）。

/// 回放事件目录名（工作区 `.my_ide/` 下）。
const String browserReplaysDirName = 'browser_replays';

/// spawnId 文件名安全化（测试可见）：仅保留 [A-Za-z0-9._-]，防路径穿越；
/// 空/全非法回退到 `rec-<时间戳>`，连续点与首尾点/分隔符不保留。
String rrwebSanitizeSpawnIdForTest(String? raw, {int? nowMs}) {
  final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  final fallback = 'rec-$ts';
  var s = (raw ?? '').trim();
  if (s.isEmpty) return fallback;
  s = s.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  // 防路径穿越：连续点（..）不保留。
  s = s.replaceAll(RegExp(r'\.{2,}'), '_');
  s = s.replaceFirst(RegExp(r'^[._-]+'), '');
  s = s.replaceFirst(RegExp(r'[._-]+$'), '');
  if (s.isEmpty) return fallback;
  if (s.length > 80) s = s.substring(0, 80);
  return s;
}

/// D6 录制回放 start/end：rrweb 事件缓冲与落盘。start/end 幂等口径见各方法。
extension BrowserServiceReplay on BrowserService {
  /// D6 start：开始一段 rrweb 回放记录。
  ///
  /// 生成（或复用调用方给定的）spawnId，写入 rrweb Meta(type=4) 与
  /// Custom(type=5, tag=browser-replay-start) 初始事件并立即落盘到
  /// `.my_ide/browser_replays/<spawnId>.json`——即使未正常 end 也留有半截
  /// 产物（与帧录制 manifest 缺省同口径）。纯本地缓冲+落盘，不依赖 CDP/
  /// 页面连接；工作区未打开或目录命中区外时抛 StateError（由工具层兜底，
  /// 不阻断帧录制主流程）。
  Future<String> startBrowserReplay({String? spawnId}) async {
    _ensureAlive();
    final now = DateTime.now();
    final id = rrwebSanitizeSpawnIdForTest(
      spawnId,
      nowMs: now.millisecondsSinceEpoch,
    );
    // 重入：上一段未 end 又 start，重置缓冲（旧半截文件保留在磁盘）。
    _rrwebSpawnId = id;
    _rrwebStartedAt = now;
    _rrwebActive = true;
    _rrwebEvents
      ..clear()
      ..add(_rrwebMetaEvent(now))
      ..add(
        _rrwebCustomEvent(now, 'browser-replay-start', {
          'spawnId': id,
          'url': _currentUrl,
          'startedAt': now.toIso8601String(),
        }),
      );
    await _flushRrwebEvents();
    return id;
  }

  /// D6 end：结束当前回放记录——追加 Custom(type=5, browser-replay-end)
  /// 事件并把完整 rrweb 事件数组落盘。无进行中记录时返回 null（幂等，重复
  /// stop / dispose 竞态不报错）。成功返回回放文件绝对路径。
  Future<String?> endBrowserReplay() async {
    if (!_rrwebActive || _rrwebSpawnId == null) return null;
    final now = DateTime.now();
    final startedAt = _rrwebStartedAt;
    _rrwebEvents.add(
      _rrwebCustomEvent(now, 'browser-replay-end', {
        'spawnId': _rrwebSpawnId,
        'url': _currentUrl,
        if (startedAt != null)
          'durationMs': now.difference(startedAt).inMilliseconds,
      }),
    );
    final path = await _flushRrwebEvents();
    _rrwebActive = false;
    _rrwebSpawnId = null;
    _rrwebStartedAt = null;
    return path;
  }

  Map<String, dynamic> _rrwebMetaEvent(DateTime t) => {
    'type': 4,
    'timestamp': t.millisecondsSinceEpoch,
    'data': {
      'href': _currentUrl,
      // 视口尺寸未接 Emulation 指标，置 0；rrweb 仅作回放布局参考，加载器
      // 时间线不依赖这两个值。
      'width': 0,
      'height': 0,
    },
  };

  Map<String, dynamic> _rrwebCustomEvent(
    DateTime t,
    String tag,
    Map<String, dynamic> payload,
  ) => {
    'type': 5,
    'timestamp': t.millisecondsSinceEpoch,
    'data': {'tag': tag, 'payload': payload},
  };

  /// 回放文件目标：`.my_ide/browser_replays/<spawnId>.json`，写前 realpath
  /// 门禁（fail-closed，与 browser_record 工具层 / setDownloadDir 同口径）：
  /// 目录被预置为区外 symlink 时解析到区外，insideAnyRootReal 返回 false，
  /// 拒绝而非跟随写偏。
  Future<File> _rrwebTargetFile(String spawnId) async {
    final root = workspaceRoot;
    if (root == null || root.isEmpty) {
      throw StateError('未打开工作区，浏览器回放产物无法落盘（先打开项目）');
    }
    final dirPath = p.join(root, '.my_ide', browserReplaysDirName);
    if (!WorkspaceFs.insideAnyRootReal(dirPath, root)) {
      throw StateError(
        '回放目录命中工作区外/敏感路径，已拒绝（fail-closed）：$dirPath',
      );
    }
    final dir = Directory(dirPath);
    await dir.create(recursive: true);
    return File(p.join(dir.path, '$spawnId.json'));
  }

  Future<String> _flushRrwebEvents() async {
    final id = _rrwebSpawnId;
    if (id == null || !_rrwebActive) {
      throw StateError('无进行中的浏览器回放记录');
    }
    final file = await _rrwebTargetFile(id);
    final json = const JsonEncoder.withIndent('  ').convert(_rrwebEvents);
    await file.writeAsString(json, flush: true);
    return file.path;
  }
}
