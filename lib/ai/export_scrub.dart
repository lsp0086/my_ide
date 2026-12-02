/// 规则1 #15：导出口径共享脱敏——会话回放 HTML 与 markdown 导出同源，
/// 杜绝"回放已剥 token、markdown 原样落盘"的两口径不一致。
/// 顺序与回放 HTML 既有 `_sanitize` 一致：先密钥脱敏，再剥 token 计数。
library;

import '../diagnostics/app_logger.dart';

/// token 计数占位符（回放 HTML 既有口径，两处导出一致）。
const String exportTokenCountPlaceholder = '[tokens 已略]';

/// 剥除 token 计数文本（`1.2k tokens`、`↑ 350 tokens`、`2.5M Token` 等）。
/// 与 session_replay_html 回放侧同一定义（单点维护，不再两处各写正则）。
String stripExportTokenCounts(String raw) => raw.replaceAllMapped(
  RegExp(r'[↑↓]?\s*\d+(?:\.\d+)?[kKmM]?\s*tokens?', caseSensitive: false),
  (_) => exportTokenCountPlaceholder,
);

/// 导出口径脱敏：密钥（token/key/secret/Bearer 等）走 redactSensitiveText，
/// token 计数同回放口径剥除。
String sanitizeExportText(String raw) =>
    stripExportTokenCounts(AppLogger.redactSensitiveText(raw));