part of 'browser_service.dart';

// ── E4 route mock 大 body 流式分块装配 ────────────────────────────────────
// CDP Fetch.fulfillRequest 的 body 参数只接受单个 base64 串（协议无分块下发
// 通道），逼近工具层 256KB 上限的 base64 整串驻留内存 + 单次封装下发有体积
// 风险。对齐 lib/browser/browser_service_heapprofile.dart 的既有 IO 流式链路
// 口径（分块写盘 → 分块读回 → 逐步装配），按分块流式经临时文件中转装配，
// 装配结果与原始整串逐字校验通过才下发；任一步失败即回落原整传路径
// （保留降级路径，不把 mock 变成不可用）。
// 临时文件落系统临时目录、pid+微秒+随机 nonce 命名（与全库临时文件统一模式），
// 完成/失败均删除。

/// E4（测试可见）：分块流式装配的写/读分片大小（字节口径）。
const int routeMockIoChunkBytes = 36 * 1024;

/// E4（测试可见）：流式装配读回预算——写盘后超此体积直接回落整传，
/// 不再读回内存（防超长 body 读爆）。
const int routeMockStreamMaxBytes = 8 * 1024 * 1024;

/// 路由规则拦截
extension BrowserServiceRoutes on BrowserService {
  Future<void> addRoute(BrowserRouteRule rule) async {
    _routes.removeWhere((r) => r.id == rule.id);
    if (_routes.length >= BrowserService.maxRoutes) {
      _routes.removeAt(0);
    }
    _routes.add(rule);
    await _syncRouteInterception();
  }

  /// E4：大 body mock 的流式分块装配 + fulfill 下发。
  /// [base64] 为原始整串（rule.fulfillBodyBase64）；[decisionParams] 为
  /// routeDecision 生成的 fulfill 参数（含 status/headers）。
  /// [send] 为 CDP 下发回调（生产传 sessionId 透传的通道，测试注入 recorder）。
  /// 流程：base64 → 分块（4 字符组边界）→ 分片写临时文件 → 分片读回 →
  /// 拼装校验（与原始整串逐字相等）→ Fetch.fulfillRequest 下发；任一步
  /// 失败/超预算即回落"原整传路径"（直接下发 [decisionParams] 内的原始
  /// body），保证 mock 不因流式装配失败而失效。临时文件最终删除（finally）。
  Future<void> fulfillMockBodyStreamedForTest({
    required String requestId,
    required String base64,
    required Map<String, dynamic> decisionParams,
    required Future<void> Function(String method, Map<String, dynamic>? params)
    send,
    int maxBytes = routeMockStreamMaxBytes,
  }) async {
    // 原始整传路径（降级/小块兜底）：与 routeDecision 生成参数一致。
    Future<void> sendWhole() => send('Fetch.fulfillRequest', {
      'requestId': requestId,
      ...decisionParams,
    });
    if (base64.isEmpty || !routeMockShouldStreamForTest(base64)) {
      await sendWhole();
      return;
    }
    // 第6轮-C8：删除磁盘中转——base64 整串本就在内存，原实现写临时
    // 文件→读回→拼接→逐字校验再下发，纯增 IO 与故障面（临时目录权限/
    // 磁盘满/清理竞态），且双路径下发内容完全相同。改为内存分块 join
    // 校验后直接下发；超预算闸保留（分块前即判，防无谓装配）。
    try {
      if (base64.length > maxBytes) {
        await sendWhole();
        return;
      }
      final chunks = splitMockBodyChunksForTest(base64);
      final assembled = chunks.join();
      // 装配校验：逐字还原原始 base64 才按流式结果下发，否则回落整传。
      if (assembled == base64 && assembled.isNotEmpty) {
        await send('Fetch.fulfillRequest', {
          'requestId': requestId,
          ...decisionParams,
          'body': assembled,
        });
        return;
      }
      await sendWhole();
    } catch (_) {
      // 任一步失败：回落原整传路径（mock 不因装配失败失效）。
      await sendWhole();
    }
  }

  Future<void> removeRoute(String id) async {
    _routes.removeWhere((r) => r.id == id);
    if (_routes.isEmpty) {
      await _disableRouteInterceptionIfLonely();
    }
  }

  Future<void> clearRoutes() async {
    _routes.clear();
    await _disableRouteInterceptionIfLonely();
  }

  List<BrowserRouteRule> get routes => List.unmodifiable(_routes);

  /// B6：开启/维持路由拦截——有规则即 Fetch.enable 全域 patterns
  /// （auth 拦截 patterns 是其子集，重叠 enable 以最后一次为准，故此处
  /// 恒带 handleAuthRequests 保持 Basic 回填不回归）。无规则且无 auth
  /// 时停用（路由场景结束即释放全域暂停，避免无谓暂停全部请求）。
  /// G-B1：Fetch.enable 是 per-session 的——主会话 enable 不覆盖 OOPIF
  /// 子会话，跨域 iframe 内请求此前全部绕过路由/凭据拦截（Puppeteer
  /// 对每个子会话单独开启拦截的 per-session 口径，missing _interceptionId
  /// 类缺陷同源）。主会话 enable 成功后同步下发到全部已 attach 的子会话。
  Future<void> _syncRouteInterception() async {
    if (_cdp == null) return;
    if (_routes.isEmpty && !_fetchAuthEnabled) {
      await _disableRouteInterceptionIfLonely();
      return;
    }
    try {
      await _cdp!.send('Fetch.enable', {
        'patterns': [
          {'urlPattern': '*'},
        ],
        'handleAuthRequests': true,
      }, const Duration(seconds: 5));
      _routeEnabled = true;
      // G-B1：子会话补齐（串行走 _sessionEnableQueue，失败不毒化后续）。
      await _syncChildSessionFetch();
    } catch (e) {
      console.pushText(
        'warn',
        '请求路由拦截启用失败（规则暂不生效）：$e',
        url: _currentUrl.isEmpty ? null : _currentUrl,
      );
    }
  }

  /// G-B1：向全部已登记（仍存活）的子会话同步 Fetch.enable/disable。
  /// 拦截未激活时对已启用会话补 Fetch.disable 释放全域暂停；已下发的
  /// 会话记入 _sessionsFetchEnabled 防重复 enable（重连时随
  /// _sessionsEnabled 一并清空）。死亡会话的发送失败静默忽略。
  Future<void> _syncChildSessionFetch() async {
    final cdp = _cdp;
    if (cdp == null) return;
    final active = _routes.isNotEmpty || _fetchAuthEnabled;
    final sids = List<String>.of(_sessionsEnabled);
    for (final sid in sids) {
      if (sid.isEmpty) continue;
      if (active) {
        if (_sessionsFetchEnabled.contains(sid)) continue;
        final q = _sessionEnableQueue
            .then((_) async {
              // C3：出队复检——等待窗口内会话已 detach（_onDetachedFromTarget
              // 摘除登记）即跳过，死会话逐条 5s 超时占住全局串行 enable 队列
              //（对照 _onAttachedToTarget 的 C12 同口径复检）。
              if (!_sessionsEnabled.contains(sid)) return;
              await cdp.send(
                'Fetch.enable',
                {
                  'patterns': [
                    {'urlPattern': '*'},
                  ],
                  'handleAuthRequests': true,
                },
                const Duration(seconds: 5),
                sid,
              );
              _sessionsFetchEnabled.add(sid);
            })
            .catchError((_) {});
        _sessionEnableQueue = q;
        await q;
      } else if (_sessionsFetchEnabled.remove(sid)) {
        final q = _sessionEnableQueue
            .then((_) async {
              // C3：出队复检同上——死会话的 Fetch.disable 无意义（Chrome 端
              // 会话已关闭），不占队列。
              if (!_sessionsEnabled.contains(sid)) return;
              await cdp.send(
                'Fetch.disable',
                null,
                const Duration(seconds: 5),
                sid,
              );
            })
            .catchError((_) {});
        _sessionEnableQueue = q;
        await q;
      }
    }
  }

  Future<void> _disableRouteInterceptionIfLonely() async {
    if (_routeEnabled && !_fetchAuthEnabled && _cdp != null) {
      try {
        await _cdp!.send('Fetch.disable', null, const Duration(seconds: 5));
      } catch (_) {}
      _routeEnabled = false;
    }
    // G-B1：拦截解除时子会话同步停用（防子会话全域暂停残留挂死请求）。
    if (!_fetchAuthEnabled) {
      await _syncChildSessionFetch();
    }
  }
}
