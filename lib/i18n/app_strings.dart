import 'dart:io' show Platform;

import 'package:flutter/material.dart';

class AppStrings {
  final String localeCode;
  const AppStrings(this.localeCode);

  bool get isZh => localeCode == 'zh';

  static AppStrings of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<_StringsScope>();
    return scope?.strings ?? const AppStrings('zh');
  }

  static const supported = ['zh', 'en'];

  String get settings => isZh ? '设置' : 'Settings';
  String get appearance => isZh ? '外观' : 'Appearance';
  String get appearanceDesc => isZh ? '选择 IDE 的整体色调风格' : 'Choose the overall IDE tone';
  // R20-E4：themeStyle/light/dark/explorer/editor/chatHint 六个 getter
  // 零引用已删（文案补齐前界面仍以中文为准）。
  String get language => isZh ? '语言' : 'Language';
  String get languageDesc => isZh ? '切换界面语言，默认中文' : 'UI language, default Chinese';
  String get codeHighlight => isZh ? '代码高亮' : 'Highlight';
  String get aiAssistant => isZh ? 'AI 助手' : 'AI Assistant';
  String get newChat => isZh ? '新对话' : 'New chat';
  String get exportMd => isZh ? '导出为 MD' : 'Export MD';
  String get deleteChat => isZh ? '删除对话' : 'Delete chat';
  String get deleteChatAndMergeVersions =>
      isZh ? '删除对话&合并版本' : 'Delete chat & merge versions';
  String get emptyChat => isZh ? '暂无对话，新建一个开始' : 'No chats yet';
  // UI-1：主聊天空态 prompt starters（对标 Zed 空态 New Thread menu /
  // Lovable 单 surface / AI UX 八状态 Empty 节 3-6 个 starter tasks）。
  String get chatStarterExplain =>
      isZh ? '解释项目结构' : 'Explain project structure';
  String get chatStarterBugs =>
      isZh ? '找出可能的 bug 风险' : 'Find possible bug risks';
  String get chatStarterTests =>
      isZh ? '给核心模块补测试' : 'Add tests for core modules';
  String get chatStarterReview =>
      isZh ? '审查最近的改动' : 'Review recent changes';
  String get chatStartersTitle =>
      isZh ? '试试从这些开始' : 'Try starting with these';
  // 空态副标题/建议卡说明/加载中文案（空态与骨架自绘，见
  // ui/ide_shell_chat_build_empty.dart）。
  String get chatEmptySubtitle => isZh
      ? '把这一轮要做的事直接说出来：改代码、查问题、跑测试，Agent 会自己动手'
      : 'Describe what this round should do — edit code, find bugs, run tests';
  String get chatStarterExplainHint =>
      isZh ? '模块职责与调用链' : 'Modules and call chains';
  String get chatStarterBugsHint =>
      isZh ? '并发与边界隐患' : 'Concurrency and edge cases';
  String get chatStarterTestsHint =>
      isZh ? '补齐边界用例' : 'Fill boundary cases';
  String get chatStarterReviewHint =>
      isZh ? '看 diff 给建议' : 'Review the diff';
  String get chatLoading => isZh ? '正在加载对话…' : 'Loading chats…';
  // 已新建但还没发消息的会话：与"首次进入无会话"区分开，让点「新对话」
  // 之后界面有明确变化（欢迎建议卡收起，换成这一条引导）。
  String get chatDraftEmptyTitle =>
      isZh ? '这个对话还没有消息' : 'This chat is empty';
  String get chatDraftEmptySubtitle => isZh
      ? '直接在下方说出这一轮要做的事，发送后我就会开始动手'
      : 'Type what this round should do below and send it';
  // 空态背景水印短词（不重复标题全句）。
  String get chatWatermark => isZh ? '暂无对话' : 'NO CHATS';
  String get chatNewChatShortcut => isZh ? '⌘ N' : '⌘ N';
  String get providers => isZh ? '供应商' : 'Providers';
  String get providersDesc => isZh ? 'OpenAI 兼容 BaseURL + Token，拉取模型列表后配置' : 'OpenAI-compatible BaseURL + token';
  String get cleanProject => isZh ? '清理项目' : 'Clean project';
  String get cleanProjectDesc => isZh
      ? '清理当前项目的对话与记忆数据，不会删除工作区源码'
      : 'Clear chats and memory for this project without deleting source files';
  String get clearChats => isZh ? '清理对话' : 'Clear chats';
  String get clearChatsDesc =>
      isZh ? '仅删除所有对话，保留版本记录' : 'Delete all chats, keep version history';
  String get clearProjectMemory => isZh ? '清空项目记忆' : 'Clear project memory';
  String get clearProjectMemoryDesc => isZh
      ? '删除所有对话和版本记录'
      : 'Delete all chats and version history';
  String get confirmDeleteChat => isZh
      ? '仅删除该对话记录，保留相关版本。'
      : 'Delete this chat only. Version history is kept.';
  String get confirmDeleteChatAndMerge => isZh
      ? '删除该对话，并合并/清理其关联版本节点。'
      : 'Delete this chat and merge/drop its linked versions.';
  String get confirmClearChats => isZh
      ? '将删除当前项目的全部对话，版本记录会保留。'
      : 'Delete all chats in this project. Version history is kept.';
  String get confirmClearProjectMemory => isZh
      ? '将删除全部对话、版本记录与项目记忆，此操作不可撤销。'
      : 'Delete all chats, versions, and project memory. This cannot be undone.';

  // —— E2 常驻终端面板 ——
  String get terminal => isZh ? '终端' : 'Terminal';
  String get terminalNewSession => isZh ? '新建会话' : 'New session';
  String get terminalInterrupt => isZh ? '中断' : 'Interrupt';
  String get terminalNoActiveSession =>
      isZh ? '无活动会话' : 'No active session';
  String get terminalEmptyHint => isZh
      ? '点击“新建会话”打开常驻终端；输入命令回车执行，输出实时滚动。'
      : 'Create a session to open a persistent terminal. Type a command and press Enter.';
  String get terminalInputHint =>
      isZh ? '输入命令，回车执行' : 'Type a command, Enter to run';
  String get terminalSend => isZh ? '发送' : 'Send';
  String get terminalClosePanel =>
      isZh ? '收起终端面板' : 'Hide terminal panel';
  String get terminalNoOutput => isZh ? '暂无输出' : 'No output yet';
  String get terminalLimitReached => isZh
      ? '终端会话已达上限（4 个），请先关闭空闲会话'
      : 'Terminal session limit reached (4). Close an idle session first.';
  String get terminalCreateFailed =>
      isZh ? '创建终端失败' : 'Failed to create terminal';
  String get terminalWriteFailed =>
      isZh ? '命令写入失败' : 'Failed to write command';
  String get terminalKillFailed => isZh
      ? '中断超时，会话已保留，可重试中断'
      : 'Interrupt timed out; session kept, retry available';
  String get terminalGateRejected =>
      isZh ? '命令已被安全策略拒绝' : 'Command rejected by safety policy';
  String get terminalSessionFinished =>
      isZh ? '该终端已结束，请新建会话' : 'This terminal has exited. Create a new session.';
  String get terminalStateDirty => isZh
      ? 'shell 状态已变更，命令语义可能已脱离工作区'
      : 'Shell state changed; commands may have left the workspace';
  String terminalExitLabel(int? code) =>
      isZh ? '已结束 (exit ${code ?? '?'})' : 'Exited (exit ${code ?? '?'})';

  // E1：供应商设置页「补全模型」小组件——inline 补全独立小模型配置。
  String get inlineCompletionModel => isZh ? '补全模型' : 'Completion model';
  String get inlineCompletionModelDesc => isZh
      ? '为编辑器 ghost-text 补全单独指定小模型；留空跟随当前对话主模型，请求失败自动降级'
      : 'Dedicated small model for editor ghost-text completions; leave empty to follow the chat model, with automatic fallback on failure';
  String get inlineCompletionProviderLabel =>
      isZh ? '补全供应商' : 'Completion provider';
  String get inlineCompletionFollowMain =>
      isZh ? '跟随主模型' : 'Follow main model';
  String get inlineCompletionModelIdLabel => isZh ? '模型名' : 'Model ID';
  String get inlineCompletionModelIdHint =>
      isZh ? '如 qwen2.5-coder:1.5b' : 'e.g. qwen2.5-coder:1.5b';

  // T38：chat 式行内补全主开关（此前仅 prefs 键、无 UI 入口）。
  String get inlineCompletionTitle =>
      isZh ? '行内补全（跟随模型）' : 'Inline completion (model-driven)';
  String get inlineCompletionDesc => isZh
      ? '输入停顿后由会话模型给出灰色行内建议：Tab 接受，Ctrl+Right/Ctrl+Down 按词/行部分接受，Esc 或继续输入丢弃。默认关闭；模型可在下方「补全模型」单独指定。'
      : 'Ghost-text suggestions from the chat model after typing pauses: Tab to accept, Ctrl+Right/Ctrl+Down to accept by word/line, Esc or keep typing to dismiss. Off by default; configure a dedicated model below.';

  // B2：FIM 行内补全（本地 FIM 端点）设置小组件。
  String get fimAutocompleteTitle => isZh ? 'FIM 行内补全（本地）' : 'FIM inline completion (local)';
  String get fimAutocompleteDesc => isZh
      ? '连接本地 FIM 端点（Ollama/vLLM，OpenAI 兼容 /v1/completions）。输入停顿后给出灰色行内建议：Tab 接受，Esc 或继续输入丢弃。默认关闭。'
      : 'Connect a local FIM endpoint (Ollama/vLLM, OpenAI-compatible /v1/completions). Shows a grey inline suggestion after typing pauses: Tab to accept, Esc or keep typing to dismiss. Off by default.';
  String get fimAutocompleteEnabledLabel =>
      isZh ? '启用 FIM 行内补全' : 'Enable FIM completion';
  String get fimAutocompleteEndpointLabel =>
      isZh ? 'FIM 端点' : 'FIM endpoint';
  String get fimAutocompleteEndpointHint =>
      isZh ? '如 http://127.0.0.1:11434' : 'e.g. http://127.0.0.1:11434';
  String get fimAutocompleteModelLabel => isZh ? '模型名' : 'Model ID';
  String get fimAutocompleteModelHint =>
      isZh ? '如 qwen2.5-coder:1.5b' : 'e.g. qwen2.5-coder:1.5b';
  String get fimAutocompleteApiKeyLabel =>
      isZh ? 'API Key（可选）' : 'API Key (optional)';
  // B2：FIM 模板选择（qwen/codestarp/none）。
  String get fimAutocompleteTemplateLabel =>
      isZh ? 'FIM 模板' : 'FIM template';
  String get fimTemplateQwen => isZh
      ? 'Qwen（<|fim_prefix|> 风格）'
      : 'Qwen (<|fim_prefix|> style)';
  String get fimTemplateCodestarp => isZh
      ? 'StarCoder/Codestarp（<fim_prefix> 风格）'
      : 'StarCoder/Codestarp (<fim_prefix> style)';
  String get fimTemplateNone =>
      isZh ? '无标记（端点自行处理）' : 'None (endpoint handles FIM)';

  // I4：本地桌面通知（cron 完成/审批挂起，纯本地无远程服务）。
  String get notifyDesktop =>
      isZh ? '本地桌面通知' : 'Local desktop notifications';
  String get notifyDesktopDesc => isZh
      ? '定时任务完成、审批等待超 30 秒时弹系统通知（默认关闭）'
      : 'OS notifications when scheduled jobs finish or an approval waits over 30s (off by default)';

  // I6：可选本地 web_search（SearXNG，用户本地部署才生效）。
  String get searxngUrlLabel =>
      isZh ? 'SearXNG 搜索地址' : 'SearXNG search URL';
  String get searxngUrlDesc => isZh
      ? '本地部署 SearXNG（开源 docker）后填写，如 http://127.0.0.1:8080；留空不启用 web_search 工具'
      : 'Run SearXNG locally (open-source docker) and fill in, e.g. http://127.0.0.1:8080; leave empty to disable the web_search tool';
  String get searxngUrlHint =>
      isZh ? '如 http://127.0.0.1:8080' : 'e.g. http://127.0.0.1:8080';

  // 规则1 #16：Docker 沙箱镜像（命令沙箱 docker 档；留空回落 DOCKER_IMAGE
  // 环境变量/内置默认）。
  String get dockerImageLabel => isZh ? 'Docker 沙箱镜像' : 'Docker sandbox image';
  String get dockerImageDesc => isZh
      ? '命令沙箱 Docker 档使用的镜像；留空回落 DOCKER_IMAGE 环境变量（再回落内置默认）'
      : 'Image used by the Docker command sandbox tier; empty falls back to the DOCKER_IMAGE env var, then the built-in default';
  String get dockerImageHint =>
      isZh ? '如 ubuntu:24.04' : 'e.g. ubuntu:24.04';

  // —— D4 有限批次：设置页主骨架 + 高频菜单/按钮/空态短文案 ——
  // （其余界面文案按长期分批计划迁移，不在本批次承诺范围。）

  // 通用。
  String get cancel => isZh ? '取消' : 'Cancel';
  String get close => isZh ? '关闭' : 'Close';
  String get refresh => isZh ? '刷新' : 'Refresh';
  String get retry => isZh ? '重试' : 'Retry';
  String get openProject => isZh ? '打开项目' : 'Open project';
  String get noProjectOpen => isZh ? '未打开项目' : 'No project open';

  // 设置页。
  String get uiStyle => isZh ? '界面风格' : 'UI style';
  // 编辑器缩放（⌘+ / ⌘- / ⌘0 落盘值，设置页下拉）：原先中文硬编码，
  // en 界面残留中文，补进有限批次 i18n。
  String get editorZoom => isZh ? '编辑器缩放' : 'Editor zoom';
  String get editorZoomDesc => isZh
      ? '⌘+ / ⌘- 步进 10%，⌘0 复位 100%；整块编辑器等比缩放，不改变换行与诊断位置'
      : '⌘+ / ⌘- step 10%, ⌘0 resets to 100%; the whole editor scales, wrapping and diagnostics stay put';
  String get themeLight => isZh ? '亮色' : 'Light';
  String get themeDark => isZh ? '暗色' : 'Dark';
  String get localeSwitchedZh => isZh ? '已切换为中文' : 'Switched to Chinese';
  // E15：原实现两分支同为 'Switched to English'（疑似想写"已切换为
  // English"）。语义修正：按当前语言回显对应语言文案（切换英语后界面
  // 已是英文，提示显示英文）。
  String get localeSwitchedEn =>
      isZh ? '已切换为 English' : 'Switched to English';
  String get i18nCoverageNote => isZh
      ? '提示：部分界面文案仍为中文（覆盖范围有限）。'
      : 'Note: some UI text is still in Chinese.';
  String get highlightDesc => isZh
      ? '基于 re_highlight 主题，按当前界面亮暗筛选可用风格'
      : 'Based on re_highlight themes, filtered by the current light/dark mode';
  // 通用页尾巴三组设置（窗口/网络/Markdown 风格）。此前为中文硬编码，
  // 切到 en 后设置页仍有中文残留（i18n 有限批次测试口径）。
  String get settingsWindowSection => isZh ? '窗口' : 'Window';
  String get settingsWindowSectionDesc => isZh
      ? '冷启动时的窗口尺寸；关闭则沿用上次退出时的尺寸'
      : 'Window size on cold start; off keeps the size from last exit';
  String get settingsMaximizeTitle =>
      isZh ? '默认全屏打开' : 'Open maximized by default';
  String get settingsMaximizeDesc => isZh
      ? '启动后窗口撑满屏幕可视区域（保留标题栏与红绿灯，不是 macOS 全屏 Space）'
      : 'Fill the visible screen on launch (title bar and traffic lights kept; '
            'not a macOS full-screen Space)';
  String get settingsNetworkSection => isZh ? '网络' : 'Network';
  String get settingsNetworkSectionDesc =>
      isZh ? '模型请求的连接方式' : 'How model requests are connected';
  String get settingsProxyTitle =>
      isZh ? 'AI 请求走系统代理' : 'Route AI requests through system proxy';
  String get settingsProxyDesc => isZh
      ? '默认关闭：直连模型 API，不受系统代理（Clash/Surge 等）分流与 TLS 中间人影响。'
            '只有必须走公司代理时才打开。'
      : 'Off by default: connect directly to the model API, unaffected by system '
            'proxies (Clash/Surge, etc.) or TLS interception. Turn on only when a '
            'corporate proxy is required.';
  String get settingsMarkdownSkinSection =>
      isZh ? 'Markdown 风格' : 'Markdown style';
  String get settingsMarkdownSkinSectionDesc => isZh
      ? '聊天与预览共用的视觉皮肤，排版档位单独在预览工具栏切换'
      : 'Visual skin shared by chat and preview; typography presets switch '
            'separately in the preview toolbar';
  String get settingsMarkdownSkinPreview => isZh ? '预览' : 'Preview';
  String get highlightStyle => isZh ? '高亮风格' : 'Highlight style';
  String get memoryNav => isZh ? '长期记忆' : 'Memory';
  String get lspNav => isZh ? '语言服务器' : 'Language servers';
  String get lspSectionTitle => isZh
      ? '语言服务器与符号索引'
      : 'Language servers & symbol index';
  String get lspSectionDesc => isZh
      ? 'Ctrl/Cmd+点击：优先 LSP → 内置多语言符号索引（ctags 风格）→ 当前文件规则。'
          '打开项目会自动建索引；也可在下方配置外部语言服务器路径。'
      : 'Ctrl/Cmd+click: LSP first → built-in multi-language symbol index '
          '(ctags style) → current-file rules. Indexes build automatically '
          'when a project opens; configure external servers below.';
  String get mcpDesc => isZh
      ? '导入并连接 Model Context Protocol 服务器；工具会自动提供给 Agent。'
      : 'Import and connect Model Context Protocol servers; their tools are '
          'exposed to the Agent automatically.';
  String get skillsDesc => isZh
      ? '兼容开源 Agent Skills（SKILL.md）。可导入通用 skill，并设置全局目录；Agent 通过 load_skill 按需加载。'
      : 'Compatible with open-source Agent Skills (SKILL.md). Import skills '
          'and set a global directory; the Agent loads them on demand via load_skill.';
  String get shortcutsTitle => isZh ? '快捷键' : 'Shortcuts';
  String get shortcutsDesc => isZh
      ? '自定义后立即生效并落盘，重启后保留；录入时按 Esc 取消。'
      : 'Custom bindings apply immediately, persist across restarts; '
          'press Esc to cancel capture.';
  String get saveFileAction => isZh ? '保存文件' : 'Save file';
  String get saveFileDesc => isZh
      ? '保存当前编辑器中打开的文件'
      : 'Save the file open in the editor';
  String get fixedShortcutsTitle =>
      isZh ? '常用快捷键（固定键位）' : 'Common shortcuts (fixed keys)';

  /// 设置页只读快捷键速查：第一项是键位，第二项是当前语言说明。
  List<(String, String)> get fixedShortcutRows => isZh
      ? const [
          ('⌘K', '命令面板'),
          ('⌘P', '快速打开文件'),
          ('⇧⌘P', '命令面板（别名）'),
          ('⌘S', '保存当前文件'),
          ('⇧⌘S', '保存全部'),
          ('⌘W', '关闭当前标签'),
          ('⇧⌘T', '重开已关闭标签'),
          ('⌃Tab / ⇧⌃Tab', '切换标签'),
          ('⌘1…⌘9', '跳到第 N 个标签'),
          ('⌘B / ⇧⌘E', '切换侧栏'),
          ('⌘J', '切换底部面板'),
          ('⌘F', '查找'),
          ('⌥⌘F', '查找并替换'),
          ('⌘G / ⇧⌘G', '下一个 / 上一个匹配'),
          ('⌘D', '加下一个匹配光标'),
          ('⇧⌘L', '选中当前行'),
          ('⇧⌘K', '删除当前行'),
          ('⌘I', '触发 AI 补全'),
          ('Tab', '接受 AI 补全建议'),
          ('Esc', '丢弃 AI 补全建议'),
          ('⌘O', '打开文件夹'),
          ('⌘T / ⇧⌘O', '转到符号'),
          ('⌘,', '打开设置'),
          ('⌃`', '切换底部面板 / 终端'),
          ('⌘+ / ⌘- / ⌘0', '编辑器缩放 / 复位'),
          ('⇧⌘F', '全局搜索'),
          ('F8 / ⇧F8', '下一个 / 上一个问题'),
          ('⌘.', '快速修复'),
        ]
      : const [
          ('⌘K', 'Command palette'),
          ('⌘P', 'Quick open file'),
          ('⇧⌘P', 'Command palette (alias)'),
          ('⌘S', 'Save current file'),
          ('⇧⌘S', 'Save all'),
          ('⌘W', 'Close tab'),
          ('⇧⌘T', 'Reopen closed tab'),
          ('⌃Tab / ⇧⌃Tab', 'Cycle tabs'),
          ('⌘1…⌘9', 'Go to tab N'),
          ('⌘B / ⇧⌘E', 'Toggle sidebar'),
          ('⌘J', 'Toggle bottom panel'),
          ('⌘F', 'Find'),
          ('⌥⌘F', 'Find & replace'),
          ('⌘G / ⇧⌘G', 'Next / previous match'),
          ('⌘D', 'Add next occurrence'),
          ('⇧⌘L', 'Select current line'),
          ('⇧⌘K', 'Delete current line'),
          ('⌘I', 'Trigger AI completion'),
          ('Tab', 'Accept AI suggestion'),
          ('Esc', 'Dismiss AI suggestion'),
          ('⌘O', 'Open folder'),
          ('⌘T / ⇧⌘O', 'Go to symbol'),
          ('⌘,', 'Open settings'),
          ('⌃`', 'Toggle bottom panel / terminal'),
          ('⌘+ / ⌘- / ⌘0', 'Editor zoom / reset'),
          ('⇧⌘F', 'Search in files'),
          ('F8 / ⇧F8', 'Next / previous problem'),
          ('⌘.', 'Quick fix'),
        ];

  String get capturingShortcut =>
      isZh ? '按下新快捷键…' : 'Press a new shortcut…';
  String get modify => isZh ? '修改' : 'Change';
  String get restoreDefault => isZh ? '恢复默认' : 'Reset';
  String get guardChatsBusy => isZh
      ? '对话进行中，完成后才能清理对话'
      : 'A chat is running; clean chats after it finishes';
  String get guardMemoryBusy => isZh
      ? '对话进行中，完成后才能清理项目记忆'
      : 'A chat is running; clear project memory after it finishes';

  // 文件树/资源管理器。
  String get explorer => isZh ? '资源管理器' : 'Explorer';
  String get collapseAll => isZh ? '全部折叠' : 'Collapse all';
  String get newFile => isZh ? '新建文件' : 'New file';
  String get newFolder => isZh ? '新建文件夹' : 'New folder';
  String get closeProject => isZh ? '关闭项目' : 'Close project';
  String get extraRoots => isZh ? '附加根' : 'Extra roots';
  String get noProjectYet => isZh ? '尚未打开项目' : 'No project open yet';
  String get pickFolderHint => isZh
      ? '选择一个本地文件夹作为工作区'
      : 'Choose a local folder as your workspace';
  String get chooseFolderAgain => isZh ? '重新选择文件夹' : 'Choose another folder';
  String get revealInFileManager => isZh
      ? (Platform.isMacOS ? '在 Finder 中显示' : '在资源管理器中显示')
      : (Platform.isMacOS ? 'Reveal in Finder' : 'Reveal in file manager');

  // 搜索面板。
  String get search => isZh ? '搜索' : 'Search';
  String get searchHint => isZh ? '在文件中搜索' : 'Search in files';
  String get openProjectFirst => isZh ? '请先打开项目' : 'Open a project first';
  String get matchCase => isZh ? '区分大小写' : 'Match case';
  String get wholeWord => isZh ? '全词匹配' : 'Whole word';
  String get regexToggle => isZh ? '正则' : 'Regex';
  String get searchNeedsProject =>
      isZh ? '打开项目后即可搜索' : 'Open a project to search';
  String get searchNeedsProjectDetail => isZh
      ? '在左上角打开本地文件夹，可对整个工作区做全文检索'
      : 'Open a local folder to full-text search the entire workspace';
  String get searchFailed => isZh ? '搜索失败' : 'Search failed';
  String get searchPromptTitle =>
      isZh ? '输入关键词搜索工作区' : 'Type to search the workspace';
  String get searchPromptDetail => isZh
      ? '支持区分大小写 / 全词匹配 / 正则三种过滤开关'
      : 'Filter with match case / whole word / regex';
  String get noResults => isZh ? '无结果' : 'No results';
  String get noResultsDetail => isZh
      ? '换个关键词，或放宽大小写/全词/正则过滤再试'
      : 'Try another keyword, or relax the case/word/regex filters';

  // 聊天面板。
  String get chatList => isZh ? '对话列表' : 'Chats';
  String get compactNow => isZh ? '立即压缩上下文' : 'Compact context now';
  String get compacting => isZh ? '正在压缩上下文…' : 'Compacting context…';
  String get undoLastCompaction =>
      isZh ? '撤销上次压缩' : 'Undo last compaction';
  String get floatChat => isZh
      ? '悬浮对话（Agent 编辑文件时查资料用，仅对话）'
      : 'Floating chat (look things up while the Agent edits; chat only)';
  String get composerHint => isZh
      ? '@ 添加上下文，/ 使用命令和技能'
      : '@ for context, / for commands and skills';
  String get composerHintDetail => isZh
      ? '@ 可引用 文件/诊断/@terminal 终端输出，可拖入图片/文件/文件夹，或粘贴图片'
      : 'Use @ to reference files/diagnostics/@terminal output; drag in '
          'images/files/folders or paste an image';
  String get projectRequiredHint =>
      isZh ? '请先打开项目后再对话' : 'Open a project to start chatting';
  String get chatsStoredInProject => isZh
      ? '对话会保存在项目的 .my_ide/chats 下，未打开项目时不可新建或发送'
      : 'Chats are stored under .my_ide/chats in the project; creating or '
          'sending requires an open project';
}

class _StringsScope extends InheritedWidget {
  const _StringsScope({required this.strings, required super.child});
  final AppStrings strings;
  @override
  bool updateShouldNotify(_StringsScope old) => old.strings.localeCode != strings.localeCode;
}

class StringsScope extends StatelessWidget {
  const StringsScope({super.key, required this.strings, required this.child});
  final AppStrings strings;
  final Widget child;
  @override
  Widget build(BuildContext context) {
    return _StringsScope(strings: strings, child: child);
  }
}
