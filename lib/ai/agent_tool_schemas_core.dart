part of 'agent_tool_schemas.dart';

/// 只读与核心工具（读文件/检索/git/提问/子 Agent 派生）
List<Map<String, dynamic>> _schemaGroupCore() => [
  {
    'type': 'function',
    'function': {
      'name': 'read_file',
      'description':
          '读取文件内容。工作区内用相对路径；用户附件若给出相对路径可直接读。工作区外用绝对路径（按读取档位：默认 auto 直接读，ask 才弹窗；密钥/凭据与 .my_ide 状态库恒拒，改落点别重试同一路径）。支持直接读取文档格式 pdf/docx/xlsx/pptx（自动抽取纯文本，无需额外工具）。默认一次返回最多 2000 行，且单次输出另有约 40000 字符上限（防止一次读爆上下文）；返回头写明「共 N 行，显示 a-b」，被上限截断时会给出「用 offset=… 续读」，文件更长时按该行号续读即可，不需要也不要改用 cat 之类命令跑 shell。传 anchor（0-based 行号）时按缩进锚定返回包含该行的整个函数/类块，适合查看栈追踪对应的完整实现（Markdown/纯文本等无缩进文件会自动退化成该行附近的窗口）。anchor 与 offset 同时传时以 offset 为准（按行续读时不要带 anchor）；同会话重复读取未变化文件会返回"未变化"短标记（省 token）；上下文被压缩后看不到上次内容时传 refresh=true 重新获取全文。',
      'parameters': {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'limit': {
            'type': 'integer',
            'description': '本次最多返回多少行，默认 2000（上限 2000）。',
          },
          'offset': {
            'type': 'integer',
            'description': '从第几行开始（0-based），配合 limit 续读大文件。',
          },
          'anchor': {
            'type': 'integer',
            'description':
                '0-based 行号，按缩进锚定返回包含该行的整个函数/类块。与 offset 同传时以 offset 为准（续读时不要带 anchor）。',
          },
          'refresh': {
            'type': 'boolean',
            'description': 'true=跳过未变化去重缓存，强制返回全文（上次读取内容被上下文压缩丢弃后使用）',
          },
        },
        'required': ['path'],
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'list_files',
      'description':
          '列出目录内容。工作区内用相对路径（默认根目录）；用户附件文件夹可用其路径。'
          '区外绝对路径按读取档位（默认 auto 直接读）；目录条目过多时会截断并在回执里说明。',
      'parameters': {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
        },
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'search_text',
      'description':
          '全文搜索（走 isolate，不卡 UI）。query 为关键词/正则；'
          'include 按后缀或 glob 过滤如 .dart；regex=true 用正则；'
          'caseSensitive/wholeWord 可选；contextLines 返回上下 N 行；maxResults 上限；'
          'excludeDirs 按目录名/相对路径排除如 ["build", "test/fixtures"]。'
          'contextLines 最多 5（超出按 5 处理）；maxResults 默认 50、上限 200，'
          '命中达上限时回执会注明「已达上限 N 条」。',
      'parameters': {
        'type': 'object',
        'properties': {
          'query': {'type': 'string'},
          'path': {'type': 'string'},
          'include': {'type': 'string'},
          'regex': {'type': 'boolean'},
          'caseSensitive': {'type': 'boolean'},
          'wholeWord': {'type': 'boolean'},
          'contextLines': {'type': 'integer'},
          'maxResults': {'type': 'integer'},
          'excludeDirs': {
            'type': 'array',
            'items': {'type': 'string'},
          },
        },
        'required': ['query'],
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'git_status',
      'description': '读取工作区本地 Git 状态，返回结构化的文件级变更与摘要。不执行写操作、不访问远程。',
      'parameters': {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'includeUntracked': {'type': 'boolean'},
        },
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'git_diff',
      'description': '读取工作区本地 Git diff，返回文件级与 hunk 级结构化变更。不执行写操作、不访问远程。',
      'parameters': {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'staged': {'type': 'boolean'},
          'contextLines': {'type': 'integer'},
        },
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'git_preflight',
      'description':
          '只读执行本地 Git 提交前检查，返回结构化统计、风险/敏感文件和提交信息建议。不会执行 commit 或 push。',
      'parameters': {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'staged': {'type': 'boolean'},
        },
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'git_blame',
      'description': '只读执行本地 git blame，返回指定文件行区间的变更归因。不执行写操作、不访问远程。',
      'parameters': {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'startLine': {'type': 'integer'},
          'lineCount': {'type': 'integer'},
        },
        'required': ['path'],
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'ask_question',
      'description':
          '向用户提问以澄清需求。question 为问题，options 为候选答案列表。'
          '同一问题（含选项）60 秒内重复会直接复用上次回答、不再弹窗；'
          '本轮最多 5 次（与 request_manual_command 共用额度），超限直接拒绝，'
          '此时请基于已有信息继续而不要换措辞反复问。',
      'parameters': {
        'type': 'object',
        'properties': {
          'question': {'type': 'string'},
          'options': {
            'type': 'array',
            'items': {'type': 'string'},
          },
        },
        'required': ['question'],
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'request_manual_command',
      'description':
          '请求用户在他自己的终端里手动执行一条命令，等用户执行完回报结果后你再继续对话。'
          '仅用于你无法亲自执行的场景：需要用户本机登录态/硬件/外网身份/GUI 授权，或命令被沙箱策略拦截需要用户手动走替代路径。'
          'command 为Shell命令；reason 说明为何需要用户手动执行；expected 为期望用户回报的结果说明（可选）。'
          'UI 会渲染接管卡（命令一行 + 已完成/执行失败/跳过三钮），用户点击后结果作为工具返回值回到你这里；用户超时未处理你也会收到可继续的提示，不要反复请求同一条命令。',
      'parameters': {
        'type': 'object',
        'properties': {
          'command': {'type': 'string', 'description': '需要用户手动执行的Shell命令'},
          'reason': {
            'type': 'string',
            'description': '为何需要用户手动执行（如：需要你的 GitHub 登录态）',
          },
          'expected': {
            'type': 'string',
            'description': '期望用户回报的结果说明（如：返回仓库列表 JSON）',
          },
        },
        'required': ['command'],
      },
    },
  },
  {
    'type': 'function',
    'function': {
      'name': 'spawn_subagent',
      'description':
          '派生子 Agent 处理独立子任务。task 为任务描述，files 为相关文件，todos 为可选子任务清单（仅进子代理上下文声明，不做执行语义）。'
          'mode 可选 research（默认，只读调研返摘要）/plan（只出方案不落 diff，主循环审后执行）/architect（只做规划产出分步执行方案，写入由主循环审批执行）'
          '/write（写档：文件写工具放行，每笔写盘经父循环守卫链——按审批档位处理，'
          '默认 auto 直接写、ask 才弹窗；派生本身恒走委派级审批）。'
          'model 可选：子 Agent 使用的模型 id（须为设置中已启用模型的 id），适合给机械子任务配弱模型、给关键调研配强模型；未传沿用当前模型。'
          'role 可选：子 Agent 角色模板名（工作区 .my_ide/agents/<role>.md）。命中模板即以模板的角色系统提示附加段+工具白名单派生，'
          '模板未命中则本工具返回可用角色清单；模板 tools 白名单与当前 Skill 约束求交生效。'
          'research/plan/architect 档只读、不写文件；write 档下白名单里的写工具可用，'
          '每笔写盘仍经父循环守卫链（默认 auto 直接写、ask 才弹窗），写结果由子 Agent 回传摘要。'
          '编排建议（orchestrator）：大型多文件任务先拆成相互独立、文件集不相交的子任务，'
          '一批并行派发、每个子任务只回传变更摘要（不要回传全文）；子任务失败时单独重派该子任务，不影响已成功的兄弟任务；'
          '全部完成后由你在主会话汇总并统一验证。'
          '并行约束：同一批次的多个 spawn_subagent 会并发执行；research 档只读、write 档可写，'
          '两者都与主循环共享同一工作区（不做 worktree 隔离）：不要让多个子任务同时依赖同一文件的实时写入结果，'
          '也不要让子任务假设其它并发子任务的输出已落盘；写文件一律由主循环串行执行。'
          '隔离说明：与 Claude Code worktree 隔离模式不同，本项目子 Agent 不做工作区隔离/分支隔离，'
          '仅靠只读约束避免 last-writer-wins 覆盖竞争，切勿用于并行写不同文件后人工合并的场景。',
      'parameters': {
        'type': 'object',
        'properties': {
          'task': {'type': 'string'},
          'files': {
            'type': 'array',
            'items': {'type': 'string'},
          },
          'todos': {
            'type': 'array',
            'items': {'type': 'string'},
          },
          // R8-S1：mode 参数透出——此前文档写可选research/plan，
          // parameters 无 mode，模型传 mode 被 args 校验丢弃，plan 恒走 research。
          // B9：枚举补 architect——与实现一致（args 校验与 Registry
          // spawn case 均支持 mode='architect'，仅做规划不落 diff）。
          // B1：枚举补 write——写档子 Agent：文件写工具放行，每笔写盘
          // 走父循环审批链逐次放行（派生本身恒走委派级审批）。
          'mode': {
            'type': 'string',
            'enum': ['research', 'plan', 'architect', 'write'],
          },
          // E5-MODEL：子任务可指定模型（弱/强模型），Runner 侧按已启用模型解析。
          'model': {
            'type': 'string',
            'description': '子 Agent 模型 id（须为设置中已启用模型），未传沿用当前模型',
          },
          // G-R2-9：角色模板名（.my_ide/agents/<role>.md）。命中即以模板
          // 提示+工具白名单派生；未命中返回可用角色清单。
          'role': {
            'type': 'string',
            'description':
                '子 Agent 角色模板名（工作区 .my_ide/agents/ 下的 *.md），未命中时返回可用角色清单',
          },
          // T36：异步派生——传 async=true 立即返回 spawnId 不阻塞主流，
          // 后续用 poll_task 按 id 取回结果。对标 Claude Code 后台子 Agent。
          'async': {
            'type': 'boolean',
            'description':
                'true=异步派生：立即返回 spawnId，主流继续执行；结果用 poll_task 按 id 取回',
          },
          // B1-2（Claude Code fork 模式，来源见任务清单 B 组）：继承父
          // 会话近期对话摘要——子 Agent 默认只看 task/files；需要父轮
          // 上下文时传 true，前导附加有界摘要（UNTRUSTED 围栏内只读参考）。
          'inherit_context': {
            'type': 'boolean',
            'description':
                'true=子 Agent 任务前导附加父会话近期对话有界摘要（默认 false：子 Agent 仅看 task/files）',
          },
        },
        'required': ['task'],
      },
    },
  },
];
