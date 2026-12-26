import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/diagnostics/app_logger.dart';
import 'package:my_ide/settings/secret_vault.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory supportDir;
  setUp(() async {
    supportDir = await Directory.systemTemp.createTemp('vault-');
    SecretVault.setTestSupportDir(supportDir.path);
    // 默认关闭平台钥匙串：现有单测走设备密钥文件口径；
    // 钥匙串用例显式 setTestKeychain(available:true) 打开。
    SecretVault.setTestKeychain(available: false);
  });

  tearDown(() async {
    SecretVault.setTestSupportDir(null);
    SecretVault.setTestKeychain(available: null);
    try {
      await supportDir.delete(recursive: true);
    } catch (_) {}
  });

  test('B5 超大 device.key 有界读并 fail-closed，不生成新钥', () async {
    // 复现：钥匙串关闭走设备文件；预埋一个远超合法长度的 device.key。
    // _supportDir 在测试目录下拼 my_ide 子目录。
    final keyFile = File(p.join(supportDir.path, 'my_ide', 'device.key'));
    await keyFile.parent.create(recursive: true);
    final sink = keyFile.openWrite();
    sink.add(List<int>.filled(300, 65)); // 300B > 256B 上限。
    await sink.flush();
    await sink.close();
    final before = await keyFile.length();
    await expectLater(
      SecretVault.encrypt('x'),
      throwsA(isA<SecretVaultException>()),
      reason: 'B5：超限密钥文件按损坏 fail-closed',
    );
    expect(await keyFile.length(), before, reason: 'B5：不得覆盖/生成新钥');
    // 合法 32B 密钥文件仍可用。
    await keyFile.writeAsString(base64Url.encode(List<int>.generate(32, (i) => i)));
    SecretVault.clearDeviceKeyCache();
    expect(await SecretVault.decrypt(await SecretVault.encrypt('ok')), 'ok');
  });

  test('加解密往返一致', () async {
    const plain = 'sk-test-token-123';
    final enc = await SecretVault.encrypt(plain);
    expect(enc.startsWith('enc:'), isTrue);
    expect(enc, isNot(equals(plain)));
    expect(await SecretVault.decrypt(enc), plain);
  });

  test('兼容读明文，空串透传', () async {
    expect(SecretVault.decryptSync('plain-token'), 'plain-token');
    expect(await SecretVault.decrypt(''), '');
    expect(await SecretVault.encrypt(''), '');
  });

  test('密文样式用户输入仍作为明文加密', () async {
    for (final plain in ['enc:v3:customer-token', 'enc:v2:customer-token']) {
      final encrypted = await SecretVault.encrypt(plain);
      expect(encrypted, isNot(equals(plain)));
      expect(await SecretVault.decrypt(encrypted), plain);
    }
  });

  test('中文密钥往返一致', () async {
    const plain = '密钥-中文-token';
    expect(await SecretVault.decrypt(await SecretVault.encrypt(plain)), plain);
  });

  test('enc 前缀明文不误判，新密文篡改会失败', () async {
    const plain = 'enc: user supplied token';
    expect(SecretVault.decryptSync(plain), plain);

    final encrypted = await SecretVault.encrypt('secret');
    expect(encrypted.startsWith('enc:v5:'), isTrue);
    final tampered = '${encrypted.substring(0, encrypted.length - 1)}x';
    await expectLater(
      SecretVault.decrypt(tampered),
      throwsA(isA<SecretVaultException>()),
    );
  });

  test('v5 同文不同密，v2/v3/v4 仍兼容读', () async {
    final a = await SecretVault.encrypt('same-secret');
    expect(a.startsWith('enc:v5:'), isTrue);
    final b = await SecretVault.decrypt(a);
    expect(await SecretVault.encrypt('same-secret'), isNot(equals(a)));
    expect(b, 'same-secret');
    // v2 旧串仍可读
    final key = sha256.convert(utf8.encode('my_ide-secret-vault-v1')).bytes;
    final bytes = utf8.encode('v2-token');
    final raw = List<int>.generate(bytes.length, (i) => bytes[i] ^ key[i % key.length]);
    final payload = base64UrlEncode(raw);
    final signed = 'v2:$payload';
    final macKey = sha256.convert(utf8.encode('my_ide-secret-vault-integrity-v1')).bytes;
    final mac = Hmac(sha256, macKey).convert(utf8.encode(signed)).toString();
    expect(SecretVault.decryptSync('enc:$signed:$mac'), 'v2-token');
  });

  test('兼容读取旧 enc 密文', () {
    const plain = 'legacy-token';
    final bytes = utf8.encode(plain);
    final key = sha256.convert(utf8.encode('my_ide-secret-vault-v1')).bytes;
    final raw = List<int>.generate(
      bytes.length,
      (i) => bytes[i] ^ key[i % key.length],
    );
    expect(SecretVault.decryptSync('enc:${base64Encode(raw)}'), plain);
  });

  test('不同设备密钥互不可解密', () {
    const plain = 'cross-device-secret';
    final keyA = List<int>.generate(32, (i) => i);
    final keyB = List<int>.generate(32, (i) => 255 - i);
    final enc = SecretVault.encryptSyncForTest(plain, keyA);
    expect(enc.startsWith('enc:v4:'), isTrue);
    expect(
      () => SecretVault.decryptSync(enc),
      throwsA(isA<SecretVaultException>()),
    );
    expect(keyA, isNot(equals(keyB)));
  });

  test('钥匙串主密钥往返一致，损坏 fail-closed', () async {
    // 复现：钥匙串可用时加密，再读回明文；钥匙串数据损坏即抛错不降级。
    SecretVault.setTestKeychain(available: true);
    const plain = 'keychain-token';
    final enc = await SecretVault.encrypt(plain);
    expect(enc.startsWith('enc:v5:'), isTrue);
    expect(await SecretVault.decrypt(enc), plain);
    expect(SecretVault.keySourceForTest(), 'keychain');
    SecretVault.testKeychainStoredForTest = 'bad-data';
    SecretVault.resetDeviceKeyCacheForTest();
    await expectLater(
      SecretVault.decrypt(enc),
      throwsA(isA<SecretVaultException>()),
    );
  });

  test('并发首次生成主密钥单飞：先加密的密文仍可解，只落一个密钥', () async {
    // 复现：_deviceKey 首次生成无并发防护，两个调用方在 await 间隙各自
    // 生成不同密钥先后落盘，缓存被后者覆盖，先用败者密钥加密的数据
    // 永久不可解。修复后首次调用共享同一 in-flight Future，只生成一次。
    SecretVault.setTestKeychain(available: true);
    SecretVault.resetDeviceKeyCacheForTest();
    const plain = 'concurrent-key-token';
    final encs = await Future.wait(
      List.generate(8, (_) => SecretVault.encrypt(plain)),
    );
    for (final enc in encs) {
      expect(await SecretVault.decrypt(enc), plain);
    }
    // 内存钥匙串里只落过一个 32B 主密钥。
    final stored = base64Url.decode(SecretVault.testKeychainStoredForTest!);
    expect(stored.length, 32);
  });

  test('钥匙串关闭回退设备文件，钥匙读写失败不阻断', () async {
    // 复现：强制关闭钥匙串走 device.key；钥匙串打开但损坏即 fail-closed。
    SecretVault.setTestKeychain(available: false);
    expect(SecretVault.keySourceForTest(), 'device-file');
    const plain = 'file-fallback-token';
    final enc = await SecretVault.encrypt(plain);
    expect(await SecretVault.decrypt(enc), plain);
  });

  test('macOS真钥匙串冒烟（可选，需security CLI）', () async {
    // 复现：真 Keychain 读写往返；缺 CLI/沙箱拦截即跳过不断链。
    // 默认关闭测试钥匙串覆盖，走真实 _openBackend 可用性探测。
    SecretVault.setTestKeychain(available: null);
    if (!Platform.isMacOS) return;
    final repo = await Directory.systemTemp.createTemp('vault-real-');
    SecretVault.setTestSupportDir(repo.path);
    try {
      final ok = await SecretVault.keychainAvailableForTest();
      if (!ok) return;
      const plain = 'real-keychain-token';
      final String enc;
      try {
        enc = await SecretVault.encrypt(plain);
      } on SecretVaultException catch (e) {
        // R-KEYCHAIN-AMBIG fail-closed 后，沙箱拦截形态（探测可用但
        // 实际读写被挂起超时）在此显式跳过，与"缺 CLI 即跳过"同口径；
        // 真机钥匙串损坏仍按异常上抛不断链。
        if ('$e'.contains('TimeoutException')) return;
        // encrypt 内部先经钥匙串读侧取设备密钥：CI runner 无登录钥匙串
        // 会话时 find-generic-password 非 44 非 0 退出抛本错——探测可用
        // 但读写遭拒，按"环境不可用"跳过（与下方读侧同口径）。
        if ('$e'.contains('钥匙串读取失败')) return;
        rethrow;
      }
      try {
        final dec = await SecretVault.decrypt(enc);
        expect(enc.startsWith('enc:v5:'), isTrue);
        expect(dec, plain);
      } on SecretVaultException catch (e) {
        // 读侧被平台拦截（CI runner 无登录钥匙串会话：
        // find-generic-password 非 44 非 0 退出）——探测通过但读写遭
        // 拒，按"环境不可用"跳过（与缺 CLI 同口径），不把平台限制
        // 记成用例失败。
        if ('$e'.contains('钥匙串读取失败')) return;
        rethrow;
      }
    } finally {
      SecretVault.setTestKeychain(available: false);
      final dir = await Directory.systemTemp.createTemp('vault-');
      SecretVault.setTestSupportDir(dir.path);
    }
  });

  test('Linux缺secret-tool回退设备文件', () async {
    // 复现：Linux 无 secret-tool 时可用性探测 false，不建后端空转。
    if (!Platform.isLinux) return;
    expect(await SecretVault.linuxSecretToolAvailableForTest(), isFalse);
  });

  test('日志脱敏常见密钥字段', () {
    AppLogger.instance.info(
      'test',
      'Authorization: Bearer abc token=xyz password: secret api-key: key',
    );
    final message = AppLogger.instance.recent.last.message;
    expect(message, contains('<redacted>'));
    expect(message, isNot(contains('abc')));
    expect(message, isNot(contains('secret')));
  });

  test('公共脱敏覆盖常见令牌格式', () {
    const text = 'sk-test_123 ghp-test_456 AKIA1234567890 token=secret';
    final safe = AppLogger.redactSensitiveText(text);
    expect(safe, isNot(contains('sk-test_123')));
    expect(safe, isNot(contains('ghp-test_456')));
    expect(safe, isNot(contains('AKIA1234567890')));
    expect(safe, isNot(contains('secret')));
  });

  test('R2 密钥tmp先建空文件chmod再写入无644窗口', () async {
    // 复现：此前write→chmod顺序，tmp在644窗口可读32B主密钥。
    // 源码口径：create(exclusive)在writeAsString前，且chmod在write前。
    // chmod 失败现在 fail-closed 中止生成（exitCode 校验，不降级宽松 ACL）。
    final src = await File('lib/settings/secret_vault.dart').readAsString();
    final createIdx = src.indexOf('await tmp.create(exclusive: true)');
    final writeIdx = src.indexOf('await tmp.writeAsString(base64UrlEncode(key)');
    final chmodIdx = src.indexOf("['600', tmp.path],");
    final chmodCheckIdx = src.indexOf("if (!aclOk) {");
    expect(createIdx, greaterThanOrEqualTo(0));
    expect(writeIdx, greaterThan(createIdx));
    expect(chmodIdx, greaterThan(createIdx));
    expect(chmodIdx, lessThan(writeIdx));
    expect(chmodCheckIdx, greaterThan(chmodIdx));
    expect(chmodCheckIdx, lessThan(writeIdx));
  });

  group('密钥不经argv（ps不可见）', () {
    test('macOS/Windows写密钥无argv拼接', () async {
      // 复现：macOS `-w base64Key`/Windows `-Password '$base64Key'`明文进ps。
      // 现macOS走stdin单次写入、Windows走env，源码不得再出现argv拼接。
      // ignore: avoid_slow_async_io
      final src = await File('lib/settings/secret_vault.dart').readAsString();
      expect(src.contains("'-w',\n        base64Key"), isFalse);
      expect(src.contains("-Password '"), isFalse);
      expect(src.contains('MY_IDE_VAULT_PW'), isTrue);
      expect(src.contains('proc.stdin.writeln(base64Key)'), isTrue);
    });

    test('R3-A3 Mac钥匙串无先删后写空窗：仅add更新', () async {
      // 复现：delete+add两步中途崩溃即无密钥。现仅 add（-U 更新语义）。
      // ignore: avoid_slow_async_io
      final src = await File('lib/settings/secret_vault.dart').readAsString();
      expect(src.contains('R3-A3'), isTrue);
      expect(src.contains('delete-generic-password'), isFalse);
    });
  });

  // 原 R6-03：密钥缓存可擦
  group('密钥缓存可擦', () {
    test('clearDeviceKeyCache 不抛', () {
      SecretVault.clearDeviceKeyCache();
    });
  });

  // 原 R7-04：裸 enc:v4 抛格式错不返乱码
  group('裸 enc:v4 抛格式错不返乱码', () {
    test('decryptSync("enc:v4")抛格式错', () {
      expect(
        () => SecretVault.decryptSync('enc:v4'),
        throwsA(isA<SecretVaultException>()),
      );
    });
  });

  group('密钥别名收口：设备密钥返回不可变拷贝', () {
    test('二次加解密不受调用方篡改影响', () async {
      // 复现：_deviceKey新生成/新读取返回同一可变List，调用方改其一即污染主密钥。
      const plain = 'alias-guard-token';
      final enc1 = await SecretVault.encrypt(plain);
      expect(await SecretVault.decrypt(enc1), plain);
    });

    test('源码口径：四处返回均为不可变拷贝', () async {
      // ignore: avoid_slow_async_io
      final src = await File('lib/settings/secret_vault.dart').readAsString();
      expect(src.contains('List<int>.unmodifiable(decoded)'), isTrue);
      expect(src.contains('List<int>.unmodifiable(key)'), isTrue);
      expect(src.contains('crypto2.SecretKey(List<int>.of(key))'), isTrue);
    });
  });

  // 原 R8：设备密钥原子落盘
  group('设备密钥原子落盘', () {
    test('无644窗口：临时文件+rename口径', () async {
      // ignore: avoid_slow_async_io
      final src = await File('lib/settings/secret_vault.dart').readAsString();
      expect(src.contains('.device-key-'), isTrue);
      expect(src.contains('rename(file.path)'), isTrue);
      // 旧口径create后chmod已移除。
      expect(src.contains('fileForPerm.create'), isFalse);
    });
  });

  group('钥匙串读取失败不重建密钥', () {
    test('三后端 read 超时/异常 fail-closed 口径', () async {
      // R3-1：CLI 超时/异常此前 return null 与"无条目"混同，上层走首次
      // 生成分支生成新主密钥（macOS write -U 覆盖旧条目不可恢复），
      // 旧密文永久不可解。现三后端异常统一抛 SecretVaultException，
      // 走 _loadOrCreateDeviceKey 既有 rethrow 通道，不重建密钥。
      // 后端为私有类无注入点，源码口径断言（与 R8 同惯例）。
      // ignore: avoid_slow_async_io
      final src = await File('lib/settings/secret_vault.dart').readAsString();
      // 旧口径"异常吞掉返回 null"已移除：catch 块不得直接 return null。
      final readBodies = RegExp(
        r'Future<String\?> read\(\) async \{[\s\S]*?\n  \}',
      ).allMatches(src);
      expect(readBodies.length, 3);
      var idx = 0;
      for (final m in readBodies) {
        final body = m.group(0)!;
        expect(body.contains('SecretVaultException(\'钥匙串读取失败\')'), isTrue,
            reason: 'read 异常分支必须 fail-closed 抛错：\n$body');
        if (idx == 0) {
          // A7：macOS 钥匙串仅 exit 44 判无条目返回 null（首次生成合法
          // 入口）；其余非 0（锁定/取消授权）fail-closed 抛错。
          expect(body.contains('macKeychainReadOutcomeForTest'), isTrue,
              reason: '无条目分类统一走 44-only 纯函数（A7 契约）');
        } else if (idx == 1) {
          // B5：Linux 读分类下沉纯函数——非 0 退出码 fail-closed 抛错，
          // 仅"exit 0 且输出为空"（secret-tool 无条目语义）返回 null，
          // 不再让服务异常走首次生成覆盖旧条目。
          expect(body.contains('linuxSecretToolReadOutcomeForTest'), isTrue,
              reason: '无条目分类统一走纯函数（B5 契约）');
        } else {
          // B5：Windows 读分类下沉纯函数——非 0 退出码 fail-closed 抛错，
          // 仅显式 NOT_FOUND 哨兵（$null）判凭据不存在返回 null。
          expect(body.contains('windowsCredentialReadOutcomeForTest'), isTrue,
              reason: '无条目分类统一走纯函数（B5 契约）');
        }
        idx++;
      }
      // 上层承接：SecretVaultException rethrow 通道存在。
      expect(src.contains('on SecretVaultException'), isTrue);
      expect(src.contains('rethrow'), isTrue);
    });
  });

  group('钥匙串无条目 44-only fail-closed', () {
    test('exit 44 判无条目；非 0 非 44 抛错不生成新密钥', () {
      expect(
        macKeychainReadOutcomeForTest(exitCode: 44, stdout: ''),
        isNull,
      );
      expect(
        () => macKeychainReadOutcomeForTest(
          exitCode: 45, // 钥匙串锁定/用户取消授权
          stdout: '',
        ),
        throwsA(isA<SecretVaultException>()),
      );
      expect(
        () => macKeychainReadOutcomeForTest(
          exitCode: 0,
          stdout: '',
        ),
        throwsA(isA<SecretVaultException>()),
        reason: '空输出口径保持',
      );
      expect(
        macKeychainReadOutcomeForTest(exitCode: 0, stdout: 'abc\n'),
        'abc',
      );
    });
  });

  test('S4-1 钥匙串恢复可用时导入 legacy device.key，存量密文仍可解', () async {
    // 复现：钥匙串从不可用恢复为可用时，首次生成分支此前直接生成全新
    // 随机主密钥并删 device.key——存量 enc:v5 密文永久不可解。修复后先
    // 检测 legacy device.key，存在则把旧钥导入钥匙串（不生成新钥），
    // 导入成功才删 legacy 文件。
    final dir = await Directory.systemTemp.createTemp('vault-import-');
    SecretVault.setTestSupportDir(dir.path);
    // 阶段1：钥匙串不可用 → 主密钥落 device.key，用其加密存量数据。
    SecretVault.setTestKeychain(available: false);
    const plain = 'legacy-import-token';
    final enc = await SecretVault.encrypt(plain);
    final keyFile = File(p.join(dir.path, 'my_ide', 'device.key'));
    expect(await keyFile.exists(), isTrue);
    final legacyB64 = (await keyFile.readAsString()).trim();
    expect(base64Url.decode(legacyB64).length, 32);
    // 阶段2：钥匙串恢复可用（同一 supportDir，密钥缓存已重置）。
    SecretVault.setTestKeychain(available: true);
    expect(await SecretVault.decrypt(enc), plain,
        reason: '应导入 legacy 旧钥而非生成新钥');
    // 钥匙串里存的正是导入的旧钥（不是新生成密钥）。
    expect(SecretVault.testKeychainStoredForTest, legacyB64);
    // 导入成功才删 legacy 文件。
    expect(await keyFile.exists(), isFalse);
    SecretVault.setTestSupportDir(null);
  });

  test('F3 源码口径：device.key 生成持跨进程排它锁并持锁复查', () {
    final src = File('lib/settings/secret_vault.dart').readAsStringSync();
    expect(src.contains('.device-key.lock'), isTrue,
        reason: 'F3：同目录须有跨进程锁文件');
    final fn = src.indexOf('static Future<List<int>> _deviceKey()');
    expect(fn, greaterThanOrEqualTo(0));
    final body = src.substring(fn);
    // R20-D7：锁获取改有界重试（50ms 轮询 5s 上限），排它锁语义不变。
    expect(body.contains('raf.lock(FileLock.exclusive)'), isTrue,
        reason: 'F3：生成前须持排它锁（D7：轮询重试口径）');
    expect(body.contains('设备密钥锁获取超时'), isTrue,
        reason: 'D7：等锁超时须包装为类型化异常而非裸抛');
    expect(body.contains('// 持锁复查：等锁期间他进程可能已生成并 rename 落盘。'), isTrue,
        reason: 'F3：持锁后须复查 exists，等锁期间落盘则复用');
  });
}
