part of 'browser_service.dart';

/// 迭代规则3 F1/F2：测试断言探针（browser_assert）与元素高亮（browser_highlight）
/// 的 service 侧。复用既有 pierce 穿透链路（同源 iframe + open shadow root，
/// 与 waitForSelector/快照同源 helper），ref 经 B2-1 ref 表解析（stale 口径
/// 一致）；高亮走 Overlay 域（仅绘制覆盖层，不改动 DOM，低扰动）。
extension BrowserServiceVerify on BrowserService {
  /// F1 断言探针：mode=exists|visible|text|value。返回 (pass, actual, why)：
  /// - exists：元素在穿透域内存在即过；
  /// - visible：存在且 __pierceVisible（bbox>0 且非 display:none/visibility:hidden）；
  /// - text：元素 innerText/textContent 包含 expected（Playwright verify_text
  ///   的包含口径，宽松适配渲染差异）；
  /// - value：元素 value（input/select/textarea，缺失回退 text）包含 expected。
  /// actual 截断 200 字符防大文本刷屏。ref 优先经 _resolveElementRef（stale
  /// 报错口径与 click/fill 一致）；未命中元素 pass=false 不抛错（断言语义）。
  Future<({bool pass, String actual, String why})> assertElementProbe({
    required String mode,
    String? ref,
    String? selector,
    String? expected,
  }) async {
    _ensureAlive();
    var sel = (selector ?? '').trim();
    if (ref != null && ref.trim().isNotEmpty) {
      // ref 解析失败（未快照/stale）属于定位错误而非断言失败，抛给工具层。
      sel = await _resolveElementRef(ref);
    }
    if (sel.isEmpty) throw StateError('browser_assert 缺少 ref 或 selector');
    if (sel.length > 500) throw StateError('browser_assert selector 过长（>500）');
    await _ensureCdp();
    _ensureAlive();
    final want = (expected ?? '').trim();
    final js =
        "${jsPayloadPrefixForTest({'s': sel, 'm': mode, 'e': want})}"
        '${CdpClient.pierceHelperJs}'
        "var el=null;try{el=__pierceQuery(a.s);}catch(_){}"
        "if(!el){try{el=document.querySelector(a.s);}catch(_){}}"
        "if(!el) return JSON.stringify({found:false});"
        "function atxt(e){return ((e.innerText||e.textContent||'')+'');}"
        "function aval(e){if(e.value!==undefined&&e.value!==null)return String(e.value);"
        "return atxt(e);}"
        "if(a.m==='exists') return JSON.stringify({found:true});"
        "if(a.m==='visible') return JSON.stringify({found:true,visible:__pierceVisible(el)});"
        "var t=(a.m==='value'?aval(el):atxt(el));"
        // B4：判定用全文（截断仅展示层）——此前先截 200 再 contains，
        // 期望在 200 字后真实包含仍假 FAIL。
        "if(t.length>20000) t=t.slice(0,20000);"
        "return JSON.stringify({found:true,actual:t});"
        "}catch(e){return JSON.stringify({found:false,err:String(e).slice(0,200)});}})()";
    final r = await _cdp!.evaluate(js, cdpTimeout: const Duration(seconds: 10));
    final text = _unwrapEvaluateValue(r).trim();
    Map<String, dynamic> probe;
    try {
      final decoded = jsonDecode(text.startsWith('{') ? text : '{}');
      probe = decoded is Map ? Map<String, dynamic>.from(decoded) : {};
    } catch (_) {
      probe = {};
    }
    if (probe['err'] != null) {
      throw StateError('断言探针执行失败：${probe['err']}');
    }
    final found = probe['found'] == true;
    final actual = '${probe['actual'] ?? ''}';
    switch (mode) {
      case 'exists':
        return (
          pass: found,
          actual: found ? '（元素存在）' : '（未找到元素）',
          why: found ? '元素存在于穿透域' : '穿透域（同源 iframe + open shadow）内未找到元素',
        );
      case 'visible':
        final visible = probe['visible'] == true;
        if (!found) {
          return (pass: false, actual: '（未找到元素）', why: '元素不存在，无从判定可见');
        }
        return (
          pass: visible,
          actual: visible ? '（可见）' : '（不可见）',
          why: visible
              ? 'bbox>0 且未被隐藏'
              : '元素存在但 bbox 为 0 或被隐藏（display/visibility）',
        );
      case 'text':
      case 'value':
        if (!found) {
          return (pass: false, actual: '（未找到元素）', why: '元素不存在，无从取值');
        }
        final pass = want.isNotEmpty && actual.contains(want);
        // 展示摘要截 200（判定已用全文 actual，摘要只影响文案）。
        final shown = actual.length > 200
            ? '${actual.substring(0, 200)}…（已截断展示，全文 ${actual.length} 字已判定）'
            : actual;
        return (
          pass: pass,
          actual: actual.isEmpty ? '（空）' : shown,
          why: pass
              ? '${mode == 'text' ? '文本' : '值'}包含期望'
              : '${mode == 'text' ? '文本' : '值'}不包含期望片段',
        );
      default:
        throw StateError('browser_assert mode 非法：$mode');
    }
  }

  /// F2 元素高亮（Overlay.highlightNode）：仅绘制 DevTools 覆盖层，不改 DOM
  /// 不影响布局（低扰动）。ref 经 ref 表解析；selector 走 DOM 域 pierce 查询
  /// （同源 iframe/shadow 覆盖）。重复调用覆盖上一次高亮（Chrome 语义）。
  Future<String> highlightNodeForTools({String? ref, String? selector}) async {
    _ensureAlive();
    var sel = (selector ?? '').trim();
    if (ref != null && ref.trim().isNotEmpty) {
      sel = await _resolveElementRef(ref);
    }
    if (sel.isEmpty) throw StateError('browser_highlight 缺少 ref 或 selector');
    await _ensureCdp();
    _ensureAlive();
    final cdp = _cdp;
    if (cdp == null) throw StateError('CDP 已关闭（会话重连中）');
    // Overlay.enable 每连接一次（同 _axEnabledOn 幂等口径）。
    if (!identical(_overlayEnabledOn, cdp)) {
      await cdp.send('Overlay.enable', null, const Duration(seconds: 5));
      _overlayEnabledOn = cdp;
    }
    final nodeId = await cdp.querySelectorNodeId(sel);
    if (nodeId == null) {
      throw StateError('元素未出现（穿透域未命中）：$sel');
    }
    await cdp.send('Overlay.highlightNode', {
      'highlightConfig': {
        'showInfo': true,
        'showStyles': false,
        'contentColor': {'r': 111, 'g': 168, 'b': 220, 'a': 0.66},
        'paddingColor': {'r': 147, 'g': 196, 'b': 125, 'a': 0.66},
        'borderColor': {'r': 255, 'g': 229, 'b': 153, 'a': 0.66},
        'marginColor': {'r': 246, 'g': 178, 'b': 107, 'a': 0.66},
      },
      'nodeId': nodeId,
    });
    return '已高亮 $sel（nodeId=$nodeId，Overlay.highlightNode 仅绘制覆盖层，不改动 DOM）';
  }

  /// F2 清除高亮（Overlay.hideHighlight）：无参/clear=true 时调用。
  Future<void> highlightClear() async {
    _ensureAlive();
    final cdp = _cdp;
    if (cdp == null) return; // 未连接时无高亮可清，静默完成。
    try {
      await cdp.send('Overlay.hideHighlight', null, const Duration(seconds: 3));
    } catch (_) {}
  }
}
