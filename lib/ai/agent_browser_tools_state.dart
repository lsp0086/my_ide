part of 'agent_browser_tools.dart';

/// G3 登录态整体导出/恢复工具（对标 Playwright storageState，
/// https://playwright.dev/docs/auth ）。导出走 artifacts 落盘——cookie 值
/// 等敏感字段不进对话上下文（输出脱敏口径：只列名字与掩码计数）。
extension AgentBrowserToolsState on AgentBrowserTools {
  /// G3：browser_storage_export——登录态整体导出。
  /// cookie（Storage.getCookies 全量）+ 当前 origin 的 localStorage/
  /// sessionStorage 打包 JSON 落盘 .my_ide/artifacts/，输出含掩码计数。
  /// 注：IndexedDB 默认不采（体量不可控，单 origin 可达数百 MB）；
  /// C2：includeIdb=true 时追加只读盘点（≤20 库 × 前 50 条，64KB 输出
  /// 预算），仅进对话输出不进导出文件（登录态 JSON 口径不变），配额
  /// meta（Storage.getUsageAndQuota）随盘点一并输出。
  Future<AgentToolResult> _storageExport(Map<String, dynamic> args) async {
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(ok: false, output: '尚未打开页面，先调用 browser_open');
    }
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），只读通道已隔离，请切回可信页后再读',
      );
    }
    final includeIdb = args['includeIdb'] == true;
    try {
      final exp = await service.storageStateExport();
      final root = service.workspaceRoot;
      // 落盘走 artifactsDirForTest（symlink 校验，trace/pdf 同口径）。
      final dir = await artifactsDirForTest(root);
      final name =
          'browser-storage-${artifactSlugForTest(service.currentUrl)}-${DateTime.now().millisecondsSinceEpoch}.json';
      final f = File(p.join(dir.path, name));
      await f.writeAsString(exp.json, flush: true);
      final rel = p.join('.my_ide', 'artifacts', name);
      // 脱敏口径：cookie 只列名字（≤10），值不回显（掩码在 _maskCookieValue
      // 口径之内——导出文件本体保留原值供回写，对话/日志只见名字）。
      final names = exp.cookieNames
          .where((n) => n.isNotEmpty)
          .take(10)
          .join(', ');
      // C2：IndexedDB 只读盘点（includeIdb=true）。域不可用优雅降级，
      // 盘点失败不阻断登录态导出主结果。
      String idbSection = '';
      if (includeIdb) {
        try {
          final idb = await service.idbInspect();
          if (idb.unsupported) {
            idbSection =
                '\nIndexedDB：该页面/内核不支持 IndexedDB 域'
                '${idb.quotaMeta.isEmpty ? '' : '\n${idb.quotaMeta}'}';
          } else {
            idbSection =
                '\n—— IndexedDB 盘点（只读，每库前 50 条） ——\n${idb.text}'
                '${idb.truncated ? '\n…（超出 64KB 输出预算已截断）' : ''}'
                '${idb.quotaMeta.isEmpty ? '' : '\n${idb.quotaMeta}'}';
          }
        } catch (e) {
          idbSection = '\nIndexedDB 盘点失败：$e';
        }
      }
      return _untrusted(
        'browser_storage_export',
        '登录态已导出：$f（相对 $rel，${exp.json.length} 字节）\n'
            'cookies ${exp.cookieCount} 条${names.isEmpty ? '' : '（$names${exp.cookieCount > 10 ? ' 等' : ''}）'}；'
            'origin ${exp.origin.isEmpty ? '（未知）' : exp.origin}，'
            'storage ${exp.storageEntries} 条'
            '${exp.truncated ? '（超出预算已截断 ${exp.droppedEntries} 条）' : ''}\n'
            '恢复：先打开目标站点，再调用 browser_storage_import path=上述路径'
            '$idbSection',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '登录态导出失败：$e');
    }
  }

  /// G3：browser_storage_import——导入恢复登录态。path 须为 export 产物
  /// （工作区内，zone 门禁纵深与 download_dir 同口径）；cookie 经
  /// Storage.setCookies 批量写回，storage 经 evaluate 写回当前页 origin。
  Future<AgentToolResult> _storageImport(Map<String, dynamic> args) async {
    final path = '${args['path'] ?? args['file'] ?? ''}'.trim();
    if (path.isEmpty) {
      return AgentToolResult(
        ok: false,
        output: 'browser_storage_import 缺少 path',
      );
    }
    if (path.length > 4096) {
      return AgentToolResult(
        ok: false,
        output: 'browser_storage_import path 过长（>4096）',
      );
    }
    if (service.currentUrl.isEmpty) {
      return AgentToolResult(
        ok: false,
        output: '尚未打开页面，先调用 browser_open（storage 写回按当前页 origin）',
      );
    }
    if (service.urlBlocked) {
      return AgentToolResult(
        ok: false,
        output: '当前页面被门禁拦截（blocked：${service.currentUrl}），写入通道已隔离，请切回可信页后再操作',
      );
    }
    // zone 门禁纵深（download_dir 同口径，rootPath 为空即单测直调跳过）。
    final root = rootPath;
    if (root != null && root.isNotEmpty) {
      try {
        if (WorkspaceFs(rootPath: root).zoneOf(path) != FsZone.inside) {
          return AgentToolResult(
            ok: false,
            output: '导入路径命中工作区外/敏感路径，已拒绝：$path',
          );
        }
      } catch (_) {
        return AgentToolResult(ok: false, output: '导入路径校验失败，已拒绝：$path');
      }
    }
    final String text;
    try {
      final f = File(path);
      if (!f.existsSync()) {
        return AgentToolResult(ok: false, output: '导入文件不存在：$path');
      }
      final len = f.lengthSync();
      // 大小上限与服务侧预算同源（2MB+裕量），防失控文件整包进 CDP。
      if (len > service.storageStateMaxBytes + 4096) {
        return AgentToolResult(
          ok: false,
          output: '导入文件超出预算（>${service.storageStateMaxBytes + 4096} 字节）：$len',
        );
      }
      // 有界读（单 FD 判大+读）消除预检后裸 readAsStringSync 的 TOCTOU
      // 窗口；null=窗口内被涨大，按预算拒绝。
      final bounded = CheckpointStore.readTextBoundedSync(
          f, service.storageStateMaxBytes + 4096);
      if (bounded == null) {
        return AgentToolResult(
          ok: false,
          output:
              '导入文件超出预算（>${service.storageStateMaxBytes + 4096} 字节，读取窗口内被涨大）',
        );
      }
      text = bounded;
    } catch (e) {
      return AgentToolResult(ok: false, output: '读取导入文件失败：$e');
    }
    try {
      final r = await service.storageStateImport(text);
      return _untrusted(
        'browser_storage_import',
        '登录态已恢复：cookies ${r.cookies} 条，storage ${r.storageEntries} 条'
            '${r.origin.isEmpty ? '' : '（origin=${r.origin}）'}'
            '${r.skippedOrigins > 0 ? '，跳过其它 origin ${r.skippedOrigins} 个（需打开对应站点后再导）' : ''}'
            // 第6轮-C9：未恢复 origin 显式列出——只计数时多 origin 产物
            // 导入后看不出登录态只恢复了一半。
            '${r.skippedOriginList.isNotEmpty ? '：${r.skippedOriginList.join('、')}' : ''}',
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: '登录态恢复失败：$e');
    }
  }
}
