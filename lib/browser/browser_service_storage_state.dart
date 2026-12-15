part of 'browser_service.dart';

/// G3 登录态整体导出/恢复（对标 Playwright storageState，
/// https://playwright.dev/docs/auth ）。
/// 注：IndexedDB 本轮不采——体量不可控（单 origin 可达数百 MB），
/// 2MB 导出预算装不下，整包拖进对话/落盘风险高；如需库级备份应走
/// 页面侧专用导出（后续可加开关按库限量采集）。
extension BrowserServiceStorageState on BrowserService {
  // 导出预算字段移至主类 BrowserService（扩展不能声明实例字段，
  // 基线编译错误修复；语义不变）。

  /// C2：IndexedDB 只读盘点（browser_storage_export includeIdb=true）——
  /// 列库名（上限 [maxDatabases]=20）→ 每库 objectStores → 每库前
  /// [rowsPerStore]=50 条记录（IndexedDB.requestData skipCount/pageSize
  /// 分页）。experimental 域不可用（-32601 方法不存在等）优雅降级：
  /// 返回 unsupported=true 而非抛错。单值序列化 ≤2KB 截断；总输出复用
  /// [idbOutputMaxBytes]（64KB，与工具输出 64k 截断线同口径）。只读不写。
  /// 来源 https://chromedevtools.github.io/devtools-protocol/tot/IndexedDB/#method-requestDatabaseNames 。
  /// 配额观测（Storage.getUsageAndQuota）顺带输出 meta（P5 并入）。
  Future<IdbInspectResult> idbInspect({
    int maxDatabases = 20,
    int rowsPerStore = 50,
  }) async {
    _ensureAlive();
    await _ensureCdp();
    // 单值序列化截断阈值：2KB。
    const valueMaxChars = 2048;
    // 当前页 origin（requestDatabaseNames/requestDatabase/requestData 的
    // securityOrigin 参数；about:blank 等 origin 为 'null' 的页省略参数，
    // 交由内核按执行上下文判定）。
    var origin = '';
    try {
      final r0 = await _cdp!.send('Runtime.evaluate', {
        'expression': 'location.origin',
        'returnByValue': true,
        'awaitPromise': false,
      });
      origin = '${r0['result']?['value'] ?? ''}'.trim();
    } catch (_) {}
    final originParam = (origin.isEmpty || origin == 'null')
        ? const <String, dynamic>{}
        : <String, dynamic>{'securityOrigin': origin};
    // 配额观测：Storage.getUsageAndQuota（稳定域），失败不阻断盘点。
    var quotaMeta = '';
    try {
      final q = await _cdp!.send('Storage.getUsageAndQuota');
      final usage = (q['usage'] as num?)?.toInt();
      final quota = (q['quota'] as num?)?.toInt();
      if (usage != null || quota != null) {
        quotaMeta = '配额 meta：usage ${usage ?? '?'} B / quota ${quota ?? '?'} B';
      }
    } catch (_) {}
    // 列库：域不可用/方法不存在即降级（任务书：返回"不支持"而非抛错）。
    List<String> dbs;
    try {
      final r = await _cdp!.send('IndexedDB.requestDatabaseNames', {
        ...originParam,
      });
      dbs = ((r['databaseNames'] as List?) ?? const [])
          .map((e) => '$e')
          .where((n) => n.trim().isNotEmpty)
          .toList();
    } catch (e) {
      if (_isTransportError(e)) await _resetCdp();
      return IdbInspectResult(
        text: '',
        unsupported: true,
        truncated: false,
        quotaMeta: quotaMeta,
      );
    }
    // 输出装配：64KB 预算内逐行计入，超限截断并标注。
    final buf = StringBuffer();
    var used = 0;
    var truncated = false;
    void emit(String line) {
      if (truncated) return;
      final cost = line.length + 1;
      if (used + cost > idbOutputMaxBytes) {
        truncated = true;
        return;
      }
      used += cost;
      buf.writeln(line);
    }

    String ser(Object? v) {
      var s = '$v';
      try {
        s = jsonEncode(v);
      } catch (_) {}
      if (s.length > valueMaxChars) {
        s = '${s.substring(0, valueMaxChars)}…（已截断）';
      }
      return s;
    }

    /// CDP RemoteObject 取值：可序列化值在 value；否则回退 description/
    /// unserializableValue（bigint/symbol 等不可序列化形态）。
    Object? unwrapRemote(Object? ro) {
      if (ro is Map) {
        if (ro.containsKey('value')) return ro['value'];
        return ro['description'] ??
            ro['unserializableValue'] ??
            '${ro['type'] ?? ''}';
      }
      return ro;
    }

    emit(
      'IndexedDB 盘点（只读）：库 ${dbs.length} 个'
      '${dbs.length > maxDatabases ? '（仅列前 $maxDatabases）' : ''}',
    );
    for (var i = 0; i < dbs.length && i < maxDatabases; i++) {
      final dbName = dbs[i];
      // A3-3/C21 同口径：多库盘点为长 await 循环，前几库的 await 期间他协程
      // reset 可把 _cdp 置空/换连，裸 `_cdp!` 解引用即 Null check operator
      // 崩溃。逐库复检：null 即抛可读的"连接已复位，请重试"。
      final dbCdp = _cdp;
      if (dbCdp == null) throw StateError('浏览器连接已复位，请重试');
      try {
        final r = await dbCdp.send('IndexedDB.requestDatabase', {
          ...originParam,
          'databaseName': dbName,
        });
        final db = (r['database'] as Map?) ?? const {};
        final stores = (db['objectStores'] as List?) ?? const [];
        final storeNames = stores
            .whereType<Map>()
            .map((s) => '${s['name'] ?? ''}')
            .where((n) => n.trim().isNotEmpty)
            .toList();
        emit(
          '[${i + 1}] $dbName：objectStores ${storeNames.length} 个'
          '${storeNames.isEmpty ? '' : '（${storeNames.join(', ')}）'}',
        );
        // 每库各 objectStore 前 N=50 条（skipCount=0/pageSize=50 分页；
        // hasMore 注明不拉全量——只读盘点口径，防大库拖爆预算）。
        for (final storeName in storeNames) {
          // A3-3/C21 同口径：objectStore 分页同样是长 await 循环，逐 store
          // 复检连接（null 即抛"连接已复位，请重试"，不走裸异常）。
          final storeCdp = _cdp;
          if (storeCdp == null) throw StateError('浏览器连接已复位，请重试');
          final rd = await storeCdp.send('IndexedDB.requestData', {
            ...originParam,
            'databaseName': dbName,
            'objectStoreName': storeName,
            'skipCount': 0,
            'pageSize': rowsPerStore,
          });
          final entries = (rd['objectStoreDataEntries'] as List?) ?? const [];
          emit('  $storeName（前 ${entries.length} 条）：');
          for (final e in entries) {
            final value = e is Map ? e['value'] : null;
            emit('  ${ser(unwrapRemote(value))}');
          }
          if (rd['hasMore'] == true) {
            emit('  $storeName：仅前 $rowsPerStore 条（hasMore，未拉全量）');
          }
        }
      } catch (e) {
        if (_isTransportError(e)) await _resetCdp();
        // 单库失败不阻断盘点（其余库照常列）。
        emit('[${i + 1}] $dbName：读取失败（$e）');
      }
    }
    return IdbInspectResult(
      text: buf.toString().trim(),
      unsupported: false,
      truncated: truncated,
      quotaMeta: quotaMeta,
    );
  }

  /// 导出：Storage.getCookies 全量 + 当前 origin 的 localStorage/
  /// sessionStorage（一次 evaluate 取齐；页面对存储不可访问时 storage
  /// 置空不阻断 cookie 导出）。预算装配：cookies 优先（登录态核心），
  /// storage 条目装到预算为止，超限截断并计数。
  Future<StorageStateExport> storageStateExport() async {
    _ensureAlive();
    await _ensureCdp();
    final cookies = await cookiesGet();
    var origin = '';
    var ls = const <List<dynamic>>[];
    var ss = const <List<dynamic>>[];
    try {
      final r = await _cdp!.send('Runtime.evaluate', {
        'expression':
            'JSON.stringify({origin:location.origin,'
            'ls:Object.entries(localStorage),ss:Object.entries(sessionStorage)})',
        'returnByValue': true,
        'awaitPromise': false,
      });
      // send 返回 resp['result']（evaluate 结果自带 result 包装），
      // 取值路径 r['result']?['value']（与 snapshot/navigation 同口径）。
      final v = r['result']?['value'];
      if (v is String && v.isNotEmpty) {
        final decoded = jsonDecode(v);
        if (decoded is Map) {
          origin = '${decoded['origin'] ?? ''}';
          ls =
              (decoded['ls'] as List?)?.whereType<List>().toList(
                growable: false,
              ) ??
              const [];
          ss =
              (decoded['ss'] as List?)?.whereType<List>().toList(
                growable: false,
              ) ??
              const [];
        }
      }
    } catch (e) {
      if (_isTransportError(e)) await _resetCdp();
      rethrow;
    }
    var used = jsonEncode(cookies).length;
    var truncated = false;
    var dropped = 0;
    final outLs = <List<dynamic>>[];
    final outSs = <List<dynamic>>[];
    void add(List<dynamic> e, List<List<dynamic>> sink) {
      if (truncated) {
        dropped++;
        return;
      }
      used += jsonEncode(e).length + 8;
      if (used > storageStateMaxBytes) {
        truncated = true;
        dropped++;
        return;
      }
      sink.add(e);
    }

    for (final e in ls) {
      add(e, outLs);
    }
    for (final e in ss) {
      add(e, outSs);
    }
    final exportMap = <String, dynamic>{
      // 任务书口径：打包元信息（采集时间/采集时页面 URL，恢复侧可溯源）。
      'capturedAt': DateTime.now().toIso8601String(),
      'url': currentUrl,
      'cookies': cookies,
      'origins': [
        {'origin': origin, 'localStorage': outLs, 'sessionStorage': outSs},
      ],
      if (truncated) 'truncated': true,
    };
    final json = jsonEncode(exportMap);
    return StorageStateExport(
      json: json,
      cookieCount: cookies.length,
      cookieNames: cookies.map((c) => '${c['name'] ?? ''}').toList(),
      origin: origin,
      storageEntries: outLs.length + outSs.length,
      droppedEntries: dropped,
      truncated: truncated,
    );
  }

  /// 导入：cookie 按 CDP 写回（Storage.setCookies 批量，字段白名单透传
  /// CookieParam 形状——导出里 session/size 等非参数字段丢弃）；storage
  /// 经 evaluate 写回当前页 origin（其余 origin 需打开对应站点后单独导，
  /// 此处跳过计数）。存储条目上限 5000 防失控。
  Future<
    ({
      int cookies,
      int storageEntries,
      String origin,
      int skippedOrigins,
      List<String> skippedOriginList,
    })
  >
  storageStateImport(String jsonText) async {
    _ensureAlive();
    await _ensureCdp();
    final text = jsonText.trim();
    if (text.isEmpty) throw StateError('导入内容为空');
    if (text.length > storageStateMaxBytes + 4096) {
      throw StateError('导入内容超出预算（>${_fmtStorageBytes(storageStateMaxBytes)}）');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (e) {
      throw StateError('导入 JSON 解析失败：$e');
    }
    if (decoded is! Map) {
      throw StateError('导入内容须为 JSON 对象（storageState 格式）');
    }
    // cookies：白名单字段构 CookieParam。
    var cookieCount = 0;
    final rawCookies = decoded['cookies'];
    if (rawCookies is List && rawCookies.isNotEmpty) {
      if (rawCookies.length > 1000) throw StateError('cookies 过多（>1000）');
      final params = <Map<String, dynamic>>[];
      for (final c in rawCookies.whereType<Map>()) {
        final name = '${c['name'] ?? ''}';
        if (name.isEmpty) continue;
        // C4：url/domain 至少其一——CookieParam 无 url 也无 domain 时
        // Chrome 无法定位归属，Storage.setCookies 整批失败（此前只校验
        // name 非空，残次 cookie 混进批量写回即拖垮整批导入）。构造期逐条
        // 校验，缺失显式拒绝并指明第几条/名字（Playwright storageState
        // 口径：name+value+domain/url 缺一不可）。
        final url = c['url'] is String ? '${c['url']}'.trim() : '';
        final domain = c['domain'] is String ? '${c['domain']}'.trim() : '';
        if (url.isEmpty && domain.isEmpty) {
          throw StateError(
            '第 ${cookieCount + 1} 条 cookie「$name」缺少 url 或 domain，'
            '无法确定归属，已拒绝整批导入',
          );
        }
        params.add({
          'name': name,
          'value': '${c['value'] ?? ''}',
          if (url.isNotEmpty) 'url': c['url'],
          if (domain.isNotEmpty) 'domain': c['domain'],
          if (c['path'] is String && '${c['path']}'.isNotEmpty)
            'path': c['path'],
          if (c['secure'] == true) 'secure': true,
          if (c['httpOnly'] == true) 'httpOnly': true,
          if (c['sameSite'] is String && '${c['sameSite']}'.isNotEmpty)
            'sameSite': c['sameSite'],
          if (c['expires'] is num) 'expires': c['expires'],
          if (c['partitionKey'] is String && '${c['partitionKey']}'.isNotEmpty)
            'partitionKey': c['partitionKey'],
        });
        cookieCount++;
      }
      if (params.isNotEmpty) {
        try {
          await _cdp!.send('Storage.setCookies', {'cookies': params});
        } catch (e) {
          if (_isTransportError(e)) await _resetCdp();
          rethrow;
        }
      }
    }
    // storage：仅写当前页 origin 条目。
    var storageEntries = 0;
    var skippedOrigins = 0;
    var origin = '';
    // 第6轮-C9：未恢复 origin 显式列表——此前只计数，多 origin 产物
    // 导入后输出看不出"登录态只恢复了一半"（哪些站点没恢复）。
    final skippedOriginList = <String>[];
    final origins = decoded['origins'];
    if (origins is List && origins.isNotEmpty) {
      String curOrigin = '';
      try {
        final r0 = await _cdp!.send('Runtime.evaluate', {
          'expression': 'location.origin',
          'returnByValue': true,
          'awaitPromise': false,
        });
        curOrigin = '${r0['result']?['value'] ?? ''}';
      } catch (_) {}
      Map<String, dynamic>? entry;
      for (final o in origins.whereType<Map>()) {
        final e = Map<String, dynamic>.from(o);
        final oOrigin = '${e['origin'] ?? ''}';
        if (curOrigin.isNotEmpty && oOrigin == curOrigin) {
          entry = e;
          break;
        }
      }
      if (entry == null) {
        // E1：单 origin 兜底收紧——无精确命中且产物仅一个 origin 时，
        // 此前无条件采信写回当前页：A 站导出→打开 B 站导入即谎报成功
        // 实际未恢复。现产物 origin 与当前页 origin 不一致显式报错
        // （curOrigin 取不到时无从比对，保留原采信口径）。多 origin
        // 产物跳过其余 origin 并计数不变。
        if (origins.length == 1) {
          final single = Map<String, dynamic>.from(origins.first as Map);
          final singleOrigin = '${single['origin'] ?? ''}';
          if (curOrigin.isNotEmpty &&
              singleOrigin.isNotEmpty &&
              singleOrigin != curOrigin) {
            throw StateError(
              'storage origin 不匹配：产物来自 $singleOrigin，当前页为 '
              '$curOrigin；storage 仅写当前页 origin，请先打开 $singleOrigin '
              '页面再导入',
            );
          }
          entry = single;
        } else {
          skippedOrigins = origins.length;
          for (final o in origins.whereType<Map>()) {
            final so = '${o['origin'] ?? ''}';
            if (so.isNotEmpty) skippedOriginList.add(so);
          }
        }
      }
      if (entry != null) {
        origin = '${entry['origin'] ?? ''}';
        final ls =
            (entry['localStorage'] as List?)?.whereType<List>().toList() ??
            const <List>[];
        final ss =
            (entry['sessionStorage'] as List?)?.whereType<List>().toList() ??
            const <List>[];
        if (ls.length + ss.length > 5000) {
          throw StateError('storage 条目过多（>5000）');
        }
        if (ls.isNotEmpty || ss.isNotEmpty) {
          final payload = jsonEncode({'ls': ls, 'ss': ss});
          final js =
              '(function(){var d=$payload;var n=0;'
              'd.ls.forEach(function(e){try{localStorage.setItem(String(e[0]),String(e[1]));n++;}catch(_){}});'
              'd.ss.forEach(function(e){try{sessionStorage.setItem(String(e[0]),String(e[1]));n++;}catch(_){}});'
              'return n;})()';
          try {
            final r = await _cdp!.send('Runtime.evaluate', {
              'expression': js,
              'returnByValue': true,
              'awaitPromise': false,
            });
            storageEntries = (r['result']?['value'] as num?)?.toInt() ?? 0;
          } catch (e) {
            if (_isTransportError(e)) await _resetCdp();
            rethrow;
          }
        }
      }
    }
    return (
      cookies: cookieCount,
      storageEntries: storageEntries,
      origin: origin,
      skippedOrigins: skippedOrigins,
      skippedOriginList: skippedOriginList,
    );
  }

  static String _fmtStorageBytes(int b) {
    if (b >= 1024 * 1024) return '${(b / 1024 / 1024).toStringAsFixed(1)}MB';
    if (b >= 1024) return '${(b / 1024).toStringAsFixed(1)}KB';
    return '$b B';
  }
}

/// C2 IndexedDB 只读盘点产物（工具层组装输出用）。
class IdbInspectResult {
  const IdbInspectResult({
    required this.text,
    required this.unsupported,
    required this.truncated,
    required this.quotaMeta,
  });

  /// 盘点正文（多行：库 → objectStores → 记录）。
  final String text;

  /// experimental 域不可用（优雅降级：工具层输出"不支持"文案而非报错）。
  final bool unsupported;

  /// 总输出超出 64KB 预算已截断。
  final bool truncated;

  /// 配额 meta 行（Storage.getUsageAndQuota；取不到为空）。
  final String quotaMeta;
}

/// G3 导出产物（工具层组装输出用）。
class StorageStateExport {
  const StorageStateExport({
    required this.json,
    required this.cookieCount,
    required this.cookieNames,
    required this.origin,
    required this.storageEntries,
    required this.droppedEntries,
    required this.truncated,
  });

  final String json;
  final int cookieCount;

  /// cookie 名单（输出脱敏口径：只列名字，值不回显）。
  final List<String> cookieNames;
  final String origin;
  final int storageEntries;
  final int droppedEntries;
  final bool truncated;
}
