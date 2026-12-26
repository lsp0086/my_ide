import 'dart:io';

import 'package:path/path.dart' as p;

/// 子进程 PATH / 环境补全。
///
/// GUI（Finder / DMG / `open`）启动的 Flutter 应用，父进程继承的是
/// launchd 窄 PATH（通常仅 `/usr/bin:/bin:/usr/sbin:/sbin`），缺 Homebrew、
/// 语言 SDK（flutter/dart/node/…）和用户开发 bin。此时 agent 跑
/// `flutter analyze`、`dart`、`npm` 等命令会 command not found。
///
/// 这里在继承父环境的基础上，把"存在的"常用 bin 目录补进 PATH，
/// 去重保序；父环境已有的路径不被覆盖。

/// 一次性缓存探测到的额外 bin 目录（同步目录列举，启动时只算一次）。
List<String>? _extraBinDirsCache;

/// 构造 spawn 子进程用的环境表。
///
/// [base] 为父环境表；缺省取 `Platform.environment`。Windows 分支叠加
/// `NoDefaultCurrentDirectoryInExePath=1`（exe 劫持防护）。
Map<String, String> buildSpawnEnvironment({
  Map<String, String>? base,
  bool? windowsOverrideForTest,
}) {
  final isWindows = windowsOverrideForTest ?? Platform.isWindows;
  final env = Map<String, String>.from(base ?? Platform.environment);
  if (isWindows) {
    env['NoDefaultCurrentDirectoryInExePath'] = '1';
    return env;
  }

  final home = Platform.environment['HOME'];
  final extras = <String>[..._staticBinDirs(home), ..._detectedSdkBinDirs(home)];

  final current = (env['PATH'] ?? '')
      .split(':')
      .where((e) => e.isNotEmpty);
  final merged = <String>[
    ...extras.where((e) => e.isNotEmpty && Directory(e).existsSync()),
    ...current,
  ];
  final seen = <String>{};
  env['PATH'] = merged.where((e) => seen.add(e)).join(':');
  return env;
}

/// 静态已知的常见安装位置（不存在的目录由 existsSync 过滤掉）。
List<String> _staticBinDirs(String? home) {
  final homeBin = home == null
      ? <String>[]
      : [
          p.join(home, '.local', 'bin'),
          p.join(home, '.cargo', 'bin'),
          p.join(home, '.npm-global', 'bin'),
          p.join(home, 'go', 'bin'),
        ];
  if (Platform.isMacOS) {
    return [
      '/opt/homebrew/bin',
      '/usr/local/bin',
      '/usr/local/go/bin',
      ...homeBin,
    ];
  }
  return [
    '/home/linuxbrew/.linuxbrew/bin',
    '/usr/local/bin',
    '/usr/bin',
    ...homeBin,
  ];
}

/// 探测 Flutter / Dart SDK 的 bin 目录：扫描 HOME 下两层内名字匹配
/// `flutter*` 的目录，其下 `bin` 且存在 `flutter` 可执行即纳入。
/// 结果进程内缓存，避免每次 spawn 都列举目录。
List<String> _detectedSdkBinDirs(String? home) {
  if (_extraBinDirsCache != null) return _extraBinDirsCache!;
  final found = <String>[];
  if (home != null && Directory(home).existsSync()) {
    try {
      for (final l1 in Directory(home).listSync(followLinks: false)) {
        if (l1 is! Directory) continue;
        final l1Name = p.basename(l1.path);
        final candidates = <String>[l1.path];
        // 第二层：HOME/<sub>/flutter*
        if (!l1Name.startsWith('flutter')) {
          try {
            candidates.addAll(
              l1.listSync(followLinks: false).whereType<Directory>().map(
                    (d) => d.path,
                  ),
            );
          } catch (_) {}
        }
        for (final dir in candidates) {
          if (!p.basename(dir).startsWith('flutter')) continue;
          final bin = p.join(dir, 'bin');
          if (File(p.join(bin, 'flutter')).existsSync() ||
              File(p.join(bin, 'dart')).existsSync()) {
            found.add(bin);
          }
        }
      }
    } catch (_) {}
  }
  _extraBinDirsCache = found;
  return found;
}
