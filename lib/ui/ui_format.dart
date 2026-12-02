// R1-D13：token 数与耗时的统一格式化——stats_panel 与对话气泡共用，
// 避免两处私有实现漂移。

/// token 数缩写：≥1M 以 M 显示，≥1k 以 k 显示，其余原样。
String formatTokens(int n) {
  if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
  if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}k';
  return '$n';
}

/// 耗时格式化：<60s 显示秒，>=60s 显示「分秒」。
String formatDuration(int ms) {
  final seconds = (ms / 1000).round();
  if (seconds < 60) return '${seconds}s';
  return '${seconds ~/ 60}分${seconds % 60}s';
}
