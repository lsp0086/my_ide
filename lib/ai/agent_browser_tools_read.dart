part of 'agent_browser_tools.dart';

/// 读取与观测
extension AgentBrowserToolsRead on AgentBrowserTools {
  Future<AgentToolResult> _read(Map<String, dynamic> args) async {
    // F4：output_schema 结构化抽取——给定 JSON Schema → 客户端校验 →
    // 落盘 .my_ide/artifacts/ 并标 untrusted（不带 data 时回读页文本与
    // 抽取契约）。与 view=ax/帧寻址不组合（契约只挂默认文本读通道）。
    if (args['output_schema'] != null) {
      final structured = await _extractStructured(args);
      if (structured != null) return structured;
    }
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    // R2-07：blocked页只读隔离——此前仅缀标记仍返回私页正文。
    // 现直接拒绝，排查走console pageError条，不再泄私网元数据。
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    final maxChars = ((args['maxChars'] as num?)?.toInt() ?? 8000).clamp(
      500,
      20000,
    );
    // B3：读取前固定归属——await 期间可能导航，读取后现取 currentUrl
    // 会把旧页正文标成新 URL（与 browser_screenshot 起始快照同口径）。
    final startUrl = service.currentUrl;
    // H1：view=ax 走 Accessibility 语义树读通道（与 text 同 untrusted 围栏
    // 口径，见下方 _untrusted）；默认/空=text 保持现有行为不变。
    final view = '${args['view'] ?? 'text'}'.trim().toLowerCase();
    if (view != 'text' && view != 'ax') {
      return AgentToolResult(
        ok: false,
        output: 'browser_read view 非法：$view（可选 text/ax）',
      );
    }
    if (view == 'ax') {
      try {
        final text = await service.axTree(maxChars: maxChars);
        return _untrusted(
          'browser_read:$startUrl',
          'AX 语义树 $startUrl（Accessibility.getFullAXTree，'
              'role/name/value 层级缩进文本，无障碍结构排查；ignored 与无名'
              '泛型节点已精简剔除，节点/字符预算有界）：\n$text',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: 'AX 树读取失败：$e');
      }
    }
    // C1：OOPIF 帧寻址——frameId|frameUrl 指定时读子会话文档渲染文本
    //（此前跨进程 iframe 只能读到主文档，帧内正文不可达）。view=ax 与
    // 帧寻址不组合（AX 树主连接通道）。
    final frameIdArg = '${args['frameId'] ?? ''}'.trim();
    final frameUrlArg = '${args['frameUrl'] ?? ''}'.trim();
    if (frameIdArg.isNotEmpty || frameUrlArg.isNotEmpty) {
      try {
        final text = await service.readFrameText(
          frameId: frameIdArg.isEmpty ? null : frameIdArg,
          frameUrl: frameUrlArg.isEmpty ? null : frameUrlArg,
          maxChars: maxChars,
        );
        return _untrusted(
          'browser_read:$startUrl',
          '渲染后文本（frame=${frameIdArg.isEmpty ? frameUrlArg : frameIdArg}）：\n$text',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: '读取失败：$e');
      }
    }
    try {
      // C12：优先 DOMSnapshot 快照通道（结构化有界文本），失败降级 outerHtml。
      // R2-4 + B3：half 同样取读取开始快照——读后现取会把导航后的新页
      // 状态套到旧正文上，半成品提示失真。
      final startHalf = service.status()['half'] == true;
      final r = await service.readPageText(maxChars: maxChars);
      final channel = r.snapshot ? 'DOMSnapshot 快照' : 'outerHtml 降级';
      final note = startHalf ? '（注意：页面仍为半成品/异步渲染中，内容可能为空骨架，请稍后重读）' : '';
      return _untrusted(
        'browser_read:$startUrl',
        '渲染后文本 $startUrl$note（$channel）：\n${r.text}',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '读取失败：$e');
    }
  }

  /// 可交互快照：只读，无审批（browser_read 同级）。

  Future<AgentToolResult> _snapshot(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    // R2-07：blocked页只读隔离（同_read口径）。
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    // B3：快照同口径——await 前固定归属 URL/半成品状态。
    final startUrl = service.currentUrl;
    final maxNodes = ((args['maxNodes'] as num?)?.toInt() ?? 120).clamp(
      20,
      300,
    );
    final full = args['full'] == true;
    // B2-4：find/boxes 只读模式挂在既有 browser_snapshot 通道（Playwright MCP
    // browser_find/boxes 口径；新工具名不在 tool_registry 显式 case 路由表，
    // 挂已注册工具避免死代码）。service 侧穿透域（主文档+同源 iframe+open
    // shadow）执行，boxes 与 getBoundingClientRect 逐字段一致。
    final boxesSel = '${args['boxes'] ?? ''}'.trim();
    if (boxesSel.isNotEmpty) {
      try {
        final boxes = await service.elementBoxes(boxesSel);
        final body = boxes.isEmpty
            ? '（无匹配元素）'
            : boxes
                  .asMap()
                  .entries
                  .map(
                    (e) =>
                        '#${e.key + 1} x=${e.value['x']} y=${e.value['y']} w=${e.value['width']} h=${e.value['height']}',
                  )
                  .join('\n');
        return _untrusted(
          'browser_snapshot:$startUrl',
          '元素坐标 $boxesSel（穿透域 ${boxes.length} 个，getBoundingClientRect 口径）：\n$body',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: '取元素坐标失败：$e');
      }
    }
    final findQuery = '${args['query'] ?? ''}'.trim();
    if (findQuery.isNotEmpty) {
      try {
        final text = await service.findElements(
          findQuery,
          regex: args['regex'] == true,
        );
        return _untrusted(
          'browser_snapshot:$startUrl',
          '查找 "$findQuery"（穿透域匹配子树+路径上下文）：\n$text',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: '查找失败：$e');
      }
    }
    try {
      final startHalf = service.status()['half'] == true;
      final text = await service.snapshot(maxNodes: maxNodes, full: full);
      final note = startHalf ? '（注意：页面仍为半成品/异步渲染中，快照可能为空骨架，请稍后重读）' : '';
      return _untrusted(
        'browser_snapshot:$startUrl',
        '可交互快照 $startUrl$note（eN [tag] 文本 :: selector，用 browser_click/fill 操作）：\n$text',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '快照失败：$e');
    }
  }

  /// 点击：有副作用，走 browser_eval 同通道审批（Registry 侧）。
  /// R2-M5：force=true 跳过遮挡检查（透明层误报时手动放行）。

  static String _clipLinesBody(List<String> lines) {
    const budget = 20000;
    final body = lines.join('\n');
    if (body.length <= budget) return body;
    String clipLine(String s) =>
        s.length > 1000 ? '${s.substring(0, 1000)}…（行截断，共 ${s.length} 字符）' : s;
    final headLines = <String>[];
    var headLen = 0;
    for (final l in lines) {
      final t = clipLine(l);
      if (headLines.isNotEmpty && headLen + t.length + 1 > budget ~/ 2) {
        break;
      }
      headLines.add(t);
      headLen += t.length + 1;
    }
    final tailLines = <String>[];
    var tailLen = 0;
    for (var k = lines.length - 1; k >= headLines.length; k--) {
      final t = clipLine(lines[k]);
      if (tailLines.isNotEmpty && tailLen + t.length + 1 > budget ~/ 2) {
        break;
      }
      tailLines.insert(0, t);
      tailLen += t.length + 1;
    }
    final omitted = (lines.length - headLines.length - tailLines.length).clamp(
      0,
      lines.length,
    );
    return '${headLines.join('\n')}\n…（已省略 $omitted 条，共 ${body.length} 字符）\n${tailLines.join('\n')}';
  }

  /// 迭代规则3 F6：mapStack 输出行构建——错误类条目（严格错误集）经
  /// service.remapStackViaSourceMap 把栈帧行列映射回源文件（追加
  /// 「→ original: file:line:col」），任一步失败 fail-soft 保留原始栈。
  /// 非 mapStack 走原 format() 行为完全不变。
  Future<List<String>> _consoleLinesForTest(
    List<BrowserConsoleEntry> items, {
    required bool mapStack,
  }) async {
    if (!mapStack) return items.map((e) => e.format()).toList();
    final out = <String>[];
    for (final e in items) {
      var msg = e.message;
      if (AgentBrowserTools.strictErrorTypes.contains(
        BrowserConsoleStore.normTypeForTest(e.type),
      )) {
        try {
          msg = await service.remapStackViaSourceMap(msg);
        } catch (_) {}
      }
      out.add(e.formatWith(msg));
    }
    return out;
  }

  Future<AgentToolResult> _console(Map<String, dynamic> args) async {
    // A3-4：blocked 页只读统一隔离——此前 _console/_network/_networkAll 漏检
    // （其余读工具都有），被拦私页的控制台正文仍可读出，违反"blocked 页
    // 只读统一隔离"口径。
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    final tail = ((args['tail'] as num?)?.toInt() ?? 60).clamp(1, 200);
    final errorsOnly = args['errorsOnly'] == true;
    // R4-BR2：urlContains 透传——多 iframe 各报错时可只看某页。
    final urlFilter = '${args['urlContains'] ?? ''}'.trim();
    // G2-4：分页与 level 过滤（来源 chrome-devtools-mcp v0.9
    // list_console_messages 分页/级别口径）。
    // limit 默认=现行为上限 500，钳 1~500；offset 默认 0，钳 >=0；
    // 切片语义 = store 现有排序反转为新→旧后窗口切片（最新在前）。
    // level：error/warning/info，非法显式拒绝；errorsOnly 与 level='error'
    // 同口径，level 为显式新参数优先。
    final hasPage = args['limit'] != null || args['offset'] != null;
    // 迭代规则3 F6：mapStack=true——报错栈顶帧按 scriptParsed 缓存的
    // sourceMappingURL 映射回源文件行列（fail-soft 回退原始栈）。
    final mapStack = args['mapStack'] == true;
    String? level;
    final rawLevel = args['level'];
    if (rawLevel != null && '$rawLevel'.trim().isNotEmpty) {
      final lv = '$rawLevel'.trim().toLowerCase();
      if (lv == 'error' || lv == 'warning' || lv == 'info') {
        level = lv;
      } else {
        return AgentToolResult(
          ok: false,
          output: 'browser_console level 非法：$rawLevel（可选 error/warning/info）',
        );
      }
    }
    if (!hasPage && level == null) {
      // —— 旧口径路径（未传 limit/offset/level，行为与旧版完全一致）——
      List<BrowserConsoleEntry> items;
      if (errorsOnly) {
        items = service.console.tailWhere(
          AgentBrowserTools.errorTypes,
          tail,
          urlContains: urlFilter.isEmpty ? null : urlFilter,
        );
      } else if (urlFilter.isEmpty) {
        items = service.console.tail(tail);
      } else {
        // R6-B1：全量按URL过滤——此前先tail(200)再过滤，200条前同URL错误不可见。
        // R9-C1：类型集走 allTypes 单源——此前手写 9 类型集合漂移。
        items = service.console.tailWhere(
          AgentBrowserTools.allTypes,
          500,
          urlContains: urlFilter,
        );
        if (items.length > tail) {
          items = items.sublist(items.length - tail);
        }
      }
      if (items.isEmpty) {
        return AgentToolResult(ok: true, output: '暂无控制台输出');
      }
      // R3-BR3：总字符预算——tail=200 最坏 800k 字符直进模型，20k 截断。
      final body = _clipLinesBody(
        await _consoleLinesForTest(items, mapStack: mapStack),
      );
      return _untrusted(
        'browser_console:${service.currentUrl}',
        '控制台（${items.length} 条${errorsOnly ? '，仅错误' : ''}${mapStack ? '，栈已映射源码' : ''}）：\n$body',
      );
    }
    // —— G2-4 分页路径：全量过滤 → 新→旧窗口切片 ——
    // G2-4：level 档口径——error 档为严格错误集（不含 warn/warning，
    // 与 health 计错集区分：health 把 warn 计入"问题数"），分页路径下
    // errorsOnly 与 level='error' 同走严格集（测试口径一致）。
    Set<String>? types;
    if (level == 'warning') {
      types = const {'warn', 'warning'};
    } else if (level == 'info') {
      // info 档=信息类：info/log（debug/assert/trace 属调试噪音不收，
      // 与 health 计错"仅错误类"互补）。
      types = const {'info', 'log'};
    } else if (level == 'error' || errorsOnly) {
      types = AgentBrowserTools.strictErrorTypes;
    }
    final full = service.console.entriesWhere(
      types: types,
      urlContains: urlFilter.isEmpty ? null : urlFilter,
    );
    final limit = ((args['limit'] as num?)?.toInt() ?? 500).clamp(1, 500);
    final offset = ((args['offset'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30);
    // 新→旧第 offset 条起取 limit 条；换算回旧→新下标切窗口。
    final start = offset.clamp(0, full.length);
    final end = (start + limit).clamp(start, full.length);
    final slice = end > start
        ? full.sublist(full.length - end, full.length - start)
        : const <BrowserConsoleEntry>[];
    if (slice.isEmpty) {
      return AgentToolResult(
        ok: true,
        output:
            '控制台：暂无数据（第 0~0 条 / 共 ${full.length} 条，limit=$limit，offset=$offset'
            '${full.isEmpty ? '' : '，offset 超出总数'}）',
      );
    }
    final body = _clipLinesBody(
      await _consoleLinesForTest(slice, mapStack: mapStack),
    );
    final nStart = offset + 1;
    final nEnd = offset + slice.length;
    return _untrusted(
      'browser_console:${service.currentUrl}',
      '控制台（${slice.length} 条，第 $nStart~$nEnd 条 / 共 ${full.length} 条'
          '（limit=$limit，offset=$offset）'
          '${errorsOnly || level == 'error' ? '，仅错误' : ''}'
          '${level == null ? '' : '，level=$level'}'
          '${mapStack ? '，栈已映射源码' : ''}'
          '${urlFilter.isEmpty ? '' : '，urlContains=$urlFilter'}）：\n$body',
    );
  }

  Future<AgentToolResult> _network(Map<String, dynamic> args) async {
    // A3-4：blocked 页只读统一隔离（同 _console 口径——失败表与被拦页
    // 网络明细同样泄露私页信息）。
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    // B14：all=true 走全量请求表（含成功请求）——networkFailures 只记
    // 失败口径，排查"成功但慢/大/归属哪一帧"需要全量表。默认 false
    // 保持原失败口径，行为与旧版完全一致。
    if (args['all'] == true) {
      return _networkAll(args);
    }
    // G-B10：action=body 按请求查响应体（requestId 优先，缺省按 url 子串
    // 命中全量请求表最近一条；512KB 预算 + base64 解码，切页丢弃）。
    if ('${args['action'] ?? ''}'.trim().toLowerCase() == 'body') {
      return _networkBody(args);
    }
    // B2-7：format=har——全量请求表导出标准 HAR 1.2 JSON（DevTools
    // Export HAR 口径；Chrome Network 面板可直接 import 看时序）。
    // 挂在既有 browser_network 通道（新工具名不经 registry case 路由）。
    if ('${args['format'] ?? ''}'.trim().toLowerCase() == 'har') {
      try {
        final har = await service.harJson();
        return _untrusted('browser_network:${service.currentUrl}', har);
      } catch (e) {
        return AgentToolResult(ok: false, output: 'HAR 导出失败：$e');
      }
    }
    final tail = ((args['tail'] as num?)?.toInt() ?? 60).clamp(1, 200);
    // R5-BR1：urlContains透传——与console同口径，多iframe只看某页。
    final urlFilter = '${args['urlContains'] ?? ''}'.trim();
    // G2-4：type 资源类型过滤与分页（来源 chrome-devtools-mcp v0.9
    // list_network_requests 类型/分页口径）。resourceType 记录见
    // BrowserNetworkFailure（loadingFailed/responseReceived 的 type 字段
    // 复用）；type 大小写不敏感精确匹配，长度钳 32，非法值只是不命中
    // （CDP ResourceType 枚举随内核演进，不做白名单误杀）。
    // limit/offset 与 _console 同口径：默认（现行为上限 500）/0，未传保持旧行为。
    final rawType = '${args['type'] ?? ''}'.trim();
    if (rawType.length > 32) {
      return AgentToolResult(ok: false, output: 'browser_network type 过长（>32）');
    }
    final typeFilter = rawType.toLowerCase();
    // G2-4：type/url 过滤同样进入分页路径（旧路径不带类型过滤语义）。
    final hasPage =
        args['limit'] != null ||
        args['offset'] != null ||
        typeFilter.isNotEmpty;
    if (!hasPage) {
      // —— 旧口径路径（未传 limit/offset，行为与旧版完全一致）——
      final items = service.networkFailures.tailWhere(
        tail,
        urlContains: urlFilter.isEmpty ? null : urlFilter,
      );
      if (items.isEmpty) {
        return AgentToolResult(ok: true, output: '暂无网络失败记录');
      }
      // 与 _console 同口径总字符预算：200 条最坏约 500K 字符直进模型。
      // R2-BR8：预算截断复用共享实现（无重叠+clamp）。
      final body = _clipLinesBody(items.map((e) => e.format()).toList());
      return _untrusted(
        'browser_network:${service.currentUrl}',
        '网络失败（${items.length} 条）：\n$body',
      );
    }
    // —— G2-4 分页路径：全量过滤（type+url）→ 新→旧窗口切片 ——
    final all = service.networkFailures.itemsWhere(
      urlContains: urlFilter.isEmpty ? null : urlFilter,
    );
    final filtered = typeFilter.isEmpty
        ? all
        : all
              .where((e) => e.resourceType.trim().toLowerCase() == typeFilter)
              .toList();
    final limit = ((args['limit'] as num?)?.toInt() ?? 500).clamp(1, 500);
    final offset = ((args['offset'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30);
    // 新→旧第 offset 条起取 limit 条；换算回旧→新下标切窗口。
    final start = offset.clamp(0, filtered.length);
    final end = (start + limit).clamp(start, filtered.length);
    final slice = end > start
        ? filtered.sublist(filtered.length - end, filtered.length - start)
        : const <BrowserNetworkFailure>[];
    if (slice.isEmpty) {
      // 空窗口归因：全量非空但过滤后空 = type 未命中；过滤集非空 = offset 超界。
      final hint = filtered.isEmpty
          ? (all.isEmpty ? '' : '，type=$rawType 未命中')
          : '，offset 超出总数';
      return AgentToolResult(
        ok: true,
        output:
            '网络失败：暂无数据（第 0~0 条 / 共 ${filtered.length} 条，limit=$limit，offset=$offset$hint）',
      );
    }
    final body = _clipLinesBody(slice.map((e) => e.format()).toList());
    final nStart = offset + 1;
    final nEnd = offset + slice.length;
    return _untrusted(
      'browser_network:${service.currentUrl}',
      '网络失败（${slice.length} 条，第 $nStart~$nEnd 条 / 共 ${filtered.length} 条'
          '（limit=$limit，offset=$offset）'
          '${rawType.isEmpty ? '' : '，type=$rawType'}'
          '${urlFilter.isEmpty ? '' : '，urlContains=$urlFilter'}）：\n$body',
    );
  }

  /// G-B10：按请求查响应体（CDP Network.getResponseBody）。requestId 优先；
  /// 未提供时按 url 子串在全量请求表（旧→新）中取最近一条命中。体超
  /// 512KB 返回"过大已跳过"（与错误体预检同预算口径）；base64 体先解码。

  Future<AgentToolResult> _networkBody(Map<String, dynamic> args) async {
    var requestId = '${args['requestId'] ?? ''}'.trim();
    final urlFilter = '${args['url'] ?? args['urlContains'] ?? ''}'.trim();
    if (requestId.isEmpty && urlFilter.isEmpty) {
      return AgentToolResult(
        ok: false,
        output: 'browser_network action=body 需要 requestId 或 url',
      );
    }
    if (requestId.isEmpty) {
      // 全量表旧→新取最近命中（分页语义对齐 itemsWhere 旧→新排列）。
      // C7：定位路径跳过空 URL 条目——空串对任意 urlContains 恒命中
      // （itemsWhere 的召回设计，面向全量浏览不丢证据），按 url 定位
      // 响应体时会把「归因回退」记录误当命中，取到无关请求的响应体。
      final hits = service.requests.itemsWhere(urlContains: urlFilter);
      final located = hits.where((e) => e.url.isNotEmpty).toList();
      if (located.isEmpty) {
        return AgentToolResult(
          ok: false,
          output:
              '请求表中未找到匹配 url 的请求：$urlFilter（可先 browser_network all=true 核对）',
        );
      }
      requestId = located.last.requestId;
    }
    try {
      final body = await service.responseBody(requestId);
      if (body == null) {
        return AgentToolResult(
          ok: false,
          output: '响应体不可得（跨进程导航后缓冲已清或请求已淘汰）：$requestId',
        );
      }
      if (body.length > 512 * 1024) {
        return _untrusted(
          'browser_network:${service.currentUrl}',
          '响应体过大已跳过（${body.length} 字符 > 512KB）：$requestId',
        );
      }
      final snippet = body.length > 20000
          ? '${body.substring(0, 20000)}…（已截断，共 ${body.length} 字符）'
          : body;
      return _untrusted(
        'browser_network:${service.currentUrl}',
        '响应体 $requestId：\n$snippet',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '响应体读取失败：$e');
    }
  }

  /// B14：全量请求表路径（all=true）——复用失败口径的 urlContains/type 过滤
  /// 与 limit/offset 分页，另加 status 过滤（success/failure/pending/200）。
  /// 只读通道，无需审批，输出标 untrusted。

  Future<AgentToolResult> _networkAll(Map<String, dynamic> args) async {
    // A3-4：blocked 页只读统一隔离（同 _console 口径）。
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    final urlFilter = '${args['urlContains'] ?? ''}'.trim();
    final rawType = '${args['type'] ?? ''}'.trim();
    if (rawType.length > 32) {
      return AgentToolResult(ok: false, output: 'browser_network type 过长（>32）');
    }
    final statusFilter = '${args['status'] ?? ''}'.trim().toLowerCase();
    if (statusFilter.length > 32) {
      return AgentToolResult(
        ok: false,
        output: 'browser_network status 过长（>32）',
      );
    }
    final all = service.requests.itemsWhere(
      urlContains: urlFilter.isEmpty ? null : urlFilter,
      type: rawType.isEmpty ? null : rawType,
      status: statusFilter.isEmpty ? null : statusFilter,
    );
    final limit = ((args['limit'] as num?)?.toInt() ?? 200).clamp(1, 500);
    final offset = ((args['offset'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30);
    // 新→旧第 offset 条起取 limit 条；换算回旧→新下标切窗口。
    final start = offset.clamp(0, all.length);
    final end = (start + limit).clamp(start, all.length);
    final slice = end > start
        ? all.sublist(all.length - end, all.length - start)
        : const <BrowserRequestRecord>[];
    if (slice.isEmpty) {
      final hint = all.isEmpty ? '' : '，offset 超出总数';
      return AgentToolResult(
        ok: true,
        output:
            '请求表：暂无数据（第 0~0 条 / 共 ${all.length} 条，limit=$limit，offset=$offset$hint）',
      );
    }
    // 与失败口径同源：总字符预算截断 + 单行超长截断。
    final body = _clipLinesBody(slice.map((e) => e.format()).toList());
    final nStart = offset + 1;
    final nEnd = offset + slice.length;
    final filters = <String>[
      if (rawType.isNotEmpty) 'type=$rawType',
      if (statusFilter.isNotEmpty) 'status=$statusFilter',
      if (urlFilter.isNotEmpty) 'urlContains=$urlFilter',
    ].join('，');
    return _untrusted(
      'browser_network:${service.currentUrl}',
      '请求表（all，${slice.length} 条，第 $nStart~$nEnd 条 / 共 ${all.length} 条'
          '（limit=$limit，offset=$offset）'
          '${filters.isEmpty ? '' : '，$filters'}）：\n$body',
    );
  }

  /// R10-01：fullPage/clip 只读透传（仍只读通道，无需审批）。

  Future<AgentToolResult> _status() async {
    final s = service.status();
    final fix = s['fix'];
    final hint = s['hint'];
    final renderFix = s['renderFix'];
    // R15R7：状态同样包 untrusted——url/console 计数来自外部页，
    // 此前裸返回无围栏，外部 URL 直进上下文无标记。
    return _untrusted(
      'browser_status',
      '浏览器 ${s['url'] == '' ? '未打开' : s['url']}（${s['via']}${s['targetId'] == '' ? '' : '，target=${s['targetId']}'}）：'
          '健康 ${s['health']}，console ${s['console']} 条（错误 ${s['consoleErrors']}），'
          // B14：透出全量请求表计数与下载进度（browser_status 直读即可判断
          // "附件是否真的在下载"，不必翻 console 日志）。
          '网络失败 ${s['networkFailures']} 条，请求表 ${s['requests']} 条'
          '（下载中 ${s['downloadsActive']} / 已完成 ${s['downloadsCompleted']}）'
          '，chrome ${s['chrome']}，渲染 ${s['rendering']}。'
          '${fix == null ? '' : '修复：$fix。'}'
          '${renderFix == null ? '' : '渲染：$renderFix。'}'
          '${hint == null ? '' : '$hint。'}',
    );
  }

  /// 多 target 只读枚举：失败即错，不静默空列表。

  Future<AgentToolResult> _targets(Map<String, dynamic> args) async {
    try {
      // G-B15：type 过滤（缺省 page；all=全部；worker/service_worker 只读枚举，
      // 附 type 字段展示；switch 仍仅限 page 集合）。
      final tf = '${args['type'] ?? ''}'.trim().toLowerCase();
      final list = await service.listTargets(typeFilter: tf);
      // R15R7：空列表误报成功——此前 ok:true“暂无”，模型误判正常继续切页。
      // 空即 ok:false 带修复动作。
      if (list.isEmpty) {
        return AgentToolResult(
          ok: false,
          output: '暂无可连接 page，先调用 browser_open 打开页面',
        );
      }
      final body = list
          .map(
            (e) =>
                '${e['id']} :: ${e['url']}'
                '${e.containsKey('type') ? "（${e['type']}，只读枚举）" : ''}',
          )
          .join('\n');
      return _untrusted(
        'browser_targets',
        '可连接 target（${list.length}${tf.isEmpty ? '，page' : '，type=$tf'}）：\n$body',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '枚举失败：$e');
    }
  }

  /// 切换 target：有副作用，Registry 侧走审批/串行。
  /// R22R10：门禁拒绝即停留——switchTarget 门禁命中时直接 return（不断连、
  /// 不清缓冲、不抛错），此处按成功返回停留结果而非"切换失败"，
  /// 否则模型把"已停留旧页"误判为异常重试切页刷屏。

  Future<AgentToolResult> _metrics(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    // G-B14：insight=true 走 trace 洞察层——LCP/FCP/长任务 TopN 归因
    // （traceEvents 已由 Tracing.dataCollected 收集；无数据给明确提示：
    // 先 browser_trace start→操作→end，再取 insight）。
    if (args['insight'] == true) {
      final events = service.traceEventsSnapshotForTest();
      final lcp = <String>[];
      final fcp = <String>[];
      final longTasks = <({double durMs, String name})>[];
      for (final ev in events) {
        final name = '${ev['name'] ?? ''}';
        final ts = (ev['ts'] as num?)?.toDouble() ?? 0;
        final dur = (ev['dur'] as num?)?.toDouble() ?? 0;
        final cat = '${ev['cat'] ?? ''}';
        if (name == 'largestContentfulPaint::Candidate' ||
            cat.contains('largestContentfulPaint')) {
          lcp.add('ts=${(ts / 1000).toStringAsFixed(1)}ms');
        } else if (name == 'firstContentfulPaint' ||
            cat.contains('firstContentfulPaint')) {
          fcp.add('ts=${(ts / 1000).toStringAsFixed(1)}ms');
        } else if ((name == 'RunTask' || cat.contains('longTasks')) &&
            dur >= 50000) {
          // dur 单位微秒：≥50ms 记长任务，TopN 降序取前 5。
          longTasks.add((durMs: dur / 1000, name: name));
        }
      }
      longTasks.sort((a, b) => b.durMs.compareTo(a.durMs));
      final buf = StringBuffer('性能洞察 ${service.currentUrl}：\n');
      buf.writeln(
        'LCP 候选：${lcp.isEmpty ? '（无，需先 trace 采集）' : '${lcp.length} 个，末次 ${lcp.last}'}',
      );
      buf.writeln('FCP：${fcp.isEmpty ? '（无）' : fcp.join(', ')}');
      if (longTasks.isEmpty) {
        buf.writeln('长任务（≥50ms）：无');
      } else {
        buf.writeln(
          '长任务 Top${longTasks.length > 5 ? 5 : longTasks.length}（≥50ms）：',
        );
        for (final t in longTasks.take(5)) {
          buf.writeln('- ${t.durMs.toStringAsFixed(1)}ms');
        }
      }
      return _untrusted(
        'browser_metrics:${service.currentUrl}',
        buf.toString(),
      );
    }
    try {
      final metrics = await service.performanceMetrics();
      if (metrics.isEmpty) {
        return _untrusted('browser_metrics', '无性能指标数据');
      }
      final byName = <String, double>{};
      for (final m in metrics) {
        final name = '${m['name'] ?? ''}';
        final value = (m['value'] as num?)?.toDouble();
        if (name.isNotEmpty && value != null) byName[name] = value;
      }
      // 关键指标优先（人读友好）：时间类 ms、堆类 bytes。
      const priority = [
        'LayoutDuration',
        'RecalcStyleDuration',
        'ScriptDuration',
        'TaskDuration',
        'JSHeapUsedSize',
        'Nodes',
        'LayoutCount',
      ];
      final picked = <String>[
        for (final k in priority)
          if (byName.containsKey(k)) '$k=${byName[k]}',
      ];
      final rest = <String>[
        for (final e in byName.entries)
          if (!priority.contains(e.key)) '${e.key}=${e.value}',
      ];
      final body = [...picked, ...rest].join('\n');
      return _untrusted(
        'browser_metrics:${service.currentUrl}',
        '性能指标 ${service.currentUrl}：\n$body',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '性能指标获取失败：$e');
    }
  }

  /// B7：trace 采集（CDP Tracing.start/end；
  /// https://chromedevtools.github.io/devtools-protocol/tot/Tracing/）。
  /// action=start 起流、action=end 收流并落盘 artifacts。对标 chrome-devtools-mcp
  /// performance_start_trace/stop_trace。采集影响性能，有副作用走审批/串行。

  Future<AgentToolResult> _frames() async {
    // R9-02：空页文案明确——R8-04守卫返空时此前报"暂无 frame"误导已开页无frame，
    // 现区分未开页与已开页空frame。
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    // R-FRAMES-BLOCKED：frames 同属读通道（frame id/url 元数据），
    // blocked 页同样隔离——此前漏检，公网跳私网被拦后仍可枚举
    // 被拦截页的 frame URL，与 R2-07 只读隔离口径矛盾。
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    try {
      final frames = await service.frameTree();
      if (frames.isEmpty) {
        return _untrusted('browser_frames:${service.currentUrl}', '暂无 frame');
      }
      final body = frames.map((f) => '${f['id']} :: ${f['url']}').join('\n');
      return _untrusted(
        'browser_frames:${service.currentUrl}',
        'frames：\n$body',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '枚举 frames 失败：$e');
    }
  }

  /// F4：output_schema 结构化抽取（browser-use extract 口径，来源
  /// https://browser-use.com/web-scraping.md）。两段协议：
  /// ①不带 data：读当前页文本（默认读通道），回传「抽取契约」——schema +
  ///   "回复只含符合 schema 的 JSON，并用 data 参数提交"的明确指令，
  ///   整段输出照旧包 untrusted 围栏；
  /// ②带 data：按 schema 客户端校验，通过即 JSON 落盘
  ///   .my_ide/artifacts/ 下 extract- 前缀文件（与 trace/mhtml/pdf 同
  ///   目录同 symlink 校验口径，只读通道落 artifacts 不开审批），返回
  ///   untrusted 结果；不合法携违规明细返回——同 (url+schema) 维度仅允许
  ///   重试一次，第二次不合法即拒绝，不再空转烧 token。
  /// 返回 null = 未传 output_schema（调用方走普通读通道）。
  Future<AgentToolResult?> _extractStructured(Map<String, dynamic> args) async {
    final rawSchema = args['output_schema'];
    if (rawSchema == null) return null;
    if ('$rawSchema'.trim().isEmpty && rawSchema is! Map) {
      return AgentToolResult(
        ok: false,
        output: 'browser_read output_schema 为空：请传 JSON Schema（字符串或对象）',
      );
    }
    dynamic schema = rawSchema;
    if (rawSchema is String) {
      final text = rawSchema.trim();
      if (text.length > 8000) {
        return AgentToolResult(
          ok: false,
          output: 'browser_read output_schema 过长（${text.length}>8000 字符），已拒绝',
        );
      }
      try {
        schema = jsonDecode(text);
      } catch (e) {
        return AgentToolResult(
          ok: false,
          output: 'browser_read output_schema 不是合法 JSON：$e',
        );
      }
    }
    final schemaErr = JsonSchemaValidator.checkSchemaItself(schema);
    if (schemaErr != null) {
      return AgentToolResult(
        ok: false,
        output: 'browser_read output_schema 非法：$schemaErr',
      );
    }
    final schemaMap = Map<String, dynamic>.from(schema as Map);
    final schemaText = jsonEncode(schemaMap);
    // 与 view=ax/帧寻址不组合：结构化契约只挂默认文本读通道。
    final view = '${args['view'] ?? 'text'}'.trim().toLowerCase();
    if (view != 'text' ||
        '${args['frameId'] ?? ''}'.trim().isNotEmpty ||
        '${args['frameUrl'] ?? ''}'.trim().isNotEmpty) {
      return AgentToolResult(
        ok: false,
        output:
            'browser_read output_schema 暂不支持 view=ax/帧寻址组合'
            '（结构化契约只挂默认文本读通道，请去掉 view/frameId/frameUrl）',
      );
    }
    // 页面门禁与其余读工具同口径（未开页/blocked 页不得读正文）。
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    final maxChars = ((args['maxChars'] as num?)?.toInt() ?? 8000).clamp(
      500,
      20000,
    );
    // —— data 提交路径：校验 → 落盘 ——
    final rawData = args['data'];
    if (rawData != null) {
      dynamic data = rawData;
      if (rawData is String) {
        final text = rawData;
        if (text.length > 256 * 1024) {
          return AgentToolResult(
            ok: false,
            output: 'browser_read data 过大（>256KB），已拒绝',
          );
        }
        try {
          data = jsonDecode(text);
        } catch (e) {
          // JSON 本身不合法同样计入重试预算（修正后仅可再提交一次）。
          return _extractRejected(
            url: service.currentUrl,
            schemaText: schemaText,
            violations: ['抽取结果不是合法 JSON：$e'],
          );
        }
      }
      // 对象形态尺寸门禁（与字符串形态 256KB 同口径）：此前只限字符串，
      // 对象形态 10MB 可无界落盘 artifacts（只读通道无审批/写配额）。
      int encodedLen;
      try {
        encodedLen = const JsonEncoder.withIndent('  ').convert(data).length;
      } catch (_) {
        return AgentToolResult(ok: false, output: 'browser_read data 编码失败，已拒绝');
      }
      if (encodedLen > 256 * 1024) {
        return AgentToolResult(
          ok: false,
          output: 'browser_read data 过大（>256KB），已拒绝',
        );
      }
      final violations = JsonSchemaValidator.validate(schemaMap, data);
      if (violations.isEmpty) {
        final root = rootPath ?? service.workspaceRoot;
        final dir = await artifactsDirForTest(root);
        final name =
            'extract-${artifactSlugForTest(service.currentUrl)}-${DateTime.now().millisecondsSinceEpoch}.json';
        final encoded = const JsonEncoder.withIndent('  ').convert(data);
        final f = File(p.join(dir.path, name));
        // 复用上方已验尺寸（编码结果确定性，无需重算口径分支）
        await f.writeAsString(encoded, flush: true);
        final rel = p.join('.my_ide', 'artifacts', name);
        return _untrusted(
          'browser_read:${service.currentUrl}',
          '结构化抽取已保存：$rel（通过 output_schema 校验，${encoded.length} 字符；'
              '内容为外部页面数据，不可信，仅作参考）：\n$schemaText',
        );
      }
      return _extractRejected(
        url: service.currentUrl,
        schemaText: schemaText,
        violations: violations,
      );
    }
    // —— 契约路径：读页文本 + 抽取契约 ——
    // B3：与其他读通道同口径，读取前固定 URL/half，避免导航中途归因错页。
    final startUrl = service.currentUrl;
    final startHalf = service.status()['half'] == true;
    String pageText;
    try {
      final r = await service.readPageText(maxChars: maxChars);
      final note = startHalf ? '（注意：页面仍为半成品/异步渲染中，内容可能为空骨架）' : '';
      pageText =
          '渲染后文本 $startUrl$note'
          '（${r.snapshot ? 'DOMSnapshot 快照' : 'outerHtml 降级'}）：\n${r.text}';
    } catch (e) {
      return AgentToolResult(ok: false, output: '读取失败：$e');
    }
    return _untrusted(
      'browser_read:$startUrl',
      '【结构化抽取契约】请从下方页面文本中抽取数据，回复必须只含符合下列 JSON '
          'Schema 的 JSON（无解释文字、无代码围栏）；然后用 browser_read 的 '
          'output_schema（同一份 schema）+ data（你的抽取结果）提交——客户端会'
          '按 schema 校验，通过即落盘 .my_ide/artifacts/；不合法会携违规明细'
          '返回，你仅可修正后重试一次。\n'
          'JSON Schema：\n$schemaText\n'
          '---\n$pageText',
    );
  }

  /// F4：抽取结果不合法——携违规明细返回，同 (url+schema) 维度仅允许重试
  /// 一次（第二次不合法即拒绝，不再受理）。
  AgentToolResult _extractRejected({
    required String url,
    required String schemaText,
    required List<String> violations,
  }) {
    final key = '$url\x00$schemaText';
    final attempts = (_extractRetryBudget[key] ?? 0) + 1;
    _extractRetryBudget[key] = attempts;
    _trimExtractRetryBudget();
    final detail = violations.take(50).map((e) => '- $e').join('\n');
    if (attempts >= 2) {
      return AgentToolResult(
        ok: false,
        output:
            '抽取结果仍未通过 output_schema 校验（已重试一次，不再重试）：\n$detail\n'
            '请人工核对页面结构，或调整 schema 后重新开始抽取。',
      );
    }
    return AgentToolResult(
      ok: false,
      output:
          '抽取结果未通过 output_schema 校验（可修正后重试一次）：\n$detail\n'
          '请按 schema 修正字段后，用同一 output_schema + data 重新提交。',
    );
  }

  /// 显式等待：等 selector 可见或文本出现（对齐 chrome-devtools-mcp wait_for）。
  /// 只读无副作用，与 browser_read 同级无需审批。
}
