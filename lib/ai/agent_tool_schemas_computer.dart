part of 'agent_tool_schemas.dart';

/// computer-use 与模式切换（screenshot/click/move/drag/scroll/press/type/open/key/wait/switch_mode）
List<Map<String, dynamic>> _schemaGroupComputer() => [
      {
        'type': 'function',
        'function': {
          'name': 'computer_screenshot',
          'description':
              '本机截图（macOS screencapture / Linux需gnome-screenshot或import或scrot / Windows PowerShell），落盘 tmp/myide-computer-shots（20张轮转）。截图按最长边1366/总像素≤1.15MP/JPEG70 缩放后作为图片附件回传给视觉模型（非视觉模型仅返回路径文本）；与上一张画面相同时不重复附图。可选 region 区域截图（x/y/width/height 四者须同时给；口径同点击的 coordinate_space，默认 0-1000 归一化）。需要审批（approveComputer，默认 ask）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'x': {'type': 'integer'},
              'y': {'type': 'integer'},
              'width': {'type': 'integer'},
              'height': {'type': 'integer'},
              'coordinate_space': {
                'type': 'string',
                'enum': ['normalized', 'pixels'],
                'description': 'region 坐标口径：normalized（默认，0-1000 按分辨率换算）或 pixels（屏幕像素 0~10000）',
              },
            },
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'computer_click',
          'description': '本机鼠标点击。x/y 坐标默认按 0-1000 归一化换算（coordinate_space 缺省=normalized）；coordinate_space="pixels" 时 x/y 直接按屏幕像素（0~10000）执行，避免 ≤1000 的像素值被归一化错移。button=left/right/middle，times=1/2/3 单击/双击/三击。需要审批（approveComputer，默认 ask）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'x': {'type': 'integer'},
              'y': {'type': 'integer'},
              'coordinate_space': {
                'type': 'string',
                'enum': ['normalized', 'pixels'],
                'description': '坐标口径：normalized（默认，0-1000 按分辨率换算）或 pixels（屏幕像素 0~10000）',
              },
              'button': {'type': 'string'},
              'times': {'type': 'integer'},
            },
            'required': ['x', 'y'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'computer_move',
          'description': '本机鼠标移动到 x/y。坐标默认 0-1000 归一化换算；coordinate_space="pixels" 时按屏幕像素直接执行。需要审批（approveComputer，默认 ask）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'x': {'type': 'integer'},
              'y': {'type': 'integer'},
              'coordinate_space': {
                'type': 'string',
                'enum': ['normalized', 'pixels'],
                'description': '坐标口径：normalized（默认，0-1000 按分辨率换算）或 pixels（屏幕像素 0~10000）',
              },
            },
            'required': ['x', 'y'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'computer_drag',
          'description': '本机鼠标拖拽 (x1,y1)→(x2,y2)。坐标默认 0-1000 归一化换算；coordinate_space="pixels" 时按屏幕像素直接执行。需要审批（approveComputer，默认 ask）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'x1': {'type': 'integer'},
              'y1': {'type': 'integer'},
              'x2': {'type': 'integer'},
              'y2': {'type': 'integer'},
              'coordinate_space': {
                'type': 'string',
                'enum': ['normalized', 'pixels'],
                'description': '坐标口径：normalized（默认，0-1000 按分辨率换算）或 pixels（屏幕像素 0~10000）',
              },
            },
            'required': ['x1', 'y1', 'x2', 'y2'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'computer_scroll',
          'description': '本机滚轮。direction=up/down/left/right（macOS 仅支持纵向），amount=1~20 默认3；x/y 可选指定位置——滚动前先把鼠标移到该点（口径同 click 的 coordinate_space）。需要审批（approveComputer，默认 ask）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'direction': {'type': 'string'},
              'amount': {'type': 'integer'},
              'x': {'type': 'integer'},
              'y': {'type': 'integer'},
              'coordinate_space': {
                'type': 'string',
                'enum': ['normalized', 'pixels'],
                'description': '坐标口径：normalized（默认，0-1000 按分辨率换算）或 pixels（屏幕像素 0~10000）',
              },
            },
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'computer_press',
          'description': '本机按键（Enter/Escape/Tab/F5 等，≤64字符）。需要审批（approveComputer，默认 ask）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'key': {'type': 'string'},
            },
            'required': ['key'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'computer_type',
          'description': '本机键入文本（1~4000字符，macOS经剪贴板中转，粘贴前备份原文本、粘贴后尽力恢复；图片/文件剪贴板不承诺恢复）。需要审批（approveComputer，默认 ask）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'text': {'type': 'string'},
            },
            'required': ['text'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'computer_open',
          'description': '本机打开路径或 http(s) URL（open/xdg-open/start）。需要审批（approveComputer，默认 ask）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'target': {'type': 'string'},
            },
            'required': ['target'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'computer_key',
          'description': '本机组合键/修饰键按住释放分离。keys 支持组合（ctrl+shift+a；修饰键 cmd/ctrl/alt/shift/fn）；action=tap（默认，触发组合键）/down（按住不释放）/up（释放）/hold（按住 holdMs 毫秒后释放）。用于 ctrl+click 多选、shift+click 连选、长按菜单。需要审批（approveComputer，默认 ask）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'keys': {'type': 'string'},
              'action': {'type': 'string'},
              'holdMs': {'type': 'integer'},
            },
            'required': ['keys'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'computer_wait',
          'description': '本机操作后等待渲染落定（100~30000ms，默认 1000）——SPA 懒加载/动画期间替代盲截图猜时机，等待后自动回传截图。until_app 可选：等到指定应用成为前台即提前返回（仅 macOS，此时 ms 为总超时、默认 10000，超时明确失败；其他平台退化为纯等待）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'ms': {'type': 'integer'},
              'until_app': {
                'type': 'string',
                'description': '等待目标应用成为前台的应用名（如 "Safari"），仅 macOS',
              },
            },
          },
        },
      },
      {
        // 第8轮-B1：批量动作（参考 dsh-computer-use computer_batch）——
        // "点输入框→输入→回车"一次调用完成，结尾只回传一张稳定截图。
        'type': 'function',
        'function': {
          'name': 'computer_batch',
          'description': '批量执行多个电脑操控子动作（1~10个）：actions=[{name, args}]，name 限 computer_click/move/drag/scroll/press/type/key/wait/open（禁 screenshot/batch 嵌套）。顺序执行遇错即停（返回已完成步数与失败原因）；中间不截图，结尾统一回传一张稳定截图（finish="none" 可关闭）。按非 wait 子动作数计入每轮20次上限。需要审批（approveComputer，默认 ask）。',
          'parameters': {
            'type': 'object',
            'properties': {
              'actions': {
                'type': 'array',
                'items': {
                  'type': 'object',
                  'properties': {
                    'name': {'type': 'string'},
                    'args': {'type': 'object'},
                  },
                  'required': ['name'],
                },
              },
              'finish': {
                'type': 'string',
                'enum': ['screenshot', 'none'],
                'description': '结尾是否回传稳定截图，默认 screenshot',
              },
            },
            'required': ['actions'],
          },
        },
      },
      {
        // T37：模型自主切换模式（对标 Cline switch_mode / Roo Code mode switch）。
        // 仅 agent↔plan 互切，禁止自行进 chat；切换事件落 app.log。
        'type': 'function',
        'function': {
          'name': 'switch_mode',
          'description':
              '在本轮内切换 Agent 模式。plan→agent：只读调研结论已足够、需要写文件或执行命令时用；'
              'agent→plan：改动风险升高、想先只读核对现状时用。'
              '不支持切到 chat。切换后同轮后续工具按新模式门禁生效。',
          'parameters': {
            'type': 'object',
            'properties': {
              'mode': {
                'type': 'string',
                'enum': ['agent', 'plan'],
                'description': '目标模式',
              },
              'reason': {
                'type': 'string',
                'description': '切换原因（≤200 字，落审计日志）',
              },
            },
            'required': ['mode'],
          },
        },
      },
    ];
