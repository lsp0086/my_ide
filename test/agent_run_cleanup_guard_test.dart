import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 源码口径：Agent 流程的收尾/回填链路不允许出现"一处抛错即中断整条清理"
/// 的写法。这两处都是"抛了之后下一个用户就再发不出消息"的饿死路径，必须在
/// 源码层面锁住形态（运行时不可注入监听器抛错，故用源码断言）。
void main() {
  final runSrc = File('lib/ai/agent_runner_run.dart').readAsStringSync();
  final turnSrc = File('lib/ai/agent_runner_turn.dart').readAsStringSync();

  /// 断言 `needle` 处于某个 try 块内、且该 try 带 catch（不是裸调用）。
  /// catch 在调用之后，所以前后两段窗口都看。
  void expectGuarded(String src, String needle, {int window = 500}) {
    final idx = src.indexOf(needle);
    expect(idx, greaterThan(0), reason: '找不到锚点：$needle（实现已变更需同步测试）');
    final from = idx - window < 0 ? 0 : idx - window;
    final to = idx + 400 > src.length ? src.length : idx + 400;
    final head = src.substring(from, idx);
    final tail = src.substring(idx, to);
    expect(
      head.contains('try {'),
      isTrue,
      reason:
          '$needle 必须包在 try{} 内：抛错会跳过后面的 _gate.endRun / '
          '_running 复位 / _stopCaffeinate，会话与全局闩锁泄漏',
    );
    expect(
      tail.contains('catch'),
      isTrue,
      reason: '$needle 的 try 必须带 catch，否则异常照样中断清理链',
    );
  }

  test('run() finally：unlockSession 抛错不断链', () {
    expectGuarded(runSrc, '_chats.unlockSession(runSessionId);');
  });

  test('run() finally：releaseSession 抛错不断链', () {
    expectGuarded(runSrc, '_chats.releaseSession(runSessionId);');
  });

  test('无工作区 tool 回填带 name（与其余回填分支同口径）', () {
    const needle = '（无工作区会话，该工具未执行）';
    final idx = turnSrc.indexOf(needle);
    expect(idx, greaterThan(0), reason: '找不到无工作区回填分支');
    final from = idx - 300 < 0 ? 0 : idx - 300;
    final head = turnSrc.substring(from, idx);
    expect(
      head.contains("'name': t.name,"),
      isTrue,
      reason: 'tool 消息缺 name，部分网关会把结果归因到空名工具',
    );
  });
}
