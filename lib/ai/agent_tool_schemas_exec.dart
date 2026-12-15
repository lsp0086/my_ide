part of 'agent_tool_schemas.dart';

/// 执行与扩展类工具（命令/轮询/skill/MCP/目录拷贝权限/媒体/终端）
List<Map<String, dynamic>> _schemaGroupExec() => [
      {
        'type': 'function',
        'function': {
          'name': 'run_command',
          'description':
              '在工作区执行 shell 命令。白名单只读命令自动放行，其余弹窗确认，高危直接拒绝。'
              'background=true（或 run_in_background 别名）时后台运行并返回任务 id'
              '（长任务如 flutter run/build 用它），'
              '再用 poll_task 查输出/等待/结束；任务完成会在下一轮自动送达通知。',
          'parameters': {
            'type': 'object',
            'properties': {
              'command': {'type': 'string'},
              'timeout': {'type': 'integer'},
              'background': {'type': 'boolean'},
              'run_in_background': {'type': 'boolean'},
            },
            'required': ['command'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'poll_task',
      'description':
          '轮询后台任务输出。taskId 为 run_command background 返回的 id，或 spawn_subagent 传 async=true 时返回的异步子 Agent spawnId；'
          'tail 行数可选；wait=true 时阻塞等待任务结束（最多 waitSeconds 秒，默认 30）后返回；'
          'kill=true 时结束任务；'
          'resume=true 且 taskId 为子 Agent spawnId 时，取回该子 Agent 已落盘的续跑上下文'
          '（结果已被消费/被驱逐/进程重启后仍可用，只读盘不重新派生、不重复计 token）。只读，无需审批。',
      'parameters': {
        'type': 'object',
        'properties': {
              'taskId': {'type': 'string'},
              'tail': {'type': 'integer'},
          'wait': {'type': 'boolean'},
          'waitSeconds': {'type': 'integer'},
          'kill': {'type': 'boolean'},
          'resume': {'type': 'boolean'},
        },
        'required': ['taskId'],
      },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'load_skill',
          'description':
              '加载某个 Agent Skill 的完整说明（SKILL.md 正文与附属文件列表）。'
              '仅当任务与某 skill 的 description 明显相关，或用户用 /skill-name 点名时再调用。'
              '参数 name 为 skill 名称。',
          'parameters': {
            'type': 'object',
            'properties': {
              'name': {
                'type': 'string',
                'description': 'skill 名称（与目录名 / frontmatter name 一致）',
              },
            },
            'required': ['name'],
          },
        },
      },
      {
        // B5：本地 skill 评测（离线、零 token，只读档归类）。
        'type': 'function',
        'function': {
          'name': 'run_evals',
          'description':
              '本地运行 skill 评测用例（离线、零 token）。读取工作区 '
              '.my_ide/evals/<skill>/ 下的 YAML/JSON 用例（input + expect '
              '断言，支持 contains/not_contains/equals/regex/tools_used_any/'
              'max_rounds），以渲染后的 skill prompt 为评测对象逐用例打分，'
              '输出 PASS/FAIL 与失败 diff 摘要及分数（与上次相比 ±N，'
              '通过数原子存档 .my_ide/evals/<skill>.last_results.json）。'
              '解析失败/执行异常的用例计入 FAIL 不中断。只读，无需审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'skill': {
                'type': 'string',
                'description': 'skill 名称（对应 .my_ide/evals/<skill>/ 用例目录）',
              },
            },
            'required': ['skill'],
          },
        },
      },
      {
        // B4：Goal mode 长目标自驱循环入口（只读编排档：本工具自身不落盘
        // 不执行命令，每轮 Agent 回合与验证命令仍走既有审批链）。
        'type': 'function',
        'function': {
          'name': 'set_goal',
          'description':
              '设定长目标进入 Goal mode 自驱循环（Codex goal-mode 本地化口径）。'
              '每轮结束后自动执行 verify_command（exit 0 视为达成并停止），'
              '未通过则把验证失败输出回灌为下一轮输入继续推进，'
              '直到达成 / 最大轮数熔断 / token 预算熔断 / 用户取消，结束后返回进度报告。'
              '适合「让某个测试变绿」「修复某个报错」等可用命令客观验证的目标。'
              '只读编排：本工具自身不写文件不执行命令，每轮执行与验证命令照常走审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'goal': {
                'type': 'string',
                'description': '要达成的目标（如"让 foo_test 测试变绿"）',
              },
              'verify_command': {
                'type': 'string',
                'description':
                    '验证命令：每轮结束自动执行，exit 0 即达成（如 "flutter test test/foo_test.dart"）',
              },
              'max_rounds': {
                'type': 'integer',
                'description': '最大自驱轮数（默认 5，达上限熔断停机）',
              },
              'token_budget': {
                'type': 'integer',
                'description': '循环累计 token 预算（默认 200000，超出熔断停机不再开新轮）',
              },
            },
            'required': ['goal', 'verify_command'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'mcp_list_resources',
          'description':
              '列出已连接 MCP 服务器的 resources（serverId -> uri 列表）。只读，无需审批。',
          'parameters': {'type': 'object', 'properties': {}},
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'mcp_read_resource',
          'description': '读取指定 MCP 服务器的 resource 文本。参数 serverId、uri。只读，无需审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'serverId': {'type': 'string'},
              'uri': {'type': 'string'},
            },
            'required': ['serverId', 'uri'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'mcp_list_prompts',
          'description': '列出已连接 MCP 服务器的 prompts（serverId -> 名称列表）。只读，无需审批。',
          'parameters': {'type': 'object', 'properties': {}},
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'mcp_get_prompt',
          // C4：带参 prompt 补齐 arguments（JSON 对象），无参可不传。
          'description': '取指定 MCP 服务器 prompt 展开后的文本。参数 serverId、name，带参 prompt 可传 arguments 对象。只读，无需审批。',
          'parameters': {
            'type': 'object',
            'properties': {
              'serverId': {'type': 'string'},
              'name': {'type': 'string'},
              'arguments': {'type': 'object'},
            },
            'required': ['serverId', 'name'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'mcp_output_read',
          // A2：MCP 超长输出分页续读注册——此前截断注记指引
          // "mcp_read_output" 但该名无 dispatch/schema，续读死路；
          // 真执行体是只读直达分支的 mcp_output_read（H8，参数与
          // McpManager.readMcpOutputPage 一致）。
          'description':
              '分页续读被截断的 MCP 超长输出全文（本地 artifact 只读，无审批）。path 传截断输出注记中的 artifact 相对路径；offset 为起始字符偏移（默认 0）；limit 为单页字符数（默认 20000，上限 65536）。每页输出尾部附下一页 offset 提示，按提示递进即可读完全文。',
          'parameters': {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': 'artifact 相对路径（见截断输出中的 [artifact] 注记）',
              },
              'offset': {
                'type': 'integer',
                'description': '起始字符偏移（默认 0，越界钳制为空页）',
              },
              'limit': {
                'type': 'integer',
                'description': '单页字符数（默认 20000，上限 65536）',
              },
            },
            'required': ['path'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'make_dir',
          'description': '新建目录（含父级递归）。path 为相对路径。执行前会弹窗请用户确认。',
          'parameters': {
            'type': 'object',
            'properties': {
              'path': {'type': 'string'},
            },
            'required': ['path'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'copy_file',
          'description':
              '复制文件。from 为源相对路径，to 为目标相对路径（可跨目录）。同名目标直接拒绝，不覆盖。执行前会弹窗请用户确认。',
          'parameters': {
            'type': 'object',
            'properties': {
              'from': {'type': 'string'},
              'to': {'type': 'string'},
            },
            'required': ['from', 'to'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'set_executable',
          'description': '给文件置可执行位。path 为相对路径。执行前会弹窗请用户确认。',
          'parameters': {
            'type': 'object',
            'properties': {
              'path': {'type': 'string'},
            },
            'required': ['path'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'read_media',
          'description':
              '媒体/文档转文本：图片返回尺寸+大小+base64长度；pdf/docx/xlsx/pptx 抽取纯文本（有界）；其它二进制给 file 判定。path 为相对路径。只读。',
          'parameters': {
            'type': 'object',
            'properties': {
              'path': {'type': 'string'},
            },
            'required': ['path'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'terminal_create',
          'description': '创建常驻交互终端会话，返回 sessionId。Agent 模式可用，Plan 禁用。',
          'parameters': {'type': 'object', 'properties': {}},
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'terminal_write',
          'description':
              '向常驻终端写入 stdin（命令+回车）。sessionId 为 terminal_create 返回的 id；cols/rows 可选调整尺寸。',
          'parameters': {
            'type': 'object',
            'properties': {
              'sessionId': {'type': 'string'},
              'input': {'type': 'string'},
              'cols': {'type': 'integer'},
              'rows': {'type': 'integer'},
            },
            'required': ['sessionId', 'input'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'terminal_poll',
          'description': '轮询常驻终端增量输出。sessionId 必填，tail 可选。只读。',
          'parameters': {
            'type': 'object',
            'properties': {
              'sessionId': {'type': 'string'},
              'tail': {'type': 'integer'},
            },
            'required': ['sessionId'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'terminal_kill',
          'description': '结束常驻终端会话。sessionId 必填。',
          'parameters': {
            'type': 'object',
            'properties': {
              'sessionId': {'type': 'string'},
            },
            'required': ['sessionId'],
          },
        },
      },
    ];
