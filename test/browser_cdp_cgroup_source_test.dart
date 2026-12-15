// C 组（lib/browser）缺陷修复回归·源码口径批：
// C2：waitForNetworkEvent 的 ensure 调用包 try/catch，命中即 waiter.dispose()
//     再上抛（waiter 在 ensure 之前创建，finally 覆盖不到建连失败路径）。
// C3：重连对账 Runtime.evaluate('location.href') 传 3-5s 短预算（与
//     Page.getFrameTree 的 5s 同口径），不再吃默认 20s 计入 ensure 30s 总阀。
// C4：traceEnd 入口固定 traceCdp=_cdp，流收 IO.read/IO.close 与 Tracing.end
//     全程复用，收流期间 reset 换连不报句柄错、finally 不抛 Null check。
// C5：fillEditableJs/fillReadbackJs/selectOption 三处命中判定改走
//     __pierceQuery（与预等待 waitForSelector/click 同口径），同源 iframe/
//     open shadow 内 fill/select 不再报"元素已消失"。
// C11：Log.entryAdded 不再读协议不存在的 executionContextId 字段（死参数）。
// 源码口径判定点均位于私有方法体内/无现成行为通道，与既有
// browser_*_test 系列同惯例；C5 另附 JS 长度守卫（<8000 主路径闸）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/browser/browser_service.dart';
import 'package:my_ide/browser/chrome_cdp.dart';

/// 读取 lib 源码（各判定点均为单文件 part，直读即可）。
String _src(String libPath) => File('lib/$libPath').readAsStringSync();

/// 取 [start] 起到 [end] 前的源码窗口（找不到即返回空串，断言必失败）。
// 第6轮-C2：窗口支持正则锚点——源码被 dart format 重排后（多行调用/
// 拆行模板串），字面锚点失配。正则锚点只认结构不认格式。
String _window(String src, Pattern start, String end) {
  final a = start is RegExp
      ? (start.firstMatch(src)?.start ?? -1)
      : src.indexOf(start as String);
  if (a < 0) return '';
  final b = src.indexOf(end, a + 1);
  return b < 0 ? src.substring(a) : src.substring(a, b);
}

void main() {
  group('C2：ensure 失败即释放 waiter（源码口径）', () {
    test('waitForNetworkEvent 的 ensure 调用包 try/catch + dispose + 上抛', () {
      final src = _src('browser/browser_service_network_wait.dart');
      final win = _window(src, 'final preCdp = _cdp;', 'final cdp = _cdp!;');
      expect(
        win.contains('await _ensureCdp();') &&
            win.contains('waiter?.dispose();') &&
            win.contains('rethrow;'),
        isTrue,
        reason:
            'ensure 抛错必须先 dispose waiter 再上抛，否则其 Timer 到点 '
            'completeError 无监听者成 unhandled error',
      );
      expect(
        win.indexOf('try {'),
        lessThan(win.indexOf('await _ensureCdp();')),
        reason: 'try 必须包住 ensure 调用本身',
      );
      // 建 waiter 即挂吞错消费：ensure 期间连接断开时 onDone 会先行结算
      // 错误 future，仅靠 catch 里 dispose 的消费赶不上（实测复现）。
      expect(
        win.contains('unawaited(waiter.future.then((_) {}, onError: (_) {}))'),
        isTrue,
        reason:
            'waiter future 必须先有吞错消费，否则 onDone 先行 completeError '
            '仍成 unhandled error',
      );
    });
  });

  group('C3：重连对账 evaluate 短预算（源码口径）', () {
    test('location.href 对账传 4s 预算（与 getFrameTree 5s 同口径）', () {
      final src = _src('browser/browser_service_cdp_reconnect.dart');
      final win = _window(
        src,
        'Future<void> _reconcileReconnectedPage',
        'Future<void> _disposeChrome',
      );
      // 第6轮-C2：模式改换行无关——dart format 曾把该调用拆成多行
      // （'location.href' 与 cdpTimeout: 各占一行），单行字符串取样
      // 即失配（既往教训：源码口径断言不绑魔法格式，只认结构）。
      expect(
        RegExp(
          r"client\.evaluate\(\s*'location\.href',\s*cdpTimeout:",
        ).hasMatch(win),
        isTrue,
        reason:
            '对账 evaluate 不得吃 CdpClient 默认 20s：同步 await 在 '
            '_buildCdpLocked 内计入 ensure 30s 总阀，忙页谎报建连超时',
      );
      expect(
        win.contains('cdpTimeout: const Duration(seconds: 4)'),
        isTrue,
        reason: '短预算须落在 3-5s 区间（getFrameTree 5s 同口径）',
      );
      expect(
        win.contains("client.evaluate(") && win.contains("'location.href'"),
        isTrue,
      );
      // 帧树已是 5s 口径：两条对账命令同量级。
      expect(
        win.contains("'Page.getFrameTree',"),
        isTrue,
        reason: '对账仍须保留 getFrameTree 主帧 URL 骨架',
      );
    });
  });

  group('C4：traceEnd 收流固定连接引用（源码口径）', () {
    test('traceEnd 内不再引用实例当前 _cdp!（IO.read/IO.close 同 traceCdp）', () {
      final src = _src('browser/browser_service_device.dart');
      // 窗口覆盖 wrapper + _traceEndInner（B4 拆分为“wrapper try/finally 收敛
      // 流式标记 + inner 捕获 traceCdp 全程复用”两段后，连接引用捕获点在 inner）。
      final win = _window(src, 'Future<String> traceEnd()', '/// B10 mhtml 存档');
      expect(win.contains('return await _traceEndInner();'), isTrue);
      expect(
        win.contains('_traceStreaming = false;'),
        isTrue,
        reason: 'finally 必须清流式档位（挂起态会让下次 traceStart 跳过 Tracing.start）',
      );
      expect(
        win.contains('final traceCdp = _cdp;'),
        isTrue,
        reason: '入口即捕获发起采集时的连接（printToPDF/heap 既有模式）',
      );
      expect(
        win.contains('await _cdp!'),
        isFalse,
        reason:
            '收流期间 reset 换连后 _cdp! 指向新连接（句柄无效）或被置空'
            '（Null check 顶掉原始异常）；注释文案不受此断言约束',
      );
      // B4 后 traceCdp 为入口 null 检查后的非空局部，直接 .send（不再 !）。
      expect(
        RegExp(r"traceCdp\s*\.send\('IO.read'").hasMatch(win),
        isTrue,
        reason: 'IO.read 须走 traceCdp',
      );
      expect(
        RegExp(r"traceCdp\s*\.send\('IO.close'").hasMatch(win),
        isTrue,
        reason: 'IO.close（含 finally 尽力关闭）须走 traceCdp',
      );
    });
  });

  group('C5：fill/select 命中判定走 pierce 穿透（源码口径）', () {
    test(
      'fillEditableJs/fillReadbackJs 注入 pierceHelperJs 并用 __pierceQuery',
      () {
        final editable = fillEditableJsForTest('{"s":"#a"}');
        final readback = fillReadbackJsForTest('{"s":"#a"}');
        for (final js in [editable, readback]) {
          expect(
            js.contains(CdpClient.pierceHelperJs),
            isTrue,
            reason: '与 click 兜底链/遮挡检查同源复用穿透 helper',
          );
          expect(
            js.contains('__pierceQuery(a.s)'),
            isTrue,
            reason: '命中判定须走穿透查询（同源 iframe + open shadow root）',
          );
          expect(
            js.contains('document.querySelector(a.s)'),
            isFalse,
            reason: '裸主文档 querySelector 对穿透域内元素必 miss',
          );
          // 主路径 CdpClient.evaluate 的 8000 闸：注入 helper 后仍须放行。
          expect(
            js.length,
            lessThan(8000),
            reason: 'pierce 注入后 JS 仍须在 8000 主闸内，否则 fill 全灭',
          );
        }
      },
    );

    test('selectOption 的 node 解析注入 pierceHelperJs + __pierceQuery', () {
      final src = _src('browser/browser_service_input.dart');
      // 第6轮-C2：窗口锚点改正则（format 曾把模板串拆行）。
      final win = _window(
        src,
        RegExp(r'''final js =\s*"\$\{jsPayloadPrefixForTest\('''),
        "final r = await _cdp!.evaluate(js);",
      );
      expect(win.contains(r'${CdpClient.pierceHelperJs}'), isTrue);
      expect(win.contains('__pierceQuery(a.s)'), isTrue);
      expect(win.contains('document.querySelector(a.s)'), isFalse);
    });
  });

  group('C11：Log.entryAdded 不再读协议不存在的字段（源码口径）', () {
    test('帧归因调用不再传 params[\'executionContextId\']，第二参可缺省', () {
      final src = _src('browser/browser_service_console_logs.dart');
      expect(
        src.contains("_subFrameIdOf(sid, params['executionContextId'])"),
        isFalse,
        reason: 'CDP Log.Entry 协议无 executionContextId 字段，恒 null 死参数',
      );
      expect(
        src.contains('_subFrameIdOf(sid)'),
        isTrue,
        reason: '帧归因按来源会话区分（子会话 sessionId 派生帧标）',
      );
      expect(
        src.contains(
          'String? _subFrameIdOf(String sid, [Object? executionContextId])',
        ),
        isTrue,
        reason: 'executionContextId 仅 exceptionThrown 分支传入，改可选参数',
      );
      // exceptionThrown 分支仍用真实的 exceptionDetails.executionContextId。
      // 第6轮-C2：换行无关——format 曾把第二参拆到独立行。
      expect(
        RegExp(
          r'''_subFrameIdOf\(\s*'\$\{e\['sessionId'\] \?\? ''\}',\s*''',
        ).hasMatch(src),
        isTrue,
        reason: 'exceptionThrown 的 exceptionDetails.executionContextId 是真实字段',
      );
    });
  });
}
