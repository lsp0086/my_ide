// E 组（E60-E64）缺陷修复回归的源码口径锚定：
// E61 LSP 诊断回调注销、E62 迟达诊断门控、E63 终端并发关 tab 按对象删除、
// E64 wordWrap 覆盖层门控。行为回归分散在既有 widget 测试（code_editor/
// terminal_panel/lsp）与本仓库的源码口径惯例中。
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

  test('E63：closeSession 按对象删除（并发关 tab 不错删）', () {
    final src = File('lib/ui/terminal_panel_model.dart').readAsStringSync();
    expect(src.contains('tabs.indexOf(tab)'), isTrue,
        reason: 'E63：await 后按对象定位，不按旧 index removeAt');
    expect(src.contains('if (idx < 0) return'), isTrue);
  });

  test('E64：wordWrap 档 ghost/多光标/色块三个覆盖层门控', () {
    final editor = File('lib/ui/code_editor.dart').readAsStringSync();
    expect(editor.contains('!_wordWrap)'), isTrue,
        reason: 'E64：ghost 覆盖层在 wordWrap 下不渲染');
    final mc = File('lib/ui/code_editor_multicursor.dart').readAsStringSync();
    expect(mc.contains('if (_wordWrap) return const [];'), isTrue,
        reason: 'E64：多光标覆盖层不渲染');
    expect(mc.contains('if (_wordWrap) return;'), isTrue,
        reason: 'E64：Alt+Click 加光标在 wordWrap 下忽略（落错行）');
    final sw = File('lib/ui/code_editor_colors.dart').readAsStringSync();
    expect(sw.contains('if (_wordWrap) return const [];'), isTrue,
        reason: 'E64：色块覆盖层不渲染');
  });
}