part of 'mcp_client.dart';

/// 会话装配域：日志、initialize、分页列举与工具刷新
extension _McpSessionSetupExt on McpSession {
  void _appendLog(String text) {
    final value = McpSession.redactSecrets(text.trim());
    if (value.isEmpty) return;
    // D17：截断改按 rune——substring 按 UTF-16 码元切，emoji/扩展区字符
    // 落 1000 边界即被拦腰切成代理对乱码进日志面板（clipRunes 统一口径）。
    _logs.add(value.runes.length > 1000 ? clipRunes(value, 1000) : value);
    if (_logs.length > _maxLogEntries) {
      _logs.removeRange(0, _logs.length - _maxLogEntries);
    }
  }

  Future<void> _initialize() async {
    // 优先协商较新版本，失败则回退（对齐开源客户端）
    const versions = ['2026-07-28', '2025-06-18', '2025-03-26', '2024-11-05'];
    Object? lastErr;
    for (final ver in versions) {
      try {
        final resp = await _rpc(
          'initialize',
          params: {
            'protocolVersion': ver,
            // B3-2：不声明未实现的能力——声明不实现违反 MCP 2026-07-28。
            // F6 起 roots/sampling/elicitation 已真实实现，按实际装配声明：
            // roots 恒声明（纯只读应答，空列表也合法）；sampling 仅在
            // forward 且转发 handler 已装配时声明（deny/structuredDeny
            // 不声明，server 不应下发）；elicitation 仅在审批回调装配时
            // 声明。未声明能力的请求到达仍由分发器/-32601 兜底不挂起。
            'capabilities': <String, dynamic>{
              'roots': {'listChanged': false},
              if (samplingPolicy == McpSamplingPolicy.forward &&
                  samplingForwardHandler != null)
                'sampling': <String, dynamic>{},
              if (elicitationHandler != null)
                'elicitation': <String, dynamic>{},
            },
            'clientInfo': {'name': 'my_ide', 'version': kAppVersion},
          },
        );
        final result = resp['result'];
        if (result is! Map) {
          throw StateError('initialize 无 result');
        }
        await _notify('notifications/initialized', {});
        return;
      } catch (e) {
        lastErr = e;
      }
    }
    throw StateError('initialize 失败：$lastErr');
  }

  /// B3-1：list 类请求分页拉全——按 nextCursor 续页（上限 McpSession._maxListPages
  /// 页兜底防恶意 server 无限续页把内存撑爆），返回合并后的条目深拷贝列表。
  /// 首页失败（server 不支持/连接断）由 _rpc 抛错，语义与旧单页一致。
  Future<List<Map<String, dynamic>>> _rpcListAll(
    String method, {
    required String itemsKey,
  }) async {
    final out = <Map<String, dynamic>>[];
    // C6：聚合总量上限——此前只限页数（100 页 × 每页万条仍可撑爆）。
    var approxBytes = 0;
    String? cursor;
    for (var page = 0; page < McpSession._maxListPages; page++) {
      final resp = await _rpc(method, params: {'cursor': ?cursor});
      final result = resp['result'];
      if (result is! Map) break;
      final list = result[itemsKey];
      if (list is List) {
        for (final e in list.whereType<Map>()) {
          if (out.length >= 2000) break;
          final item = Map<String, dynamic>.from(e);
          approxBytes += item.length * 64 + '${item.values}'.length;
          if (approxBytes > 4 * 1024 * 1024) break;
          out.add(item);
        }
        if (out.length >= 2000 || approxBytes > 4 * 1024 * 1024) break;
      }
      final next = result['nextCursor'];
      if (next is String && next.isNotEmpty) {
        cursor = next;
        continue;
      }
      break;
    }
    return out;
  }

  Future<void> _refreshTools() async {
    final out = <McpToolDef>[];
    for (final item in await _rpcListAll('tools/list', itemsKey: 'tools')) {
      final name = '${item['name'] ?? ''}';
      if (name.isEmpty) continue;
      // R2-01：原生含___的工具名拒绝入库——___转义不可逆，还原坍缩误路由。
      if (name.contains('___')) continue;
      final schemaRaw = item['inputSchema'] ?? item['parameters'];
      Map<String, dynamic> schema;
      if (schemaRaw is Map) {
        schema = Map<String, dynamic>.from(schemaRaw);
      } else {
        schema = {'type': 'object', 'properties': <String, dynamic>{}};
      }
      final annotations = item['annotations'];
      final def = McpToolDef(
        serverId: config.id,
        serverName: config.name,
        name: name,
        description: '${item['description'] ?? ''}',
        inputSchema: schema,
        readOnlyHint: annotations is Map && annotations['readOnlyHint'] == true,
      );
      // G1：Provider（OpenAI/Anthropic）要求 function 名
      // ^[a-zA-Z0-9_-]{1,64}$——qualifiedName 含 `.`/`/`/空格/非 ASCII
      // 或超长时，携带该工具的整轮请求 400，全部工具（含合规的）一起
      // 不可用。这里对拼装后的 qualifiedName 整体校验（server 段已
      // safeToken，工具段只转义 __）；不合法的跳过并告警，不做收敛改名
      // ——改名后与审批规则/注册表/调用侧路由不一致，比不可用更危险。
      if (!McpToolDef.providerToolNamePattern.hasMatch(def.qualifiedName)) {
        _appendLog(
          'MCP 工具「$name」限定名不符合 Provider 约束'
          '（1~64 位字母/数字/下划线/连字符），已跳过该工具',
        );
        continue;
      }
      out.add(def);
    }
    _tools = out;
  }
}
