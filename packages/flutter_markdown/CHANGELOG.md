# Changelog

## 0.7.7+local.1

本地 fork 首发。基线上游 `flutter_markdown 0.7.7+1`（官方 discontinued），
整体采用社区续作 [flutter_markdown_plus 1.1.0](https://github.com/foresightmobile/flutter_markdown_plus)
的实现，包名保持 `flutter_markdown`，宿主 import 与 API 调用不变。

相对上游 0.7.7+1 移植的优化（对应 flutter_markdown_plus 1.0.6 ~ 1.1.0）：

- blockquote：行内样式（粗体/斜体/链接）在引用块内正确渲染；默认引用块样式
  改为主题感知（`surfaceContainerHighest` 底色 + primary 左边框），深浅色模式
  均可读（plus #42、#128）。
- 行高：每个文本块内强制一致行高（`StrutStyle`，混合字重不再漂移行高）；
  新增 `forceStrutHeight` 参数（默认 true）可退回自然行高；含 `WidgetSpan`
  的块自动放开限制，内联 widget 不再被裁剪（plus #109、#130、#152）。
- 自定义 builder 修复：`hr` 标签的 `builders`/`paddingBuilders` 不再被忽略；
  `a` 标签有自定义 builder 时不再与默认链接 recognizer 冲突；自定义 inline
  builder 替换子节点时先清空旧 children，链接文本含 `_`/`*` 时不再重复渲染
  尾部文本；`isBlockElement()` 的自定义块语法按块处理（plus #131、#4rthur、#132）。
- 选择与上下文菜单：`Markdown`/`MarkdownBody` 新增 `contextMenuBuilder`；
  `onSelectionChanged` 回传完整可选中纯文本（`toPlainText()`），富文本段落
  不再传 null（plus #134）。
- 嵌套 `WidgetSpan`：扁平化与相邻 span 合并时保留嵌套 children 与父级自身
  文本，深层 WidgetSpan 不再丢失（plus #175）。
- GitHub alert 语法（`> [!NOTE]` 等，需 `ExtensionSet.gitHubWeb`）：未知
  `div` 容器不再触发 `Bad state`/`RangeError` 崩溃（plus #59）。
- 表格：新增 `tableHeadCellsPadding`/`tableHeadCellsDecoration`，`th` 单元格
  支持独立样式与内边距；`tableBorder` 带 borderRadius 时按圆角裁剪内容；
  修 `tr` 装饰的奇偶行判定（plus #jlandon）。
- 移除上游已废弃的 `sizedImageBuilder`/`MarkdownImageConfig`/`MarkdownSizedImageBuilder`
  （plus 的取舍：仅保留 `imageBuilder`）；行内样式合并支持父级 style 为 null。
- 依赖与工具链：`markdown ^7.3.1`；迁移到 `package:flutter_lints` 严格分析；
  宿主环境要求 Flutter >=3.35 / Dart ^3.10。
