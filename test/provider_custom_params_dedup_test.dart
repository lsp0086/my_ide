// D6：模型自定义参数重复 key 检测（纯函数）+ UI 保存阻止口径回归。
//
// UI 走查路径（人工验证，_ModelParamsTable 为私有 part 类无法直接构造）：
// 设置 → 模型供应商 → 展开模型卡片 → 「自定义参数」表两行输入同名 key：
//   1) 两行 key 输入框立即标红（errorText「重复参数名」）；
//   2) 底部文案由灰变红：「存在重复参数名（xxx），已暂停保存，请修改或
//      删除重复行。」；
//   3) onChanged→_commit 在重复存在时提前 return，model.customParams 不被
//      覆写——修复前 out[k]=v 静默覆盖，后行吞前行、输入无提示丢失；
//   4) 重复消除后自动恢复保存（onChanged 继续触发 _commit）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/provider_settings_card.dart';

void main() {
  group('D6 detectDuplicateParamKeys', () {
    test('空输入与无重复返回空集', () {
      expect(detectDuplicateParamKeys(const <String>[]), isEmpty);
      expect(detectDuplicateParamKeys(const ['a', 'b', 'c']), isEmpty);
    });

    test('重复 key（trim 归一）检出；大小写不合并（JSON key 区分大小写）', () {
      expect(detectDuplicateParamKeys(['temperature', ' temperature ']),
          {'temperature'});
      expect(
        detectDuplicateParamKeys(const ['Top_P', 'top_p']),
        isEmpty,
        reason: 'trim 后大小写不同不视为重复（与 out[k]=v 的实际键口径一致）',
      );
    });

    test('空白 key 不参与查重，不误报', () {
      expect(detectDuplicateParamKeys(const ['', '   ']), isEmpty);
      expect(detectDuplicateParamKeys(const ['', '  ', 'x', 'x']), {'x'});
    });

    test('三行同 key 只报该 key 一个', () {
      expect(detectDuplicateParamKeys(const ['k', 'k', 'k']), {'k'});
    });

    test('源码口径：_commit 重复检测先于写 customParams，命中即阻止保存', () async {
      final src = await File(
        'lib/ui/provider_settings_card_params.dart',
      ).readAsString();
      final commitIdx = src.indexOf('void _commit()');
      expect(commitIdx, greaterThan(0));
      final body = src.substring(commitIdx, src.indexOf('@override', commitIdx));
      final detectIdx = body.indexOf('detectDuplicateParamKeys');
      final writeIdx = body.indexOf('final out = <String, String>{}');
      expect(detectIdx, greaterThan(0));
      expect(writeIdx, greaterThan(detectIdx),
          reason: '重复检测必须先于写 customParams 的循环（否则先吞后查）');
      expect(body.contains('return;'), isTrue,
          reason: '存在重复即提前 return，阻止本次保存');
    });
  });
}
