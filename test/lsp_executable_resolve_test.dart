import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/lsp/language_servers.dart';

/// 命令解析（PATH → 登录 shell → Flutter SDK 兜底）。
///
/// 用户口径：「有些机器本地有 Flutter 环境但说找不到 dart，验证时额外跑命令
/// 能通就算有」——所以这里断言的是"能不能真的解析出可执行文件"，而不是
/// 只看进程自己的 PATH。
void main() {
  final service = DefinitionService.instance;

  setUp(() => service.invalidateAvailabilityCache());

  test('相对命令解析为存在的绝对路径', () async {
    final command = Platform.isWindows ? 'cmd' : 'sh';
    final path = await service.resolveExecutablePath(command);
    expect(path, isNotNull);
    final isAbsolute = Platform.isWindows
        ? RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path!)
        : path!.startsWith('/');
    expect(isAbsolute, isTrue, reason: '必须给出绝对路径才能启动');
    expect(File(path).existsSync(), isTrue);
  });

  test('绝对路径原样返回（存在时）', () async {
    final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final shellPath = Platform.isWindows
        ? '$systemRoot\\System32\\cmd.exe'
        : '/bin/sh';
    expect(File(shellPath).existsSync(), isTrue);
    expect(await service.resolveExecutablePath(shellPath), shellPath);
    expect(
      await service.resolveExecutablePath('/no/such/binary-xyz'),
      isNull,
      reason: '绝对路径不存在就是没有，不去猜别的',
    );
  });

  test('不存在的命令返回 null，且不会把 shell banner 当成路径', () async {
    expect(
      await service.resolveExecutablePath('myide-no-such-cmd-9f3a'),
      isNull,
    );
  });

  test('结果缓存：重复调用返回同一答案', () async {
    final command = Platform.isWindows ? 'cmd' : 'sh';
    final first = await service.resolveExecutablePath(command);
    final second = await service.resolveExecutablePath(command);
    expect(second, first);
    service.invalidateAvailabilityCache();
    final third = await service.resolveExecutablePath(command);
    expect(third, first, reason: '清缓存后仍应解析成功（环境没变）');
  });

  test('dart 语言服务可用性：本机跑得通 dart 就算有', () async {
    // 测试进程的 PATH 里通常有 dart（flutter SDK）；若没有，登录 shell 或
    // Flutter SDK 兜底也应补上。解析不到才算失败。
    final dart = await service.resolveExecutablePath('dart');
    expect(dart, isNotNull, reason: '跑得通 dart/flutter 就算有 Dart 环境');
    expect(File(dart!).existsSync(), isTrue);
  });
}
