import 'dart:convert';

/// F4：最小 JSON Schema 校验器（客户端侧，零外部依赖）——浏览器结构化
/// 抽取（browser_read output_schema）等场景的「给定 Schema → 校验 → 落盘」
/// 链路共用。只实现抽取约束所需子集，未声明的关键字一律放行（不误杀）。
///
/// 支持子集：
/// - type：object / array / string / integer / number / boolean / null
/// - properties + required（object）
/// - items（array，单 schema 形态）
/// - enum
/// - minimum / maximum（number）
/// - minLength / maxLength（string，按字符数）
/// - additionalProperties: false（未声明字段即违规）
///
/// 预算护栏：schema 自身结构深度 ≤ 6、节点 ≤ 2000；数据校验深度 ≤ 8、
/// 违规上限 50 条（提前收敛，防病态 schema/数据把调用链拖死）。
class JsonSchemaValidator {
  JsonSchemaValidator._();

  /// schema 自身合法性：根必须是 JSON 对象且 type ∈ {object, array}；
  /// properties/required/items 结构性错误直接拒（明确错误，不读页不落盘）。
  /// 返回 null = 合法，否则为明确错误原因。
  static String? checkSchemaItself(dynamic schema) {
    if (schema is! Map) return '根必须是 JSON 对象（如 {"type":"object","properties":{...}}）';
    final type = schema['type'];
    if (type != 'object' && type != 'array') {
      return '根 type 必须是 object 或 array（收到 ${type ?? '缺失'}）';
    }
    final nodes = <int>[0];
    return _checkNode(schema, 'schema', 0, nodes);
  }

  static String? _checkNode(dynamic node, String path, int depth, List<int> nodes) {
    nodes[0] += 1;
    if (nodes[0] > 2000) return 'schema 节点数超出校验预算（>2000），已拒绝';
    if (depth > 6) return '$path 嵌套超过 6 层，已拒绝（防病态 schema）';
    if (node is! Map) return null;
    if (node['type'] is String) {
      const allowed = {
        'object',
        'array',
        'string',
        'integer',
        'number',
        'boolean',
        'null',
      };
      if (!allowed.contains(node['type'])) {
        return '$path type 非法：${node['type']}（支持 ${allowed.join('/')}）';
      }
    }
    final props = node['properties'];
    if (props != null && props is! Map) return '$path properties 必须是对象';
    final required = node['required'];
    if (required != null) {
      if (required is! List) return '$path required 必须是数组';
      for (final r in required) {
        if (r is! String) return '$path required 必须是字符串数组';
      }
    }
    final items = node['items'];
    if (items != null && items is! Map && items is! List) {
      return '$path items 必须是 schema 对象或数组';
    }
    // 递归下钻 properties/items：嵌套深度与节点总数都在此收敛。
    if (props is Map) {
      for (final entry in props.entries) {
        final err = _checkNode(entry.value, '$path.properties.${entry.key}', depth + 1, nodes);
        if (err != null) return err;
      }
    }
    if (items is Map) {
      final err = _checkNode(items, '$path.items', depth + 1, nodes);
      if (err != null) return err;
    }
    return null;
  }

  /// 数据校验：返回违规列表（空 = 通过）。[schema] 必须是已通过
  /// [checkSchemaItself] 的合法 schema。
  static List<String> validate(dynamic schema, dynamic data) {
    final out = <String>[];
    if (out.length >= 50) return out;
    _validateNode(schema, data, 'data', 0, out);
    return out;
  }

  static void _validateNode(
    dynamic schema,
    dynamic data,
    String path,
    int depth,
    List<String> out,
  ) {
    if (out.length >= 50) return;
    if (schema is! Map) return; // 未声明约束：放行。
    if (depth > 8) {
      out.add('$path 嵌套超过 8 层，已拒绝（防病态数据）');
      return;
    }
    final type = schema['type'];
    if (type is String && !_typeMatches(type, data)) {
      out.add('$path 类型应为 $type，实际为 ${_typeName(data)}');
      return; // 类型不符即中止该分支，避免连锁误报。
    }
    final enumValues = schema['enum'];
    if (enumValues is List && !enumValues.contains(data)) {
      out.add('$path 取值应为 ${jsonEncode(enumValues)} 之一，实际为 ${jsonEncode(data)}');
    }
    if (data is num) {
      final min = schema['minimum'];
      final max = schema['maximum'];
      if (min is num && data < min) out.add('$path 不得小于 $min（实际 $data）');
      if (max is num && data > max) out.add('$path 不得大于 $max（实际 $data）');
    }
    if (data is String) {
      final minLen = schema['minLength'];
      final maxLen = schema['maxLength'];
      if (minLen is num && data.length < minLen) {
        out.add('$path 长度不得短于 $minLen（实际 ${data.length}）');
      }
      if (maxLen is num && data.length > maxLen) {
        out.add('$path 长度不得超过 $maxLen（实际 ${data.length}，越界字段）');
      }
    }
    if (data is Map && type == 'object') {
      final props = schema['properties'];
      final propsMap = props is Map ? props : const {};
      final required = schema['required'];
      if (required is List) {
        for (final key in required) {
          if (key is String && !data.containsKey(key)) {
            out.add('$path 缺少必填字段：$key');
          }
        }
      }
      if (schema['additionalProperties'] == false) {
        for (final key in data.keys) {
          if (!propsMap.containsKey(key)) {
            out.add('$path 含未声明字段（越界字段）：$key');
          }
        }
      }
      for (final entry in propsMap.entries) {
        final key = '${entry.key}';
        if (data.containsKey(key)) {
          _validateNode(entry.value, data[key], '$path.$key', depth + 1, out);
        }
      }
      return;
    }
    if (data is List && type == 'array') {
      final items = schema['items'];
      if (items is Map) {
        for (var i = 0; i < data.length; i++) {
          _validateNode(items, data[i], '$path[$i]', depth + 1, out);
        }
      } else if (items is List) {
        for (var i = 0; i < data.length && i < items.length; i++) {
          _validateNode(items[i], data[i], '$path[$i]', depth + 1, out);
        }
      }
    }
  }

  static bool _typeMatches(String type, dynamic data) {
    switch (type) {
      case 'object':
        return data is Map;
      case 'array':
        return data is List;
      case 'string':
        return data is String;
      case 'integer':
        return data is int || (data is num && data == data.toInt());
      case 'number':
        return data is num;
      case 'boolean':
        return data is bool;
      case 'null':
        return data == null;
      default:
        return true;
    }
  }

  static String _typeName(dynamic data) {
    if (data == null) return 'null';
    if (data is Map) return 'object';
    if (data is List) return 'array';
    if (data is String) return 'string';
    if (data is bool) return 'boolean';
    if (data is int) return 'integer';
    if (data is num) return 'number';
    return data.runtimeType.toString();
  }
}