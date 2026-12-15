part of 'browser_service.dart';

/// H1：无障碍语义树读通道（Accessibility 域）。
extension BrowserServiceAx on BrowserService {
  /// H1 AX 语义树读取（Accessibility.enable + Accessibility.getFullAXTree，
  /// 来源 https://chromedevtools.github.io/devtools-protocol/tot/Accessibility/#method-queryAXTree
  /// 同域整树口径 getFullAXTree）：enable 幂等（identical(_axEnabledOn, _cdp)
  /// 判定，同一连接只发一次，连接复位/换代后自动重发）；输出精简文本树
  /// （role/name/value + 层级缩进，ignored 与无名泛型节点剔除，节点上限与
  /// 字符预算双有界，见 [axTreeTextForTest]）。只读，走传输错 reset 口径。
  Future<String> axTree({int maxChars = 8000}) async {
    _ensureAlive();
    await _ensureCdp();
    _ensureAlive();
    if (!identical(_axEnabledOn, _cdp)) {
      await _cdp!.send('Accessibility.enable');
      _axEnabledOn = _cdp;
    }
    try {
      final r = await _cdp!.send('Accessibility.getFullAXTree');
      final nodes = r['nodes'];
      return axTreeTextForTest(
        nodes is List ? nodes : const [],
        maxChars: maxChars <= 0 ? 8000 : maxChars,
      ).text;
    } catch (e) {
      if (_isTransportError(e)) await _resetCdp();
      rethrow;
    }
  }
}

/// H1（测试可见）：AX 节点列表 → 精简文本树。深度按 parentId 链展开
/// （防环上限 64）；剔除 ignored==true 与「generic/none 且无名无值」占位
/// 容器；节点上限 [maxNodes] 与字符预算 [maxChars] 双有界，超界截断并在
/// 末尾注明（untrusted 围栏由工具层同口径包裹，本函数只产出正文）。
({String text, int total, int rendered, bool truncated}) axTreeTextForTest(
  List<Object?> nodes, {
  int maxNodes = 300,
  int maxChars = 8000,
}) {
  final byId = <String, Map<dynamic, dynamic>>{};
  for (final n in nodes) {
    if (n is Map) byId['${n['nodeId'] ?? ''}'] = n;
  }
  // AXNode 字段形如 {type, value}，只取 value；异常形态原样字符串化。
  String field(Map n, String key) {
    final v = n[key];
    if (v is Map) return '${v['value'] ?? ''}';
    return v == null ? '' : '$v';
  }

  int depthOf(Map n) {
    var d = 0;
    var cur = n;
    while (d < 64) {
      final pid = '${cur['parentId'] ?? ''}';
      final parent = pid.isEmpty ? null : byId[pid];
      if (parent == null || identical(parent, cur)) break;
      d++;
      cur = parent;
    }
    return d;
  }

  final budget = maxChars <= 0 ? 8000 : maxChars;
  final cap = maxNodes <= 0 ? 300 : maxNodes;
  final lines = <String>[];
  var chars = 0;
  var truncated = false;
  var rendered = 0;
  for (final n in nodes) {
    if (n is! Map) continue;
    if (n['ignored'] == true) continue;
    final role = field(n, 'role');
    final name = field(n, 'name').replaceAll('\n', ' ').replaceAll('\r', ' ');
    final value = field(n, 'value').replaceAll('\n', ' ').replaceAll('\r', ' ');
    // 精简：无名无值的泛型/呈现占位容器（generic/none）不入输出。
    if ((role == 'generic' || role == 'none') &&
        name.isEmpty &&
        value.isEmpty) {
      continue;
    }
    if (rendered >= cap) {
      truncated = true;
      break;
    }
    final line =
        '${'  ' * depthOf(n)}${role.isEmpty ? 'node' : role}'
        '${name.isEmpty ? '' : ' "$name"'}'
        '${value.isEmpty ? '' : ' = $value'}';
    if (chars + line.length + 1 > budget) {
      truncated = true;
      break;
    }
    lines.add(line);
    chars += line.length + 1;
    rendered++;
  }
  final text = lines.isEmpty
      ? '（AX 树为空或全部节点被精简剔除）'
      : lines.join('\n') +
            (truncated
                ? '\n…（已截断：共 ${nodes.length} 节点，输出 $rendered 条，字符预算 $budget）'
                : '');
  return (
    text: text,
    total: nodes.length,
    rendered: rendered,
    truncated: truncated,
  );
}
