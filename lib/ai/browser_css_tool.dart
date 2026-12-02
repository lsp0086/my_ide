import 'dart:convert';

/// C1 元素样式读取工具 browser_css 的纯逻辑（对标 chrome-devtools-mcp
/// `get_css_styles`，https://github.com/ChromeDevTools/chrome-devtools-mcp/blob/main/docs/tool-reference.md）：
/// 入参 selector，经 Runtime.evaluate 注入脚本取 computed style 摘要
/// （display/position/盒尺寸/颜色/字体等核心属性）+ getBoundingClientRect，
/// 不新增 CDP 域依赖。本层只做脚本构建与结果 JSON 格式化，单测直调。
class BrowserCssTool {
  BrowserCssTool._();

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
    buf.write('元素：$ident');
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
