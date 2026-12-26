// E 组缺陷修复回归的源码口径锚定：
// E61 LSP 诊断回调注销、E62 迟达诊断门控、E63 终端并发关 tab 不错删（同步摘除+后台 kill）。
// （原 E64 wordWrap 覆盖层门控已随「markdown 源码软换行」对齐 Trae 重新启用，
//   该用例与软换行/小地图不做项断言一并移除，见 2026-12-25 不做项反转。）
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('E61：LspClient 提供 clearDiagnosticsHandler，pane dispose 注销', () {
    final client = File('lib/lsp/lsp_client.dart').readAsStringSync();
    expect(client.contains('void clearDiagnosticsHandler('), isTrue,
        reason: 'E61：注销 API 存在（共享 client 跨 pane 存活）');
    final pane = File('lib/ui/code_editor.dart').readAsStringSync();
    expect(pane.contains('_lspClient?.clearDiagnosticsHandler('), isTrue,
        reason: 'E61：pane dispose 调注销（防闭包滞留/触碰已 dispose 控制器）');
  });

  test('F1：诊断回调多监听+pane 按身份摘除（互不清背）', () {
    final client = File('lib/lsp/lsp_client.dart').readAsStringSync();
    expect(client.contains('final Set<LspDiagnosticsHandler> _diagnosticsHandlers'),
        isTrue,
        reason: 'F1：handler 改多监听集合（共享 client 跨 pane 单槽互覆/互清）');
    expect(client.contains('_diagnosticsHandlers.remove(handler)'), isTrue,
        reason: 'F1：clearDiagnosticsHandler 支持按闭包身份摘除');
    final pane = File('lib/ui/code_editor.dart').readAsStringSync();
    expect(pane.contains('_lspClient?.clearDiagnosticsHandler(_lspDiagHandler)'),
        isTrue,
        reason: 'F1：pane dispose 只摘自身注册的回调');
    final diag = File('lib/ui/code_editor_diagnostics.dart').readAsStringSync();
    expect(diag.contains('_lspDiagHandler ??='), isTrue,
        reason: 'F1：回调按 pane 缓存单例（重复注册幂等）');
  });

  test('E62：已关闭文件的迟到诊断被丢弃', () {
    final src = File('lib/ui/code_editor_diagnostics.dart').readAsStringSync();
    expect(src.contains('!CodeEditorPaneState._openEditorPaths.contains(path)'),
        isTrue,
        reason: 'E62：非当前文件且未在任何 pane 打开即丢弃');
    final pane = File('lib/ui/code_editor.dart').readAsStringSync();
    expect(pane.contains('_openEditorPaths.remove(widget.path);'), isTrue,
        reason: 'E62：dispose 同步摘除登记');
  });

  test('E63：closeSession 同步摘除后再后台 kill（并发关 tab 不错删、关闭不等待）', () {
    final src = File('lib/ui/terminal_panel_model.dart').readAsStringSync();
    expect(src.contains('void closeSession(int index)'), isTrue,
        reason: 'E63：closeSession 同步摘除，不再 await 进程终止链');
    final removeAt = src.indexOf('tabs.removeAt(index)');
    final detached = src.indexOf('_detachedKill(tab)');
    expect(removeAt, greaterThanOrEqualTo(0),
        reason: 'E63：同步按当前 index 摘除 tab');
    expect(detached, greaterThan(removeAt),
        reason: 'E63：先同步摘除再后台 kill；kill 只持 tab 对象、不回删列表，'
            'await 期间并发关 tab 也不会按旧 index 错删');
    expect(src.contains('unawaited(_runDetachedKill(tab))'), isTrue,
        reason: 'E63：进程终止转后台 detach，不阻塞摘除与最后一个会话关面板');
  });
}
