import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/ide_shell.dart';

/// 第11轮（2026-12-14）：ui_elements / target 由永久不做改为
/// 「默认关独立开关 + 书面授权持久化」。本文件钉死策略门：
/// 开关关 / 无授权记录 / 记录残缺 / 授权给别的能力 一律拒绝；
/// 仅当开关开 + 本能力存在完整授权记录才放行；关开关即使有记录也拒绝。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('computer special capability authorization gate', () {
    test('默认关闭、无记录、脏 JSON 一律拒绝', () {
      expect(
        isComputerCapabilityAuthorized(
          enabled: false,
          grantsRaw: null,
          capability: kComputerCapAxElements,
        ),
        isFalse,
      );
      expect(
        isComputerCapabilityAuthorized(
          enabled: true,
          grantsRaw: null,
          capability: kComputerCapAxElements,
        ),
        isFalse,
      );
      expect(
        isComputerCapabilityAuthorized(
          enabled: true,
          grantsRaw: '',
          capability: kComputerCapTargetClick,
        ),
        isFalse,
      );
      expect(
        isComputerCapabilityAuthorized(
          enabled: true,
          grantsRaw: 'not-json',
          capability: kComputerCapAxElements,
        ),
        isFalse,
      );
    });

    test('授权给 A 能力不放行 B；残缺记录拒绝', () {
      final raw = computerGrantsWithGrant(
        raw: null,
        capability: kComputerCapAxElements,
        consent: 'phrase=我书面授权',
        at: DateTime(2026, 12, 14),
      );
      // 只有 ui_elements 授权，target 仍拒绝。
      expect(
        isComputerCapabilityAuthorized(
          enabled: true,
          grantsRaw: raw,
          capability: kComputerCapTargetClick,
        ),
        isFalse,
      );
      // grantedAt 为空的残缺记录不算授权。
      expect(
        isComputerCapabilityAuthorized(
          enabled: true,
          grantsRaw:
              '{"ui_elements":{"grantedAt":"","consent":"x","version":"1"}}',
          capability: kComputerCapAxElements,
        ),
        isFalse,
      );
      // consent 为空也不算。
      expect(
        isComputerCapabilityAuthorized(
          enabled: true,
          grantsRaw:
              '{"ui_elements":{"grantedAt":"2026-12-14T10:00:00.000","consent":"","version":"1"}}',
          capability: kComputerCapAxElements,
        ),
        isFalse,
      );
    });

    test('开关开 + 完整授权记录放行；关开关即使有记录也拒绝', () {
      final raw = computerGrantsWithGrant(
        raw: null,
        capability: kComputerCapAxElements,
        consent: 'phrase=$kComputerGrantTypedPhrase; terms=risk',
        at: DateTime(2026, 12, 14, 10),
      );
      expect(
        isComputerCapabilityAuthorized(
          enabled: true,
          grantsRaw: raw,
          capability: kComputerCapAxElements,
        ),
        isTrue,
      );
      expect(
        isComputerCapabilityAuthorized(
          enabled: false,
          grantsRaw: raw,
          capability: kComputerCapAxElements,
        ),
        isFalse,
      );
      expect(
        computerGrantedAt(
          grantsRaw: raw,
          capability: kComputerCapAxElements,
        ),
        contains('2026-12-14'),
      );
    });

    test('两能力授权分别累积、互不覆盖', () {
      var raw = computerGrantsWithGrant(
        raw: null,
        capability: kComputerCapAxElements,
        consent: 'a',
        at: DateTime(2026, 12, 14),
      );
      raw = computerGrantsWithGrant(
        raw: raw,
        capability: kComputerCapTargetClick,
        consent: 'b',
        at: DateTime(2026, 12, 14),
      );
      final m = decodeComputerGrants(raw);
      expect(
        m.keys,
        containsAll([kComputerCapAxElements, kComputerCapTargetClick]),
      );
      expect(
        isComputerCapabilityAuthorized(
          enabled: true,
          grantsRaw: raw,
          capability: kComputerCapAxElements,
        ),
        isTrue,
      );
      expect(
        isComputerCapabilityAuthorized(
          enabled: true,
          grantsRaw: raw,
          capability: kComputerCapTargetClick,
        ),
        isTrue,
      );
      // 重新授权 A 不影响 B 记录。
      raw = computerGrantsWithGrant(
        raw: raw,
        capability: kComputerCapAxElements,
        consent: 'a2',
        at: DateTime(2026, 12, 15),
      );
      expect(
        decodeComputerGrants(raw)[kComputerCapTargetClick]['consent'],
        'b',
      );
      expect(
        decodeComputerGrants(raw)[kComputerCapAxElements]['consent'],
        'a2',
      );
    });
  });
}
