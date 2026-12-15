import 'dart:convert';

/// C1 元素样式读取工具 browser_css 的纯逻辑（对标 chrome-devtools-mcp
/// `get_css_styles`，https://github.com/ChromeDevTools/chrome-devtools-mcp/blob/main/docs/tool-reference.md）：
/// 入参 selector，经 Runtime.evaluate 注入脚本取 computed style 摘要
/// （display/position/盒尺寸/颜色/字体等核心属性）+ getBoundingClientRect，
/// 不新增 CDP 域依赖。本层只做脚本构建与结果 JSON 格式化，单测直调。
///
/// E6（实验性 CDP CSS 域，https://chromedevtools.github.io/devtools-protocol/tot/CSS/ ）：
/// 新增 pseudo 参数（如 ':hover'）时走 CDP CSS.forcePseudoState 伪类态后
/// 再读 computed（CSS.getComputedStyleForNode）。CSS 域调用失败/experimental
/// 不支持时自动降回 Runtime.evaluate 路径（本类 evalScript/format 原口径），
/// 每个能力保留降级路径。CDP 信封构建与降级判定收敛在本层纯函数，调用方
/// （browser_css 工具分发点）注入 CDP 传输与 evaluate 通道即可接线。
class BrowserCssTool {
  BrowserCssTool._();

  /// E6（测试可见）：pseudo 参数归一化——接受 ':hover' / 'hover' /
  /// '::before' / 'before' 等书写形态，统一为 CDP forcedPseudoClasses 条目
  /// （单冒号一个、双冒号两个）；空/纯空白返回 null（无 pseudo = 走原
  /// Runtime.evaluate 路径）。
  static String? normalizePseudo(String? raw) {
    final v = (raw ?? '').trim();
    if (v.isEmpty) return null;
    // 已带冒号（:hover / ::before 等）原样保留；裸名补单冒号。
    if (v.startsWith(':')) return v;
    return ':$v';
  }

  /// E6（测试可见）：pseudo 是否存在（决定走 CDP 伪类态路径还是原
  /// Runtime.evaluate 路径）。[] 空串/空白均视为不存在。
  static bool hasPseudoForTest(String? raw) => normalizePseudo(raw) != null;

  /// E6（测试可见）：CSS.forcePseudoState 信封——nodeId 为
  /// DOM.querySelector 解析出的目标节点 id（调用方先行 DOM.getDocument /
  /// DOM.querySelector 取得），forcedPseudoClasses 为归一化后的伪类条目。
  /// https://chromedevtools.github.io/devtools-protocol/tot/CSS/#method-forcePseudoState
  static Map<String, dynamic> forcePseudoStateEnvelopeForTest(
    String? pseudo, {
    required int nodeId,
  }) {
    return {
      'method': 'CSS.forcePseudoState',
      'params': {
        'nodeId': nodeId,
        'forcedPseudoClasses': [
          ?normalizePseudo(pseudo),
        ],
      },
    };
  }

  /// E6（测试可见）：CSS.getComputedStyleForNode 信封——伪类态强制后按
  /// nodeId 读 computed style。
  /// https://chromedevtools.github.io/devtools-protocol/tot/CSS/#method-getComputedStyleForNode
  static Map<String, dynamic> computedStyleEnvelopeForTest(int nodeId) {
    return {
      'method': 'CSS.getComputedStyleForNode',
      'params': {'nodeId': nodeId},
    };
  }

  /// E6：CDP 伪类态样式读取编排——pseudo 不存在时直接走
  /// [evaluateScript]（Runtime.evaluate 原路径）。pseudo 存在时：
  /// DOM.getDocument → DOM.querySelector（取 nodeId）→ CSS.forcePseudoState
  /// → CSS.getComputedStyleForNode；任一 CDP 调用抛错/experimental 不
  /// 支持（老内核无 CSS 域实现）即自动降级 [evaluateScript] 路径。
  /// [cdp] 注入 CDP 传输（method+params → 结果 Map），[evaluateScript]
  /// 注入 Runtime.evaluate 通道（js → 原始结果串，通常即
  /// BrowserCssTool.evalScript(selector)）。
  static Future<String> readStyles({
    required String selector,
    String? pseudo,
    required Future<Map<String, dynamic>> Function(
      String method,
      Map<String, dynamic>? params,
    ) cdp,
    required Future<String> Function(String js) evaluateScript,
  }) async {
    final norm = normalizePseudo(pseudo);
    if (norm == null) {
      return evaluateScript(evalScript(selector));
    }
    int? forcedNodeId;
    try {
      final doc = await cdp('DOM.getDocument', const {});
      final root = doc['root'];
      final rootNodeId = root is Map ? root['nodeId'] : null;
      if (rootNodeId is! int) {
        throw StateError('DOM.getDocument 未返回 root.nodeId');
      }
      final found = await cdp('DOM.querySelector', {
        'nodeId': rootNodeId,
        'selector': selector,
      });
      final nodeId = found['nodeId'];
      if (nodeId is! int || nodeId == 0) {
        throw StateError('DOM.querySelector 未命中元素');
      }
      await cdp('CSS.forcePseudoState', {
        'nodeId': nodeId,
        'forcedPseudoClasses': [norm],
      });
      // 记录已强制节点供 finally 清理（强制态不清会污染后续截图/点击）。
      forcedNodeId = nodeId;
      final styled =
          await cdp('CSS.getComputedStyleForNode', {'nodeId': nodeId});
      // CSS.getComputedStyleForNode 返回 {computedStyle:[{name,value}…]}，
      // 取条目数组装配（非 List 时装配为空 styles，由降级/空态兜底）。
      final entries = styled['computedStyle'];
      return jsonEncode(
        _pseudoComputedEnvelope(entries, nodeId: nodeId),
      );
    } catch (_) {
      // 降级路径：CSS 域不可用/调用失败——回 Runtime.evaluate 原口径。
      // B1：降级显式标注——此前普通 computed 被当作伪类结果无从区分。
      // 标注走信封字段（degradedFromPseudo）保持 JSON 可解析，format 展示。
      final degraded = await evaluateScript(evalScript(selector));
      try {
        final decoded = jsonDecode(degraded);
        if (decoded is Map<String, dynamic>) {
          decoded['degradedFromPseudo'] = norm;
          return jsonEncode(decoded);
        }
      } catch (_) {}
      return degraded;
    } finally {
      // B1：强制态清理（成功/失败/降级三路一致）+ 关 CSS 域防残留。
      final nid = forcedNodeId;
      if (nid != null) {
        try {
          await cdp('CSS.forcePseudoState', {
            'nodeId': nid,
            'forcedPseudoClasses': <String>[],
          });
        } catch (_) {}
      }
      try {
        await cdp('CSS.disable', const {});
      } catch (_) {}
    }
  }

  /// E6（测试可见）：CDP computed style 数组 → 与 Runtime.evaluate 脚本
  /// 同构的结果信封（{found,tag,rect,styles}），供 [format] 统一格式化。
  /// CDP computedStyleEntries 形如 [{"name":"display","value":"flex"},…]。
  static Map<String, dynamic> pseudoComputedEnvelopeForTest(
    Object? computedStyleEntries, {
    int nodeId = 0,
  }) =>
      _pseudoComputedEnvelope(computedStyleEntries, nodeId: nodeId);

  static Map<String, dynamic> _pseudoComputedEnvelope(
    Object? computedStyleEntries, {
    required int nodeId,
  }) {
    final styles = <String, dynamic>{};
    if (computedStyleEntries is List) {
      for (final e in computedStyleEntries) {
        if (e is! Map) continue;
        final name = '${e['name'] ?? ''}';
        if (name.isEmpty) continue;
        styles[name] = e['value'];
      }
    }
    return {
      'found': true,
      'pseudo': true,
      'nodeId': nodeId,
      'styles': styles,
    };
  }

  /// E6（测试可见）：降级判定——pseudo 缺省（空/空白）即走原
  /// Runtime.evaluate 路径，不触发 CDP。
  static bool shouldUseCdpPseudoPathForTest(String? pseudo) =>
      hasPseudoForTest(pseudo);

  /// 注入脚本：querySelector 首个匹配元素的 computed style 核心属性 +
  /// getBoundingClientRect，JSON.stringify 返回。未匹配返回 {found:false}；
  /// 页面侧异常捕获为 {error}（不让脚本异常冒泡中断 evaluate）。
  static String evalScript(String selector) {
    final lit = jsonEncode(selector);
    return '''
(function(){
  try {
    var el = document.querySelector($lit);
    if (!el) return JSON.stringify({found:false});
    var cs = getComputedStyle(el);
    var r = el.getBoundingClientRect();
    var pick = {};
    ['display','position','zIndex','visibility','opacity','overflow',
     'color','backgroundColor','fontSize','fontFamily','fontWeight',
     'lineHeight','textAlign','marginTop','marginRight','marginBottom',
     'marginLeft','paddingTop','paddingRight','paddingBottom','paddingLeft',
     'borderTopWidth','borderRightWidth','borderBottomWidth','borderLeftWidth',
     'borderTopColor','flexDirection','justifyContent','alignItems',
     'gridTemplateColumns','width','height','boxSizing','pointerEvents',
     'textDecorationLine'].forEach(function(k){ pick[k]=cs[k]; });
    return JSON.stringify({
      found: true,
      tag: el.tagName.toLowerCase(),
      id: el.id || '',
      cls: (el.getAttribute && el.getAttribute('class')) || '',
      rect: {x: r.x, y: r.y, w: r.width, h: r.height},
      styles: pick
    });
  } catch (e) { return JSON.stringify({error: String(e)}); }
})()''';
  }

  /// 结果格式化：JSON 摘要 → 人类可读行；未匹配/页面侧错误/非 JSON
  ///（旧通道/异常输出）按原样或明确文案返回（调用方据此定 ok）。
  /// 返回 null 表示元素未匹配（调用方转 ok:false 显式报错）。
  static String? format(String raw) {
    String trimmed = raw.trim();
    // evaluate 通道可能带引号包装（字符串结果序列化），剥一层。
    if (trimmed.startsWith('"') && trimmed.endsWith('"') && trimmed.length >= 2) {
      try {
        trimmed = jsonDecode(trimmed) as String;
      } catch (_) {}
    }
    Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } catch (_) {
      return raw;
    }
    if (decoded is! Map) return raw;
    if (decoded['error'] != null) return '脚本执行错误：${decoded['error']}';
    if (decoded['found'] != true) return null;
    // E6：CDP 伪类态读路径（CSS.forcePseudoState + getComputedStyleForNode）
    // 无 tag/rect（CDP computed 只有属性名值对），按 nodeId 标注来源。
    if (decoded['pseudo'] == true) {
      final pseudoBuf = StringBuffer();
      pseudoBuf.write('元素：node #${decoded['nodeId'] ?? '?'}（伪类态读取，'
          'CDP CSS.forcePseudoState + getComputedStyleForNode）');
      final styles = decoded['styles'];
      if (styles is Map && styles.isNotEmpty) {
        String? s(String k) => styles[k] == null ? null : '${styles[k]}';
        final rows = <String>[
          if (s('display') != null) 'display=${s('display')}',
          if (s('position') != null) 'position=${s('position')}',
          if (s('color') != null) 'color=${s('color')}',
          if (s('backgroundColor') != null) 'background=${s('backgroundColor')}',
          if (s('fontSize') != null) 'size=${s('fontSize')}',
          if (s('fontWeight') != null) 'weight=${s('fontWeight')}',
        ];
        if (rows.isNotEmpty) pseudoBuf.write('\n样式：${rows.join(' ')}');
      }
      return pseudoBuf.toString();
    }
    final degradedNote = decoded['degradedFromPseudo'] != null
        ? '（伪类样式读取失败，已降级为普通样式，pseudo=${decoded['degradedFromPseudo']} 不生效）\n'
        : '';
    final tag = '${decoded['tag'] ?? ''}';
    final id = '${decoded['id'] ?? ''}';
    final cls = '${decoded['cls'] ?? ''}';
    final buf = StringBuffer();
    final ident = [
      tag,
      if (id.isNotEmpty) '#$id',
      if (cls.isNotEmpty)
        ...cls
            .split(RegExp(r'\s+'))
            .where((c) => c.isNotEmpty)
            .map((c) => '.$c'),
    ].join();
    buf.write('$degradedNote元素：$ident');
    final rect = decoded['rect'];
    if (rect is Map) {
      buf.write(
        '　盒模型：x=${_n(rect['x'])} y=${_n(rect['y'])} '
        'w=${_n(rect['w'])} h=${_n(rect['h'])}',
      );
    }
    final styles = decoded['styles'];
    if (styles is Map) {
      String? s(String k) => styles[k] == null ? null : '${styles[k]}';
      final layout = [
        if (s('display') != null) 'display=${s('display')}',
        if (s('position') != null) 'position=${s('position')}',
        if (s('boxSizing') != null) 'boxSizing=${s('boxSizing')}',
        if (s('zIndex') != null) 'zIndex=${s('zIndex')}',
        if (s('visibility') != null) 'visibility=${s('visibility')}',
        if (s('opacity') != null) 'opacity=${s('opacity')}',
        if (s('overflow') != null) 'overflow=${s('overflow')}',
      ];
      if (layout.isNotEmpty) buf.write('\n布局：${layout.join(' ')}');
      final visual = [
        if (s('color') != null) 'color=${s('color')}',
        if (s('backgroundColor') != null) 'background=${s('backgroundColor')}',
        if (s('borderTopColor') != null) 'borderColor=${s('borderTopColor')}',
      ];
      if (visual.isNotEmpty) buf.write('\n颜色：${visual.join(' ')}');
      final font = [
        if (s('fontSize') != null) 'size=${s('fontSize')}',
        if (s('lineHeight') != null) 'lineHeight=${s('lineHeight')}',
        if (s('fontWeight') != null) 'weight=${s('fontWeight')}',
        if (s('fontFamily') != null) 'family=${s('fontFamily')}',
        if (s('textAlign') != null) 'align=${s('textAlign')}',
      ];
      if (font.isNotEmpty) buf.write('\n字体：${font.join(' ')}');
      final spacing = [
        if (s('marginTop') != null)
          'margin=${s('marginTop')} ${s('marginRight')} ${s('marginBottom')} ${s('marginLeft')}',
        if (s('paddingTop') != null)
          'padding=${s('paddingTop')} ${s('paddingRight')} ${s('paddingBottom')} ${s('paddingLeft')}',
        if (s('borderTopWidth') != null)
          'borderWidth=${s('borderTopWidth')} ${s('borderRightWidth')} ${s('borderBottomWidth')} ${s('borderLeftWidth')}',
      ];
      if (spacing.isNotEmpty) buf.write('\n间距：${spacing.join('  ')}');
      final flex = [
        if (s('flexDirection') != null) 'flexDirection=${s('flexDirection')}',
        if (s('justifyContent') != null) 'justifyContent=${s('justifyContent')}',
        if (s('alignItems') != null) 'alignItems=${s('alignItems')}',
        if (s('gridTemplateColumns') != null)
          'gridColumns=${s('gridTemplateColumns')}',
        if (s('pointerEvents') != null) 'pointerEvents=${s('pointerEvents')}',
      ];
      if (flex.isNotEmpty) buf.write('\n弹性/其它：${flex.join(' ')}');
    }
    return buf.toString();
  }

  static String _n(dynamic v) =>
      v is num ? (v % 1 == 0 ? v.toInt().toString() : v.toStringAsFixed(1)) : '$v';
}
