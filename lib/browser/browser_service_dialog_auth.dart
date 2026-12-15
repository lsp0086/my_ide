part of 'browser_service.dart';

/// 对话框与Basic认证拦截
extension BrowserServiceDialogAuth on BrowserService {
  /// E1：Page.javascriptDialogOpening 处理——原生 alert/confirm 卡 load 与
  /// evaluate，到达即自动 dismiss（Page.handleJavaScriptDialog accept:false，
  /// 否则导航/脚本永久挂起），并把 type/message 记入 console（chrome-devtools
  /// -mcp 口径，来源 https://chromedevtools.github.io/devtools-protocol/tot/Page/#event-javascriptDialogOpening）。
  /// URL 归因：事件 params.url 优先，回退会话页面（子会话 flatten 带
  /// sessionId 时用 targetInfo.url，与主会话 _currentUrl 同口径）；子会话
  /// 事件 dismiss 带原 sessionId 路由（flatten 信封口径），不误发主连接。
  void _onDialogOpening(
    Map<String, dynamic> e, [
    void Function(
      String method,
      Map<String, dynamic>? params,
      String sessionId,
    )?
    sendOverride,
  ]) {
    final params = (e['params'] as Map?) ?? const {};
    final sid = '${e['sessionId'] ?? ''}';
    // R3-B8/C15：登记本枚弹窗的会话信封（有界队列）——flatten 下
    // OOPIF/iframe 弹窗事件带 sessionId，工具 dialogAccept 此前一律发
    // 主连接致主会话报 no dialog、子会话框卡死。dialogAccept 取队列
    // 最近一枚路由同信封；handle 成功即按 sid 摘除。
    _pendingDialogSids.add(sid);
    while (_pendingDialogSids.length > BrowserService._maxPendingDialogSids) {
      _pendingDialogSids.removeAt(0);
    }
    final sessionUrl = sid.isEmpty ? '' : (_sessionUrls[sid] ?? '');
    final pageUrl = sessionUrl.isNotEmpty ? sessionUrl : _currentUrl;
    final msg = '${params['message'] ?? ''}';
    final dlgType = '${params['type'] ?? ''}';
    final rawUrl = '${params['url'] ?? ''}';
    final url = rawUrl.isNotEmpty ? rawUrl : (pageUrl.isEmpty ? null : pageUrl);

    void sendViaCdp(String m, Map<String, dynamic>? ps, String s) {
      final cdp = _cdp;
      if (cdp == null) return;
      unawaited(() async {
        try {
          // dismiss 超时收敛进 send（5s），在途 pending 即刻释放不悬挂。
          await cdp.send(
            m,
            ps,
            const Duration(seconds: 5),
            s.isEmpty ? null : s,
          );
          // 轮次1/C15：handle 成功即按 sid 摘除本枚信封（不再整槽清，
          // 并发子会话各自的弹窗信封互不影响）；C14：登记自动 dismiss
          // 成功时刻（dialogAccept 的 no-dialog 归因用）。
          _lastAutoDismissAt = DateTime.now();
          _pendingDialogSids.remove(s);
        } catch (e) {
          // R2-B2 dismiss 失败可观测：此前 catch 空吞错，丢包后
          // navigate/evaluate 卡满 15s/20s 才超时。现记 console 留排查线索。
          try {
            console.pushText('pageError', '对话框自动处理失败（后续操作可能等待超时）：$e', url: url);
          } catch (_) {}
        }
      }());
    }

    // C2：优先消费「下一弹窗先占」登记——dialogAccept 在无活动弹窗时
    // 登记的决策（30s TTL）在此落地，accept/promptText 按登记值透传；
    // 无登记（或登记已过期）才走自动 dismiss 默认防卡死。
    final decision = _consumePendingDialogDecision();
    if (decision != null) {
      final dAccept = decision['accept'] == true;
      final dPrompt = '${decision['promptText'] ?? ''}';
      console.pushText(
        'nav',
        '[dialog] ${dlgType.isEmpty ? 'dialog' : dlgType}: $msg'
            '（已按登记决策${dAccept ? '接受' : '取消'}处理）',
        url: url,
      );
      (sendOverride ?? sendViaCdp)('Page.handleJavaScriptDialog', {
        'accept': dAccept,
        if (dAccept && dPrompt.isNotEmpty) 'promptText': dPrompt,
      }, sid);
      if (sendOverride != null) _pendingDialogSids.remove(sid);
      return;
    }

    console.pushText(
      'pageError',
      '[dialog] ${dlgType.isEmpty ? 'dialog' : dlgType}: $msg（已自动 dismiss）',
      url: url,
    );
    (sendOverride ?? sendViaCdp)('Page.handleJavaScriptDialog', {
      'accept': false,
    }, sid);
    if (sendOverride != null) _pendingDialogSids.remove(sid);
  }

  /// C2：取出并清空「下一弹窗先占」登记（惰性过期：超 TTL 视为无登记）。
  Map<String, dynamic>? _consumePendingDialogDecision() {
    final d = _pendingDialogDecision;
    if (d == null) return null;
    _pendingDialogDecision = null;
    final at = d['at'];
    if (at is DateTime &&
        DateTime.now().isAfter(
          at.add(BrowserService._pendingDialogDecisionTtl),
        )) {
      return null;
    }
    return d;
  }

  /// 设置本次导航的 Basic 认证凭据（open 前调用；origin 从 url 提取）。
  /// 凭据仅用于该 origin 的 authRequired 回填，不进日志/审计行。
  void setBasicAuth({
    required String username,
    required String password,
    required String url,
  }) {
    _authUser = username;
    _authPass = password;
    _authOrigin = originOfUrl(url);
  }

  /// 清除凭据并停用拦截（resetCdp/切换无凭据导航时调用）。
  /// A3-5：仍有路由规则时不停用 Fetch——此前直接 Fetch.disable 会把 B6
  /// 路由拦截一并关掉（abort/fulfill/headers 静默失效），改为补一次
  /// _syncRouteInterception 维持全域暂停（凭据已清，authRequired 分支
  /// 一律 CancelAuth）。
  /// C6：[syncRoutes]=false 供复位路径（_resetCdpInner）跳过路由同步——
  /// reset 即弃整条连接，向 dying 会话发 Fetch.enable/disable 既无谓又
  /// 与在途新 build 抢时序；重连后 _buildCdpLocked 会重建路由拦截，
  /// 凭据清空语义不受影响。
  Future<void> clearBasicAuth({bool syncRoutes = true}) async {
    _authUser = null;
    _authPass = null;
    _authOrigin = '';
    if (!_fetchAuthEnabled) return;
    _fetchAuthEnabled = false;
    // C6：复位路径不碰 dying 连接的 Fetch 状态（整条连接即将关闭）。
    if (!syncRoutes) return;
    if (_routes.isNotEmpty && _cdp != null) {
      try {
        await _syncRouteInterception();
      } catch (_) {}
      return;
    }
    try {
      await _cdp?.send('Fetch.disable', null, const Duration(seconds: 5));
    } catch (_) {}
  }

  /// 导航前启用 auth 拦截。
  /// A3-5：patterns 恒带全域 `*` + handleAuthRequests——Chrome 以最后一次
  /// Fetch.enable 的 patterns 为准，此前按 origin/* 启用会在 addRoute 之后
  /// 覆盖路由拦截的全域 `*`，带 basicAuth 的 open 之后 abort/fulfill/headers
  /// 规则静默失效。凭据本身不随 patterns 外泄：_onAuthRequired 仍按 origin
  /// 决策回填（authChallengeResponseForTest），非配置 origin 一律 CancelAuth。
  /// 失败不阻断导航（401 页将按原语义展示挑战页，可观测不挂死）。
  Future<void> _enableAuthInterceptionIfNeeded(String targetUrl) async {
    final origin = originOfUrl(targetUrl);
    if (_authUser == null || _authOrigin.isEmpty || origin != _authOrigin) {
      // 本次导航不带凭据或 origin 不匹配：停用旧拦截，防凭据误用他站。
      if (_fetchAuthEnabled) {
        await clearBasicAuth();
      }
      return;
    }
    // C10：局部捕获连接引用——open 在 _ensureCdp 与 cdpAtNav 复检之间调用
    // 本方法，await 窗口内并发 reset 置空 _cdp 时此前 `_cdp!` 抛 Null
    // check 被上层吞成"打开失败"。空判优雅返回（拦截未启用，401 页按原
    // 语义展示挑战页，与 catch 分支同口径不阻断导航）。
    final cdp = _cdp;
    if (cdp == null) return;
    try {
      await cdp.send('Fetch.enable', {
        'patterns': [
          {'urlPattern': '*'},
        ],
        'handleAuthRequests': true,
      }, const Duration(seconds: 5));
      _fetchAuthEnabled = true;
      // C11：auth-only 拦截（无路由规则）同样同步已存在子会话——
      // Fetch.enable 是 per-session 的（G-B1），主会话 enable 不覆盖
      // flatten 子会话；此前仅 _routes 非空才经 _syncRouteInterception
      // 间接同步，OOPIF 内 401 的 authRequired 走子会话信封但拦截未
      // 开启，恒不触发。现无条件向全部已 attach 子会话补 Fetch.enable。
      await _syncChildSessionFetch();
      // A3-5：auth enable 之后若有路由规则，补一次全域同步——路由拦截
      // 规则（abort/fulfill/headers）不得被凭据覆盖而静默失效。
      if (_routes.isNotEmpty) await _syncRouteInterception();
    } catch (e) {
      console.pushText(
        'warn',
        'Basic 认证拦截启用失败（401 页将显示挑战页）：$e',
        url: _currentUrl.isEmpty ? null : _currentUrl,
      );
    }
  }

  /// Fetch.authRequired 处理：按 origin 决策回填凭据或取消。
  /// sendOverride 供单测注入 recorder（与 _onDialogOpening 同口径）。
  /// A3-12：回包透传事件信封的 sessionId——flatten 下 OOPIF/iframe 的
  /// authRequired 带子会话 sid，此前硬编码 '' 发主连接，子会话请求挂死
  /// 且主会话报 no auth challenge。
  void _onAuthRequired(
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
    // A3-12：sessionId 透传（主会话为空串，走默认路由）。
    final sid = '${e['sessionId'] ?? ''}';
    String requestUrl;
    Map<String, dynamic> response;
    try {
      final request = (params['request'] as Map?) ?? const {};
      requestUrl = '${request['url'] ?? ''}';
      response = authChallengeResponseForTest(
        authOrigin: _authOrigin,
        authUser: _authUser,
        authPass: _authPass,
        requestUrl: requestUrl,
      );
    } catch (e, st) {
      // C4：auth 决策/载荷解析异常兜底 CancelAuth——畸形载荷（request 非
      // Map 等）此前让 401 挑战请求永久挂死（既不回填也不取消）。兜底取消
      // 并留痕。
      try {
        AppLogger.instance.error(
          'browser.authDecision',
          'Fetch.authRequired 决策失败，已兜底取消',
          '$e\n$st',
        );
      } catch (_) {}
      requestUrl = '';
      response = const {'response': 'CancelAuth'};
    }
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
        } catch (_) {}
      }());
    }

    (sendOverride ?? sendViaCdp)('Fetch.continueWithAuth', {
      'requestId': requestId,
      'authChallengeResponse': response,
    }, sid);
    if (response['response'] == 'ProvideCredentials') {
      console.pushText(
        'nav',
        '[auth] 401 挑战已按配置注入凭据（origin 限定）',
        url: requestUrl.isEmpty ? null : requestUrl,
      );
    } else {
      console.pushText(
        'warn',
        '[auth] 认证挑战 origin 与配置不符，已取消：$requestUrl',
        url: requestUrl.isEmpty ? null : requestUrl,
      );
    }
  }
}
