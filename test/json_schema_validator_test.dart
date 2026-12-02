// F4 回归：最小 JSON Schema 校验器——结构化抽取（browser_read
// output_schema）的「给定 Schema → 校验 → 落盘」链路共用。
// 覆盖：schema 自身合法性拒绝、类型/必填/越界字段/enum/数值边界校验、
// 预算护栏（嵌套深度），未声明关键字放行不误杀。
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/json_schema_validator.dart';

void main() {
  group('F4 schema 自身合法性', () {
    test('合法 object schema（properties+required）返回 null', () {
      expect(
        JsonSchemaValidator.checkSchemaItself({
          'type': 'object',
          'properties': {
            'name': {'type': 'string'},
            'age': {'type': 'integer'},
          },
          'required': ['name'],
        }),
        isNull,
      );
    });

    test('合法 array schema（items）返回 null', () {
      expect(
        JsonSchemaValidator.checkSchemaItself({
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {'id': {'type': 'string'}},
          },
        }),
        isNull,
      );
    });

    test('根非对象明确拒绝', () {
      expect(
        JsonSchemaValidator.checkSchemaItself([1, 2]),
        contains('根必须是 JSON 对象'),
      );
      expect(
        JsonSchemaValidator.checkSchemaItself('not a schema'),
        contains('根必须是 JSON 对象'),
      );
    });

    test('根 type 非 object/array 明确拒绝', () {
      expect(
        JsonSchemaValidator.checkSchemaItself({'type': 'string'}),
        contains('根 type 必须是 object 或 array'),
      );
      expect(
        JsonSchemaValidator.checkSchemaItself({'type': 'banana'}),
        contains('根 type 必须是 object 或 array'),
      );
    });

    test('嵌套超 6 层明确拒绝（防病态 schema）', () {
      dynamic node = {'type': 'string'};
      for (var i = 0; i < 7; i++) {
        node = {
          'type': 'object',
          'properties': {'n': node},
        };
      }
      expect(
        JsonSchemaValidator.checkSchemaItself(node),
        contains('嵌套超过 6 层'),
      );
    });

    test('properties/required 结构错误明确拒绝', () {
      expect(
        JsonSchemaValidator.checkSchemaItself({
          'type': 'object',
          'properties': 'oops',
        }),
        contains('properties 必须是对象'),
      );
      expect(
        JsonSchemaValidator.checkSchemaItself({
          'type': 'object',
          'required': 'name',
        }),
        contains('required 必须是数组'),
      );
    });
  });

  group('F4 数据校验', () {
    final schema = {
      'type': 'object',
      'properties': {
        'title': {'type': 'string', 'maxLength': 8},
        'count': {'type': 'integer', 'minimum': 1, 'maximum': 10},
        'tags': {
          'type': 'array',
          'items': {'type': 'string'},
        },
        'level': {'type': 'string', 'enum': ['low', 'high']},
      },
      'required': ['title'],
      'additionalProperties': false,
    };

    test('合法数据零违规', () {
      expect(
        JsonSchemaValidator.validate(schema, {
          'title': '标题',
          'count': 3,
          'tags': ['a', 'b'],
          'level': 'low',
        }),
        isEmpty,
      );
    });

    test('缺少必填字段明确报告', () {
      final out = JsonSchemaValidator.validate(schema, {'count': 1});
      expect(out, hasLength(1));
      expect(out.single, contains('缺少必填字段：title'));
    });

    test('越界字段（maxLength 超限）明确报告', () {
      final out = JsonSchemaValidator.validate(schema, {'title': '一二三四五六七八九'});
      expect(out, hasLength(1));
      expect(out.single, contains('长度不得超过 8'));
      expect(out.single, contains('越界字段'));
    });

    test('未声明字段（additionalProperties=false）明确报告', () {
      final out = JsonSchemaValidator.validate(schema, {
        'title': 't',
        'extra': 1,
      });
      expect(out, hasLength(1));
      expect(out.single, contains('含未声明字段（越界字段）：extra'));
    });

    test('数值越界（minimum/maximum）明确报告', () {
      expect(
        JsonSchemaValidator.validate(schema, {'title': 't', 'count': 0}).single,
        contains('不得小于 1'),
      );
      expect(
        JsonSchemaValidator.validate(schema, {'title': 't', 'count': 11}).single,
        contains('不得大于 10'),
      );
    });

    test('枚举外取值明确报告', () {
      final out = JsonSchemaValidator.validate(schema, {'title': 't', 'level': 'mid'});
      expect(out, hasLength(1));
      expect(out.single, contains('取值应为'));
    });

    test('数组元素类型不符逐项报告', () {
      final out = JsonSchemaValidator.validate(schema, {
        'title': 't',
        'tags': ['ok', 42],
      });
      expect(out, hasLength(1));
      expect(out.single, contains('tags[1] 类型应为 string'));
    });

    test('类型不符时分枝中止，不连锁误报', () {
      final out = JsonSchemaValidator.validate(schema, {
        'title': 42,
        'count': 'x',
      });
      // title 类型错（1 条）+ count 类型错（1 条），不再下钻连锁。
      expect(out, hasLength(2));
      expect(out[0], contains('title 类型应为 string'));
      expect(out[1], contains('count 类型应为 integer'));
    });

    test('未声明的关键字放行（不误杀）', () {
      final loose = {
        'type': 'object',
        'properties': {
          'n': {'type': 'integer', 'description': '任意正整数', 'format': 'int'},
        },
      };
      expect(JsonSchemaValidator.validate(loose, {'n': 999}), isEmpty);
    });

    test('嵌套数据超 8 层拒绝（防病态数据，深 schema 直调 validate 触发）', () {
      // schema 与数据同步深嵌套：沿 schema 下钻到第 9 层即触发深度护栏。
      dynamic schema = {'type': 'string'};
      for (var i = 0; i < 10; i++) {
        schema = {
          'type': 'array',
          'items': schema,
        };
      }
      dynamic data = 'leaf';
      for (var i = 0; i < 10; i++) {
        data = [data];
      }
      final out = JsonSchemaValidator.validate(schema, data);
      expect(out.any((e) => e.contains('嵌套超过 8 层')), isTrue);
    });

    test('schema 未声明下层约束时放行（不误杀深层数据）', () {
      final shallow = {'type': 'array', 'items': {'type': 'array'}};
      dynamic data = 'leaf';
      for (var i = 0; i < 9; i++) {
        data = [data];
      }
      expect(JsonSchemaValidator.validate(shallow, data), isEmpty);
    });

    test('违规上限 50 条提前收敛', () {
      final many = <String, dynamic>{};
      for (var i = 0; i < 80; i++) {
        many['k$i'] = 'x' * 20;
      }
      final s = {
        'type': 'object',
        'properties': {
          for (var i = 0; i < 80; i++) 'k$i': {'type': 'string', 'maxLength': 1},
        },
      };
      final out = JsonSchemaValidator.validate(s, many);
      expect(out.length, 50, reason: '违规列表必须有界，防拖死调用链');
    });
  });
}