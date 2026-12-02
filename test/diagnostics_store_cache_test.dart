import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/diagnostics/diagnostics_store.dart';
import 'package:my_ide/diagnostics/ide_diagnostic.dart';

IdeDiagnostic diag(
  String file,
  int line, {
  DiagnosticSeverity severity = DiagnosticSeverity.error,
  String source = 'lsp:test',
  String message = 'boom',
  String? code,
}) {
  return IdeDiagnostic(
    filePath: file,
    startLine: line,
    startChar: 0,
    endLine: line,
    endChar: 1,
    severity: severity,
    message: message,
    source: source,
    code: code,
  );
}

void main() {
  test('D8 allDiagnostics 命中缓存：两次调用复用同一列表实例', () {
    final store = DiagnosticsStore();
    store.setForFileSource(
      path: '/a.dart',
      source: 'lsp:test',
      diagnostics: [diag('/a.dart', 1)],
    );
    final first = store.allDiagnostics;
    final second = store.allDiagnostics;
    expect(identical(first, second), isTrue,
        reason: '无变更期间聚合 getter 必须复用缓存，不再每次全量去重+排序');
  });

  test('D8 变更后缓存失效重建：新诊断可见且列表实例更换', () {
    final store = DiagnosticsStore();
    store.setForFileSource(
      path: '/a.dart',
      source: 'lsp:test',
      diagnostics: [diag('/a.dart', 1)],
    );
    final before = store.allDiagnostics;
    store.setForFileSource(
      path: '/b.dart',
      source: 'lsp:test',
      diagnostics: [diag('/b.dart', 2, severity: DiagnosticSeverity.warning)],
    );
    final after = store.allDiagnostics;
    expect(identical(before, after), isFalse, reason: '写入后缓存必须失效重建');
    expect(after, hasLength(2));
    // 排序语义保持：error 在 warning 前。
    expect(after.first.severity, DiagnosticSeverity.error);
    expect(after.first.filePath, '/a.dart');
    expect(store.totalCount, 2);
    expect(store.errorCount, 1);
    expect(store.warningCount, 1);
  });

  test('D8 各失效点（clearFile/clearSource/clearAll）同步失效缓存', () {
    final store = DiagnosticsStore();
    store.setForFileSource(
      path: '/a.dart',
      source: 'lsp:test',
      diagnostics: [diag('/a.dart', 1)],
    );
    store.setForFileSource(
      path: '/b.dart',
      source: 'lsp:other',
      diagnostics: [diag('/b.dart', 2)],
    );
    store.allDiagnostics; // 预热缓存

    store.clearSource('lsp:other');
    expect(store.totalCount, 1, reason: 'clearSource 后缓存必须失效');
    expect(store.allDiagnostics.single.filePath, '/a.dart');

    store.clearFile('/a.dart');
    expect(store.totalCount, 0, reason: 'clearFile 后缓存必须失效');
    expect(store.allDiagnostics, isEmpty);

    store.setForFileSource(
      path: '/c.dart',
      source: 'lsp:test',
      diagnostics: [diag('/c.dart', 3), diag('/c.dart', 4)],
    );
    expect(store.totalCount, 2);
    store.clearAll();
    expect(store.totalCount, 0, reason: 'clearAll 后缓存必须失效');
  });

  test('D8 去重与计数语义与旧口径一致：跨来源同位置去重保留首个', () {
    final store = DiagnosticsStore();
    // 同文件同位置同消息：两个 source 各存一份，读取只保留首个 source。
    store.setForFileSource(
      path: '/a.dart',
      source: 'lsp:a',
      diagnostics: [diag('/a.dart', 1, message: 'same')],
    );
    store.setForFileSource(
      path: '/a.dart',
      source: 'lsp:b',
      diagnostics: [diag('/a.dart', 1, message: 'same')],
    );
    final all = store.allDiagnostics;
    expect(all, hasLength(1), reason: '重复条目（同文件/位置/消息）只保留首个');
    expect(all.single.source, 'lsp:a');
    expect(store.totalCount, 1);
    expect(store.errorCount, 1);
    // 集合变更（source 清理）后计数同步正确：去重是展示层语义、存储不动，
    // clearSource 只移除该来源，lsp:b 的同位置条目此时照常显示。
    store.clearSource('lsp:a');
    expect(store.totalCount, 1, reason: 'clearSource 后另一来源条目照常显示');
    expect(store.errorCount, 1);
    expect(store.allDiagnostics.single.source, 'lsp:b');
  });

  test('D8 无效写入（迟到包）不失效缓存：列表实例不变', () {
    final store = DiagnosticsStore();
    store.setForFileSource(
      path: '/a.dart',
      source: 'lsp:test',
      diagnostics: [diag('/a.dart', 1)],
      contentVersion: 2,
    );
    final before = store.allDiagnostics;
    // 低版本迟到包被丢弃：_byFile 未变，缓存保持有效。
    store.setForFileSource(
      path: '/a.dart',
      source: 'lsp:test',
      diagnostics: [diag('/a.dart', 9)],
      contentVersion: 1,
    );
    expect(identical(before, store.allDiagnostics), isTrue,
        reason: '未变更数据的写入路径不得无谓失效缓存');
  });
}
