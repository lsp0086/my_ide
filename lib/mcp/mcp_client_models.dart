part of 'mcp_client.dart';

/// D6：脱敏键清单共享常量（JSON 引号形态键名集合）——
/// `app_logger.redactSensitiveText` 与 [McpSession.redactSecrets] 的
/// 键组规则同源引用：此前两处各抄一份正则字符串，漏同步即成日志/落盘
/// 泄漏缺口（如 `refresh_token` 只在一侧覆盖）。键名含连字符变体，
/// 大小写不敏感由引用侧 RegExp 指定。
const redactSensitiveKeyGroup =
    r'(?:x[-_]?api[-_]?key|api[-_]?key|apikey|api_key|access[-_]?token|access[-_]?key|client[-_]?secret|secret[-_]?key|private[-_]?key|refresh[-_]?token|id[-_]?secret|signing[-_]?secret|app[-_]?secret|auth(?:orization)?|authorization|token|secret|password|key|session[-_]?id|jsessionid|phpsessid|connect[.]sid)';

/// 数据模型域：MCP 工具定义与调用结果

/// F6：sampling/createMessage 策略三档（server 请求模型采样时的客户端策略）。
/// - deny（默认）：按未实现回 -32601——默认安全，绝不自动烧 token；
/// - structuredDeny：回结构化错误（-32002 + 明确 message），server 可读原因；
/// - forward：转发当前会话模型（需 manager 装配 samplingForwardHandler 且
///   配置允许；未装配 handler 时自动降级 structuredDeny）。
enum McpSamplingPolicy { deny, structuredDeny, forward }

/// F6：elicitation/create 请求（server 请求用户输入）。
class McpElicitationRequest {
  McpElicitationRequest({required this.message, required this.requestedSchema});

  /// server 请求文案（审批卡片展示，已有界 4KB）。
  final String message;

  /// 期望的输入 schema（object）。
  final Map<String, dynamic> requestedSchema;
}

/// F6：elicitation 应答。action ∈ accept/decline/cancel（MCP 规范）；
/// cancel（拒绝/超时/未装配审批门）不得携带 content。
class McpElicitationResult {
  const McpElicitationResult({required this.action, this.content});

  final String action;
  final Map<String, dynamic>? content;

  /// 拒绝/超时/未装配审批门的统一应答：cancel 无 content。
  static const McpElicitationResult cancel = McpElicitationResult(
    action: 'cancel',
  );

  /// F6：审批通过后的应答内容——按 requestedSchema 构造可安全填充的默认值：
  /// 取属性 default（字符串经 4KB 有界裁剪）；必填字符串缺省填空串；
  /// 无 default 的非字符串必填项不填（宁缺勿造）。schema 非 object 回 null，
  /// 由调用方按 cancel 处理。
  static McpElicitationResult? acceptWithDefaults(
    Map<String, dynamic> requestedSchema,
  ) {
    if (requestedSchema['type'] != null &&
        '${requestedSchema['type']}' != 'object') {
      return null;
    }
    final props = requestedSchema['properties'];
    final required = requestedSchema['required'] is List
        ? (requestedSchema['required'] as List).map((e) => '$e').toSet()
        : const <String>{};
    final content = <String, dynamic>{};
    if (props is Map) {
      props.forEach((key, prop) {
        final name = '$key';
        if (prop is! Map) return;
        if (prop.containsKey('default')) {
          final v = prop['default'];
          // C10：复合 default（对象/数组）不回送——字符串裁剪回送，
          // 数值/布尔标量保留，其余丢弃该键。
          if (v is String) {
            content[name] = clipUtf84KB(v);
          } else if (v is num || v is bool) {
            content[name] = v;
          }
          return;
        }
        if ('${prop['type'] ?? ''}' == 'string' && required.contains(name)) {
          content[name] = '';
        }
      });
    }
    return McpElicitationResult(action: 'accept', content: content);
  }

  /// F6：审批通过 + 单输入框用户文本——按 schema 默认值构造后，把用户输入
  /// 回填到唯一的 string 属性（零个/多个 string 属性时保留默认值口径，
  /// 宁缺勿猜）；文本 4KB 有界。schema 非 object 回 null（调用方按 cancel）。
  static McpElicitationResult? acceptWithUserText(
    Map<String, dynamic> requestedSchema,
    String input,
  ) {
    final base = acceptWithDefaults(requestedSchema);
    if (base == null) return null;
    final props = requestedSchema['properties'];
    if (props is Map && input.isNotEmpty) {
      final stringKeys = <String>[];
      props.forEach((key, prop) {
        if (prop is Map && '${prop['type'] ?? ''}' == 'string') {
          stringKeys.add('$key');
        }
      });
      if (stringKeys.length == 1) {
        base.content![stringKeys.single] = clipUtf84KB(input);
      }
    }
    return base;
  }

  /// F6：文本输入有界——按 UTF-8 字节裁剪到 4KB（先 rune 上限收敛防长串
  /// 反复重编码；对齐 _appendLog 的 rune 裁剪口径，不切断代理对）。
  static String clipUtf84KB(String raw) {
    var out = raw;
    if (out.runes.length > 4096) {
      out = clipRunesForElicitation(out, 4096);
    }
    while (out.isNotEmpty && utf8.encode(out).length > 4096) {
      out = out.substring(0, out.length ~/ 2);
    }
    return out;
  }

  static String clipRunesForElicitation(String s, int maxRunes) {
    final runes = s.runes.toList();
    if (runes.length <= maxRunes) return s;
    return String.fromCharCodes(runes.take(maxRunes));
  }
}

/// MCP 工具定义（OpenAI function-calling 友好）。
class McpToolDef {
  McpToolDef({
    required this.serverId,
    required this.serverName,
    required this.name,
    required this.description,
    required this.inputSchema,
    this.readOnlyHint = false,
  });

  final String serverId;
  final String serverName;
  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;

  /// 服务端 annotations.readOnlyHint，仅用于风险展示，不替代审批决策。
  final bool readOnlyHint;

  /// 暴露给模型的唯一工具名，避免多 server 重名冲突。
  /// 工具名自带 `__` 时用 `___` 转义分隔，避免首分隔切分错位；
  /// safeToken 碰撞（`a b` 与原生 `a_b`，G2 后 `a__b` 亦然）由 manager
  /// 侧告警+调用侧原名精确路由。
  /// 注意 `___` 转义不可逆：原生含 `___` 的工具名还原时会坍缩为 `__`，
  /// 此类工具名调用可能误路由，server 侧应避免 `___` 命名。
  String get qualifiedName =>
      'mcp__${safeToken(serverName)}__${name.replaceAll('__', '___')}';

  /// 反解 qualifiedName：按 `mcp__server__tool` 切分，tool 段的 `___` 还原 `__`。
  /// 返回 null 表示格式错误。
  /// D1：safeToken 把非法字符折叠成下划线——纯中文 server 名
  /// （`中文工具`→`_`，G2 后连续下划线再折叠）与分隔符 `__` 连成一串后，
  /// indexOf 首个 `__` 落在开头（sep=0），此前恒判"工具名格式错误"。
  /// 现回退用贪心回溯正则取最长下划线前缀、使其后恰为 `__` 分隔
  /// （server 名以下划线结尾且工具名以下划线开头的组合存在理论歧义，
  /// 取最长前缀近似）。
  static ({String serverKey, String toolName})? splitQualifiedName(
    String qualifiedName,
  ) {
    if (!qualifiedName.startsWith('mcp__')) return null;
    final rest = qualifiedName.substring(5);
    final sep = rest.indexOf('__');
    if (sep > 0 && sep + 2 < rest.length) {
      final serverKey = rest.substring(0, sep);
      final toolName = rest.substring(sep + 2).replaceAll('___', '__');
      if (serverKey.isEmpty || toolName.isEmpty) return null;
      return (serverKey: serverKey, toolName: toolName);
    }
    if (rest.startsWith('_')) {
      final m = RegExp(r'^(_+)__(.+)$').firstMatch(rest);
      if (m != null) {
        final toolName = m.group(2)!.replaceAll('___', '__');
        if (toolName.isNotEmpty) {
          return (serverKey: m.group(1)!, toolName: toolName);
        }
      }
    }
    return null;
  }

  /// G2：连续下划线折叠为单下划线——safeToken 不折叠时，server 名自带
  /// `__`（如 `a__b`）会与 qualifiedName 的 `__` 分隔符连串，
  /// splitQualifiedName 首个 `__` 落在 server 段内部，该 server 全部工具
  /// 反解错位路由失败；折叠后 server 段不含 `__`，拼装/反解往返一致。
  /// 折叠引入的 token 碰撞（`a__b`/`a b`/`a_b` → `a_b`）由 manager 侧
  /// safeTokenCollisions 告警 + 调用侧原名精确消歧兜底（既有口径）。
  static String safeToken(String raw) {
    final replaced = raw.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    return replaced.replaceAll(RegExp(r'_{2,}'), '_');
  }

  Map<String, dynamic> toOpenAiTool() {
    var schema = sanitizeInputSchema(inputSchema);
    return {
      'type': 'function',
      'function': {
        'name': qualifiedName,
        'description':
            '[$serverName] ${description.isEmpty ? name : description}',
        'parameters': schema,
      },
    };
  }

  /// G1：Provider（OpenAI/Anthropic）function 名白名单——qualifiedName
  /// 超长或含非法字符（`.`/`/`/空格/非 ASCII 等）会让整轮请求 400，
  /// 该 server 连同全部合规工具一轮全不可用。_refreshTools 落库前整体校验。
  static final RegExp providerToolNamePattern = RegExp(
    r'^[a-zA-Z0-9_-]{1,64}$',
  );

  /// schema 预校验：非法 `$ref`/嵌套 required 会致 LLM 400，先清洗再透传。
  static Map<String, dynamic> sanitizeInputSchema(Map<String, dynamic> raw) {
    Map<String, dynamic> clean(dynamic node, int depth) {
      if (node is! Map) {
        return {'type': 'object', 'properties': <String, dynamic>{}};
      }
      final m = Map<String, dynamic>.from(node);
      m.remove(r'$ref');
      m.remove('allOf');
      m.remove('anyOf');
      m.remove('oneOf');
      // D55：保留非 object 的合法 type——此前无条件改写为 object，
      // {"type":"array","items":{...}} 的数组参数被注入模型上下文后
      // 模型按 object 生成实参，数组类工具调用持续失败。
      // array 递归清洗 items 不改写 type；$ref/allOf 已在上方移除。
      if (m['type'] != 'object' && m['type'] != 'array') {
        m['type'] = 'object';
      }
      if (m['type'] == 'array') {
        final items = m['items'];
        if (items is Map) {
          // 深层嵌套（与 properties 同口径 depth>=3）降级为 string，
          // 避免模型生成过深非法结构。
          m['items'] = depth >= 3
              ? <String, dynamic>{'type': 'string'}
              : clean(items, depth + 1);
        }
      }
      final props = m['properties'];
      if (props is Map) {
        final next = <String, dynamic>{};
        props.forEach((k, v) {
          if (v is Map) {
            final c = Map<String, dynamic>.from(v);
            c.remove(r'$ref');
            if (depth >= 3) {
              // 深层嵌套降级为 string，避免模型生成非法结构。
              next['$k'] = {'type': 'string'};
            } else {
              final sub = clean(v, depth + 1);
              next['$k'] = v.containsKey('properties') || v.containsKey('items')
                  ? sub
                  : c;
            }
          } else {
            next['$k'] = {'type': 'string'};
          }
        });
        m['properties'] = next;
        final req = m['required'];
        if (req is List) {
          m['required'] = req
              .where((e) => next.containsKey('$e'))
              .map((e) => '$e')
              .toList();
        } else {
          m.remove('required');
        }
      } else {
        m['properties'] = <String, dynamic>{};
        m.remove('required');
      }
      return m;
    }

    final schema = Map<String, dynamic>.from(raw);
    if (schema['type'] != 'object') {
      return {
        'type': 'object',
        'properties': schema['properties'] is Map
            ? Map<String, dynamic>.from(schema['properties'] as Map)
            : <String, dynamic>{},
        if (schema['required'] is List) 'required': schema['required'],
      };
    }
    return clean(schema, 0);
  }
}

class McpCallResult {
  McpCallResult({
    required this.ok,
    required this.output,
    this.fullOutput,
    // B1-3：工具结果 image 块（Zed "MCP tool image output" 口径）——
    // base64 原文随结果上交，调用方落盘 chat_assets 供工具气泡渲染
    // 缩略图；模型上下文只留占位标记（不写 base64，占位不膨胀）。
    // mcp_client 侧上限 4 张/单张 8MB base64 字符，超限丢弃防恶意
    // server 撑爆内存。
    this.images = const [],
  });

  final bool ok;
  final String output;

  /// B6：输出超 64k 截断时的未截断全文（上限 8MB，防恶意 server 撑爆
  /// 内存），调用方落盘 artifacts 供 read_file 按需回读；未截断为 null。
  final String? fullOutput;

  /// B1-3：image 块集合（mime + base64 原文，未截断）。
  final List<({String mime, String base64})> images;
}
