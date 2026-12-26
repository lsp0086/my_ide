import 'package:flutter/painting.dart';

/// 补齐 highlight.js / re_highlight 的嵌套 scope。
///
/// 例如 JS 的 `console` 属于 `variable.language`，但多数主题只有 `variable`，
/// 直接查表会丢样式。这里做前缀回退，并补常见别名。
Map<String, TextStyle> normalizeHighlightTheme(Map<String, TextStyle> theme) {
  if (theme.isEmpty) return theme;

  final normalized = Map<String, TextStyle>.from(theme);

  TextStyle? resolve(String scope) {
    final direct = normalized[scope];
    if (direct != null) return direct;

    var current = scope;
    while (current.contains('.')) {
      current = current.substring(0, current.lastIndexOf('.'));
      final parent = normalized[current];
      if (parent != null) return parent;
    }
    return null;
  }

  // 常见嵌套 scope → 父级 / 等价 scope
  const aliases = <String, List<String>>{
    'variable.language': ['variable', 'built_in'],
    'variable.constant': ['variable', 'literal'],
    'title.class': ['title', 'class', 'type'],
    'title.class.inherited': ['title.class', 'title', 'class'],
    'title.function': ['title', 'function'],
    'title.function.invoke': ['title.function', 'title', 'function'],
    'attr': ['attribute'],
    'attribute': ['attr'],
    'name': ['title', 'tag', 'keyword'],
    'tag': ['name', 'keyword'],
    'selector-tag': ['tag', 'keyword'],
    'selector-class': ['selector-tag', 'title'],
    'selector-id': ['selector-tag', 'title'],
    'selector-attr': ['attribute'],
    'selector-pseudo': ['keyword'],
    'meta.keyword': ['meta', 'keyword'],
    'meta-keyword': ['meta', 'keyword'],
    'meta-string': ['meta', 'string'],
    'symbol': ['literal', 'number'],
    'bullet': ['literal'],
    'code': ['string'],
    'formula': ['string'],
    'section': ['title'],
    'property': ['attribute', 'attr'],
    'params': ['variable'],
    'operator': ['keyword'],
    'punctuation': ['base'],
    'subst': ['variable'],
    'regexp': ['string'],
    'link': ['string'],
    'emphasis': ['literal'],
    'strong': ['keyword'],
    'built_in': ['keyword', 'variable.language', 'variable'],
    'literal': ['keyword', 'number'],
    'type': ['title', 'class', 'keyword'],
    'class': ['title', 'type'],
    'function': ['title', 'title.function'],
    'keyword': ['built_in'],
  };

  for (final entry in aliases.entries) {
    if (normalized.containsKey(entry.key)) continue;
    for (final candidate in entry.value) {
      if (candidate == 'base') continue;
      final style = resolve(candidate);
      if (style != null) {
        normalized[entry.key] = style;
        break;
      }
    }
  }

  return normalized;
}

/// Markdown 行内强调（`*x*` / `**x**`）在 re_highlight 的 markdown 语法里是
/// 可跨行配对的：正文里出现的单个 `*`（例如 `browser_*工具`、
/// `prompts/*.md`、`4591.*.mjs`）会被当成强调起始，一直到几十行之后遇到
/// 下一个 `*` 才收尾，中间整段被渲染成斜体/粗体——编辑器里表现为「一大片
/// 内容莫名其妙变斜/变粗」的显示异常（任务清单.md 第 50 行 `*` 配到第 166
/// 行 `*`，148-166 行整段变斜即此）。
///
/// 编辑器无法区分「同行内合法的强调」与「跨行误配对」（行渲染器会把
/// className 原样继承到后续每一行），因此对 markdown 主题直接清掉强调类
/// 样式的斜体/字重：跨行配对不再有可见副作用，颜色（标题/链接/代码/引用）
/// 仍然照常高亮。
Map<String, TextStyle> withoutInlineEmphasis(Map<String, TextStyle> theme) {
  if (theme.isEmpty) return theme;
  bool isEmphasisScope(String key) {
    const scopes = <String>[
      'emphasis',
      'strong',
      'em',
      'marked',
    ];
    for (final scope in scopes) {
      if (key == scope || key.startsWith('$scope.') || key.startsWith('$scope-')) {
        return true;
      }
    }
    return false;
  }

  final out = Map<String, TextStyle>.from(theme);
  for (final entry in theme.entries) {
    if (!isEmphasisScope(entry.key)) continue;
    final style = entry.value;
    if (style.fontStyle == null && style.fontWeight == null) continue;
    out[entry.key] = style.copyWith(
      fontStyle: FontStyle.normal,
      fontWeight: FontWeight.normal,
    );
  }
  return out;
}

/// markdown 类语言（含 mdx）才需要 [withoutInlineEmphasis]。
bool isMarkdownLanguage(String languageId) =>
    languageId == 'markdown' || languageId == 'mdx';
