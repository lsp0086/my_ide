part of 'browser_service.dart';

/// 文件选择器拦截
extension BrowserServiceFileChooser on BrowserService {
  /// Page.fileChooserOpened 处理：有待回填文件 → DOM.setFileInputFiles
  /// （backendNodeId 定位触发元素）；无待回填 → 记 console 提示并放行
  /// completer，不挂死 click（原生框已被拦截不再弹出，选择器静默悬置）。
  void _onFileChooserOpened(
    Map<String, dynamic> e, [
    void Function(
      String method,
      Map<String, dynamic>? params,
      String sessionId,
    )?
    sendOverride,
  ]) {
    final params = (e['params'] as Map?) ?? const {};
    // 第6轮-C3：透传事件信封 sessionId——此前回填恒以主会话（null）
    // 发出，OOPIF/iframe 内文件选择器事件在子会话，backendNodeId 主会话
    // 不认识，回填必败（dialog C15 已修路由、此处漏同源处理）。
    final eventSid = '${e['sessionId'] ?? ''}'.trim();
    final backendNodeId = (params['backendNodeId'] as num?)?.toInt();
    final mode = '${params['mode'] ?? ''}';
    final files = _pendingChooserFiles;
    final completer = _pendingChooserCompleter;
    // 消费即清：防旧 pending 串到后续选择器。
    _pendingChooserFiles = null;
    _pendingChooserCompleter = null;

    if (completer == null || completer.isCompleted) return;
    if (files == null || files.isEmpty || backendNodeId == null) {
      console.pushText(
        'warn',
        '[fileChooser] 检测到文件选择器（$mode）但未提供回填文件；'
            '原生对话框已拦截，请用 browser_click 的 fileChooserFiles 参数回填',
        url: _currentUrl.isEmpty ? null : _currentUrl,
      );
      completer.complete('检测到文件选择器但未提供回填文件（fileChooserFiles 为空）');
      return;
    }
    // C1：发前复检——回填文件仅在点击前做过一次 zone+exists 校验，事件
    // 到达（数秒后）与 setFileInputFiles 发出之间无任何复检：换链/改链
    // 窗口内可把工作区外文件外发给页面（uploadFile 有 R11R5-01 复检而
    // 此路径没有）。逐文件重验 zone+链接+存在三重，不过即拒发。
    // 第6轮-B7：复检同样 fail-closed——root 缺失（未开项目）时回填无
    // zone 判定依据，直接拒绝发出（与 _beginFileChooserInterception
    // 入口门禁同口径）。
    final recheckRoot = workspaceRoot;
    if (recheckRoot == null || recheckRoot.isEmpty) {
      if (!completer.isCompleted) {
        completer.complete('回填被拒绝：未打开工作区，无文件区判定依据');
      }
      return;
    }
    {
      try {
        for (final f in files) {
          final abs = p.normalize(
            p.isAbsolute(f.trim()) ? f.trim() : p.join(recheckRoot, f.trim()),
          );
          final rezone = WorkspaceFs(rootPath: recheckRoot).zoneOf(abs);
          final link = WorkspaceFs.isWriteLink(abs, recheckRoot);
          final stillThere = File(abs).existsSync();
          final verdict = uploadRecheckForTest(
            filePath: f,
            workspaceRoot: recheckRoot,
            exists: stillThere,
            isLink: link,
            inside: rezone == FsZone.inside,
          );
          if (verdict != null) throw StateError(verdict);
        }
      } catch (e) {
        if (!completer.isCompleted) {
          completer.complete('回填被拒绝：$e');
        }
        return;
      }
    }
    // sendOverride（单测 recorder）优先直调并同步完成 completer；
    // 正常路径走 _cdp，异步完成后结算。
    void emit(String m, Map<String, dynamic>? ps) {
      if (sendOverride != null) {
        sendOverride(m, ps, eventSid);
        if (!completer.isCompleted) {
          completer.complete('已回填 ${files.length} 个文件');
        }
        return;
      }
      final cdp = _cdp;
      if (cdp == null) {
        if (!completer.isCompleted) {
          completer.complete('回填失败：CDP 连接已断开');
        }
        return;
      }
      unawaited(() async {
        try {
          // 第6轮-C3：回填按事件会话路由（子会话选择器回子会话连接）。
          await cdp.send(
            m,
            ps,
            const Duration(seconds: 5),
            eventSid.isEmpty ? null : eventSid,
          );
          console.pushText(
            'nav',
            '[fileChooser] 已回填 ${files.length} 个文件到选择器',
            url: _currentUrl.isEmpty ? null : _currentUrl,
          );
          if (!completer.isCompleted) {
            completer.complete('已回填 ${files.length} 个文件');
          }
        } catch (err) {
          if (!completer.isCompleted) {
            completer.complete('回填失败：$err');
          }
        }
      }());
    }

    emit('DOM.setFileInputFiles', {
      'files': files,
      'backendNodeId': backendNodeId,
    });
  }

  /// C4：click 前开启选择器拦截并登记待回填文件（工作区门禁在工具层/此处
  /// 双检），click 收尾 finally 停用。返回待完成 completer，调用方在点击后
  /// 再 await。A9：此前登记后立即 await completer，事件最早也要点击后才到，
  /// 恒吃满 5s 超时且输出恒为误导性"未触发"文案，"已回填 N 个文件"真值
  /// 被丢弃——现登记仍在点击前，等待移到点击后。
  Future<Completer<String>> _beginFileChooserInterception(
    List<String> files,
  ) async {
    // 区外/敏感路径拒绝（与 uploadFile zone 门禁同口径，fail-closed）。
    // 第6轮-B7：root 缺失即 fail-closed——此前"root 非空才校验"，
    // 未开项目/root 失配时区外/敏感路径可直接回填外发（fail-open），
    // 与 browser_upload 的恒拒口径分裂。无根即无从判定 zone，一律拒绝。
    final uploadRoot = workspaceRoot;
    if (uploadRoot == null || uploadRoot.isEmpty) {
      throw StateError('未打开工作区，文件回填已拒绝（fail-closed）');
    }
    for (final f in files) {
      try {
        final zone = WorkspaceFs(rootPath: uploadRoot).zoneOf(f.trim());
        if (zone != FsZone.inside) {
          throw StateError('回填文件命中工作区外/敏感路径，已拒绝：$f');
        }
      } catch (e) {
        if (e is StateError) rethrow;
        throw StateError('回填文件路径校验失败，已拒绝：$f');
      }
      final abs = p.normalize(p.isAbsolute(f) ? f : p.join(uploadRoot, f));
      if (!File(abs).existsSync()) {
        throw StateError('回填文件不存在：$f');
      }
    }
    // 第6轮-C12：发送前后换连复检——此前 await _cdp!.send 无守卫，
    // 并发 reset 后 _cdp 置 null 再发即裸 null check 异常（click 外层
    // 有复检，begin 自身 await 窗口无守卫）。先取本地引用，发送前后
    // 比对同一性，换连即明确失败而非 NPE。
    final cdpNow = _cdp;
    if (cdpNow == null) {
      throw StateError('文件选择器拦截启用失败：CDP 连接已断开');
    }
    try {
      await cdpNow.send('Page.setInterceptFileChooserDialog', {
        'enabled': true,
      }, const Duration(seconds: 5));
      if (!identical(_cdp, cdpNow)) {
        throw StateError('文件选择器拦截启用中连接被重置，请重试点击');
      }
    } on StateError {
      rethrow;
    } catch (e) {
      throw StateError('文件选择器拦截启用失败（旧内核不支持）：$e');
    }
    _pendingChooserFiles = [
      // 第6轮-B7 后 uploadRoot 恒非空（上方 fail-closed 已拒），
      // 原三级条件退化为单一 join 口径。
      for (final f in files)
        p.normalize(p.isAbsolute(f) ? f : p.join(uploadRoot, f)),
    ];
    final completer = Completer<String>();
    _pendingChooserCompleter = completer;
    return completer;
  }

  /// C4：click 收尾停用选择器拦截并清理 pending（不挂死后续选择器）。
  Future<void> _endFileChooserInterception() async {
    _pendingChooserFiles = null;
    final c = _pendingChooserCompleter;
    _pendingChooserCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete('点击流程结束仍未触发文件选择器');
    }
    try {
      await _cdp?.send('Page.setInterceptFileChooserDialog', {
        'enabled': false,
      }, const Duration(seconds: 5));
    } catch (_) {}
  }
}
