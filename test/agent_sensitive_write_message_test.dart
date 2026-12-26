import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 源码口径：敏感路径写拒绝的回执必须自带"为什么 + 该改写到哪 + 别重试"，
/// 否则模型只能看到一句"拒绝写入"，会对着同一目录反复重写空转。
/// 真机证据：rel13 自检让 Agent 写 .my_ide/flow_probe.txt，连续 3 步各
/// 数百行思考反复重写同一路径，最后才自己判定失败。
void main() {
  final writeSrc = File(
    'lib/ai/tool_registry_exec_write.dart',
  ).readAsStringSync();

  test('敏感路径拒绝走分类化回执函数，不再是一句内联字面量', () {
    expect(
      writeSrc.contains('_sensitiveWriteDeniedMessage('),
      isTrue,
      reason: '敏感路径拒绝必须走 _sensitiveWriteDeniedMessage 出可执行指引',
    );
    expect(
      writeSrc.contains("output: '敏感路径拒绝写入，无需审批：\$writePath'"),
      isFalse,
      reason: '裸字面量回执没有归属/替代落点，模型会反复重试同一路径',
    );
  });

  test('.my_ide 命中时点名归属并给替代落点', () {
    final idx = writeSrc.indexOf("lower == '.my_ide'");
    expect(idx, greaterThan(0), reason: '找不到 .my_ide 分类分支');
    final seg = writeSrc.substring(idx, idx + 700);
    expect(seg.contains('IDE 自身状态库'), isTrue, reason: '必须说明 .my_ide 属于自身状态库');
    expect(
      seg.contains('tmp/') || seg.contains('项目内普通目录'),
      isTrue,
      reason: '必须给出可落盘的替代位置，否则模型只能猜',
    );
  });

  test('回执明确禁止换写法重试同一路径', () {
    expect(
      writeSrc.contains('不要用 ./ 前缀、绝对路径、改名或 edit_file/apply_patch'),
      isTrue,
      reason: '不同工具/不同写法的绕过重试是最常见的空转形态，必须显式劝退',
    );
  });

  test('回执按操作类型区分动词（删除/移动/新建目录不冒充写入）', () {
    expect(
      writeSrc.contains("verb: isDelete"),
      isTrue,
      reason: 'delete_file/move_file/make_dir 命中敏感路径时文案不能都写"拒绝写入"',
    );
  });

  test('敏感路径读拒绝同样带归属与替代（不能只回一句话）', () {
    final readSrc = File(
      'lib/ai/tool_registry_exec_read.dart',
    ).readAsStringSync();
    expect(
      readSrc.contains("output: '读取已被审批策略拒绝：\$readPath'"),
      isFalse,
      reason: '裸字面量读拒绝回执缺指引，模型会换通道再读同一路径',
    );
    final idx = readSrc.indexOf('拒绝读取 ');
    expect(idx, greaterThan(0), reason: '找不到读侧拒绝文案');
    final seg = readSrc.substring(idx, idx + 600);
    expect(
      seg.contains('敏感区') || seg.contains('工作区外'),
      isTrue,
      reason: '必须说明命中的是哪一类保护区',
    );
    expect(seg.contains('不要用 run_command'), isTrue, reason: '必须显式劝退换通道重读同一路径');
  });
}
