part of 'browser_service.dart';

/// CDP 事件域：target 挂接/下载/绑定回调与 dispose
extension _BrowserServiceCdpEventsExt on BrowserService {
  /// G-B1（自 handleCdpEvent 分支提取，测试可经 attachedToTargetForTest 注入）：
  /// flatten 子会话登记——OOPIF/worker 的 console/网络/异常事件按 sessionId
  /// 汇入同一分发逻辑，子会话采集域单独启用（flatten 口径信封带 sessionId），
  /// URL 归因用 targetInfo.url。注记：子会话仅做事件归并采集，不提供独立
  /// evaluate/screenshot 通道。enable 队列补 Fetch.enable：路由/auth 拦截
  /// 激活时子会话（OOPIF 跨进程 iframe）单独开启全域暂停，跨域 iframe 请求
  /// 不再绕过 abort/fulfill/headers 与 Basic 凭据回填（G-B1）。
  void _onAttachedToTarget(
    Map<String, dynamic> params,
    CdpClient client, {
    // C1：单会话 enable 批次总预算（生产用 BrowserService.sessionEnableBudget，
    // 测试注入短值免等满 20s）。
    Duration? enableBudget,
  }) {
    final tsid = '${params['sessionId'] ?? ''}';
    final ti = params['targetInfo'];
    final tUrl = ti is Map ? '${ti['url'] ?? ''}' : '';
    if (tsid.isEmpty) return;
    // C9：tUrl 为空（about:blank/targetInfo 缺 url）不登记归因表——空串
    // 既占用 50 条归因表额度，又触发淘汰告警把"未登记"与"登记为空"混为
    // 一谈，排查误导。空 url 的真实值由后续 Target.targetInfoChanged 或
    // 帧导航事件补登。
    if (tUrl.trim().isNotEmpty) {
      _registerSessionUrl(tsid, tUrl);
    }
    // C1：登记子会话 frameId（type=iframe 的 flatten 子会话带 frameId），
    // 供帧寻址路由（evaluateInFrame/clickInFrame 等）。
    final tFrame = '${params['frameId'] ?? ''}'.trim();
    if (tFrame.isNotEmpty) {
      if (_sessionFrames.length >= 100) {
        _sessionFrames.remove(_sessionFrames.keys.first);
      }
      _sessionFrames[tsid] = tFrame;
    }
    // C7：仅对未 enable 的会话入队串行发送（见字段注释）——同 sid
    // 重复 attach（worker 重建）不重复 enable；detach 时摘除。
    if (_sessionsEnabled.add(tsid)) {
      final q = _sessionEnableQueue
          .then((_) async {
            // B1：waitForDebuggerOnStart=true 挂起的子目标必须在 enable 后
            // 放行；任何提前 return（预算耗尽/分离）也走 finally，防目标
            // 永久停在调试器前（页面/worker 假死）。
            try {
              // C12：detach 竞态短路——openInNewTab 临时 attach 的子会话在
              // detach 响应竞态下已被 _onDetachedFromTarget 摘除登记，队列
              // 等待窗口内执行到此即跳过全部 enable，不向死会话串行发送
              // （每条各占超时，可占住队列数十秒阻塞后续子会话 enable）。
              if (!_sessionsEnabled.contains(tsid)) return;
              // C1：单会话 enable 批次总预算——忙渲染器 Runtime.enable 无响应
              // 时每条各占 15s，6 条最坏 90s 全被单会话占住，后续子会话的
              // 采集/Fetch 拦截全延迟（队列全局串行）。现整批共享一个
              // Deadline：每条 send 只领剩余预算，超预算即弃该会话采集
              // （enable 到哪算哪）并记日志，队列交还后续会话。
              final batchBudget =
                  enableBudget ?? BrowserService.sessionEnableBudget;
              final deadline = DateTime.now().add(batchBudget);
              // 剩余预算传 send（下限 1ms，超预算的发送几乎立即超时收尾）。
              Duration sendBudget() {
                final remain = deadline.difference(DateTime.now());
                return remain <= Duration.zero
                    ? const Duration(milliseconds: 1)
                    : remain;
              }

              bool budgetLeft() => DateTime.now().isBefore(deadline);
              for (final m in const [
                'Runtime.enable',
                'Network.enable',
                'Log.enable',
                'Debugger.enable',
                'Audits.enable',
                // C51：Page.enable——_onDialogOpening 设计了子会话弹窗
                // 路由（_lastDialogSid），但 CDP 域事件须按会话显式
                // enable：子会话未开 Page 域则跨进程 iframe 内
                // alert/confirm 不可达，帧被弹窗阻塞、evaluate 吃满超时。
                'Page.enable',
              ]) {
                // C1：预算已耗尽即弃该会话——6 条 enable 到哪算哪，队列交还
                // 后续会话，不让单会话拖垮全局采集链。
                if (!budgetLeft()) {
                  console.pushText(
                    'warn',
                    '子会话 enable 批次超预算（${batchBudget.inSeconds}s），'
                        '已放弃该会话采集：$tsid',
                  );
                  return;
                }
                try {
                  await client.send(m, null, sendBudget(), tsid);
                } catch (e) {
                  // C12：fail-fast 错误即分离信号——CdpClient 收到
                  // detachedFromTarget 会先结算在途调用（"子会话已分离"），
                  // 服务侧 _sessionsEnabled 摘除经事件分发异步到达，此处仅查
                  // 登记集会读到旧状态继续发下一条。错误文案直接判分离，
                  // 双信号任一命中即短路。
                  if ('$e'.contains('子会话已分离')) return;
                }
                // C12：每次发送后复检——首个 enable 期间 detach 到达即放弃
                // 余下发送，不占住队列。
                if (!_sessionsEnabled.contains(tsid)) return;
              }
              // G-B1：拦截激活时子会话补 Fetch.enable（执行时取状态，
              // 队列等待窗口内 addRoute 的先后序均正确）。
              if (_routes.isNotEmpty || _fetchAuthEnabled) {
                // C1：补发同样受批次预算约束（忙页上 Fetch.enable 也可能无响应）。
                final fetchRemain = deadline.difference(DateTime.now());
                final fetchBudget = fetchRemain <= Duration.zero
                    ? const Duration(milliseconds: 1)
                    : (fetchRemain < const Duration(seconds: 5)
                          ? fetchRemain
                          : const Duration(seconds: 5));
                try {
                  await client.send(
                    'Fetch.enable',
                    {
                      'patterns': [
                        {'urlPattern': '*'},
                      ],
                      'handleAuthRequests': true,
                    },
                    fetchBudget,
                    tsid,
                  );
                  _sessionsFetchEnabled.add(tsid);
                } catch (_) {}
              }
            } finally {
              try {
                await client.send(
                  'Runtime.runIfWaitingForDebugger',
                  null,
                  const Duration(seconds: 3),
                  tsid,
                );
              } catch (_) {}
            }
          })
          .catchError((_) {});
      _sessionEnableQueue = q;
    }
  }

  /// B2：下载事件按 frameId 归因——Browser.downloadWillBegin 不带 sessionId，
  /// 依次查主帧 id、子会话 frameId、执行上下文 frameId；查不到回退当前页。
  String? _downloadUrlForFrame(String frameId) {
    if (frameId.isEmpty) return null;
    final mainFrameId = _cdp?.targetFrameId ?? '';
    if (mainFrameId.isNotEmpty && frameId == mainFrameId) {
      return _currentUrl.isEmpty ? null : _currentUrl;
    }
    for (final e in _sessionFrames.entries) {
      if (e.value != frameId) continue;
      final u = _sessionUrls[e.key] ?? '';
      if (u.isNotEmpty) return u;
    }
    for (final e in _ctxFrameById.entries) {
      if (e.value != frameId) continue;
      final u = _contextUrls[e.key] ?? '';
      if (u.isNotEmpty) return u;
    }
    return null;
  }

  /// G-B5（自 handleCdpEvent 分支提取，测试可经 downloadEventForTest 直灌）：
  /// 下载事件记账——willBegin 记 url+suggestedFilename（文件名归因，
  /// 此前只有 url，Agent 看不到下载落盘文件名）；进度节流同 R8-01；
  /// 完成/取消按需清表，完成且目录已知时拼绝对路径写 console。
  void _onDownloadEvent(
    String method,
    Map<String, dynamic> params,
    String pageUrl,
  ) {
    final isBegin =
        method == 'Browser.downloadWillBegin' || method == 'Download.willBegin';
    final durl = '${params['url'] ?? ''}';
    final guid = '${params['guid'] ?? ''}';
    if (isBegin) {
      // R5-01：有界50——高频下载此前无界膨胀常驻内存，现超限删最旧。
      if (guid.isNotEmpty) {
        if (_downloadProgress.length >= 50) {
          _downloadProgress.remove(_downloadProgress.keys.first);
        }
        _downloadProgress[guid] = 0;
        // G-B5：suggestedFilename 归因（有界同表，随终态/复位清理）。
        final suggested = '${params['suggestedFilename'] ?? ''}'.trim();
        if (suggested.isNotEmpty) {
          if (_downloadFileNames.length >= 50) {
            _downloadFileNames.remove(_downloadFileNames.keys.first);
          }
          _downloadFileNames[guid] = suggested;
        }
      }
      final name = '${params['suggestedFilename'] ?? ''}'.trim();
      // C4：未接管目录时下载默认被拒（headless 无 setDownloadBehavior），
      // 此前事件都收不到（未 Browser.enable）完全无感；现建连即
      // Browser.enable，事件可达但不会落盘——begin 即提示 Agent 先
      // browser_download_dir 接管，消除"点了下载无文件无提示"。
      console.pushText(
        'nav',
        '下载开始：${durl.isEmpty ? guid : durl}'
            '${name.isEmpty ? '' : '（文件：$name）'}'
            '${_downloadDir.isEmpty ? '（未接管：先 browser_download_dir 设置目录，否则不会落盘）' : ''}',
        url: pageUrl.isEmpty ? null : pageUrl,
      );
      return;
    }
    // 进度/终态（原 Browser.downloadProgress / Download.progress 分支）。
    final state = '${params['state'] ?? ''}';
    if (guid.isNotEmpty) {
      if (state == 'completed' || state == 'canceled') {
        _downloadProgress.remove(guid);
        _downloadLoggedBucket.remove(guid);
        // B12：完成计数累计——进行中数由 _downloadProgress 长度给出，
        // 累计完成数单独计数，供 browser_status 判定"附件已落盘"。
        if (state == 'completed') _downloadsCompleted++;
        // G-B5：完成时拼绝对路径（下载目录+suggestedFilename）写 console，
        // Agent 无需再猜下载落盘位置；目录/文件名未知退化旧口径 guid。
        final name = _downloadFileNames.remove(guid) ?? '';
        final where =
            (state == 'completed' && _downloadDir.isNotEmpty && name.isNotEmpty)
            ? _downloadDir.endsWith('/')
                  ? '$_downloadDir$name'
                  : '$_downloadDir/$name'
            : '';
        console.pushText(
          'nav',
          '下载${state == 'completed' ? '完成' : '取消'}：'
              '${where.isNotEmpty ? where : guid}',
          url: pageUrl.isEmpty ? null : pageUrl,
        );
      } else {
        final received = (params['receivedBytes'] as num?)?.toInt() ?? 0;
        final total = (params['totalBytes'] as num?)?.toInt() ?? 0;
        _downloadProgress[guid] = received;
        // R9-04：档位走纯函数——与单测同源，口径分裂即回归可捉。
        final bucket = downloadBucketForTest(received, total);
        final last = _downloadLoggedBucket[guid];
        if (last == null || bucket != last || bucket == -1) {
          _downloadLoggedBucket[guid] = bucket;
          console.pushText(
            'nav',
            '下载进度 $guid：$received/${total <= 0 ? '?' : '$total'}',
            url: pageUrl.isEmpty ? null : pageUrl,
          );
        }
      }
    }
  }

  /// GB1（自 handleCdpEvent 分支提取，测试可经 bindingCalledForTest 直灌）：
  /// 页面→Agent 回报事件归因进 console——payload 为页面侧产物（不可信），
  /// 以 UNTRUSTED_DATA 围栏包裹正文（复用 wrapUntrustedToolOutput 口径），
  /// URL 归因按会话页面口径（OOPIF 用 targetInfo.url，主会话用当前页）。
  /// 空 payload 仍记条目（页面显式上报空值是合法信号），name/payload 双空跳过。
  void _onBindingCalled(Map<String, dynamic> params, String pageUrl) {
    try {
      final name = '${params['name'] ?? ''}'.trim();
      final payload = '${params['payload'] ?? ''}';
      if (name.isEmpty && payload.isEmpty) return;
      final fenced = wrapUntrustedToolOutput(
        source: 'browser:binding:$name',
        body: payload.isEmpty ? '（空 payload）' : payload,
      );
      console.pushText(
        'log',
        '[binding${name.isEmpty ? '' : ':$name'}] $fenced',
        url: pageUrl.isEmpty ? null : pageUrl,
      );
    } catch (_) {}
  }

  /// G2：ServiceWorker 事件观测（ServiceWorker.enable 后三类事件）——
  /// 注册/版本状态/错误接入 console 证据流。归因 URL 取事件自带
  /// scopeURL/scriptURL/source（SW 生命周期独立于页面帧，事件 URL 即真址；
  /// 缺失时置 null 不伪造，与 Log/console 分支"空归因不伪造"同口径）。
  /// 版本状态按 versionId 去重（同版本同状态重复推送不记，有界 100）。
  /// 复现路径：browser_console 输出可见「ServiceWorker 注册/版本/错误」条目。
  void _onServiceWorkerEvent(String method, Map<String, dynamic> params) {
    try {
      if (method == 'ServiceWorker.workerRegistrationUpdated') {
        final regs = params['registrations'];
        if (regs is! List) return;
        for (final r in regs.whereType<Map>()) {
          final scope = '${r['scopeURL'] ?? ''}';
          final id = '${r['registrationId'] ?? ''}';
          final deleted = r['isDeleted'] == true;
          console.pushText(
            deleted ? 'warn' : 'log',
            'ServiceWorker${deleted ? ' 注销' : ' 注册'}：'
            '${scope.isEmpty ? id : scope}${id.isEmpty ? '' : '（id=$id）'}',
            url: scope.isEmpty ? null : scope,
          );
        }
      } else if (method == 'ServiceWorker.workerVersionUpdated') {
        final versions = params['versions'];
        if (versions is! List) return;
        for (final v in versions.whereType<Map>()) {
          final vid = '${v['versionId'] ?? ''}';
          final status = '${v['status'] ?? ''}';
          final running = '${v['runningStatus'] ?? ''}';
          final key = '$status/$running';
          // 去重：同版本同状态重复事件不记（表有界 100 防泄漏）。
          if (vid.isEmpty || _swVersionStatus[vid] == key) continue;
          if (_swVersionStatus.length >= 100) {
            _swVersionStatus.remove(_swVersionStatus.keys.first);
          }
          _swVersionStatus[vid] = key;
          final script = '${v['scriptURL'] ?? ''}';
          console.pushText(
            status == 'redundant' ? 'warn' : 'log',
            'ServiceWorker 版本：${script.isEmpty ? vid : script} '
            '状态=$status${running.isEmpty ? '' : ' 运行=$running'}',
            url: script.isEmpty ? null : script,
          );
        }
      } else if (method == 'ServiceWorker.workerErrorReported') {
        final err = params['error'];
        if (err is! Map) return;
        final msg = err['errorMessage'];
        final m = msg is Map ? msg : const {};
        final text = '${m['message'] ?? err['message'] ?? ''}';
        final src = '${m['source'] ?? ''}';
        final line = (m['lineNumber'] as num?)?.toInt();
        final col = (m['columnNumber'] as num?)?.toInt();
        if (text.isEmpty && src.isEmpty) return;
        console.pushText(
          'pageError',
          'ServiceWorker 错误：$text'
              '${src.isEmpty ? '' : '（$src:${(line ?? -1) >= 0 ? line! + 1 : '?'}:${(col ?? -1) >= 0 ? col! + 1 : '?'}）'}',
          url: src.isEmpty ? null : src,
        );
      }
    } catch (_) {}
  }

  /// C8：Media 事件观测（Media.enable 后 playerEventsAdded/Changed/
  /// playerError）——视频/音频播放错误此前完全不可观测。对齐
  /// ServiceWorker 分支模式：player 事件无 URL，归因回退会话页面
  /// [pageUrl]（缺失置 null 不伪造）；playerError 记 pageError，其余记 log。
  /// 复现路径：browser_console 输出可见「Media 播放器/播放错误」条目。
  void _onMediaEvent(
    String method,
    Map<String, dynamic> params,
    String pageUrl,
  ) {
    try {
      final pid = '${params['playerId'] ?? ''}';
      if (method == 'Media.playerEventsAdded' ||
          method == 'Media.playerEventsChanged') {
        final events = params['events'];
        if (events is! List) return;
        for (final ev in events.whereType<Map>()) {
          final type = '${ev['value'] ?? ev['type'] ?? ''}';
          if (type.isEmpty) continue;
          // 播放器常规事件仅记关键档（play/pause/error），全量刷屏无益。
          final lower = type.toLowerCase();
          if (!lower.contains('play') && !lower.contains('error')) continue;
          console.pushText(
            lower.contains('error') ? 'pageError' : 'log',
            'Media 播放器${lower.contains('error') ? '错误' : ''}：'
            '${pid.isEmpty ? '' : 'player=$pid '}$type',
            url: pageUrl.isEmpty ? null : pageUrl,
          );
        }
      } else if (method == 'Media.playerError') {
        final err = params['error'];
        final m = err is Map ? err : const {};
        final msg = '${m['errorMessage'] ?? m['message'] ?? ''}';
        final code = '${m['code'] ?? ''}';
        if (msg.isEmpty && code.isEmpty) return;
        console.pushText(
          'pageError',
          'Media 播放错误：${pid.isEmpty ? '' : 'player=$pid '}'
              '${code.isEmpty ? '' : 'code=$code '}$msg',
          url: pageUrl.isEmpty ? null : pageUrl,
        );
      }
    } catch (_) {}
  }
}
