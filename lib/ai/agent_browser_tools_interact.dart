part of 'agent_browser_tools.dart';

/// 交互注入
extension AgentBrowserToolsInteract on AgentBrowserTools {
  Future<AgentToolResult> _click(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    final selector = '${args['selector'] ?? ''}'.trim();
    // B2-1：ref 与 selector 二选一——ref 为快照 eN，经 ref 表解析（DOM 变更
    // 即 stale 明确报错），优先 selector 向后兼容。
    final ref = '${args['ref'] ?? ''}'.trim();
    if (selector.isEmpty && ref.isEmpty) {
      return AgentToolResult(ok: false, output: 'browser_click 缺少 selector 或 ref');
    }
    final force = args['force'] == true;
    // C1：OOPIF 帧寻址——frameId|frameUrl 指定时走子会话 JS 注入点击
    // （Input 域合成事件主连接无法路由到子会话文档，el.click() 对帧内
    // 业务逻辑等效）；与 selector 组合使用（ref 指向主文档快照不适用帧内）。
    final frameIdArg = '${args['frameId'] ?? ''}'.trim();
    final frameUrlArg = '${args['frameUrl'] ?? ''}'.trim();
    if (frameIdArg.isNotEmpty || frameUrlArg.isNotEmpty) {
      if (selector.isEmpty) {
        return AgentToolResult(
          ok: false,
          output: 'browser_click 帧寻址需 selector（ref 为主文档快照编号，不适用帧内）',
        );
      }
      try {
        final out = await service.clickInFrame(
          selector,
          frameId: frameIdArg.isEmpty ? null : frameIdArg,
          frameUrl: frameUrlArg.isEmpty ? null : frameUrlArg,
        );
        return _untrusted(
          'browser_click:${service.currentUrl}',
          '点击（frame=${frameIdArg.isEmpty ? frameUrlArg : frameIdArg}）：\n$out',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: '点击失败：$e');
      }
    }
    // C4：fileChooserFiles 可选回填——点击触发原生文件选择器时（自定义
    // 上传按钮），开启拦截并经 DOM.setFileInputFiles 回填工作区内文件。
    final rawChooser = args['fileChooserFiles'];
    final chooserFiles = <String>[
      if (rawChooser is List)
        for (final f in rawChooser)
          if ('$f'.trim().isNotEmpty) '$f'.trim(),
    ];
    if (chooserFiles.length > 10) {
      return AgentToolResult(
        ok: false,
        output: 'fileChooserFiles 最多 10 个文件',
      );
    }
    // A3-4：try 收窄到点击本身——此前 autoSnapshot 在同一 try 内，
    // 点击已成功但快照抛错整条返回 ok:false"点击失败"，误导模型重试
    // （二次点击副作用）。点击失败维持原口径；快照失败仅降级为注记。
    final String out;
    try {
      out = await service.click(
        selector,
        force: force,
        fileChooserFiles: chooserFiles,
        ref: ref.isEmpty ? null : ref,
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '点击失败：$e');
    }
    String result = out;
    if (args['autoSnapshot'] == true) {
      // B2-6：可选动作后快照——一次点击返回即可判断新状态（弹对话框/
      // 跳转/新元素出现），无需额外 read 调用；默认关保持输出体积。
      // C2：autoSnapshot 前复检 blocked——点击导致跳转被门禁拒绝后
      // （_urlBlocked=true），工具层 snapshot 无守卫会把私页 DOM 读进输出。
      // 以工具层实际口径为准（同 _eval/_read 的 blocked 隔离），blocked 即
      // 跳过快照并在输出标注。
      if (service.urlBlocked) {
        result = '$out\n—— 动作后快照跳过：当前页面被门禁拦截（blocked）——';
      } else {
        try {
          final snap = await service.snapshot(maxNodes: 40);
          result = '$out\n—— 动作后快照 ——\n$snap';
        } catch (e) {
          result = '$out\n—— 动作后快照失败（点击本身已成功）：$e ——';
        }
      }
    }
    return _untrusted(
      'browser_click:${service.currentUrl}',
      '点击 ${selector.isEmpty ? 'ref $ref' : selector}：\n$result',
    );
  }

  /// 输入：有副作用，走 browser_eval 同通道审批（Registry 侧）。

  Future<AgentToolResult> _fill(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    // C1：OOPIF 帧寻址——frameId|frameUrl 指定时走子会话 JS 注入填表
    // （原生 setter + input/change 事件，受控组件口径）。仅单 selector
    // 口径，fields 批量与帧寻址不组合。
    final frameIdArg = '${args['frameId'] ?? ''}'.trim();
    final frameUrlArg = '${args['frameUrl'] ?? ''}'.trim();
    if (frameIdArg.isNotEmpty || frameUrlArg.isNotEmpty) {
      final selector = '${args['selector'] ?? ''}'.trim();
      final text = '${args['text'] ?? ''}';
      if (selector.isEmpty) {
        return AgentToolResult(
          ok: false,
          output: 'browser_fill 帧寻址需 selector + text（ref/fields 不适用帧内）',
        );
      }
      try {
        final out = await service.fillInFrame(
          selector,
          text,
          frameId: frameIdArg.isEmpty ? null : frameIdArg,
          frameUrl: frameUrlArg.isEmpty ? null : frameUrlArg,
        );
        return _untrusted(
          'browser_fill:${service.currentUrl}',
          '填充（frame=${frameIdArg.isEmpty ? frameUrlArg : frameIdArg}）：\n$out',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: '填充失败：$e');
      }
    }
    // R20-F5：fields 批量填表——数组逐项填充、逐字段收集结果，部分失败
    // 不整批失败（chrome-devtools-mcp fill_form 口径：单工具多字段省轮次）。
    // 上限 20 项；每项 {selector?|ref?, text, slowly?, sensitive?}。
    // 批量输出含页面派生文本，恒包 untrusted；ok=全部成功。
    final rawFields = args['fields'];
    if (rawFields is List && rawFields.isNotEmpty) {
      final lines = <String>[];
      var okCount = 0;
      var attempted = 0;
      for (var i = 0; i < rawFields.length; i++) {
        if (attempted >= 20) {
          lines.add('（超出 20 项上限，截断 ${rawFields.length - i} 项）');
          break;
        }
        final item = rawFields[i];
        if (item is! Map) {
          attempted++;
          lines.add('$attempted. 跳过：fields 项须为对象');
          continue;
        }
        attempted++;
        final r = await _fillOne(
          Map<String, dynamic>.from(item),
          allowAutoSnapshot: false,
        );
        if (r.$1) okCount++;
        lines.add('$attempted. ${r.$2}');
      }
      final source = 'browser_fill:${service.currentUrl}';
      return AgentToolResult(
        ok: okCount == attempted && attempted > 0,
        untrusted: true,
        source: source,
        output: wrapUntrustedToolOutput(
          source: source,
          body: '批量输入（$okCount/$attempted 成功）：\n${lines.join('\n')}',
        ),
      );
    }
    final r = await _fillOne(args);
    if (!r.$1) {
      // 单字段失败保持旧口径：不包 untrusted（错误文本无页面内容）。
      return AgentToolResult(ok: false, output: r.$2);
    }
    return _untrusted('browser_fill:${service.currentUrl}', r.$2);
  }

  /// R20-F5：单字段填充核心（旧 _fill 主体抽取）。返回 (ok, 已脱敏输出)。
  /// [allowAutoSnapshot]=false 供批量路径禁用逐项快照（上下文爆炸）。
  Future<(bool, String)> _fillOne(
    Map<String, dynamic> args, {
    bool allowAutoSnapshot = true,
  }) async {
    final selector = '${args['selector'] ?? ''}'.trim();
    // B2-1：ref 与 selector 二选一（见 _click 同口径）。
    final ref = '${args['ref'] ?? ''}'.trim();
    final text = '${args['text'] ?? ''}';
    if (selector.isEmpty && ref.isEmpty) {
      return (false, 'browser_fill 缺少 selector 或 ref');
    }
    // B13：slowly 逐字符输入——insertText 不触发只监听 key* 事件的输入框
    // （验证码/掩码/自绘组件）的 per-char onChange。默认 false 保持
    // insertText 整段快口径。
    final slowly = args['slowly'] == true;
    // B2-8：sensitive 占位符表（browser-use sensitive_data 口径）——text 中
    // 的 {{name}} 在 service 键入时替换为真实值，真实值不回显到工具输出、
    // 审计日志与对话历史（模型只见占位符）。键 ≤64 字符、单值 ≤200 字符、
    // 最多 8 个。
    final sensitive = <String, String>{};
    final rawSensitive = args['sensitive'];
    if (rawSensitive is Map) {
      for (final e in rawSensitive.entries) {
        final k = '${e.key}'.trim();
        final v = '${e.value}';
        if (k.isEmpty || k.length > 64 || v.length > 200) {
          return (false, 'sensitive 参数非法（键 ≤64、值 ≤200 字符）');
        }
        sensitive[k] = v;
      }
      if (sensitive.length > 8) {
        return (false, 'sensitive 最多 8 个占位符');
      }
    }
    try {
      var out = slowly
          ? await service.fillSlowly(
              selector,
              text,
              ref: ref.isEmpty ? null : ref,
              sensitive: sensitive,
            )
          : await service.fill(
              selector,
              text,
              ref: ref.isEmpty ? null : ref,
              sensitive: sensitive,
            );
      // B2-6：可选动作后快照（同 browser_click 口径）。
      // C2：autoSnapshot 前复检 blocked（同 _click，防私页 DOM 外泄）。
      // R20-F5：批量路径 allowAutoSnapshot=false（逐项快照即上下文爆炸）。
      if (allowAutoSnapshot && args['autoSnapshot'] == true) {
        if (service.urlBlocked) {
          out = '$out\n—— 动作后快照跳过：当前页面被门禁拦截（blocked）——';
        } else {
          final snap = await service.snapshot(maxNodes: 40);
          out = '$out\n—— 动作后快照 ——\n$snap';
        }
      }
      // B2-8：输出兜底脱敏——错误/快照路径任何真实值出现即替换回占位符。
      final body = redactSensitiveForTest(
        '输入 ${selector.isEmpty ? 'ref $ref' : selector}：\n$out',
        sensitive,
      );
      return (true, body);
    } catch (e) {
      return (false, redactSensitiveForTest('输入失败：$e', sensitive));
    }
  }

  Future<AgentToolResult> _eval(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    // R2-07：blocked页只读隔离（同_read口径）——eval 同样可外传私页内容。
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再执行',
      );
    }
    final js = '${args['js'] ?? ''}';
    if (js.trim().isEmpty) {
      return AgentToolResult(ok: false, output: 'browser_eval 缺少 js');
    }
    // R3-M9：userGesture 可选项（剪贴板等需手势 API 用）。
    // 清单高1：contextId 指定帧执行上下文（iframe 内 eval 用）。
    final userGesture = args['userGesture'] == true;
    // C1：OOPIF 帧寻址——frameId|frameUrl 指定时走子会话 evaluateInFrame
    //（此前报"目标上下文不可寻址"）。read_only 与帧寻址不组合（子会话
    // 通道无 throwOnSideEffect，拒绝以防只读语义名存实亡）。
    final frameIdArg = '${args['frameId'] ?? ''}'.trim();
    final frameUrlArg = '${args['frameUrl'] ?? ''}'.trim();
    if (frameIdArg.isNotEmpty || frameUrlArg.isNotEmpty) {
      final readOnly = args['read_only'] == true;
      if (readOnly) {
        return AgentToolResult(
          ok: false,
          output: '帧寻址暂不支持 read_only（子会话通道无副作用守卫）；'
              '只读探查请走主文档 contextId 口径',
        );
      }
      try {
        final out = await service.evaluateInFrame(
          js,
          frameId: frameIdArg.isEmpty ? null : frameIdArg,
          frameUrl: frameUrlArg.isEmpty ? null : frameUrlArg,
        );
        return _untrusted(
          'browser_eval:${service.currentUrl}',
          '执行结果（frame=${frameIdArg.isEmpty ? frameUrlArg : frameIdArg}）：\n$out',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: '执行失败：$e');
      }
    }
    // GB8：read_only 只读模式（默认 false）——Runtime.evaluate
    // throwOnSideEffect:true，副作用表达式被 V8 拒绝（EvalError），纯读取
    // 返回。blocked/untrusted 页无风险探查用。
    final readOnly = args['read_only'] == true;
    int? contextId;
    final rawCtx = args['contextId'];
    if (rawCtx is num) {
      contextId = rawCtx.toInt();
    } else if (rawCtx is String) {
      contextId = int.tryParse(rawCtx.trim());
    }
    try {
      final out = await service.evaluate(
        js,
        userGesture: userGesture,
        contextId: contextId,
        readOnly: readOnly,
      );
      return _untrusted(
        'browser_eval:${service.currentUrl}',
        '执行结果${readOnly ? '（read_only）' : ''}：\n$out',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '执行失败：$e');
    }
  }

  /// C1（对标 chrome-devtools-mcp get_css_styles）：selector → 注入脚本取
  /// computed style 核心属性摘要 + getBoundingClientRect（Runtime.evaluate，
  /// 不新增 CDP 域依赖）。只读工具：未开页/blocked 页与 _eval 同口径显式
  /// 报错；元素未匹配 ok:false（不静默空结果）。
  Future<AgentToolResult> _css(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(
        ok: false,
        output: '尚未打开页面，先调用 browser_open',
      );
    }
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output:
            '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再执行',
      );
    }
    final selector = '${args['selector'] ?? ''}'.trim();
    if (selector.isEmpty) {
      return AgentToolResult(ok: false, output: 'browser_css 缺少 selector');
    }
    // E6：pseudo（如':hover'）走 CDP CSS.forcePseudoState 伪类态读取，
    // CSS 域失败自动降级 Runtime.evaluate 原路径（BrowserCssTool 内部）。
    final pseudo = '${args['pseudo'] ?? ''}'.trim();
    try {
      final raw = pseudo.isEmpty
          ? await service.evaluate(BrowserCssTool.evalScript(selector))
          : await BrowserCssTool.readStyles(
              selector: selector,
              pseudo: pseudo,
              cdp: (method, params) => service.cdp(method, params),
              evaluateScript: (js) => service.evaluate(js),
            );
      final formatted = BrowserCssTool.format(raw);
      if (formatted == null) {
        return AgentToolResult(
          ok: false,
          output: '未找到匹配元素：$selector（页面：${service.currentUrl}）',
        );
      }
      return _untrusted(
        'browser_css:${service.currentUrl}',
        formatted,
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '读取元素样式失败：$e');
    }
  }

  /// G2-4 共享：20K 字符预算截断（R3-BR3/R2-BR8 口径单源化）——首尾保留
  /// 可定位、中间省略 N 条，单行超 1000 单独截断。lines 为待输出行。

  Future<AgentToolResult> _drag(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    final from = '${args['from'] ?? args['src'] ?? ''}'.trim();
    final to = '${args['to'] ?? args['dst'] ?? ''}'.trim();
    // B2-1：双端 ref 与 selector 二选一（见 _click 同口径）。
    final fromRef = '${args['fromRef'] ?? args['srcRef'] ?? ''}'.trim();
    final toRef = '${args['toRef'] ?? args['dstRef'] ?? ''}'.trim();
    if ((from.isEmpty && fromRef.isEmpty) || (to.isEmpty && toRef.isEmpty)) {
      return AgentToolResult(ok: false, output: 'browser_drag 缺少 from/to');
    }
    // B11：HTML5 dataTransfer 数据项（可选）——{"text/plain":"hello"}。
    // 页面 dragover/drop 读 dataTransfer 才放行的场景必须带，否则合成拖拽
    // 被业务侧拒收。非 Map 或空表视为未提供。
    Map<String, dynamic>? dt;
    final rawDt = args['dataTransfer'];
    if (rawDt is Map && rawDt.isNotEmpty) {
      dt = Map<String, dynamic>.from(rawDt);
    }
    try {
      final out = await service.drag(
        from,
        to,
        dataTransfer: dt,
        srcRef: fromRef.isEmpty ? null : fromRef,
        dstRef: toRef.isEmpty ? null : toRef,
      );
      return _untrusted(
        'browser_drag:${service.currentUrl}',
        '拖拽 ${from.isEmpty ? 'ref $fromRef' : from} → '
        '${to.isEmpty ? 'ref $toRef' : to}：\n$out',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '拖拽失败：$e');
    }
  }

  Future<AgentToolResult> _select(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    final selector = '${args['selector'] ?? ''}'.trim();
    // B2-1：ref 与 selector 二选一（见 _click 同口径）。
    final ref = '${args['ref'] ?? ''}'.trim();
    final value = '${args['value'] ?? ''}';
    if (selector.isEmpty && ref.isEmpty) {
      return AgentToolResult(ok: false, output: 'browser_select 缺少 selector 或 ref');
    }
    try {
      final out = await service.selectOption(
        selector,
        value,
        ref: ref.isEmpty ? null : ref,
      );
      return _untrusted(
        'browser_select:${service.currentUrl}',
        '选择 ${selector.isEmpty ? 'ref $ref' : selector}=$value：\n$out',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '选择失败：$e');
    }
  }

  Future<AgentToolResult> _upload(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    final selector = '${args['selector'] ?? ''}'.trim();
    // B2-1：ref 与 selector 二选一（见 _click 同口径）。
    final ref = '${args['ref'] ?? ''}'.trim();
    final file = '${args['file'] ?? args['path'] ?? ''}'.trim();
    if ((selector.isEmpty && ref.isEmpty) || file.isEmpty) {
      return AgentToolResult(
        ok: false,
        output: 'browser_upload 缺少 selector 或 ref/file',
      );
    }
    // C3：dropzone=true 拖放区上传——目标为自定义拖放上传区（无 file input
    // 可回填）时，读本地文件（≤8MB，zone 门禁与 uploadFile 同口径）经
    // Runtime.evaluate 在页面合成 File+DataTransfer 派发 drop。
    if (args['dropzone'] == true) {
      try {
        final out = await service.uploadDropzone(
          selector,
          file,
          ref: ref.isEmpty ? null : ref,
        );
        // 页面侧 JSON：{files, names, prevented}；未 preventDefault 提示
        // （drop 处理器可能未挂/未消费文件）。
        var prevented = true;
        var files = 0;
        try {
          final decoded = jsonDecode(out);
          if (decoded is Map) {
            prevented = decoded['prevented'] == true;
            files = (decoded['files'] as num?)?.toInt() ?? 0;
          }
        } catch (_) {}
        final note = prevented
            ? ''
            : '\n注意：目标未 preventDefault drop（可能未挂 drop 处理器，'
                '文件未必被页面消费，请用 browser_read/browser_eval 复核）';
        return _untrusted(
          'browser_upload:${service.currentUrl}',
          '拖放上传 $file → ${selector.isEmpty ? 'ref $ref' : selector}'
          '（合成 File+DataTransfer，文件数 $files）：\n$out$note',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: '拖放上传失败：$e');
      }
    }
    try {
      final out = await service.uploadFile(
        selector,
        file,
        ref: ref.isEmpty ? null : ref,
      );
      return _untrusted(
        'browser_upload:${service.currentUrl}',
        '上传 $file → ${selector.isEmpty ? 'ref $ref' : selector}：\n$out',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '上传失败：$e');
    }
  }

  Future<AgentToolResult> _press(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    final key = '${args['key'] ?? ''}'.trim();
    if (key.isEmpty) {
      return AgentToolResult(ok: false, output: 'browser_press 缺少 key');
    }
    // R6-B2：修饰键透传——pressKey 信封本就支持 modifiers（Ctrl+C/换行
    // 组合键），此前工具层恒丢致组合键不可表达。显式解析 ctrl/meta/shift。
    var modifiers = 0;
    final ctrl = args['ctrl'] == true || args['control'] == true;
    final meta = args['meta'] == true || args['cmd'] == true;
    final shift = args['shift'] == true;
    final alt = args['alt'] == true;
    if (ctrl || meta) modifiers |= (ctrl ? 2 : 0) | (meta ? 4 : 0);
    if (shift) modifiers |= 8;
    if (alt) modifiers |= 1;
    // C3：布尔修饰合成优先——显式 modifiers 仅在无布尔键时生效，
    // 避免回填 0/显式值覆盖 ctrl/meta/shift/alt 合成位。
    final rawMod = args['modifiers'];
    if (modifiers == 0 && rawMod is int && rawMod >= 0 && rawMod <= 15) {
      modifiers = rawMod;
    }
    try {
      final out = await service.pressKey(key, modifiers: modifiers);
      return _untrusted(
        'browser_press:${service.currentUrl}',
        '按键 $key：\n$out',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '按键失败：$e');
    }
  }

  Future<AgentToolResult> _scroll(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    final selector = '${args['selector'] ?? ''}'.trim();
    // B2-1：ref 与 selector 二选一（见 _click 同口径）。
    final ref = '${args['ref'] ?? ''}'.trim();
    // H3：gesture=true 改发 Input.synthesizeScrollGesture 真实滚动手势
    // （方向=元素相对视口中心偏移；旧内核 -32601 自动回退滚轮并注明）。
    // 不传 gesture 走既有 scrollIntoViewIfNeeded 行为不变。
    if (args['gesture'] == true) {
      final srcRaw =
          '${args['gestureSourceType'] ?? 'mouse'}'.trim().toLowerCase();
      if (srcRaw != 'mouse' && srcRaw != 'touch') {
        return AgentToolResult(
          ok: false,
          output: 'gestureSourceType 非法：$srcRaw（可选 mouse/touch）',
        );
      }
      int? speed;
      final rawSpeed = args['speed'];
      if (rawSpeed != null) {
        final n = rawSpeed is num ? rawSpeed.toInt() : int.tryParse('$rawSpeed');
        if (n == null || n < 1 || n > 10000) {
          return AgentToolResult(
            ok: false,
            output: 'speed 越界：$rawSpeed（1~10000 px/s）',
          );
        }
        speed = n;
      }
      if (selector.isEmpty && ref.isEmpty) {
        return AgentToolResult(ok: false, output: 'browser_scroll 缺少 selector 或 ref');
      }
      try {
        final out = await service.scrollGestureTo(
          selector,
          ref: ref.isEmpty ? null : ref,
          gestureSourceType: srcRaw,
          speed: speed,
        );
        return _untrusted(
          'browser_scroll:${service.currentUrl}',
          '手势滚动到 ${selector.isEmpty ? 'ref $ref' : selector}：\n$out',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: '手势滚动失败：$e');
      }
    }
    if (selector.isEmpty && ref.isEmpty) {
      return AgentToolResult(ok: false, output: 'browser_scroll 缺少 selector 或 ref');
    }
    try {
      final out = await service.scrollTo(
        selector,
        ref: ref.isEmpty ? null : ref,
      );
      return _untrusted(
        'browser_scroll:${service.currentUrl}',
        '滚动到 ${selector.isEmpty ? 'ref $ref' : selector}：\n$out',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '滚动失败：$e');
    }
  }

  Future<AgentToolResult> _hover(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    final selector = '${args['selector'] ?? ''}'.trim();
    // B2-1：ref 与 selector 二选一（见 _click 同口径）。
    final ref = '${args['ref'] ?? ''}'.trim();
    if (selector.isEmpty && ref.isEmpty) {
      return AgentToolResult(ok: false, output: 'browser_hover 缺少 selector 或 ref');
    }
    // R2-M5：hover 同样 force 跳过遮挡检查。
    final force = args['force'] == true;
    try {
      final out = await service.hover(
        selector,
        force: force,
        ref: ref.isEmpty ? null : ref,
      );
      return _untrusted(
        'browser_hover:${service.currentUrl}',
        '悬停 ${selector.isEmpty ? 'ref $ref' : selector}：\n$out',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '悬停失败：$e');
    }
  }

  Future<AgentToolResult> _dialog(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    // R5-05：默认拒——缺accept此前默认true误接受原生框，现默认false dismiss。
    final accept = args['accept'] == true;
    final promptText = args['promptText'] == null
        ? null
        : '${args['promptText']}';
    try {
      final out = await service.dialogAccept(accept, promptText: promptText);
      return _untrusted('browser_dialog:${service.currentUrl}', '对话框：\n$out');
    } catch (e) {
      return AgentToolResult(ok: false, output: '对话框处理失败：$e');
    }
  }

  /// 20h：触屏事件注入（browser_touch，service 侧 Input.dispatchTouchEvent
  /// tap/swipe 序列，派发前自动开启触屏模拟）。action=tap：x/y 必填；
  /// action=swipe：fromX/fromY/toX/toY 必填、steps 可选（2~100，默认 8，
  /// service 侧下限 2 防零步序列）。坐标均为页面 CSS 像素（与 browser_click
  /// 的 quad 坐标同空间），非归一化值。有副作用（页面输入注入），
  /// blocked 页纳入写隔离（_writeToolsBlocked）。
  Future<AgentToolResult> _touch(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    final action = '${args['action'] ?? ''}'.trim().toLowerCase();
    if (action != 'tap' && action != 'swipe') {
      return AgentToolResult(
        ok: false,
        output: 'browser_touch action 非法（tap/swipe）：$action',
      );
    }
    double? numAt(String key) => AgentBrowserTools._toFiniteDouble(args[key]);
    if (action == 'tap') {
      final x = numAt('x');
      final y = numAt('y');
      if (x == null || y == null) {
        return AgentToolResult(
          ok: false,
          output: 'browser_touch tap 需要 x/y（页面 CSS 像素，非归一化）',
        );
      }
      if (x < 0 || y < 0) {
        return AgentToolResult(
          ok: false,
          output: 'browser_touch 坐标越界（须非负）：($x, $y)',
        );
      }
      try {
        await service.touchTap(x, y);
        return _untrusted(
          'browser_touch:${service.currentUrl}',
          '已触摸点击 (${AgentBrowserTools._fmtNum(x)}, ${AgentBrowserTools._fmtNum(y)})',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: '触摸点击失败：$e');
      }
    }
    final fromX = numAt('fromX');
    final fromY = numAt('fromY');
    final toX = numAt('toX');
    final toY = numAt('toY');
    if (fromX == null || fromY == null || toX == null || toY == null) {
      return AgentToolResult(
        ok: false,
        output:
            'browser_touch swipe 需要 fromX/fromY/toX/toY（页面 CSS 像素，非归一化）',
      );
    }
    if (fromX < 0 || fromY < 0 || toX < 0 || toY < 0) {
      return AgentToolResult(
        ok: false,
        output: 'browser_touch 坐标越界（须非负）：($fromX, $fromY) → ($toX, $toY)',
      );
    }
    var steps = 8;
    final rawSteps = args['steps'];
    if (rawSteps != null) {
      final n = rawSteps is num
          ? rawSteps.toInt()
          : int.tryParse('$rawSteps'.trim());
      if (n == null || n < 2 || n > 100) {
        return AgentToolResult(
          ok: false,
          output: 'browser_touch steps 非法（2~100）：$rawSteps',
        );
      }
      steps = n;
    }
    try {
      await service.touchSwipe(
        fromX: fromX,
        fromY: fromY,
        toX: toX,
        toY: toY,
        steps: steps,
      );
      return _untrusted(
        'browser_touch:${service.currentUrl}',
        '已触摸滑动 '
        '(${AgentBrowserTools._fmtNum(fromX)}, ${AgentBrowserTools._fmtNum(fromY)}) → '
        '(${AgentBrowserTools._fmtNum(toX)}, ${AgentBrowserTools._fmtNum(toY)})'
        '（$steps 步插值）',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '触摸滑动失败：$e');
    }
  }

  /// 20j：窗口查询/设置（browser_window，Browser.getWindowForTarget /
  /// Browser.setWindowBounds，service 侧先查 windowId 再下发）。无参数=查询
  /// （返回 windowId 与 bounds：left/top/width/height/windowState）；
  /// x/y/width/height（正整数，任意组合）或 windowState=设置（state 与
  /// 几何同传时拆两次调用，state 优先）。设置有副作用，blocked 页纳入
  /// 写隔离（_writeToolsBlocked）。
  Future<AgentToolResult> _window(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    const states = {'normal', 'minimized', 'maximized', 'fullscreen'};
    final rawState = args['windowState'];
    final windowState = '${rawState ?? ''}'.trim().toLowerCase();
    if (rawState != null && !states.contains(windowState)) {
      return AgentToolResult(
        ok: false,
        output:
            'browser_window windowState 非法（normal/minimized/maximized/fullscreen）：$rawState',
      );
    }
    // x/y/width/height：正整数（num 或数字串，拒绝小数/0/负数）。
    final geom = <String, int?>{};
    for (final key in const ['x', 'y', 'width', 'height']) {
      final raw = args[key];
      if (raw == null) continue;
      final num? n = raw is num ? raw : num.tryParse('$raw'.trim());
      if (n == null || n <= 0 || n != n.truncateToDouble()) {
        return AgentToolResult(
          ok: false,
          output: 'browser_window $key 非法（须为正整数）：$raw',
        );
      }
      geom[key] = n.toInt();
    }
    final hasGeom = geom.isNotEmpty;
    final hasState = rawState != null;
    if (!hasGeom && !hasState) {
      try {
        final info = await service.windowBounds();
        final bounds = (info['bounds'] as Map?) ?? const {};
        String at(String k) => '${bounds[k] ?? '-'}';
        return _untrusted(
          'browser_window:${service.currentUrl}',
          'windowId=${info['windowId'] ?? '-'}\n'
          'bounds: left=${at('left')}, top=${at('top')}, '
          'width=${at('width')}, height=${at('height')}, '
          'windowState=${at('windowState')}',
        );
      } catch (e) {
        return AgentToolResult(ok: false, output: '窗口查询失败：$e');
      }
    }
    try {
      await service.setWindowBoundsEx(
        x: geom['x'],
        y: geom['y'],
        width: geom['width'],
        height: geom['height'],
        windowState: hasState ? windowState : null,
      );
      return _untrusted(
        'browser_window:${service.currentUrl}',
        '已设置窗口'
        '${hasState ? '（windowState=$windowState）' : ''}'
        '${hasGeom
            ? '（left=${geom['x'] ?? '-'}, top=${geom['y'] ?? '-'}, '
                'width=${geom['width'] ?? '-'}, height=${geom['height'] ?? '-'}）'
            : ''}',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '窗口设置失败：$e');
    }
  }
}
