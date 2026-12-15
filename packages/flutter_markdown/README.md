# flutter_markdown（本地 fork）

Flutter 的 Markdown 渲染器。本包是项目私有 fork，**不发布到 pub.dev**。

## 来源

- 基线：上游 `flutter_markdown 0.7.7+1`（dart-lang 已 discontinued）。
- 实现：社区续作 [flutter_markdown_plus 1.1.0](https://github.com/foresightmobile/flutter_markdown_plus)，
  参考其 CHANGELOG 将 1.0.6 ~ 1.1.0 的修复与优化整体移植，包名保持
  `flutter_markdown`，宿主代码 `package:flutter_markdown/flutter_markdown.dart`
  的 import 不需要任何改动。
- 许可：沿用上游 BSD（见 [LICENSE](LICENSE)）。

移植的优化明细见 [CHANGELOG.md](CHANGELOG.md)。

## 维护约定

- 与 `packages/clipboard`、`packages/file_selector_macos` 同模式：上游
  discontinued 后锁定本地，改动须在本包内跑 `flutter test` 回归。
- 本包自带 flutter_markdown_plus 的完整回归测试（含渲染 golden），升级
  Flutter 版本时在包目录内跑 `flutter test` 验证。
- 宿主通过根 `pubspec.yaml` 的 path 依赖引用，勿再恢复 pub.dev 远程依赖。
