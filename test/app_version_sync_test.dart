import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/app_version.dart';

/// 守卫「对外自报版本 == pubspec 版本」。
///
/// 之前 MCP 的 clientInfo 硬编码 1.0.8，pubspec 升到 1.0.9 后对外仍自报旧
/// 版本，没有任何检查会发现。现在常量是唯一来源，这里逐项比对：谁忘了
/// 同步，测试直接失败，必须一起改。
void main() {
  /// 解析 `version: 1.0.9+8` → (semver, build)。
  (String, int?) parsePubspecVersion(String text) {
    final line = text
        .split('\n')
        .firstWhere((l) => l.startsWith('version:'), orElse: () => '');
    expect(line, isNotEmpty, reason: 'pubspec.yaml 必须有 version 行');
    final raw = line.substring('version:'.length).trim();
    final plus = raw.indexOf('+');
    if (plus < 0) return (raw, null);
    return (raw.substring(0, plus), int.tryParse(raw.substring(plus + 1)));
  }

  test('kAppVersion / kAppBuildNumber 与 pubspec.yaml 一致', () {
    final pubspec = File('pubspec.yaml');
    expect(pubspec.existsSync(), isTrue, reason: '测试需在工程根运行');
    final (semver, build) = parsePubspecVersion(pubspec.readAsStringSync());

    expect(
      kAppVersion,
      semver,
      reason: 'lib/app_version.dart 的 kAppVersion 必须等于 pubspec 的 version',
    );
    expect(
      kAppBuildNumber,
      build,
      reason: 'lib/app_version.dart 的 kAppBuildNumber 必须等于 pubspec 的 +N',
    );
  });

  test('源码里不再有硬编码的应用版本（1.0.x 字面量）', () {
    // MCP initialize 曾经写死 '1.0.8'：升级 pubspec 后对外自报版本不跟随。
    // 这里扫 lib/ 下的 dart 源码，出现 '1.0.<数字>' 字面量即视为漏改
    // （排除 lib/app_version.dart 自身、以及第三方协议版本号如 LSP/MCP）。
    final offenders = <String>[];
    final versionLiteral = RegExp(r"'1\.0\.\d+'");
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.endsWith('app_version.dart')) continue;
      final text = entity.readAsStringSync();
      for (final m in versionLiteral.allMatches(text)) {
        offenders.add('${entity.path}: ${m.group(0)}');
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: '应用版本只能从 lib/app_version.dart 取，不要在源码里写死：'
          '${offenders.join('；')}',
    );
  });
}
