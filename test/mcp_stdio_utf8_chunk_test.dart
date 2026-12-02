// A4-2 回归：MCP stdio 多字节字符跨 chunk 乱码。
// 此前 _onStdioBytes/stderr 用 utf8.decode(bytes, allowMalformed: true)
// 按网络 chunk 独立解码，中文/emoji 的 UTF-8 序列跨 chunk 边界被切出
// U+FFFD；SSE 路径（transform(utf8.decoder)）无此问题。修复后 stdout/
// stderr 走 Utf8Decoder 分块解码，残留不完整序列由解码器保留到下一
// chunk 续拼。harness 复制 mcp_connector_gap_fixes_test 的假进程模式。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/mcp/mcp_client.dart';
import 'package:my_ide/mcp/mcp_config.dart';

/// 协议编排用假 stdin：writeln 捕获请求行回调测试侧「server」。
class _FakeStdin implements IOSink {
  _FakeStdin(this.onLine);

  final void Function(String line) onLine;
  final List<String> lines = [];

  @override
  void writeln([Object? obj = '']) {
    final s = '$obj';
    lines.add(s);
    final line = s.endsWith('\n') ? s.substring(0, s.length - 1) : s;
    if (line.isNotEmpty) onLine(line);
  }

  @override
  Future<void> flush() => Future<void>.value();

  @override
  Encoding get encoding => utf8;
  @override
  set encoding(Encoding value) {}
  @override
  void write(Object? obj) => writeln(obj);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      writeln(objects.join(separator));
  @override
  void writeCharCode(int charCode) => writeln(String.fromCharCode(charCode));
  @override
  void add(List<int> data) => writeln(utf8.decode(data, allowMalformed: true));
  @override
  void addError(Object error, [StackTrace? stackTrace]) {}
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> close() async {}
  @override
  Future<void> get done => Future<void>.value();
}

/// 假 MCP stdio 进程：initialize 正常回包；tools/list 回包按字节在
/// 多字节字符中间劈成两 chunk 下发（A4-2 复现）；stderr 同口径可注入。
class _SplitChunkProcess implements Process {
  final stdoutCtrl = StreamController<List<int>>();
  final stderrCtrl = StreamController<List<int>>();
  final _exitCode = Completer<int>();

  @override
  late final IOSink stdin = _FakeStdin(_onLine);

  void _onLine(String line) {
    Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(jsonDecode(line) as Map);
    } catch (_) {
      return;
    }
    if (!msg.containsKey('id')) return; // notification：不回包
    final method = '${msg['method']}';
    final id = msg['id'];
    if (method == 'initialize') {
      stdoutCtrl.add(utf8.encode(
          '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': {'protocolVersion': '2024-11-05', 'capabilities': <String, dynamic>{}, 'serverInfo': {'name': 'fake', 'version': '0.0.1'}}})}\n'));
      return;
    }
    if (method == 'tools/list') {
      // 响应行按字节劈两 chunk：第一 chunk 止于 description 首个多字节
      // 字符的首字节（E5），第二 chunk 从其续字节（A5…）开始。
      final prefix =
          '{"jsonrpc":"2.0","id":$id,"result":{"tools":[{"name":"t1","description":"';
      final descBytes = utf8.encode('好😀描述');
      final suffix = utf8.encode(
          '","inputSchema":{"type":"object"}}]}}\n');
      final head = utf8.encode(prefix);
      stdoutCtrl.add(<int>[...head, descBytes.first]); // 止于 E5
      stdoutCtrl.add(<int>[...descBytes.sublist(1), ...suffix]);
      return;
    }
    stdoutCtrl.add(utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': <String, dynamic>{}})}\n'));
  }

  /// A4-2：stderr 多字节字符跨 chunk 下发（'文' 的三字节在边界处劈开）。
  void emitStderrSplit() {
    stderrCtrl.add(<int>[...utf8.encode('分块中'), 0xE6]); // 止于 '文' 首字节
    stderrCtrl.add(<int>[0x96, 0x87, ...utf8.encode('OK\n')]);
  }

  @override
  Stream<List<int>> get stdout => stdoutCtrl.stream;
  @override
  Stream<List<int>> get stderr => stderrCtrl.stream;
  @override
  Future<int> get exitCode => _exitCode.future;
  @override
  int get pid => 424242;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exitCode.isCompleted) _exitCode.complete(0);
    return true;
  }
}

void main() {
  test('A4-2 stdout：tools/list 回包中文/emoji 跨 chunk 不再出 U+FFFD',
      () async {
    final fake = _SplitChunkProcess();
    McpSession.processFactoryForTest = (command, args) async => fake;
    addTearDown(() => McpSession.processFactoryForTest = null);
    final session = McpSession(
      McpServerConfig(id: 'a42-srv', name: 'a42-srv', command: 'fake-mcp'),
    );
    addTearDown(session.disconnect);
    await session.connect().timeout(const Duration(seconds: 10));
    expect(session.tools, hasLength(1),
        reason: '劈开的回包行必须经分块解码重组为合法 JSON');
    expect(session.tools.single.description, '好😀描述',
        reason: 'A4-2：跨 chunk 多字节序列须续拼完整（修复前为 \\uFFFD\\uFFFD… 乱码）');
    expect(session.tools.single.name, 't1');
  });

  test('A4-2 stderr：多字节字符跨 chunk 不再出 U+FFFD', () async {
    final fake = _SplitChunkProcess();
    McpSession.processFactoryForTest = (command, args) async => fake;
    addTearDown(() => McpSession.processFactoryForTest = null);
    final session = McpSession(
      McpServerConfig(id: 'a42-err', name: 'a42-err', command: 'fake-mcp'),
    );
    addTearDown(session.disconnect);
    await session.connect().timeout(const Duration(seconds: 10));
    fake.emitStderrSplit();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!session.logs.any((l) => l.contains('OK')) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final stderrLogs =
        session.logs.where((l) => l.startsWith('stderr:')).join('\n');
    expect(stderrLogs, contains('分块中'),
        reason: '劈开前的完整字符须原样解码');
    expect(stderrLogs, contains('OK'));
    expect(stderrLogs, isNot(contains('\uFFFD')),
        reason: 'A4-2：跨 chunk 残留序列不得解码成 U+FFFD 乱码');
  });
}
