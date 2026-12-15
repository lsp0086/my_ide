part of 'agent_browser_tools.dart';

/// 迭代规则3 F1/F2/F4：测试断言（browser_assert）、元素高亮（browser_highlight）、
/// 操作录制（browser_record）。来源：Playwright MCP verify_* 与
/// chrome-devtools-mcp 录制思路（https://playwright.dev/mcp/capabilities）。
/// 断言失败不是工具异常（ok=true + 结构化 PASS/FAIL，照现有 query 类口径）。
extension AgentBrowserToolsVerify on AgentBrowserTools {
  /// F1 断言：mode=visible|text|value|exists + ref/selector 二选一 +
  /// expected（text/value 必填）。失败（断言不成立）返回 ok:true 的 FAIL
  /// 文案（含实际值摘要，截 200 字符），只有参数/执行错误才 ok:false。
  Future<AgentToolResult> _assert(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output:
            '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再执行',
      );
    }
    final mode = '${args['mode'] ?? ''}'.trim().toLowerCase();
    if (mode != 'visible' && mode != 'text' && mode != 'value' && mode != 'exists') {
      return AgentToolResult(
        ok: false,
        output: 'browser_assert mode 非法：$mode（可选 visible/text/value/exists）',
      );
    }
    final selector = '${args['selector'] ?? ''}'.trim();
    final ref = '${args['ref'] ?? ''}'.trim();
    if (selector.isEmpty && ref.isEmpty) {
      return AgentToolResult(ok: false, output: 'browser_assert 缺少 ref 或 selector');
    }
    final expected = '${args['expected'] ?? ''}'.trim();
    if ((mode == 'text' || mode == 'value') && expected.isEmpty) {
      return AgentToolResult(
        ok: false,
        output: 'browser_assert mode=$mode 需要 expected（期望包含的文本/值）',
      );
    }
    try {
      final r = await service.assertElementProbe(
        mode: mode,
        ref: ref.isEmpty ? null : ref,
        selector: selector.isEmpty ? null : selector,
        expected: expected.isEmpty ? null : expected,
      );
      final target = selector.isEmpty ? 'ref $ref' : selector;
      final verdict = r.pass ? 'PASS' : 'FAIL';
      final body = r.pass
          ? '断言 $verdict：mode=$mode target=$target —— ${r.why}'
          // B3：FAIL 附 [exit 1]——命令卡据此判失败态并默认展开，
          // 此前 ok:true 无 exit 标记在卡片显示绿色成功且折叠。
          : '断言 $verdict：mode=$mode target=$target —— ${r.why}；实际值：${r.actual} [exit 1]';
      // 断言失败不算工具异常（ok 语义照 query 类口径），输出仍包 untrusted
      //（actual 来自页面文本）。
      return _untrusted('browser_assert:${service.currentUrl}', body);
    } catch (e) {
      return AgentToolResult(ok: false, output: '断言执行失败：$e');
    }
  }

  /// F2 高亮：Overlay.highlightNode（仅绘制覆盖层不改 DOM，低扰动）。
  /// clear=true 或 ref/selector 全空即清除（Overlay.hideHighlight）。
  Future<AgentToolResult> _highlight(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output:
            '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再执行',
      );
    }
    final selector = '${args['selector'] ?? ''}'.trim();
    final ref = '${args['ref'] ?? ''}'.trim();
    final clear = args['clear'] == true || (selector.isEmpty && ref.isEmpty);
    try {
      if (clear) {
        await service.highlightClear();
        return _untrusted('browser_highlight:${service.currentUrl}', '已清除元素高亮');
      }
      final out = await service.highlightNodeForTools(
        ref: ref.isEmpty ? null : ref,
        selector: selector.isEmpty ? null : selector,
      );
      return _untrusted('browser_highlight:${service.currentUrl}', out);
    } catch (e) {
      return AgentToolResult(ok: false, output: '高亮失败：$e');
    }
  }

  /// F4 操作录制：start 起帧收集器订阅 screencastFrames（只读订阅，不改帧流
  /// 语义），帧（JPEG base64）解码落盘 `.my_ide/browser_record/<ts>/`，stop
  /// 写 manifest.json 并返回目录路径。落盘前 zone 门禁 fail-closed（路径经
  /// symlink 解析出工作区即拒绝）；帧上限 [BrowserFrameRecorder.maxFrames]
  /// 防失控。帧流仅在页面推流开启时产出（UI 标签页挂载即开），输出附渲染
  /// 状态提示。
  Future<AgentToolResult> _record(Map<String, dynamic> args) async {
    final action = '${args['action'] ?? ''}'.trim().toLowerCase();
    if (action != 'start' && action != 'stop') {
      return AgentToolResult(
        ok: false,
        output: 'browser_record 缺少 action（start/stop）',
      );
    }
    if (action == 'stop') {
      final rec = _recorder;
      if (rec == null) {
        return AgentToolResult(ok: false, output: '当前没有进行中的录制（先 browser_record action=start）');
      }
      _recorder = null;
      try {
        await rec.sub.cancel();
      } catch (_) {}
      final dir = await rec.finalize();
      final fromRoot = rootPath ?? dir.parent.parent.path;
      final rel = p.relative(dir.path, from: fromRoot);
      // D6：结束 rrweb 记录并取回放文件路径（无进行中记录/落盘失败均不阻断
      // 帧录制回执）。回放 .json 可用现有会话回放 HTML 加载。
      String? replayNote;
      try {
        final replayPath = await service.endBrowserReplay();
        if (replayPath != null) {
          final replayRel = p
              .relative(replayPath, from: fromRoot)
              .replaceAll(r'\', '/');
          replayNote = '；rrweb 回放 → $replayRel（.json，可用会话回放 HTML 加载）';
        }
      } catch (_) {}
      return _untrusted(
        'browser_record',
        '录制已停止：${rec.frames.length} 帧${rec.capped ? '（达 ${BrowserFrameRecorder.maxFrames} 帧上限已截断）' : ''}'
        ' → $rel（frame-XXXX.jpg + manifest.json）${replayNote ?? ''}',
      );
    }
    if (_recorder != null) {
      return AgentToolResult(
        ok: false,
        output: '已在录制中（先 browser_record action=stop 结束当前录制）',
      );
    }
    final root = rootPath;
    if (root == null || root.isEmpty) {
      return AgentToolResult(
        ok: false,
        output: '未打开工作区，录制产物无法落盘（先打开项目）',
      );
    }
    // 工作区门禁（fail-closed，写侧 realpath 复检口径）：realpath 解析
    // symlink——`.my_ide/browser_record` 被预置为区外链接时拒绝，不落任何
    // 文件。注：.my_ide 属 IDE 状态库（zoneOf 判 sensitive），产物目录与
    // trace/pdf artifacts 同走 .my_ide 前缀，故用 insideAnyRootReal 归属
    // 判定（探测异常按区外，同收敛）。
    final ts = DateTime.now().millisecondsSinceEpoch;
    final dirPath = p.join(root, '.my_ide', 'browser_record', 'rec-$ts');
    if (!WorkspaceFs.insideAnyRootReal(dirPath, root)) {
      return AgentToolResult(
        ok: false,
        output: '录制目录命中工作区外/敏感路径，已拒绝（fail-closed）：$dirPath',
      );
    }
    try {
      final dir = Directory(dirPath);
      await dir.create(recursive: true);
      final sub = service.screencastFrames.listen(
        (frame) => recHandleFrameForTest(frame),
        onError: (_) {},
        cancelOnError: true,
      );
      _recorder = BrowserFrameRecorder(dir: dir, url: service.currentUrl, sub: sub);
      // D6：同步开启 rrweb 事件记录（start 落初始事件，stop 收尾写
      // .my_ide/browser_replays/<spawnId>.json）。spawnId 可由调用方透传，
      // 缺省与帧录制同用 rec-<ts>；回放落盘失败不阻断帧录制主流程。
      final spawnArg = args['spawnId'];
      final replaySpawnId = (spawnArg is String && spawnArg.trim().isNotEmpty)
          ? spawnArg.trim()
          : 'rec-$ts';
      try {
        await service.startBrowserReplay(spawnId: replaySpawnId);
      } catch (_) {}
      final rendering = service.status()['rendering'];
      return _untrusted(
        'browser_record',
        '录制开始 → ${p.join('.my_ide', 'browser_record', 'rec-$ts')}'
        '（url=${service.currentUrl}，当前渲染状态：$rendering——'
        '帧流仅在页面推流开启时产出；上限 ${BrowserFrameRecorder.maxFrames} 帧）。'
        '操作页面后调用 browser_record action=stop 结束。',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '录制启动失败：$e');
    }
  }

  /// F4（测试可见）：帧回调入口——单测经 addScreencastFrameForTest 直灌断言
  /// 落盘产物；生产路径即 screencastFrames 订阅回调。
  void recHandleFrameForTest(String data) {
    _recorder?.accept(data);
  }
}

/// F4 录制会话：帧（JPEG base64）解码落盘 + manifest 记账。'loading:' 前缀
/// 为占位帧（C16/C17 语义）不入盘。写盘同步（订阅回调内不可 await），
/// 帧体小（≤1280x1600 JPEG），600 帧上限防失控。
class BrowserFrameRecorder {
  BrowserFrameRecorder({required this.dir, required this.url, required this.sub})
    : startedAt = DateTime.now();

  final Directory dir;
  final String url;
  final StreamSubscription<String> sub;
  final DateTime startedAt;
  final List<Map<String, dynamic>> frames = [];
  bool capped = false;

  static const int maxFrames = 600;

  void accept(String data) {
    if (capped) return;
    if (data.startsWith('loading:')) return;
    if (frames.length >= maxFrames) {
      capped = true;
      // 达上限即摘订阅（防失控），stop 时不再重复 cancel（幂等）。
      try {
        sub.cancel();
      } catch (_) {}
      return;
    }
    List<int> bytes;
    try {
      bytes = base64Decode(data);
    } catch (_) {
      return; // 非 base64 帧（异常占位）跳过。
    }
    if (bytes.isEmpty) return;
    final no = frames.length + 1;
    final name = 'frame-${no.toString().padLeft(4, '0')}.jpg';
    try {
      File(p.join(dir.path, name)).writeAsBytesSync(bytes, flush: true);
    } catch (_) {
      return;
    }
    frames.add({
      'file': name,
      't': DateTime.now().difference(startedAt).inMilliseconds,
    });
  }

  /// stop：写 manifest.json（时间戳/URL/帧清单），返回目录。
  Future<Directory> finalize() async {
    final manifest = {
      'startedAt': startedAt.toIso8601String(),
      'endedAt': DateTime.now().toIso8601String(),
      'url': url,
      'frameCount': frames.length,
      'capped': capped,
      'frames': frames,
    };
    try {
      await File(p.join(dir.path, 'manifest.json')).writeAsString(
        const JsonEncoder.withIndent('  ').convert(manifest),
      );
    } catch (_) {}
    return dir;
  }
}
