part of 'browser_service.dart';

/// 请求暂停/WS帧/网络条件/UA
extension BrowserServiceNetwork on BrowserService {
  /// G2-5 网络节流模拟（CDP Network.emulateNetworkConditions，offline=false；
  /// 来源 chrome-devtools-mcp emulate_network 口径）。downloadKbps/uploadKbps
  /// 为 KB/s（CDP 吞吐单位 bytes/s，×1024 换算），全部缺省（null）即恢复
  /// 默认（发 -1/-1/0 清除口径，见 CdpClient.emulateNetwork）。参数范围由
  /// 工具层校验，service 层只做 dispose 守卫+透传。
  Future<void> emulateNetworkConditions({
    double? downloadKbps,
    double? uploadKbps,
    int? latencyMs,
  }) async {
    _ensureAlive();
    // C10：负值显式拒绝（与 setViewport 同口径）——负 kbps ×1024 后在
    // chrome_cdp_emulate 里被 `<0` 判定为 -1（"不节流"）静默吞掉，调用方
    // 以为节流已生效；负延迟同样无意义直发。工具层漏传的负值在此显错。
    if (downloadKbps != null && downloadKbps < 0) {
      throw StateError('downloadKbps 不能为负：$downloadKbps');
    }
    if (uploadKbps != null && uploadKbps < 0) {
      throw StateError('uploadKbps 不能为负：$uploadKbps');
    }
    if (latencyMs != null && latencyMs < 0) {
      throw StateError('latencyMs 不能为负：$latencyMs');
    }
    await _ensureCdp();
    await _cdp!.emulateNetwork(
      downloadThroughput: downloadKbps == null ? null : downloadKbps * 1024,
      uploadThroughput: uploadKbps == null ? null : uploadKbps * 1024,
      latencyMs: latencyMs,
    );
  }

  /// R4-11 UA 覆盖（Emulation.setUserAgentOverride，
  /// 来源 https://chromedevtools.github.io/devtools-protocol/tot/Emulation/#method-setUserAgentOverride）。
  /// 与 Network.setUserAgentOverride 二选一走 Emulation（页面 UA 含 viewport 联动）。
  Future<void> setUserAgent(String userAgent) async {
    _ensureAlive();
    final ua = userAgent.trim();
    if (ua.isEmpty) throw StateError('UA 不能为空');
    if (ua.length > 500) throw StateError('UA 过长（>500）');
    await _ensureCdp();
    await _cdp!.send('Emulation.setUserAgentOverride', {'userAgent': ua});
    _userAgentOverride = ua.length > 80 ? '${ua.substring(0, 80)}…' : ua;
  }

  /// Fetch.requestPaused 处理：patterns 只拦目标 origin 的请求，
  /// 一律放行（本功能只做凭据回填，不改写请求），否则页面加载挂死。
  /// Fetch.requestPaused 处理：B6 路由规则优先（abort/fulfill/headers），
  /// 未命中一律放行防加载挂死（auth 挑战走 authRequired 分支）。
  /// sendOverride 供单测注入 recorder（与 _onDialogOpening 同口径）。
  /// 20l（对齐 puppeteer 25.16/25.17 拦截修复）：respond/fail 经事件信封
  /// sessionId 透传到发起 pause 的同一 session（flatten 子会话口径，
  /// #15605）；同段暂停重复投递与终态后的迟到暂停跳过回应（防 Unknown
  /// interceptionId 报错风暴，#15576/#15644，状态见主类两表注释）。
  void _onRequestPaused(
    Map<String, dynamic> e, [
    void Function(
      String method,
      Map<String, dynamic>? params,
      String sessionId,
    )?
    sendOverride,
  ]) {
    final params = (e['params'] as Map?) ?? const {};
    final requestId = '${params['requestId'] ?? ''}';
    if (requestId.isEmpty) return;
    // 20l (3)：loadingFailed 先于 requestPaused——请求已终态，Chrome 已释放
    // 拦截，迟到暂停不再 respond（consume-once：同 id 后续新段不受影响）。
    if (_interceptionDeadRequestIds.remove(requestId)) return;
    // 20l (2)：同段暂停重复投递（重放/enable 重启）只回应一次——二次
    // continueRequest/fulfillRequest 必报 Unknown interceptionId。
    if (_pausedHandledRequestIds.contains(requestId)) return;
    _markPauseHandled(requestId);
    // A3-12：sessionId 透传（同 _onAuthRequired 口径）。
    final sid = '${e['sessionId'] ?? ''}';
    void sendViaCdp(String m, Map<String, dynamic>? ps, String s) {
      final cdp = _cdp;
      if (cdp == null) return;
      unawaited(() async {
        try {
          await cdp.send(
            m,
            ps,
            const Duration(seconds: 5),
            s.isEmpty ? null : s,
          );
        } catch (e) {
          // Round：pause 回应失败必须可观测——此前 catch(_){} 静默吞错，
          // Fetch.continueRequest 失败（Unknown interceptionId/连接已断）
          // 时页面请求永久 paused 挂死，console/日志零痕迹难排查。与
          // _onDialogOpening 的 dismiss 失败留痕同口径：console + AppLogger。
          try {
            AppLogger.instance.error(
              'browser.requestPaused',
              'Fetch 暂停回应失败（$m），该请求可能保持 paused',
              '$e',
            );
          } catch (_) {}
          try {
            console.pushText(
              'pageError',
              'Fetch 暂停回应失败：$m（$e），该请求可能保持暂停',
              url: _currentUrl.isEmpty ? null : _currentUrl,
            );
          } catch (_) {}
        }
      }());
    }

    final send = sendOverride ?? sendViaCdp;
    // B6：路由规则优先（abort/fulfill/headers），未命中一律放行防挂死。
    if (_routes.isNotEmpty) {
      try {
        final request = (params['request'] as Map?) ?? const {};
        final rule = matchRouteForTest(_routes, '${request['url'] ?? ''}');
        // G-B7：命中计数（route list 透出；纯内存自增，不抛错）。
        if (rule != null) rule.hits++;
        final decision = routeDecisionForTest(_routes, {
          'requestId': requestId,
          'url': '${request['url'] ?? ''}',
        });
        // E4：大 body mock 走流式分块装配（IO 分块写/读 + 整传降级），
        // 小块/非 fulfill 维持原整传路径不回归。
        final streamedBody = decision['method'] == 'Fetch.fulfillRequest'
            ? '${(decision['params'] as Map)['body'] ?? ''}'
            : '';
        if (streamedBody.isNotEmpty &&
            routeMockShouldStreamForTest(streamedBody)) {
          unawaited(
            fulfillMockBodyStreamedForTest(
              requestId: requestId,
              base64: streamedBody,
              decisionParams: (Map<String, dynamic>.from(
                decision['params'] as Map,
              ))..remove('body'),
              // 经既有 send 通道（含 pause 回应失败的 console/日志留痕），
              // 测试注入的 sendOverride 同样覆盖流式路径。
              send: (m, ps) async => send(m, ps, sid),
            ),
          );
          return;
        }
        send(
          decision['method'] as String,
          (decision['params'] as Map).cast<String, dynamic>(),
          sid,
        );
        return;
      } catch (e, st) {
        // C4：路由决策异常不得挂死请求——坏规则（类型不符/结构畸形）此前
        // 让该请求永远 pending（既不放行也不 abort）。兜底放行并留痕。
        try {
          AppLogger.instance.error(
            'browser.routeDecision',
            'Fetch.requestPaused 路由决策失败，已兜底放行',
            '$e\n$st',
          );
        } catch (_) {}
      }
    }
    send('Fetch.continueRequest', {'requestId': requestId}, sid);
  }

  /// 20l（测试可见）：登记"本段暂停已受理"（有界 200，FIFO 逐出）。
  @visibleForTesting
  void markPauseHandledForTest(String requestId) =>
      _markPauseHandled(requestId);

  void _markPauseHandled(String requestId) {
    if (requestId.isEmpty) return;
    if (_pausedHandledRequestIds.length >=
        BrowserService._maxInterceptionTracked) {
      _pausedHandledRequestIds.remove(_pausedHandledRequestIds.first);
    }
    _pausedHandledRequestIds.add(requestId);
  }

  /// 20l：登记请求终态（loadingFailed）——迟到的 requestPaused 跳过回应。
  void _markInterceptionDead(String requestId) {
    if (requestId.isEmpty) return;
    if (_interceptionDeadRequestIds.length >=
        BrowserService._maxInterceptionTracked) {
      _interceptionDeadRequestIds.remove(_interceptionDeadRequestIds.first);
    }
    _interceptionDeadRequestIds.add(requestId);
  }

  /// B7：WS 生命周期/帧记账（自 handleCdpEvent 分支提取，单测可直灌）。
  /// created 登记请求表+console；帧按 requestId 计数（逐帧记账会刷屏，
  /// payloadData 仅样本非全量），closed 时汇总输出一次（收/发帧数+字节≈）。
  /// 补齐 round-1 仅 frameError/handshake 的缺口（Playwright/Puppeteer 均
  /// 观测 WS 帧维度）。来源
  /// https://chromedevtools.github.io/devtools-protocol/tot/Network/#event-webSocketCreated 。
  void _onWebSocketEvent(
    String method,
    Map<String, dynamic> params,
    String pageUrl,
  ) {
    try {
      final wsId = '${params['requestId'] ?? ''}';
      final wsUrl = '${params['url'] ?? ''}';
      if (method == 'Network.webSocketCreated') {
        if (wsId.isNotEmpty && wsUrl.isNotEmpty) {
          requests.add(wsId, wsUrl, resourceType: 'WebSocket');
        }
        console.pushText(
          'nav',
          '[ws] 已连接 ${wsUrl.isEmpty ? wsId : wsUrl}',
          url: pageUrl.isEmpty ? null : pageUrl,
        );
      } else if (wsId.isNotEmpty) {
        if (method == 'Network.webSocketClosed') {
          final st = _wsFrames.remove(wsId);
          if (st != null) {
            console.pushText(
              'nav',
              '[ws] 已关闭 ${st.url.isEmpty ? wsId : st.url}'
                  '（收 ${st.recv} 帧 / 发 ${st.sent} 帧 / ${st.bytes} 字节）',
              url: pageUrl.isEmpty ? null : pageUrl,
            );
          }
        } else {
          // C6：上限淘汰——closed 丢失/迟到的长连接 requestId 永不摘除，
          // 表此前无界增长。新 wsId 且表满即淘汰最旧条目（Map 字面量保
          // 插入序，keys.first 即最旧；closed 汇总丢失可接受）。
          if (!_wsFrames.containsKey(wsId) &&
              _wsFrames.length >= BrowserService._maxWsFrames) {
            _wsFrames.remove(_wsFrames.keys.first);
          }
          final st = _wsFrames.putIfAbsent(
            wsId,
            () => _WsFrameStat(url: wsUrl),
          );
          final resp = params['response'];
          final data = resp is Map ? '${resp['payloadData'] ?? ''}' : '';
          final kb = (data.length / 1024).toStringAsFixed(1);
          if (method == 'Network.webSocketFrameReceived') {
            st.recv++;
          } else {
            st.sent++;
          }
          st.bytes += data.length;
          // A3-6：帧记账节流——此前每帧 pushText 一条 console（与"逐帧记账
          // 会刷屏"注释相反），流式 WS 页几百帧即冲爆 500 条环把 pageError
          // 逐出。现同 (wsId, 方向) 1s 内仅记一条（首帧必记），closed 汇总
          // 计数不变（recv/sent/bytes 照记）。
          if (data.isNotEmpty) {
            final now = DateTime.now();
            final isRecv = method == 'Network.webSocketFrameReceived';
            final gapOk =
                now.difference(st.lastLogAt) >= BrowserService._wsFrameLogGap;
            // 方向切换也给一条（收/发交替的长连接仍有可观测性）。
            final dirFlip = st.lastLogDir != isRecv;
            if (gapOk || dirFlip || st.recv + st.sent <= 1) {
              st.lastLogAt = now;
              st.lastLogDir = isRecv;
              console.pushText(
                'nav',
                '[ws] ${isRecv ? '收' : '发'}帧'
                    ' ${wsUrl.isEmpty ? wsId : wsUrl}（${data.length}B / ${kb}KB）',
                url: pageUrl.isEmpty ? null : pageUrl,
              );
            }
          }
        }
      }
    } catch (_) {}
  }
}
