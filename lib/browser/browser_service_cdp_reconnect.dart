part of 'browser_service.dart';

/// CDP 重连与守卫域：复位/重连重试/降级/Chrome 退出处理
extension _BrowserServiceCdpReconnectExt on BrowserService {
  /// CDP 断连后丢弃陈旧连接：此前 _cdp 非空即复用，浏览器崩溃/断连后
  /// 所有读操作永久失败（半死连接）。读路径失败即 reset 后重连重试一次。
  Future<void> _resetCdp() async {
    // C5：幂等闩——closeTarget(当前页) 主动 reset 与 targetDestroyed 事件
    // 分支的 unawaited reset 常在同一 tick 双发（事件在 closeTarget 返回前
    // 即到达），双 reset 双递增 _buildSeq 作废在途建连、重复 cancel/close
    // 订阅句柄。现并发/事件驱动的第二发共享同一复位 future，只做一次。
    final inFlight = _resetInFlight;
    if (inFlight != null) return inFlight;
    final op = _resetCdpInner();
    _resetInFlight = op;
    try {
      await op;
    } finally {
      if (identical(_resetInFlight, op)) _resetInFlight = null;
    }
  }

  Future<void> _resetCdpInner() async {
    // R1-14：心跳随连接复位停止（重建时由 _buildCdpLocked 重新启动）。
    _stopHeartbeat();
    // Round1：reset 同步复位 ack 在途计数——此前 stop 才清，重连后残留计数
    // 可误判满载丢帧（_attachScreencast 满载即 return 丢帧）。随同步前缀
    // 前移（先于首个 await），与原位置收敛语义一致（晚到 ack 有 >0 守卫）。
    _screencastAckInFlight = 0;
    // C3：连接复位即停用 Fetch 拦截并清凭据，防凭据跨页残留。
    // C6：复位路径跳过 _syncRouteInterception——连接即将弃用，向 dying
    // 会话补发 Fetch.enable 无谓且与在途新 build 抢时序（凭据清空不变）。
    try {
      await clearBasicAuth(syncRoutes: false);
    } catch (_) {}
    // R11R8-01：在途旧build作废——_resetCdp不碰_cdpBuilding占位，在途旧build
    // 在reset后仍会挂载覆盖新build。现建连意图世代+1，在途旧build在下一守卫点
    // 自清不挂载（后发起赢）。
    _buildSeq++;
    // R8-1：先停帧流再断连——此前只 cancel 本地订阅，不发
    // Page.stopScreencast，复用同进程重连时 Chrome 侧旧会话仍在推，
    // 与新订阅双流并存。尽力停服，失败不阻断复位。
    try {
      await _cdp?.send('Page.stopScreencast', null, const Duration(seconds: 3));
    } catch (_) {}
    try {
      await _cdpSub?.cancel();
    } catch (_) {}
    _cdpSub = null;
    // R9-02：帧流订阅同绑旧连接，reset 只清 _cdp 即留悬空订阅/旧 client，
    // 下次 _attachScreencast 经 identical 判换代重挂，但旧订阅未摘泄漏。
    try {
      await _screencastSub?.cancel();
    } catch (_) {}
    _screencastSub = null;
    _screencastClient = null;
    // C7：降帧档位基准同清——重连后由首次 startScreencast 重新定档。
    _screencastNthSent = null;
    try {
      await _cdp?.close();
    } catch (_) {}
    _cdp = null;
    // R11-2-C reset清请求映射：新连接requestId按target自增可与旧页碰撞，
    // 此前_requestUrls/_contextUrls残留，新页loadingFailed回查到旧页url串页。
    // _sessionUrls按target路由同样失效，一并清（下次attached重建）。
    _requestUrls.clear();
    _redirectChains.clear();
    // B14：reset 同清全量请求表（新连接 requestId 可碰撞，残留即串页）。
    requests.clear();
    // R-DOC-ATTR：reset 同清文档归因表。
    _docUrlByReq.clear();
    _requestUrlTombs.clear();
    _contextUrls.clear();
    _contextUrlGens.clear();
    _sessionUrls.clear();
    // 第6轮-C6：淘汰登记随连接复位一并清空（旧连接的会话谱系全部失效）。
    _evictedSessionUrls.clear();
    // C7：子会话 frameId 映射与 _sessionUrls 同生命周期——旧连接的
    // sessionId 随旧 client 失效，残留映射会让新连接同号 sid 误用旧
    // 帧定位（跨连接 eval/click 路由错帧）。
    _sessionFrames.clear();
    // Round：reset 同清在途弹窗信封与「下一弹窗先占」登记——弹窗 sid 归属
    // 旧连接（Chrome 侧已随断连释放），残留会让 dialogAccept 把决策路由到
    // 旧会话信封（no dialog 误报已处理），登记也会被下一连接的无关注册误
    // 消费。与 _sessionUrls/_sessionFrames 同处清理（其余语义不变）。
    _pendingDialogSids.clear();
    _pendingDialogDecision = null;
    // S3-9：reset 同清在途/extraInfo 归因表——新连接 requestId 可与旧页
    // 碰撞，残留即错误归因串页（与 R11-2-C 同口径补齐两表）。
    _inflightRequests.clear();
    _extraInfoByReq.clear();
    // A6：Fetch 拦截去重表随连接复位清空——两表键为 requestId，重连后
    // Chrome 侧 requestId 重新从 1 自增可与旧页碰撞：_pausedHandledRequestIds
    // 残留使重连后同号请求的 requestPaused 被当"已受理"跳过，页面永久
    // paused 挂死；_interceptionDeadRequestIds 残留使迟到暂停被误跳过。
    // （表注释口径"连接复位随代清空"此前未落实到 reset，此处补齐。）
    _pausedHandledRequestIds.clear();
    _interceptionDeadRequestIds.clear();
    // G-B1/G-B5：子会话 Fetch 拦截登记与下载文件名归因随连接失效清空。
    _sessionsFetchEnabled.clear();
    _downloadFileNames.clear();
    // C6：WS 帧计数表随连接失效清空——旧连接 requestId 可碰撞，残留使
    // 新页 webSocketClosed 汇总到旧页计数（串页归因）。
    _wsFrames.clear();
    // GB1：initScript 注册去重快照随连接失效——新连接必重新下发（Page 域
    // 状态归零），旧 identifier 归属旧连接不得跨连复用（换脚本误删新脚本）。
    _initScriptRegisteredOn = null;
    _initScriptRegisteredSrc = '';
    _initScriptRegisteredBinding = '';
    _initScriptIdentifier = '';
    // GB5：dragIntercepted 载荷随连接失效清空（真实拖拽状态属旧连接）。
    _interceptedDragData = null;
    // G1：覆盖率采集态随连接失效（Profiler 域状态归零，stop 将报无数据）。
    _coverageActive = false;
    _cssStyleSheetUrls.clear();
    // G2：SW 版本去重表随连接失效（versionId 归属旧连接）。
    _swVersionStatus.clear();
    // G4：堆快照基线随连接失效——跨进程堆对比无意义，残留即伪差值。
    _heapBaseline = null;
    // A3-9：reset 同步清待定 abort 表并取消 flush 计时器——此前只清 12 张
    // 归因表漏这两项，reset 后迟到 flush 把旧连接的失败条目写进新页
    // networkFailures（串页归因）。
    _abortedFlushTimer?.cancel();
    _abortedFlushTimer = null;
    _pendingAbortedFailures.clear();
    _lastMainFrameNavSeq = 0;
    // R20-C7：bfcache 待定恢复标记随连接失效清空——旧连接挂起的待定
    // URL 残留时，新连接导航到同址会把 half 洗白为 loaded（恢复归属
    // 旧连接，跨连接无效）。
    _bfcachePendingUrl = '';
    // R-CTX-CLEAR：reset 同清 contextId 存活表（与 clearPageBuffers 对齐）。
    _ctxUniqueById.clear();
    _ctxFrameById.clear();
    // B4：插入序登记随连接复位一并清空（与存活表对齐）。
    _ctxIdsInOrder.clear();
    // R5-2：reset 后收敛通道归因——此前 _lastVia 仍为 cdp，status().connected
    // 仍 true 报 ready/degraded 而非 blocked，错误通道下漏修复提示。
    // R6-T1：未开过内嵌不谎报embedded——hasEmbedded含Noop占位，
    // 默认构造即true致via:embedded。现只有真内嵌才报embedded，否则none。
    if (_lastVia == 'cdp') {
      final e = _embedded;
      _lastVia = (e != null && e is! NoopEmbeddedView) ? 'embedded' : 'none';
    }
    // R-SIM-RESET：连接复位/进程崩溃重启后清 Emulation 模拟状态——
    // 新进程里 geolocation/viewport/UA override 实际已失效，
    // status() 此前仍透出字段谎报模拟生效，模型按失真状态做后续判断。
    _geolocation = null;
    _viewport = null;
    _userAgentOverride = null;
    // G-B8/G-B13：末帧缓存与焦点模拟标记随连接复位清空——旧连接残帧不得
    // 冒充新页兜底数据；焦点模拟每连接重发一次。
    _lastScreencastFrame = null;
    // C3/C11：帧流单槽与在途合并帧同随连接复位清空——旧连接的末帧不得
    // 补发给新连接的新订阅者，迟到的合并 flush 不得投递旧帧。
    _latestFrameSlot = null;
    _frameDeliveryData = null;
    _focusEmulationActive = false;
    // C1：B2/B3/B8/B6/B7 的断网/时区/语言/触屏模拟与性能/trace 采集标记
    // 同属连接级状态——R-SIM-RESET 只清了定位/视口/UA 三项，重连后
    // offline/timezone/locale/touchEnabled 残留令 status/getter 谎报离线
    // 与触屏生效，performanceEnabled/tracingEnabled 残留则让
    // performanceMetrics/traceStart 跳过 Performance.enable/Tracing.start
    // 直接取数失败（Chrome 侧重连后采集域确已停）。一并复位，trace 事件
    // 缓冲同步清掉（旧连接的数据Collected 不得混入下次采集）。
    _offline = false;
    _timezone = null;
    _locale = null;
    _touchEnabled = false;
    _performanceEnabled = false;
    _tracingEnabled = false;
    _traceEvents.clear();
    _tracingBytes = 0;
    _tracingTruncated = false;
    // G-B6：流式 trace 等待随连接复位清掉（旧连接的 tracingComplete 不再消费）。
    _traceStreaming = false;
    _traceStreamHandleReady = null;
    // C15：本地（非 external）连接复位即清下载接管目录——
    // Page.setDownloadBehavior 是连接级状态，进程重启/重连后旧目录不再
    // 生效，残留会让下载完成事件按旧目录拼绝对路径误导排查。external
    // 端点保持用户显式设置语义不动。
    if (_externalHttp == null) {
      _downloadDir = '';
    }
  }

  /// C6：重连降级统一标记——load 超时/导航抛错两分支同口径：via 收敛为
  /// none（R2-B1 语义，下次读经 _ensureCdp 重验）+ _lastLoaded=false
  /// （半成品，status 透出 half 而非 ready）+ 一条 warn 供排查。
  void _markReconnectDegraded(String reason) {
    console.pushText(
      'warn',
      reason,
      url: _currentUrl.isEmpty ? null : _currentUrl,
    );
    _lastVia = 'none';
    _lastLoaded = false;
  }

  /// C13：重连后对账——复用进程/外部端点的连接重建后，Chrome 侧页面可能与
  /// 本地 _currentUrl 认知漂移（target 崩溃重启、外部浏览器切了标签页）。
  /// 放行读操作前先对账：Page.getFrameTree 取主帧 URL 骨架 +
  /// Runtime.evaluate('location.href') 取运行态 URL，两者与本地认知比对，
  /// 不一致即同步 _currentUrl 并留一条 nav 痕迹（不得拿着错 URL 的读）。
  /// 口径来源 Selenium DevTools 会话重建后的帧树/URL 校验
  /// （https://github.com/SeleniumHQ/selenium/blob/trunk/java/src/org/openqa/selenium/devtools/DevTools.java ）。
  /// 对账命令失败（老内核无 Page.getFrameTree/传输错）不阻断建连：
  /// 留旧认知，下次读路径经 _ensureCdp 复检自愈。
  Future<void> _reconcileReconnectedPage(CdpClient client) async {
    String treeUrl = '';
    try {
      final tree = await client.send(
        'Page.getFrameTree',
        null,
        const Duration(seconds: 5),
      );
      final frame = ((tree['frameTree'] as Map?) ?? const {})['frame'];
      if (frame is Map) {
        treeUrl = '${frame['url'] ?? ''}';
        // C6：对账即主动登记主帧 frameId——重连后未收到主帧 frameNavigated
        // 的空窗内，同源 iframe hash/pushState（只有 frameId 无 parentId）
        // 的 navigatedWithinDocument 无约束放行会污染 _targetUrl/_currentUrl。
        client.registerMainFrameId('${frame['id'] ?? ''}');
      }
    } catch (_) {}
    String liveUrl = '';
    try {
      // C3：对账 evaluate 显式短预算（getFrameTree 同口径 5s）——默认 20s
      // 同步 await 在 _buildCdpLocked 内计入 ensure 的 30s 总阀，忙页读
      // 路径被这条活活吃掉大半预算，最终谎报"CDP 建连超时(30s)"。
      final r = await client.evaluate(
        'location.href',
        cdpTimeout: const Duration(seconds: 4),
      );
      liveUrl = _unwrapEvaluateValue(r).trim();
    } catch (_) {}
    final actual = liveUrl.isNotEmpty ? liveUrl : treeUrl;
    if (actual.isEmpty || actual == _currentUrl) return;
    // 同文档 hash 变化不算漂移：仅同步不刷缓冲（同文档导航不刷新证据）。
    final before = _currentUrl;
    _currentUrl = actual;
    // 本轮修复：对账同步同样过门禁——此前无条件信任重连后取到的 URL，
    // file/私网/元数据地址会被同步进 _currentUrl 且旧页缓冲不清，后续
    // read/screenshot 直接把脏页内容当本页证据输出。复用 _handleMainNavUrl
    // （nav_events.dart）的门禁口径：非 http(s)/私网/# 私网判定即同步真址
    // 并置 _urlBlocked（D1 同口径），拒绝即留痕返回，不再清缓冲洗白。
    if (actual == 'about:blank') {
      // A3-5：主帧 about:blank 豁免（与 _handleMainNavUrl/open 同口径）——
      // blank 页无门禁风险，过门禁会被判 blocked 连累后续 read/wait。
      console.pushText('nav', '重连后对账：页面 URL 与本地认知不一致，已同步（$before → $actual）');
      return;
    }
    final gate = await gateUrl(actual);
    if (gate != null) {
      _urlBlocked = true;
      console.pushText(
        'pageError',
        '重连后对账：页面 URL 被门禁拒绝，已同步真址并标注blocked：$gate',
        url: actual,
      );
      return;
    }
    _urlBlocked = false;
    // 本轮修复：放行同步后清当页缓冲——沿用 _clearPageBuffersKeepFrom 的
    // 全局序号分界口径（只清发起前旧条，保留门禁/对账窗口内新证据），
    // 与 _handleMainNavUrl 落地成功分支同口径；同文档 hash 变化（仅
    // fragment 不同）不刷缓冲（同文档导航不刷新证据）。
    if (!_reconcileSameDocument(before, actual)) {
      _clearPageBuffersKeepFrom(
        console.nextSeq,
        networkFailures.nextSeq,
        requests.nextSeq,
      );
    }
    console.pushText('nav', '重连后对账：页面 URL 与本地认知不一致，已同步（$before → $actual）');
  }

  /// 本轮修复：同文档判定（仅 fragment 不同即 hash/同文档导航）——对账同步
  /// 遇同文档变化只同步 _currentUrl 不清缓冲，与 R3-B3 的 hash 口径一致。
  bool _reconcileSameDocument(String a, String b) {
    if (a == b) return true;
    String stripFrag(String u) {
      final i = u.indexOf('#');
      return i < 0 ? u : u.substring(0, i);
    }

    return stripFrag(a) == stripFrag(b);
  }

  /// Chrome 进程整体丢弃：connect/enable 失败后不保留死进程句柄。
  Future<void> _disposeChrome() async {
    final c = _chrome;
    _chrome = null;
    try {
      await c?.dispose();
    } catch (_) {}
  }

  void _onChromeExited(ChromeSession? session, int code, int exitGen) {
    if (_disposed || exitGen != _serviceGen) return;
    if (session != null && !identical(_chrome, session)) return;
    _lastHealthyPingAt = null;
    // D9：进程退出即结算挂起的文件选择器回填——此前 completer 悬挂到
    // click 侧 5s 超时，输出误导性"未触发"文案。消费即清（同
    // _onFileChooserOpened 口径），未完成才补结算。
    final chooser = _pendingChooserCompleter;
    _pendingChooserCompleter = null;
    if (chooser != null && !chooser.isCompleted) {
      chooser.complete('回填失败：CDP 已断开');
    }
    // D9：进程级重启后清缓存 target——旧 target id 随进程消亡，残留即
    // listTargets 输出死 target（switchTarget 选中必报"已关闭"）。
    _discoveredTargets.clear();
    // C15：进程级重启后清 target→browserContext 归属表——旧上下文随进程
    // 消亡，残留即 listTargets 对死 target 误标 ctx（独立上下文）。
    _contextByTarget.clear();
    // B7：WS 帧计数随进程退出清空（旧 requestId 不会再来帧事件）。
    _wsFrames.clear();
    // C17：进程退出即清帧流 wanted 与超时定时器并补终态帧——此前不清，
    // wanted 残留 + 定时器等满，renderingState 最长 30s 仍报 starting
    // （崩溃后 UI 无谓转圈）。
    _screencastWanted = false;
    _screencastWantedAt = null;
    _screencastWantedTimer?.cancel();
    _screencastWantedTimer = null;
    _pushScreencastTerminalFrame();
    console.pushText(
      'pageError',
      'Chrome 进程已退出（code=$code），CDP 连接已复位，请重新 browser_open',
      url: _currentUrl.isEmpty ? null : _currentUrl,
    );
    final dying = _cdp;
    _cdp = null;
    if (dying != null) {
      unawaited(() async {
        try {
          await dying.close();
        } catch (_) {}
      }());
    }
    // C1：崩溃会话快照——_resetCdp 多 await（秒级）期间并发读可经
    // _ensureCdpInner 认领 launch 新 Chrome 并赋值 _chrome；旧 reset 续体
    // 若无条件 _disposeChrome 会把新进程当崩溃进程一起杀掉。现捕获崩溃时
    // 的 ChromeSession，回收前校验 _chrome 仍是该会话本尊才执行。
    final crashed = session ?? _chrome;
    unawaited(() async {
      await _resetCdp();
      // 崩溃进程句柄与 userDir 一并回收（R4-T2 口径），下次建连重新 launch。
      // C1：世代校验——_chrome 已被并发建连换成新会话即不回收。
      if (crashed != null && identical(_chrome, crashed)) {
        await _disposeChrome();
      }
    }());
  }

  /// 只读路径重试：renderedText/snapshot/reload 无副作用，传输错可重连重试一次。
  /// click/fill/evaluate 有副作用不得走此通道（已各自改为仅 reset 后抛错），
  /// 避免首发已执行但响应丢包即双执行。
  Future<T> _withCdpRetry<T>(Future<T> Function() fn) async {
    // R3-D1：dispose后禁复活——在途重试此前无守卫，dispose后仍launch。
    _ensureAlive();
    try {
      return await fn();
    } catch (e) {
      // 仅传输层错误重连重试：JS 业务异常（页面 JS 异常/空文档）重试
      // 会把有副作用的 eval 执行两次，必须直接透出。
      // 宽泛子串收紧：'Connection'/'Socket' 页面 JS 文本亦可命中，
      // 误判即副作用双执行。仅认 CDP/传输层前缀。
      if (!_isTransportError(e)) rethrow;
      await _resetCdp();
      await _ensureCdp();
      return fn();
    }
  }

  Future<void> _ensureCdp() async {
    // R4-建连总阀：此前_ensureCdp无存活守卫，dispose后任一读/写入口
    // 仍可经此新建Chrome复活（_serviceGen仅防在途，不防新起）。
    // 现新起建连一律先验，renderedText/snapshot/evaluate等直连路径同收敛。
    _ensureAlive();
    // R1-B1：总超时30s——此前单循环互斥无超时，ping5s+launch20s串行
    // 可卡25s+，并发全排队等_cdpBuilding。现整体限时，超时抛错由
    // open/reload按需再试，不永久排队。
    // E3：30s 预算只覆盖"连接可用"（launch/connect/enable/事件挂载）；
    // 全新 launch 的重连导航（恢复 _currentUrl）不占预算——在预算外等待
    // 收敛（导航自带 load 超时与降级标记），慢机慢页不再被总阀误判
    // "建连超时"谎报失败。
    await _ensureCdpInner().timeout(
      const Duration(seconds: 30),
      onTimeout: () {
        // C4：总阀超时须同时作废挂起的建连占位——认领方对
        // _buildCdpLocked 的 await 被 .timeout 抛弃后，其 finally 只在
        // 被弃计算真正完成后才跑，挂起的 build 永不释放 _cdpBuilding：
        // 此后每次 _ensureCdp 都排在死 future 上、各自 30s 后报错，
        // 浏览器连接永久楔死直至 reset/dispose。这里清占位 + 建连意图
        // 世代+1（挂起 build 的后续守卫点凭世代自清，不再挂载复活），
        // 下一次读路径可重新认领建连。仅动建连态，不碰已活连接
        // （building 非空即本轮 _cdp 为空/失活，无活连接可误伤）。
        final stuck = _cdpBuilding;
        if (stuck != null) {
          _cdpBuilding = null;
          _buildSeq++;
        }
        throw StateError('CDP 建连超时（30s），请重试');
      },
    );
    // E3：预算外等在途重连导航收敛（多为已完成 future；导航失败/超时
    // 已降级标记为 false，不外抛阻断读路径）。
    final nav = _reconnectNavFuture;
    if (nav != null) {
      try {
        await nav;
      } catch (_) {}
    }
  }

  Future<void> _ensureCdpInner() async {
    // 真互斥：check-then-set 之间无 await 窗口，claim 同步完成。
    // 此前两段 while+ping 之间各有 await（ping/reset），双并发可同时越过
    // 空位检查各起一个 _buildCdpLocked，双 launch 泄漏其一。
    // 改为单循环：每次 await 后都 continue 重检 _cdpBuilding，
    // 占位声明与检查之间无 await，原子认领。
    // R2-BR7：每次await后复检dispose——dispose中途在途循环下一轮
    // 新建_buildCdpLocked即复活新进程。现复检后直接抛错退出。
    while (true) {
      _ensureAlive();
      final building = _cdpBuilding;
      if (building != null) {
        try {
          await building;
        } catch (_) {}
        continue;
      }
      if (_cdp != null) {
        // 健康 ping 节流：10s 内复用上次健康结论，避免只读 6 件套
        // 每次调用都 evaluate('1',5s) 串行放大延迟。
        final lastPing = _lastHealthyPingAt;
        if (lastPing != null &&
            DateTime.now().difference(lastPing) < const Duration(seconds: 10)) {
          return;
        }
        // C2/C4：健康探测走单飞原语 _probeHealth（与心跳共用同一在途
        // future，同 tick 只发一条）——探测失败时 _probeHealth 的 finally
        // 已先清 _healthPingInFlight 再抛错，此处慢速 _resetCdp 期间
        // 并发调用者不再自旋（C4）。
        try {
          await _probeHealth(BrowserService.healthProbeTimeoutForTest);
          return;
        } on TimeoutException {
          // A9：忙页 evaluate 超时不下结论（与心跳"忙页不下结论"同口径）
          // ——整页 JS 忙/慢只是 evaluate 挤不进去，socket 仍健康；整连接
          // 复位反而清空归因表、打断在途请求归因并重建进程。仅清健康节流
          // 缓存（本次无结论），下次调用再探测；socket 级错误才走下方复位。
          _lastHealthyPingAt = null;
          return;
        } catch (_) {
          _lastHealthyPingAt = null;
          await _resetCdp();
          continue;
        }
      }
      // _cdp 为空且无在途建连：同步认领，后来者只能看到非空 _cdpBuilding。
      final next = _buildCdpLocked();
      _cdpBuilding = next;
      try {
        await next;
      } finally {
        if (identical(_cdpBuilding, next)) _cdpBuilding = null;
      }
      if (_cdp != null) return;
      // 建连失败（_build 内已清死进程/半死连接）：直接透出，不静默循环重试
      // 掩盖真实错误，调用方 open/reload 按需再试。
      throw StateError('CDP 建连失败');
    }
  }
}
