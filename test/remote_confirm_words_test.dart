// A4-6 回归：remote_channel 审批决议否定词误判。
// 否定词先于肯定词匹配且英文否定词 "no"+空格即命中整词边界——
// "no problem"（同意语）被误判拒绝审批。修复后英文否定词（no/deny/
// cancel/reject）收紧为整条精确（词后仅串尾或纯标点），中文否定词
// （拒绝/取消/否/不同意/不允许）维持 C5 整词边界口径不变。
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/remote_channel.dart';

void main() {
  group('A4-6 英文否定词整条精确', () {
    test('"no problem"（同意语）不再误判拒绝', () {
      expect(RemoteCommands.confirmAnswer('no problem'), isNull,
          reason: 'A4-6："no"+空格不再命中，同意语交回任务/闲聊路径');
      expect(RemoteCommands.confirmAnswer('No problem'), isNull,
          reason: '大小写不敏感口径一致');
    });

    test('"not now" 不命中否定词也不命中肯定词', () {
      expect(RemoteCommands.confirmAnswer('not now'), isNull);
    });

    test('英文否定词后接其他词一律不决议', () {
      expect(RemoteCommands.confirmAnswer('no way'), isNull);
      expect(RemoteCommands.confirmAnswer('cancel the task'), isNull,
          reason: '任务文本走任务链路，不当审批决议');
      expect(RemoteCommands.confirmAnswer('deny this request please'), isNull);
    });

    test('整条精确/纯标点收尾仍判拒绝', () {
      expect(RemoteCommands.confirmAnswer('no'), isFalse);
      expect(RemoteCommands.confirmAnswer('No!'), isFalse);
      expect(RemoteCommands.confirmAnswer('no.'), isFalse);
      expect(RemoteCommands.confirmAnswer('cancel'), isFalse);
      expect(RemoteCommands.confirmAnswer('reject.'), isFalse);
    });
  });

  group('A4-6 中文否定词行为不变', () {
    test('整词/标点边界照旧判拒绝', () {
      expect(RemoteCommands.confirmAnswer('拒绝'), isFalse);
      expect(RemoteCommands.confirmAnswer('取消'), isFalse);
      expect(RemoteCommands.confirmAnswer('否'), isFalse);
      expect(RemoteCommands.confirmAnswer('不同意，这次不行'), isFalse);
      expect(RemoteCommands.confirmAnswer('不允许'), isFalse);
    });

    test('中文决议词右边界口径（C5）不回归', () {
      expect(RemoteCommands.confirmAnswer('拒绝的话回复我'), isNull,
          reason: '后接正文即闲聊，不当决议');
    });
  });

  group('A4-6 肯定词与既有口径不回归', () {
    test('肯定词照常判同意', () {
      expect(RemoteCommands.confirmAnswer('ok'), isTrue);
      expect(RemoteCommands.confirmAnswer('yes'), isTrue);
      expect(RemoteCommands.confirmAnswer('确认'), isTrue);
      expect(RemoteCommands.confirmAnswer('同意'), isTrue);
      // "no problem" 修复后落入肯定路径之外的 null（不误判拒绝），
      // 也不得被肯定词前缀误判。
      expect(RemoteCommands.confirmAnswer('好的'), isNull);
    });

    test('单字符快捷决议与疑问句排除不回归', () {
      expect(RemoteCommands.confirmAnswer('y'), isTrue);
      expect(RemoteCommands.confirmAnswer('n'), isFalse);
      expect(RemoteCommands.confirmAnswer('是否要关机？'), isNull,
          reason: 'D6-M11：疑问句不决议');
    });
  });
}
