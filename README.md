# my_ide

基于 Flutter 的轻量桌面 IDE：资源管理器、代码编辑、全文搜索、AI 助手（Chat / Agent / Plan 三模式）、自研版本管理，以及 WebDAV 配置备份。

面向本地文件夹工作流，界面参考常见编辑器的多栏布局（活动栏 / 侧栏 / 编辑区 / AI 面板），可拖拽调宽。

## 版本更新
### 1.0.9
- **子 Agent 不再"只思考不产出"**：子 Agent 用的是自建 client，此前只继承了重试次数——输出上限、首包超时、空闲超时全是默认值。高思考档模型会把默认输出预算整块花在推理上，正文与工具调用双双为空，卡片表现成「1 步 · 14s · 未产出任何内容」或「已完成但没有正文结论」。现在父循环把这三项一并发给子 Agent；真空产出时卡片会带出「思考字数 · finish 原因 · 输出上限」，能一眼分清是被长度截断还是模型就这么回。
- **版本面板不再列构建产物**：`flutter pub get` / `build` 写出的 `macos|ios/Flutter/ephemeral/…` 与 `.flutter-plugins-dependencies` 此前被快照收录，版本节点「变更文件」里冒出用户没动过的文件（回退时还会显示成被删除）。现在快照侧不收录、变更列表读取时也一并滤掉，旧节点同样立刻干净；`pubspec.lock` 是真实改动，照旧显示。
- **子 Agent 可见性**：子 Agent 卡展开后分「思考 / 输出 / 当前动作」三段显示——推理原文与正文边产生边能看到，不再只有一行「第 N 步调研中」；历史会话回看同样保留思考与输出。
- **只读活动如实记录**：工具活动摘要行展开后逐行列出本轮读了哪几个文件、搜了什么关键词（不再只给次数），并随会话落盘。
- **版本号一致**：对外自报版本（MCP 客户端标识等）此前硬编码在 `1.0.8`，升级后与实际构建脱节；改为统一取 `lib/app_version.dart` 的单一来源，并加校验（与 `pubspec.yaml` 不一致或源码里再出现写死的 `1.0.x` 时测试直接失败）。
- **Markdown 源码**：源码视图改为「纯文本 + 着色」，`**`、`__`、`*`、`~~`、`==`、`[..](..)`、`<>`、脚注与引用式定义等语法标记全部原样显示（灰色），被强调的内容照常加粗/斜体/删除线/高亮——不再出现「输入 `**1111:**` 只看到 `1111:`」的半渲染，也不会吞掉脚注、引用定义的空白与 URL。
- **跟随打开文件**：Agent（含子 Agent 转述的只读结果）读哪个文件，编辑器就以预览位打开哪个；已打开的文件不重复抢占预览位，且不抢输入焦点。
- **任务清单只存内存**：对话流里那份 AI 任务清单（todo_write）不再写进任何文件——既不落 `.my_ide/todos` 侧车文件，也不再自动改写 `my_ide_readme/任务清单.md` 的段；只在本次对话的进程内存里记录并在顶部卡片显示，重启即清空。
- **已更改文件行**：Agent 每改一个文件（写入/编辑/新建/删除/移动，含子 Agent 代改），对话流最底部就追加一行「已更改 xxx」——最新一条在最下方，只报本轮；超过 4 条时前面折成「另有 N 个文件已更改」。
- **选中一段直接丢进对话**：编辑器里选中代码后按 ⌘L（或右键「添加到对话」），输入区就多一个小标签——只写 `文件名:12–20`（宽 160，名字太长就让名字省略、行号始终可见），点它直接跳回那个文件的那一行，文件后来被删/改名时点它有提示，不会静默失败。附件/选区块一律横向一行排开，放不下就横着滚（竖向滚轮也能滚、可按住拖、常显细滚动条），不会再把输入框越顶越高。发送时按「片段：`文件` 第 N–M 行」把原文交给模型，并注明只按这段理解、别整文件重写。同文件同范围重复添加会去重提示，历史气泡里也保留这块只读 chip。
- **已更改行可展开只读差异**：点「已更改 xxx」这一行就在对话流里原地展开该文件的差异（行号 + 增删着色，Trae 那样贴在流中），再点收起；高度封顶 240，长差异在面板内滚动。差异按本轮版本快照现算，不写进会话记录，所以旧会话零迁移、文件不变大；纯只读，没有回退气泡，回退仍在历史气泡的文件卡里。
- **对话流整列可选可复制**：正文/思考/代码块/命令输出/子 Agent 输出统一由一个文字控件产出，消息列表外层一个选区容器管选区——跨消息、跨块一次拖选，⌘C 一次复制完；右键「复制」与 ⌘C/Ctrl+C 是同一条复制入口（菜单文案直接标出快捷键，复制后选区高亮不被清掉）；不在列表里的弹窗/独立气泡仍各自可选并带「复制/全选/复制全部」右键菜单。
- **退出彻底收后台子进程**：退出/关窗时同步收割 agent 命令、终端常驻 shell、浏览器 Chrome、MCP server、LSP server、防休眠 caffeinate——不再出现「IDE 已退出、后台还挂着 node/chrome」的残留。
- **Agent 限额全部可调**：设置 → Agent 新增「子 Agent 预算」（含「无限」档）、「子 Agent 时长上限」、「每轮子 Agent 名额」（默认 3）、「电脑操控每轮上限」（默认 20）；此前这几项是硬编码常量，撞上限只能拆任务或改代码，且报错文案只让你「调高预算」却找不到入口——现在提示直接指向对应设置项，不限档下不截断输出、不占轮预算。
- **供应商卡头、模型行整行可点**：设置 → 供应商里展开/收起不再只认右侧那个小按钮——点卡头任意处（名字、图标、空白、收起态摘要行）、点模型行任意处（模型名、能力标签、「对外/隐藏」）都能开合。卡头名字在卡头只做展示，改名入口挪到展开后的第一行；勾选框与行尾「参数/删除」仍是各自热区，不会被整行抢走。
- **标签条可滚可拖**：编辑器标签太多被裁切时，标签条支持鼠标滚轮（竖向滚动自动转横向）、按住拖动，并常显细滚动条。
- **对话中断可查可调**：模型首包（连接+响应头）等待此前硬编码 15s，推理模型在长上下文下首个字节常在 15s 之后，于是每次请求都被本地判超时并重试，观感就是「对话老是中断」；现改为默认 60s，设置 → Agent 新增「模型首包超时」（5–600s，供应商连通性预检同源）。首包/空闲超时造成的中断会在 `app.log` 留一条脱敏记录，气泡里的失败文案也直接写清该调哪个设置项。
- **续聊不再"读错自己"**：跨轮历史里的工具调用此前回放成 `{"args": "<人类可读摘要>"}`——和真实工具参数不同构，模型会把错的调用约定当事实（重复做已做过的工具、参数写错、答偏）。现在按真实入参回放；旧会话没有结构化入参就降级成文本轨迹，不再臆造参数；失败结果带「失败」标记，不再让模型把失败调用当成功。
- **首字节不再抢判超时**：此前连"响应头已到、模型还在思考"的等待也按 45s 两包间隔计时，推理模型首 token 常晚于 45s，于是被判超时→重试→再超时。现在首个字节按「模型首包超时」等，到齐后回到两包间隔口径。
- **Anthropic 协议不再中途 400**：历史窗口按预算裁剪后首条可能是 assistant，Anthropic 硬要求首条 user，此前会整轮失败；现在自动补一条 user 占位，历史与工具配对一条不丢。
- **不再"跑到一半悄悄断了"**：网关不发终止标记（无 `[DONE]`/`message_stop`）时，一轮里只有第一次能自愈续写，第二次就直接收尾且不落失败气泡。现改为每步都能自愈一次（整轮上限 4 次），长轮不会走到一半被掐断。
- **多条排队追问按条目回应**：一轮跑的时候连发几条追问，此前合并成一段无分界的文本，模型常只回应最后一条；现在合并时保留 `（1）…（2）…` 编号。
- **大文件写入不再"写一半停住"**：主对话路径此前从不发输出上限，OpenAI 兼容网关多半按默认 4096 截断，`write_file` 整段内容超限即被 `finish_reason=length` 掐断，自动"简洁重试"三次照样截断，观感就是话说一半没了。现新增 设置 → Agent →「模型输出上限」（0 = 不设置即按服务端默认，最大 32768），按协议透传（chat：`max_tokens` / responses：`max_output_tokens` / anthropic：`max_tokens`，MCP 有界补全仍只收小不放大）；三次简洁重试仍被截断时，气泡尾部会明确说明被长度上限截断、可调该项或拆多步。
- **续聊一定带上"当前这一问"**：历史按 token 预算裁剪时此前无条件先保 8 条，这 8 条自身超预算时总量直接冲破窗口（网关 400 或模型只记得中段，表现为答非所问）；现在预算优先、保底只留最近 2 条（含当前提问）。
- **不会忘掉本轮开头做过什么**：工具轨迹超过 40 条时此前从最旧开始丢，恰好丢的是"读规则、定方案"的那几步，模型下一轮会以为没做过而重做一遍；现在按保头（前 6 条）+ 保尾淘汰中间最旧。
- **续聊能看到自己每步的判断依据**：跨轮回放此前只回放工具调用与结果，模型每步说的话（正文）不进历史；现在每步正文随轨迹落盘，回放成 `assistant.tool_calls.content`（同一步只挂一次，旧会话无该字段照旧）。
- **上下文压缩估算不再漏掉 Skill 正文**：探针此前不计"自动加载的 Skill"那一大块 system 消息（动辄上万 token），压缩判定系统性偏晚、中途直接撞上下文上限；现在探针与真实请求逐块同形（Skill 块同序计入，压缩后才会出现的重读块/折叠地图按保守值预留）。

### 1.0.8
- **Agent 稳定性**：模型重试、流式中断和失败原因在对话进度中直接可见，修复流式中断自动重试时已显示的半截回复可能与重发完整内容重复拼接；长任务、排队追问、连续失败与空闲超时的状态更清晰，失败后可查看详情并重试。
- **子 Agent**：修复调研类子任务过早达到步数上限而无结果的问题，步数限制支持在设置中调整；排队、并行执行、取消和续跑状态更明确。
- **对话体验**：对话流继续对齐 Trae 风格，新增消息导航、快速回到底部、代码块复制、文件链接跳转，以及会话重命名、搜索和标签切换；一轮里连续的工具调用（命令、文件改动、只读活动）收起成一条卡片，点开在原位展开；「正在做哪一条任务」和运行进度一起贴在流式内容末尾，不再被长输出顶出视口；子 Agent 整块左缩进带竖线、读作主 Agent 之下的子产物；流式思考边产生边显示原文、点标题即可收起再展开（正文一开口才收成一行摘要）；对话流里的正文、思考、命令输出、子 Agent 输出等文字控件都自带选中复制（右键「复制 / 全选 / 复制全部」，⌘C 可用）；运行中也可以继续排队发送消息与图片。
- **代码补全**：增强行内补全与补全模型设置，支持 Tab 接受、按词或按行接受、Esc 丢弃，并补齐相关快捷键。
- **编辑器与标签**：新增编辑器缩放、标签快捷菜单、复制路径、在文件管理器中定位、从文件树在终端打开等操作；优化标签预览、关闭队列和快捷键切换。
- **查找与诊断**：优化快速打开、符号跳转、全局搜索和问题面板，支持按错误级别过滤、问题导航和一键修复全部诊断。
- **文档预览**：Markdown 预览提供 12 套排版皮肤（简洁/文档/书卷/强调/印刷/暖纸/终端/海洋/森林/琥珀/樱粉/霓虹，标题、表格、引用、行内码、分隔线各自成语言），支持 `==高亮==` 扩展语法（源码与预览同口径着色），增强 HTML、CSV、RTF、ODF 等内容的只读预览；无法内置预览的文件可直接交给系统应用打开。
- **版本、会话与文件**：提升版本异常恢复、大项目快照、大量历史会话加载、外部文件修改和未保存草稿恢复的稳定性，并给出更明确的导入与预览大小提示；修复会话消息（含异常中断恢复与旧版断点日志）时间被保存或加载时刻统一覆盖的问题。
- **网络与安全**：模型请求默认直连，需要时可开启系统代理；继续收紧网页抓取、重定向、私网地址、敏感文件和凭据访问保护，密钥与 WebDAV 密码的显示、粘贴和清除操作更完整。
- **窗口与终端**：优化单实例唤起、残留进程清理、窗口尺寸与全屏状态记忆，以及终端目录识别和创建失败提示。
- **界面细节**：修复编辑器选区复制错位（含右键复制整段）、诊断、多光标、行内建议等覆盖层可能错位的问题，补充文件树、命令面板、代码块、会话列表和空状态的交互反馈。

### 1.0.7
- **版本管理**：新增 **git hunk 级暂存**（逐块 stage/unstage/放弃）、**AI 改动 Working Set**（逐文件保留/回退）、**AI 编辑每步落可回退节点**（设置「AI 编辑自动快照」可关）、提交信息学习最近提交风格
- **Agent 与子 Agent**：新增**全自动审批总开关**（⌘/Ctrl+Alt+A，带风险提示、持久化）；子 Agent 超限排队、取消即清队列，结果取回后仍可按 spawnId **续跑**取回上下文（只读盘，不重复计 token）；飞书/钉钉连接器新增**发送者白名单**
- **文档阅读支持**：新增 `pdf` / `docx` / `xlsx` / `pptx` 纯文本抽取，编辑器内只读预览，Agent 可直接读取
- **文件与沙箱安全**：新增命令 denylist 与受保护文件路径；沙箱新增 **Linux Landlock 原生档**与**网络出口策略**（域名 allow/deny）；`apply_patch` 兼容 Anthropic 风格统一 diff
- **自研浏览器**：新增 **无障碍树快照**、**网络事件等待**（request/response/networkIdle 事件驱动）、**响应体读取**、**空闲模拟**、**CSP 绕过/缓存禁用/脚本禁用开关**、**屏幕方向模拟**、**触屏注入**（tap/swipe）、**窗口控制**、**性能指标与 CPU 采样**、**PDF 页眉页脚/页边距参数**、自动深色模拟、手势滚动、JS 覆盖率分析、登录态导出/恢复、堆快照对比、**批量填表**与**截图变更检测**、**元素样式读取 `browser_css`**（computed 样式摘要+盒模型）、**操作录制回放**（rrweb 事件落 `.my_ide/browser_replays`）
- **MCP/Skills**：新增 **远程 MCP OAuth 2.1+PKCE**、**超长输出分页续读**（mcp_read_output）、**技能仓库指纹自动激活**（uv.lock/package.json 等标记）、**MCP 工具图片输出落盘渲染**、**规则目录分层**（全局 `~/.my_ide`→项目→子目录三级合并 AGENTS.md，front-matter `paths:` 按改动文件过滤注入）、**SKILL.md params 参数化**（`/skill-name key=value` 注入占位符）
- **对话流UI优化** 部分参照了Trae的UI
- **稳定性**：修复流式补刷定时器跨会话误取消、审批策略读取异常直放、子 Agent 结果池驱逐静默丢结果、CDP 构建取消泄漏 Chrome 进程、MCP stdio 断开悬挂、Skill 扫描符号链接别名绕过，以及多处 UI 卸载竞态与文件有界读（TOCTOU）

### 1.0.6
- **修复已知问题**
- **手机端外网远控（新渠道）**：手机浏览器 PWA 免安装远程接入，配对码换取会话 token，一键内网穿透实现外网访问；默认关闭，写操作仍走审批
- **自研浏览器**：新增请求路由改写（`browser_route`）、登录态 Cookie 管理（`browser_cookies`）、运行时权限管理（`browser_permissions`）、设备预设/弱网模拟、只读探查与 webp 截图等；修复多项连接与页面稳定性问题
- **远程控制与多端接入**：新增飞书 / 钉钉连接器、ACP agent 端（可被 Zed/JetBrains 等客户端驱动）、webhook 事件入站、cron 定时任务与 float_chat 悬浮窗
- **computer-use**：新增双击/三击、组合键、wait、区域截图；修复坐标换算与 Retina 适配问题
- **审批与文件、密钥安全**：高危命令强制人审、安全命令可"永久允许"；沙箱新增 macOS Seatbelt 档；@url 抓取 SSRF 校验、提及内容围栏加固；密钥与日志脱敏补全
- **版本管理**：并行会话 git worktree 隔离；Redo 前复检漂移防覆盖；敏感名文件与分叉快照修复
- **上下文与会话管理**：新增"立即压缩"入口、`/review` 内置命令、Plan 模式计划落盘、运行中转向 steer、Focus Chain 待办节奏与长期记忆、post-edit 检查门禁、文件化 subagent 模板；修复取消闩锁、预算裁剪等多处问题
- **界面与交互**：主题语义色收敛、面板空态引导、超长标签截断；修复审批卡溢出、inline 补全泄漏、定时器整树重建等多处 UI 问题

### 1.0.5
- **Agent 与审批**：只读并行 + 写串行调度、审批后复检；会话/排队/规则分桶与 glob 通配、追问轮末续轮；子 Agent 按步聚合与整批超时，超时按 spawnId 精确取消；token 增量入账防双计；审批超时/拒绝/取消三口径可区分（超时可重试）；untrusted 外联及网络命令恒提级；429 按 Retry-After、5xx 指数退避；命令重定向分区；MCP 敏感兜底、日志打码、导出去 token、毒配置持久化禁用；三档沙箱 + Docker 包装（镜像可配）；hook sha256 钉死并记审计行；cron 分桶与固定频率；用量 NaN/Infinity 钳制
- **文件安全与版本**：拒链接/越界 + 乐观锁 + 提交期重读；同文件写串行；journal/manifest fail-closed、GC 不误删 live；恢复拒绝覆盖未记录改动，失败回滚按提交前字节；大文件直通 + 版本 diff 贪心防 OOM；对话图片限 5 种位图（魔数 + 8MB）；轨迹导出含子 Agent；补丁说明支持 Conventional Commits 校验；WebDAV 密码与设置写盘串行防撕裂
- **自研浏览器**：36 工具 + SSRF 校验；click/fill 走 Input 域、select/fill 统一 base64；wait_for 显式等待防 SPA 空骨架；上传/下载工作区门禁防 TOCTOU；Chrome 退出同步关 CDP；弹窗按子会话路由；控制台脱敏与敏感 query 掩码；iframe/shadow DOM 穿透查询、evaluate 超时终止；click/hover 遮挡检查；视口/UA 模拟（含触屏）；连接世代防串扰，资源释放有界
- **编辑器与诊断**：大文件窗口化；诊断 gutter 不在布局期 setState；快捷键落盘；粘贴图片先判大小；本地检查 + LSP 合并（JSON 偏移映射、行列钳制、非法 glob 回空）；终端 unset 全分隔符检出；密钥与日志脱敏补全（含审计行）

### 1.0.4
- **版本与恢复**：完善用户/AI 编辑快照、单块/单文件/整轮回退、Redo、二进制快照、Git 状态记录与损坏校验；回滚、快照和 manifest 均采用原子写与并发保护。
- **写入安全与崩溃恢复**：增加脏缓冲/mtime/后台修改冲突确认、乐观锁、补丁与链接校验、journal 中断恢复、定时落盘重试、回收站及 todos 侧车安全处理。
- **Agent、审批与子 Agent**：审批队列、取消级联、超时熔断、只读并行/写串行、预算控制、命令沙箱、终端状态复审、敏感路径保护、运行中会话锁及外部内容提级。
- **MCP、Skills 与规则**：支持 stdio/Streamable HTTP、resources/prompts、三级审批、超时限流、SKILL.md 多源发现与硬路由、路径/外链校验、子代理只读派生，以及每轮注入 `AGENTS.md`。
- **窗口、模型与上下文**：支持多窗口、项目去重锁、Finder/Dock 拖入、Responses/Azure/自定义协议、图片引用、多模态、token 统计、请求 deadline 与上下文压缩。
- **搜索、诊断与编辑器**：新增 repo map、语义搜索、LSP 定义/引用等并行只读工具；完善诊断、外部 lint、问题修复入口、大文件窗口化编辑及结构化日志。
- **发布与其他**：Windows 改用 `pwsh` 原生打包，CI 保持三端检查；补充 WebDAV 版本校验、贡献统计、UNTRUSTED_DATA 围栏、私网限制及密钥/路径安全。

### 1.0.3
- 新增 **代码完整性 / 行号正确性检查**：本地括号与引号检查，JSON 可解析校验；统一 0-based 行号与文档版本失效
- 诊断呈现最小三件套：**行号旁 gutter 标记**、**状态栏 ✕/⚠ 计数**、**问题侧栏列表**（点击跳转）
- 扩展 LSP：接收 `textDocument/publishDiagnostics`，与本地检查按来源合并
- 语言服务改为多语言按需能力（后续版本改为询问下载，不再预置进安装包）
- Dart 仍使用本机 SDK 自带 Analysis Server
- 上下文长度选择改为弹出面板，避免竖向下拉裁切

### 1.0.2
- AI 供应商新增 **API 格式切换**：默认仍为 OpenAI 兼容；可选 Anthropic（`/v1/messages` + `x-api-key`），不改动既有 OpenAI 请求路径
- Agent 参数新增 **重试轮数**（默认 5）：请求非 2xx 时静默重试，始终复用初次请求内容，全部失败后再报错
- 默认最大步数由 25 调整为 **45**

### 1.0.1
- 更新 **清除记忆**：支持清空项目记忆，以及删除对话时合并 / 清理关联差异版本
- 添加 **拖入文件** 逻辑：可将文件 / 文件夹拖入工作区导入并记版本；也可拖到对话输入区作为附件
- 更新 **精细版本管理**：支持按变更块接受 / 拒绝并合并写回；版本页仅只读浏览

## 功能概览

### 工作区与布局
- 打开 / 关闭文件夹，记住最近项目
- 活动栏：文件、搜索、问题、版本、WebDAV、统计、设置
- 亮色 / 暗色主题，中英文界面
- 支持将文件 / 文件夹拖入工作区；文件树与最近项目支持"新窗口打开"入口（多窗口）
- 单项目打开锁：跨窗口/进程防重复打开同一项目；对话进行中锁死新建与删除对话

### 编辑器
- 多标签文本编辑（`re_editor` + `re_highlight`）
- 语法高亮、保存快捷键（默认 ⌘/Ctrl+S）
- 本地完整性检查 + LSP 诊断；gutter / 状态栏 / 问题列表；问题面板每条诊断可一键"AI 修复"
- 图片预览、SVG 预览 / 源码切换
- 文档预览：`pdf` / `docx` / `xlsx` / `pptx` 抽取纯文本只读查看（>8MB、加密或纯扫描件给明确提示）
- 外部改写或 AI 写盘后自动刷新已打开文件；脏 tab 被外部改时弹冲突框（保留本地 / 载入磁盘 / 行级三向合并），不丢撤销栈
- 未挂载脏 tab 缓冲落侧车（`.my_ide/drafts/`，sha1 文件名防穿越）：切走 tab / 关窗口不丢未保存内容，下次打开自动恢复；发送前自动落侧车再记快照
- Diff 查看：版本页只读红绿行；对话入口每个变更块右下角有红色 N，可单块回退；用户手动保存的文件自动挂到最后一条对话气泡

### 搜索
- 工作区全文搜索（大小写、全词、正则）
- 点击结果直接在编辑器中打开并定位

### 符号跳转
- ⌘/Ctrl + 点击：跳转到定义
- 语言服务器按需下载（首次打开询问）；也可在设置中配置路径或手动安装
- 内置多语言符号索引兜底；在定义处可反向查看引用

### AI 助手
- 供应商协议：默认 OpenAI 兼容；可切换 Anthropic Messages；新增 OpenAI Responses（`previous_response_id` 多轮复用、内置 `web_search` / `code_interpreter`）；兼容 Azure（`api-key` 头）与自定义请求头
- 配置 Base URL / Token（Anthropic 为 x-api-key）、拉取模型、上下文长度、思考档位、模型自定义参数（表格每行一对 key/value，均非空才保存）
- **Chat**：普通对话；**Agent**：可读写工作区文件、搜索、执行命令（高危操作需审批）；`spawn_subagent` 可派生独立只读子 Agent 执行调研任务
- **自研浏览器（Agent 专属）**：无侧栏、无独立页面，只能由 Agent 经 `browser_*` 49 工具调用；`browser_open` 打开页面即在编辑器区唤起"页面标签页"（复用 headless Chrome 的 CDP `Page.startScreencast` 帧流渲染，零原生依赖），交互（点击/输入/eval/刷新/切页）全部由 Agent 执行（默认自动审核，输出标untrusted）
- 操作审批：区内写/区外写/删除/命令/浏览器/抓取/区外读/MCP 八档全局（默认除删除文件外全部自动审核）+ 逐工具·路径自动审批规则（deny 优先），审批队列串行，取消级联子 Agent 与命令；高危二次复核开关（默认关闭，开启后高危命令强制弹窗）
- 流式输出、思考内容展开、Markdown 渲染
- 多会话切换；粘贴图片（支持 vision 的模型按多模态发送，气泡缩略展示）；每轮记录耗时与终止原因
- 请求失败可按设置静默重试；上下文过长时自动压缩；对话本地 gzip 落盘，图片存 `.my_ide/chat_assets` 独立文件

### MCP 与 Skills
- **MCP**：内置 stdio / Streamable HTTP 协议，可增删配置，按工具设只读/可写/网络三级审批与开关；resources/prompts 聚合为只读 Agent 工具（输出标 untrusted，可并行）
- **Skills**：兼容开源 Agent Skills（SKILL.md），多源自动发现，启用/禁用，`/skill-name` 硬路由
- **规则**：工作区根 `AGENTS.md` 每轮注入（8K 截断，缺失回退 `CLAUDE.md`/`.cursorrules`/`.windsurfrules`首个存在者）；**模板**：composer 设置弹窗内「模板」项（不占输入行横向空间），内置 + 项目 `.my_ide/prompts/*.md`（`{{input}}` 占位）；**分叉**：从指定消息截断复制为新会话

### 统计
- 侧栏 GitHub 风格贡献热力图：按日聚合对话轮次 / token 消耗 / 文件改动 / 耗时，点击某天查看当日详情

### 版本管理（非 Git）
- 自研内容寻址快照（blob / tree / diff），记录用户编辑与 AI 改动；二进制文件也纳入快照可回滚
- 版本面板浏览历史与文件差异（只读红绿行，无气泡）
- 对话侧支持回撤轮次、单文件回退、红色 N 单块回退；超 3 个文件改动折叠 + 总览弹窗；无剩余改动时同步删除该轮对话；中断轮（用户中断/取消）的版本节点保留在链中可从版本面板恢复，不随对话回退删除
- Restore 前自动记当前状态，Redo 栈一键恢复现场；影子仓（`versions/shadow/` 第二副本，默认开启）兜底 manifest 损坏重建；版本库损坏缺 tree 即报错，不会清空工作区
- 打开项目补记关闭后漂移，运行中外部改动防抖记 `user-edit`（AI 对话中跳过）；checkpoint 附带 git 分支/commit/脏状态；git 锚点自动 commit + 高风险前 push + 大改动前 backup 分支均有开关（默认关闭）

### 设置与备份
- 主题、高亮、语言、供应商、最近项目、语言服务器路径等本地持久化
- WebDAV：登录后备份 / 恢复设置与供应商配置
- 工作区标签/活动态持久化，启动重开最近项目；macOS 支持 Finder/Dock 拖入外部打开
- 诊断：内存 500 条 + `.my_ide/logs/app.log` 轮转；本地遥测开关（默认关闭，仅落盘 `.my_ide/logs/telemetry.log`，不做远端上报）；请求/上下文 deadline、失败重试与 dirty 提示
- 跨平台 CI：push/PR 在 ubuntu/windows/macos 跑 analyze + 全量测试

## 技术栈

- Flutter / Dart 3（桌面：macOS；Windows / Linux 需在对应系统或 CI 构建）
- 主要依赖：`re_editor`、`re_highlight`、`http`、`shared_preferences`、`desktop_drop`、`clipboard`（本地 fork：`packages/clipboard`，修复 Windows MSVC C4189）、`flutter_markdown`、`crypto`

## 推荐 Flutter 版本

本地与 CI 统一使用：

| 项目 | 版本 |
| --- | --- |
| Flutter | **3.38.6**（stable） |
| Dart SDK | 3.10.7 |
| Framework revision | `8b87286849` |

GitHub Actions（`.github/workflows/release-macos.yml` / `release-windows.yml` / `release-linux.yml`）已固定 `flutter-version: '3.38.6'`。本机请尽量使用同一版本，避免桌面插件 / MSVC / 引擎差异。

可用以下命令核对：

```bash
flutter --version
# 期望包含：Flutter 3.38.6 • channel stable
```

## 运行

```bash
flutter pub get
flutter run -d macos
```

> **macOS 27+ 自编译提醒**：新版 Xcode 下 Flutter 3.38.6 存在 thinFramework bug——通用双架构 `ARCHS="arm64 x86_64"` 透传给 `lipo -verify_arch`（一次只接受单架构）必失败。自编译请与 CI（`.github/workflows/release-macos.yml`）保持一致，使用本机单架构：
>
> ```bash
> FLUTTER_XCODE_ARCHS="$(uname -m)" FLUTTER_XCODE_ONLY_ACTIVE_ARCH=YES flutter build macos --release
> ```
>
> `tool/package_macos_release.sh` 与 `scripts/release_desktop.command` 同理，可在命令前加上述两个环境变量。

其他桌面平台需在对应操作系统上启用并构建，例如：

```bash
flutter config --enable-windows-desktop
flutter build windows --release
```

## 测试

**必须分文件串行跑，禁止一次性跑全部**——`test/` 下上百个文件，含 Agent 长轮次与真实 IO 用例，`flutter test` 全量一次跑必然超时或卡死在 `build/test_cache`。

```bash
# 一次只跑一个文件，日志落盘后再看结果
flutter test test/<单个文件>_test.dart > /tmp/ft_<关键字>.log 2>&1
tail -5 /tmp/ft_<关键字>.log | tr '\r' '\n' | tail -6
```

卡死恢复：`pkill -9 -f "flutter_tools.snapshot test"` + `pkill -9 -f frontend_server_aot` + `pkill -9 -f flutter_tester` + `rm -rf build/test_cache`，再回到单文件串行。

给 AI Agent 的完整约定（测试、门禁、构建、轮次、任务清单）见仓库根目录 [`AGENTS.md`](AGENTS.md)，该文件每轮会被注入 Agent 系统提示。

## 本地发布（本机可编平台）

```bash
./scripts/release_desktop.command
```
默认将产物输出到 `dist/`，构建前执行 `flutter analyze --no-fatal-infos` 和 `flutter test`，并为每个压缩包生成 `.sha256` 校验文件；使用 `--skip-check` 可跳过检查，使用 `--no-clean` 可保留 `build/`。macOS 产物命名包含当前架构。macOS 上通常只能打出 macOS 包；Windows / Linux 包需在对应主机或 GitHub Actions 的 Windows / Linux runner 上构建。

### 只跑 macOS 打包

在 GitHub Actions 里，旧运行的 **Re-run failed jobs / Re-run all jobs 都仍使用同一个 commit**；本地修改没有提交并推送时，重跑结果不会变化。需要先推送修复，再发起新的 workflow 运行。三端发布是三个独立 workflow（`release-macos.yml` / `release-windows.yml` / `release-linux.yml`），各自一条 run、独立 concurrency 且 `cancel-in-progress: false`：只想编 macOS 就只 Run macOS 那条，不会取消或打断在跑的其它端。

想先在本机复现 CI 的无固定证书打包，可执行：

```bash
flutter pub get
MY_IDE_SIGN_ID=- OUT_DIR="$PWD/dist-macos" \
  bash scripts/release_desktop.command --skip-check
```

不带 `MY_IDE_SIGN_ID=-` 时，脚本会使用本机 Apple Development 或自签名身份。`--skip-check` 只跳过发布脚本内的 analyze；测试仍应按仓库约定单独串行执行 `bash scripts/test_serial.sh`。

### GitHub Actions 的 macOS 签名

GitHub 托管 runner **不能直接读取你 Mac 本地钥匙串里的私钥**。未配置签名 Secret 时，Release workflow 会使用 ad-hoc 签名（`MY_IDE_SIGN_ID=-`）完成打包；这类 CI 包可用于测试，但跨构建的本地权限授权不能像固定证书一样持续保留。

如果需要让 CI 使用同一张固定签名证书，先从 macOS“钥匙串访问”导出**包含私钥**的 `.p12` 文件，再在 GitHub 仓库 Settings → Secrets and variables → Actions 中配置：

- `MACOS_SIGN_P12_BASE64`：`.p12` 文件的 Base64，可通过 `base64 -i my_ide-signing.p12 | pbcopy` 生成。
- `MACOS_SIGN_P12_PASSWORD`：导出 `.p12` 时设置的密码。

workflow 会把证书导入当次运行的临时钥匙串，按身份 SHA-1 调用 `codesign`；私钥和密码不会打印到日志。

### macOS：轻量 Release（语言服务按需下载）

`tool/package_macos_release.sh` 会执行 `flutter build macos --release`，清理旧的预置语言包后输出 `dist/my_ide-*-macos.zip`。语言服务不随安装包发布，首次打开对应文件时按应用提示下载到 Application Support。

```bash
bash tool/package_macos_release.sh
```

## 目录提示

| 路径 | 说明 |
| --- | --- |
| `lib/ui/` | 主界面、编辑器、Diff、版本 / WebDAV 面板 |
| `lib/ai/` | 对话、Agent、供应商客户端、上下文压缩 |
| `lib/version/` | 自研 checkpoint 存储 |
| `lib/lsp/` | LSP 客户端与内置符号 / 引用索引 |
| `lib/diagnostics/` | 本地完整性检查与诊断仓库 |
| `lib/settings/` | 设置持久化 |
| `lib/workspace/` | 工作区与文件树 |
| `tool/` | 语言服务预置与 macOS 打包脚本 |
| `scripts/` | 桌面发布脚本 |
| `packages/clipboard` | 本地 clipboard fork（Windows 编译修复） |
| `.github/workflows/` | 桌面三端 CI：`release-{macos,windows,linux}.yml`（发布）与 `test-{macos,linux,windows}.yml`（手动校验），每端一个独立 workflow |

## 说明

- 本项目的版本管理是独立的内容寻址快照，**不替代 Git**。
- AI Agent 的文件与命令操作受工作区门禁与审批策略约束。
- Windows 桌面包无法在 macOS 本机交叉编译，需 Windows 环境或 CI。
- `clipboard` 已改为 path 依赖，本地脚本与 GitHub Actions 都只需 `flutter pub get` + `flutter build …`，无需再运行时 patch。

## 许可证

根项目代码采用 [MITNC-1.1](LICENSE)（MIT + No Capture；属于 source-available 许可证，不是 OSI 定义的开源许可证）。`packages/` 下的第三方组件与本地 fork 仍沿用其各自原始许可证。
