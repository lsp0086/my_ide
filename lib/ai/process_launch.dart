import 'dart:io';

import 'package:path/path.dart' as p;

/// 外部脚本启动器解析：`(可执行文件, 参数)`。
///
/// Windows 无法直接 spawn `.sh`（ProcessException: %1 is not a valid
/// Win32 application）——shell 脚本须经 bash 解释执行。此处对 `.sh`/
/// `.bash` 扩展名或 `#!` shebang（sh/bash）的脚本改走 Git for Windows
/// 的 bash.exe（PATH 优先，其次常见安装位探测）。其余可执行文件
/// （.exe/.bat/.ps1 等）与原 POSIX 平台行为一致直起。探测不到 bash
/// 时回落原路径直起（错误码可观测，不静默改语义）。
///
/// 复用方：生命周期 hook 执行（agent_runner_hooks）与本地 whisper
/// 转写（voice_input）——两者都允许用户/配置指向 shell 脚本。
(String, List<String>) resolveScriptLauncher(String scriptPath) {
  if (!Platform.isWindows) return (scriptPath, const []);
  var shellScript = false;
  final ext = p.extension(scriptPath).toLowerCase();
  if (ext == '.sh' || ext == '.bash') {
    shellScript = true;
  } else {
    // 无扩展名的 `#!/bin/sh` / `#!/usr/bin/env bash` 同样无法直起。
    try {
      final f = File(scriptPath);
      if (f.existsSync()) {
        final handle = f.openSync();
        try {
          final head = handle.readSync(256);
          final text = String.fromCharCodes(head);
          final first = text.split('\n').first;
          if (first.startsWith('#!') &&
              RegExp(r'\b(ba)?sh\b').hasMatch(first)) {
            shellScript = true;
          }
        } finally {
          handle.closeSync();
        }
      }
    } catch (_) {}
  }
  if (!shellScript) return (scriptPath, const []);
  final bash = findBashOnWindows();
  if (bash == null) return (scriptPath, const []);
  return (bash, <String>[scriptPath]);
}

/// Windows bash 探测：PATH 直查优先，其次 Git for Windows 常见安装位。
String? findBashOnWindows() {
  final pathEnv = Platform.environment['PATH'] ?? '';
  for (final dir in pathEnv.split(';')) {
    if (dir.isEmpty) continue;
    for (final name in const ['bash.exe', 'bash']) {
      final candidate = File(p.join(dir, name));
      try {
        if (candidate.existsSync()) return candidate.path;
      } catch (_) {}
    }
  }
  for (final base in const [
    r'C:\Program Files\Git\bin',
    r'C:\Program Files (x86)\Git\bin',
    r'C:\Program Files\Git\usr\bin',
  ]) {
    final candidate = File(p.join(base, 'bash.exe'));
    try {
      if (candidate.existsSync()) return candidate.path;
    } catch (_) {}
  }
  return null;
}