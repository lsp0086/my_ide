part of 'ide_shell.dart';

/// 对话气泡/图片缩略/上下文环

/// D11/E(截图轮)：气泡最大宽度随面板宽自适应。用户气泡收窄到面板宽
/// 70%、封顶 560（Trae 观感：用户消息不横向占满整栏）；助手/流式块
/// 满宽直排（对照 Trae 截图：正文无底无框直贴列表左缘，不再 560 封顶
/// 留右白）。无限宽兜底：用户 560、助手（调用方恒有界）回 560 防失控。
/// 公开纯函数供测试断言上限。
double chatBubbleMaxWidthForTest(double availableWidth, {bool isUser = false}) {
  const cap = 560.0;
  if (!isUser) return availableWidth.isFinite ? availableWidth : cap;
  final limit = availableWidth * 0.7;
  if (!limit.isFinite) return cap;
  return limit < cap ? limit : cap;
}

/// D7：版本节点 id → 短标识——节点 id 形如
/// `<微秒时间戳>-<base36 随机段>`，整串在气泡尾部读作乱码；取最后一段
/// 前 7 字符作短标识（无 '-' 结构取前 7 rune），完整 id 经 Tooltip 展示。
String shortVersionId(String versionId) {
  final trimmed = versionId.trim();
  if (trimmed.isEmpty) return trimmed;
  final tail = trimmed.contains('-')
      ? trimmed.substring(trimmed.lastIndexOf('-') + 1)
      : trimmed;
  final runes = tail.runes.toList();
  return runes.length <= 7 ? tail : String.fromCharCodes(runes.take(7));
}

class ChatBubble extends StatelessWidget {
  const ChatBubble({
    super.key,
    required this.isUser,
    required this.text,
    this.thinking,
    // 主 Agent 思考默认折叠：只露最后一截，展开看全文。
    this.thinkingCollapsed = true,
    // 用户展开/收起思考后回写（宿主持久化到消息）。
    this.onThinkingCollapsedChanged,
    // 子 Agent 嵌套记录：任务标题常显主列表，摘要默认折叠。
    this.subAgents = const [],
    // 命令执行记录：命令常显主列表，输出默认折叠。
    this.commands = const [],
    // 有序片段：按模型产生时序交织 思考/正文/命令；空则回退扁平三段。
    this.parts = const [],
    this.files = const [],
    this.userEditedFiles = const [],
    this.imageRefs = const [],
    this.versionId,
    this.sessionId,
    this.messageId,
    this.canRevertHunk = false,
    this.isLastFileInTurn = false,
    this.keptFiles = const [],
    this.onKeepFile,
    this.promptTokens,
    this.completionTokens,
    this.contextUsed,
    this.contextLimit,
    this.durationMs,
    this.stopReason,
    this.showFooterMeta = false,
    // R-RETRY-HEAD：失败重试的接续消息不画「Agent」归属头——用户口径是
    // "重试不新增一个 Agent 图标，直接接在原本对话后面"。历史气泡与
    // 运行中流式块同口径（见 [retryContinuation]）。
    this.showAssistantHeader = true,
    this.onRevert,
    this.onRevertFile,
    // R20-F2：编辑重发入口（user 气泡）——截断本条及之后 + 文本回填。
    this.onEditResend,
    // 断点续跑入口（assistant 中断气泡）——从首个未完成的工具调用重放。
    this.onResumeRun,
    // 失败重试入口（assistant 失败气泡）——分叉截断失败轮并自动重发
    // 其前一条用户提示（Trae error retry 口径）；null 不渲染。
    this.onRetryTurn,
    // 失败详情复制入口（与 onRetryTurn 同条件展示）；null 不渲染。
    this.onCopyFailure,
    // H13：命令块 Rerun 回灌对话发送链（assistant 气泡；null 不显示按钮）。
    this.onRerunCommand,
    // 「在终端打开」：shell 命令预填到底部终端输入行（不自动执行）。
    this.onOpenCommandInTerminal,
    // B1-6：plan 模式完成消息的"切到 Agent 执行此方案"（Plan→Act 一键
    // 延续）；非空即渲染按钮，null 时不占位。
    this.onExecutePlan,
    // T1：本轮工具活动计数（reads/searches/computers/browsers）——
    // Trae「已读取 N 个文件，搜索 N 次 ›」摘要行；空/全零不渲染。
    this.toolCounts = const {},
    // T1：本轮读取过的具体文件相对路径（随 reads 组展开列出）。
    this.readFiles = const [],
    // T2：消息创建时间——user 气泡卡外下方右对齐时间戳（Trae 口径）。
    this.createdAt,
  });

  final bool isUser;
  final String text;
  final String? thinking;
  final bool thinkingCollapsed;
  final ValueChanged<bool>? onThinkingCollapsedChanged;
  final List<
    ({String task, String step, String output, bool running, String status})
  >
  subAgents;

  /// 命令执行记录：与 subAgents 同级嵌套显示，命令常显主列表、输出默认折叠。
  final List<
    ({
      String command,
      String output,
      bool ok,
      int? exitCode,
      List<String> imageRefs,
      bool background,
    })
  >
  commands;

  /// 有序片段（思考/正文/命令），步间交织渲染数据源；空回退扁平三段。
  final List<ChatMessagePart> parts;
  final List<String> files;
  final List<String> userEditedFiles;

  /// 用户消息的图片引用（`asset:` 或兼容旧 dataUrl），气泡内缩略展示。
  final List<String> imageRefs;
  final String? versionId;
  final String? sessionId;
  final String? messageId;
  final bool canRevertHunk;
  final bool isLastFileInTurn;

  /// H11 Working Set：本轮已被用户「保留」的文件（keptFiles 命中的行
  /// 不再展示回退入口，改为已保留标记）。
  final List<String> keptFiles;

  /// H11 Working Set Keep：点「保留」回调（null 不展示入口）。
  final ValueChanged<String>? onKeepFile;
  final int? promptTokens;
  final int? completionTokens;
  final int? contextUsed;
  final int? contextLimit;
  final int? durationMs;
  final String? stopReason;
  final bool showFooterMeta;
  final bool showAssistantHeader;
  final VoidCallback? onRevert;
  final ValueChanged<String>? onRevertFile;
  // R20-F2：编辑重发（见构造处注释）。
  final VoidCallback? onEditResend;
  // 断点续跑：中断轮「继续」入口（见构造处注释）。
  final VoidCallback? onResumeRun;
  // 失败重试：见构造处注释。
  final VoidCallback? onRetryTurn;
  // 失败详情复制：见构造处注释。
  final VoidCallback? onCopyFailure;
  // H13：命令块 Rerun 回调（见构造处注释）。
  final ValueChanged<String>? onRerunCommand;
  // 「在终端打开」回调（见构造处注释）。
  final ValueChanged<String>? onOpenCommandInTerminal;
  // B1-6：见构造函数处注释。
  final VoidCallback? onExecutePlan;
  // T1：本轮工具活动计数（见构造处注释）。
  final Map<String, int> toolCounts;
  // T1：本轮读取过的具体文件相对路径（见构造处注释）。
  final List<String> readFiles;
  // T2：消息创建时间（user 气泡卡外时间戳）。
  final DateTime? createdAt;

  /// 子 Agent 卡列表：稳定 key 由任务名+同名序号生成，增量刷新/增删时
  /// 既有卡片的展开态不错挂到别的任务。
  List<Widget> _subAgentCards() {
    final keys = subAgentCardKeysForTest([for (final s in subAgents) s.task]);
    return [
      for (final (i, sub) in subAgents.indexed)
        _SubAgentBlock(
          key: keys[i],
          task: sub.task,
          step: sub.step,
          output: sub.output,
          running: sub.running,
          status: sub.status,
        ),
    ];
  }

  Widget _markdownBody(String data, BuildContext context, IdeColors colors) {
    return MarkdownBody(
      data: linkifyChatFileRefs(
        data.isEmpty ? ' ' : data,
        rootPath: chatFileLinkRootPath(context),
      ),
      selectable: true,
      softLineBreak: true,
      styleSheet: _chatMarkdownStyle(context, colors),
      builders: chatCodeBlockBuilders(),
      onTapLink: (_, href, _) => openChatFileLink(context, href),
    );
  }

  /// 助手消息角色头：小图标 + Agent 名，建立"这一组为 Agent 产出"的归属，
  /// 与右侧右对齐的用户气泡对称；仅一行弱化标识，不铺面、不占大块高度。
  Widget _assistantHeader(IdeColors colors) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 18,
          height: 18,
          decoration: BoxDecoration(
            color: colors.accentSoft.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(5),
          ),
          child: Icon(Icons.smart_toy_outlined, size: 12, color: colors.accent),
        ),
        const SizedBox(width: 6),
        Text(
          'Agent',
          style: TextStyle(
            color: colors.textSecondary,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );

  /// 按 [parts] 时序交织：思考 → 正文 → 命令，穿插在相邻步之间。
  /// 命令片段按下标引用 [commands]，越界自动跳过（旧会话/尾部漂移兜底）。
  List<Widget> _interleaved(BuildContext context, IdeColors colors) {
    final out = <Widget>[];
    for (final part in parts) {
      if (part.isThinking) {
        final t = part.text ?? '';
        if (t.isNotEmpty) {
          out.add(
            ThinkingBlock(
              text: t,
              collapsed: thinkingCollapsed,
              onCollapsedChanged: onThinkingCollapsedChanged,
            ),
          );
        }
      } else if (part.isText) {
        final t = stripEchoedTurnTrace(part.text ?? '');
        if (t.isNotEmpty) out.add(_markdownBody(t, context, colors));
      } else if (part.isCommand) {
        final idx = part.commandIndex;
        if (idx != null && idx >= 0 && idx < commands.length) {
          out.add(
            CommandsGroup(
              commands: [commands[idx]],
              onRerun: onRerunCommand,
              onOpenTerminal: onOpenCommandInTerminal,
            ),
          );
        }
      }
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // 用户消息里的【用户附件】块只作文件索引 chip 展示，说明/内联全文不铺进气泡；
    // 清洗后的正文用于展示与复制，落盘原文与模型上下文不变。
    final userParts = isUser
        ? splitUserAttachments(text)
        : (text: text, attachments: <_HistoryAttachment>[]);
    // 模型可能把系统注入历史的【本轮…】轨迹块复述进正文（含照抄的陈旧版本号/
    // 只读误标）；助手气泡展示与复制时剥除，结构化命令/文件/版本由卡片与脚注呈现。
    final displayText = isUser
        ? userParts.text
        : stripEchoedTurnTrace(
            text,
          ); // B1-11：每轮 token 用量（Aider /tokens 口径）——prompt（↑）与
    // completion（↓）分开格式化；原平铺在脚部行占宽，现收进上下文环的
    // 悬浮气泡（见 _ContextUsageRing），两者皆缺为 null（不进 Tooltip）。
    final hasTokenData = promptTokens != null || completionTokens != null;
    final tokenLabel = hasTokenData
        ? '↑${formatTokens(promptTokens ?? 0)} '
              '↓${formatTokens(completionTokens ?? 0)} tokens'
        : null;
    final ratio =
        (contextUsed != null && contextLimit != null && contextLimit! > 0)
        ? (contextUsed! / contextLimit!).clamp(0.0, 1.0)
        : null;
    // 环悬浮第一行的已用 / 窗口上限文本（无真实窗口数据时省略）。
    final usedLimitLabel =
        (contextUsed != null && contextLimit != null && contextLimit! > 0)
        ? '${formatTokens(contextUsed!)} / ${formatTokens(contextLimit!)}'
        : null;

    // D11/E(截图轮)：外层 LayoutBuilder 取面板可用宽——用户气泡限宽
    // 70%/560，助手气泡满宽直排（无底无框无蓝条，对照 Trae 截图）。
    return LayoutBuilder(
      builder: (context, box) {
        final maxWidth = chatBubbleMaxWidthForTest(
          box.maxWidth,
          isUser: isUser,
        );
        // T2：user 脚部行（时间+编辑/复制）移到灰卡外下方——外层 Column
        // 承载「卡片 + 卡外脚部行」两段；助手气泡保持原结构（脚部在内容
        // Column 内，透明面无视觉差异）。
        return Align(
          alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: isUser
                ? CrossAxisAlignment.end
                : CrossAxisAlignment.start,
            children: [
              Container(
                key: const ValueKey('chatBubbleSurface'),
                constraints: BoxConstraints(maxWidth: maxWidth),
                // 助手：padding 归零——列表 padding 14 即正文左缘（去双层
                // 缩进：原 14 列表 + 12 气泡 = 26px 悬空）；用户气泡维持
                // H10/V8 紧凑面（B4 定版，无截图对照不动）。
                padding: isUser
                    ? const EdgeInsets.symmetric(horizontal: 10, vertical: 8)
                    : EdgeInsets.zero,
                decoration: BoxDecoration(
                  // 用户消息中性灰底无描边（Trae user-message__text-box：
                  // overlay-l2 灰 rgba(115,115,115,.12)、无边框）；助手消息
                  // 透明无面（正文直排，思考/命令/文件子卡自带面）。
                  color: isUser ? colors.panelHover : Colors.transparent,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 助手角色头：归属标识，与用户气泡对称；重试接续消息
                    // 省掉（见 [showAssistantHeader]）。
                    if (!isUser && showAssistantHeader)
                      _assistantHeader(colors),
                    // 有序片段交织：有 parts 按步穿插 思考→正文→命令；
                    // 无 parts（旧会话/兜底消息）回退扁平三段。
                    if (!isUser && parts.isNotEmpty)
                      ..._interleaved(context, colors),
                    // 主 Agent 思考：默认折叠只露最后一截，参考 trae 底部遮罩从上到下收敛。
                    if (!isUser &&
                        parts.isEmpty &&
                        thinking != null &&
                        thinking!.isNotEmpty)
                      ThinkingBlock(
                        text: thinking!,
                        collapsed: thinkingCollapsed,
                        onCollapsedChanged: onThinkingCollapsedChanged,
                      ),
                    // 正文总结：紧跟思考之后，与流式尾块同序——思考 → 总结 →
                    // 子代理/命令卡片自上而下排列，不再把正文压在命令块下方。
                    if (!isUser && parts.isEmpty)
                      _markdownBody(displayText, context, colors),
                    // 子 Agent 嵌套：任务标题常显主列表，摘要/思考默认折叠。
                    // 稳定 key：增量刷新/增删时展开态不错挂到别的任务。
                    if (!isUser && subAgents.isNotEmpty) ..._subAgentCards(),
                    // 命令执行嵌套：命令常显主列表，输出默认折叠。
                    // 交织模式命令已落在 parts 内，这里不再重复整组。
                    // H13：onRerunCommand 非空时块内提供复制/Rerun/块间跳转。
                    if (!isUser && parts.isEmpty && commands.isNotEmpty)
                      CommandsGroup(
                        commands: commands,
                        onRerun: onRerunCommand,
                        onOpenTerminal: onOpenCommandInTerminal,
                      ),
                    // T1：工具活动摘要行（Trae「已读取 N 个文件，搜索 N 次 ›」）——
                    // 置于命令组之后，与流式尾块同序；全零/空不渲染。
                    if (!isUser && toolCounts.values.any((v) => v > 0))
                      ToolSummaryRow(counts: toolCounts, readFiles: readFiles),
                    // 用户图片缩略图：`asset:` 读磁盘文件展示，旧 dataUrl 直接解码；
                    // 加载失败的图自动隐藏，不阻断整条消息展示。
                    if (isUser && imageRefs.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final ref in imageRefs.take(5))
                              ChatImageThumb(ref: ref),
                          ],
                        ),
                      ),
                    if (isUser && userParts.attachments.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final a in userParts.attachments)
                              _HistoryAttachmentChip(attachment: a),
                          ],
                        ),
                      ),
                    if (isUser && userParts.text.trim().isNotEmpty)
                      _CollapsibleUserText(
                        text: userParts.text,
                        style: TextStyle(
                          color: colors.textPrimary,
                          fontSize: 13,
                          height: 1.45,
                        ),
                      ),
                    // R20-F2：编辑重发入口（Cline 历史消息编辑重生成口径）——
                    // 与复制同处底部操作行，不再单独占一行挤压气泡高度。
                    if (userEditedFiles.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        '用户改动',
                        style: TextStyle(
                          color: colors.textMuted,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      for (final f in userEditedFiles.where(
                        (e) => !e.endsWith('.DS_Store'),
                      ))
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          // B12：改动文件可点打开（与助手侧路径链接同口径）。
                          child: InkWell(
                            borderRadius: BorderRadius.circular(10),
                            onTap: () => openChatFileLink(
                              context,
                              '$chatFileLinkScheme:${Uri.encodeComponent(f)}',
                            ),
                            child: Container(
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: colors.panelHover.withValues(
                                  alpha: 0.55,
                                ),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: colors.border),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.edit_rounded,
                                    size: 13,
                                    color: colors.textSecondary,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      f,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: colors.textSecondary,
                                        fontSize: 11.5,
                                        fontFamily: 'Menlo',
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                    if (versionId != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Tooltip(
                          // D7：完整版本节点 id（时间戳+随机段）悬浮给全 id，
                          // 尾部只显短标识，不再整串乱码。
                          message: '版本 $versionId',
                          child: Text(
                            '版本 ${shortVersionId(versionId!)}',
                            style: TextStyle(
                              color: colors.textMuted,
                              fontSize: 10.5,
                              fontFamily: 'Menlo',
                            ),
                          ),
                        ),
                      ),
                    if (files.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Builder(
                        builder: (context) {
                          final visible = files
                              .where((e) => !e.endsWith('.DS_Store'))
                              .toList();
                          const collapseAt = 3;
                          final collapsed = visible.length > collapseAt;
                          final shown = collapsed
                              ? visible.take(collapseAt).toList()
                              : visible;
                          Widget fileRow(String f) {
                            final kept = keptFiles.contains(f);
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: colors.panelHover.withValues(
                                  alpha: 0.55,
                                ),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: colors.border),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.difference_rounded,
                                    size: 13,
                                    color: colors.accent,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: InkWell(
                                      onTap: versionId == null
                                          ? null
                                          : () => _openFileDiff(
                                              context,
                                              versionId!,
                                              f,
                                              sessionId: sessionId,
                                              messageId: messageId,
                                              canRevertHunk: canRevertHunk,
                                              isLastFileInTurn:
                                                  isLastFileInTurn,
                                            ),
                                      child: Text(
                                        f,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: colors.textSecondary,
                                          fontSize: 11.5,
                                          fontFamily: 'Menlo',
                                        ),
                                      ),
                                    ),
                                  ),
                                  if (versionId != null)
                                    TextButton(
                                      style: TextButton.styleFrom(
                                        minimumSize: Size.zero,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      onPressed: () => _openFileDiff(
                                        context,
                                        versionId!,
                                        f,
                                        sessionId: sessionId,
                                        messageId: messageId,
                                        canRevertHunk: canRevertHunk,
                                        isLastFileInTurn: isLastFileInTurn,
                                      ),
                                      child: Text(
                                        '差异',
                                        style: TextStyle(
                                          color: colors.accent,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  // H11 Working Set Keep/Undo：保留=确认本轮改动
                                  //（标记持久化）；回退=逐文件 Undo（快照回退）。
                                  // 已保留文件不再提供 Undo 入口，改显已保留标记。
                                  if (versionId != null && kept)
                                    Text(
                                      '已保留',
                                      style: TextStyle(
                                        color: colors.statusOk,
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    )
                                  else if (versionId != null) ...[
                                    if (onKeepFile != null) ...[
                                      TextButton(
                                        style: TextButton.styleFrom(
                                          minimumSize: Size.zero,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          tapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                        ),
                                        onPressed: () => onKeepFile!(f),
                                        child: Text(
                                          '保留',
                                          style: TextStyle(
                                            color: colors.statusOk,
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 2),
                                    ],
                                    if (onRevertFile != null)
                                      TextButton(
                                        style: TextButton.styleFrom(
                                          minimumSize: Size.zero,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          tapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                        ),
                                        onPressed: () => onRevertFile!(f),
                                        child: Text(
                                          '回退此文件',
                                          style: TextStyle(
                                            color: colors.textMuted,
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                  ],
                                ],
                              ),
                            );
                          }

                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final f in shown)
                                Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: fileRow(f),
                                ),
                              if (collapsed)
                                Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(8),
                                    onTap: () => _openTurnFilesDialog(
                                      context,
                                      files: visible,
                                      versionId: versionId,
                                      sessionId: sessionId,
                                      messageId: messageId,
                                      canRevertHunk: canRevertHunk,
                                      isLastFileInTurn: isLastFileInTurn,
                                      onRevertFile: onRevertFile,
                                      keptFiles: keptFiles,
                                      onKeepFile: onKeepFile,
                                    ),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 10,
                                      ),
                                      decoration: BoxDecoration(
                                        color: colors.accentSoft.withValues(
                                          alpha: 0.55,
                                        ),
                                        borderRadius: BorderRadius.circular(10),
                                        border: Border.all(
                                          color: colors.accent.withValues(
                                            alpha: 0.35,
                                          ),
                                        ),
                                      ),
                                      child: Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          Icon(
                                            Icons.list_alt_rounded,
                                            size: 13,
                                            color: colors.accent,
                                          ),
                                          const SizedBox(width: 6),
                                          // 窄面板/三位数文件数时长文本省略，
                                          // 不再把整行撑出容器。
                                          Flexible(
                                            child: Text(
                                              '本轮共改动 ${visible.length} 个文件，点击查看全部',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: colors.accent,
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          );
                        },
                      ),
                    ],
                    // 脚部操作行：与正文间隔统一收紧到 4（原助手 8），右侧图标
                    // 按钮缩小（14px、h3/v1），整体降低行高占用。
                    // T2：user 脚部行移出灰卡（卡外右对齐），此处仅助手渲染。
                    if (!isUser) ...[
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          // 助手 meta：状态与用时置于最前；本轮 token 用量不再平铺
                          // 占宽，收进上下文环的悬浮气泡（_ContextUsageRing Tooltip）。
                          // Expanded 独占剩余宽，内部 Flexible+ellipsis 兜底窄面板。
                          if (showFooterMeta && !isUser)
                            Expanded(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // 状态（完成/用户中断/熔断…）最前，长文本省略。
                                  if (stopReason != null &&
                                      stopReason!.isNotEmpty)
                                    Flexible(
                                      child: Text(
                                        stopReason!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: colors.textMuted,
                                          fontSize: 11,
                                        ),
                                      ),
                                    ),
                                  if (durationMs != null) ...[
                                    const SizedBox(width: 8),
                                    Flexible(
                                      child: Text(
                                        formatDuration(durationMs!),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: colors.textMuted,
                                          fontSize: 11,
                                          fontFamily: 'Menlo',
                                        ),
                                      ),
                                    ),
                                  ],
                                  // 上下文环常显（token 文本移出后剩余宽充足，窄面板
                                  // 也放得下）；悬浮给占用%、已用/上限与本轮 token。
                                  if (ratio != null) ...[
                                    const SizedBox(width: 8),
                                    _ContextUsageRing(
                                      ratio: ratio,
                                      tokenLabel: tokenLabel,
                                      usedLabel: usedLimitLabel,
                                    ),
                                  ] else if (tokenLabel != null) ...[
                                    // 旧消息有 token 无上下文占比：给信息点作悬浮入口，
                                    // 避免用量数据无处可见。
                                    const SizedBox(width: 8),
                                    Tooltip(
                                      message: '本轮 $tokenLabel',
                                      child: Icon(
                                        Icons.info_outline_rounded,
                                        size: 14,
                                        color: colors.textMuted,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          // meta 段已 Expanded 占满剩余宽时无需 Spacer 推右；
                          // 无 meta（旧助手消息）才用 Spacer 把操作按钮推到右缘。
                          // T2：user 气泡脚部已移出灰卡，此处仅助手到达。
                          if (!showFooterMeta) const Spacer(),
                          // 失败重试（Trae error retry 口径）：失败类 stopReason
                          // 的末条 assistant 给「重试」+「复制失败详情」，仅回调
                          // 传入时渲染（接线条件见 build 侧）。
                          if (onRetryTurn != null) ...[
                            TextButton(
                              style: TextButton.styleFrom(
                                minimumSize: Size.zero,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: onRetryTurn,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.refresh_rounded,
                                    size: 14,
                                    color: colors.accent,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '重试',
                                    style: TextStyle(
                                      color: colors.accent,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          if (onCopyFailure != null) ...[
                            Tooltip(
                              message: '复制失败详情',
                              child: InkWell(
                                onTap: onCopyFailure,
                                borderRadius: BorderRadius.circular(8),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 3,
                                    vertical: 1,
                                  ),
                                  child: Icon(
                                    Icons.bug_report_rounded,
                                    size: 14,
                                    color: colors.textMuted,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          // 断点续跑：中断轮「继续」入口——从首个未完成的工具调用重放后续跑
                          // （已成功执行的写不重复落盘）。仅中断轮末条 assistant 展示。
                          if (onResumeRun != null) ...[
                            TextButton(
                              style: TextButton.styleFrom(
                                minimumSize: Size.zero,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: onResumeRun,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.play_arrow_rounded,
                                    size: 14,
                                    color: colors.accent,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '继续',
                                    style: TextStyle(
                                      color: colors.accent,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          // B1-6：Plan→Act 一键延续（Cline Plan&Act 口径）——plan
                          // 模式完成的本条方案消息，操作区给一个显式执行入口，点击切
                          // Agent 并按方案直接开跑（不重写历史）。仅 plan 完成时
                          // 由调用方传入回调，其它消息不渲染。
                          if (onExecutePlan != null) ...[
                            TextButton(
                              style: TextButton.styleFrom(
                                minimumSize: Size.zero,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: onExecutePlan,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.play_arrow_rounded,
                                    size: 14,
                                    color: colors.accent,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '切到 Agent 执行此方案',
                                    style: TextStyle(
                                      color: colors.accent,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          // R20-F2：user 编辑重发入口已随 T2 移出灰卡（卡外脚部行），
                          // 助手脚部仅保留复制/回撤/截断等。
                          Tooltip(
                            message: '复制内容',
                            child: InkWell(
                              onTap: () async {
                                final buf = StringBuffer();
                                if (thinking != null && thinking!.isNotEmpty) {
                                  buf.writeln(thinking);
                                  buf.writeln();
                                }
                                buf.write(displayText);
                                await Clipboard.setData(
                                  ClipboardData(text: buf.toString()),
                                );
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('已复制到剪贴板')),
                                  );
                                }
                              },
                              borderRadius: BorderRadius.circular(8),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 3,
                                  vertical: 1,
                                ),
                                child: Icon(
                                  Icons.copy_rounded,
                                  size: 14,
                                  color: colors.textMuted,
                                ),
                              ),
                            ),
                          ),
                          if (showFooterMeta &&
                              !isUser &&
                              onRevert != null) ...[
                            const SizedBox(width: 2),
                            Tooltip(
                              message: '回撤对话',
                              child: InkWell(
                                onTap: onRevert,
                                borderRadius: BorderRadius.circular(8),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 3,
                                    vertical: 1,
                                  ),
                                  child: Icon(
                                    Icons.undo_rounded,
                                    size: 14,
                                    color: colors.textMuted,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              // T2：user 脚部行——灰卡外下方右对齐：时间（HH:mm）+ 编辑重发
              // + 复制（Trae 口径）；无时间戳的旧消息只渲染操作图标。
              if (isUser) ...[
                const SizedBox(height: 3),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (createdAt != null) ...[
                      Text(
                        '${createdAt!.hour.toString().padLeft(2, '0')}:'
                        '${createdAt!.minute.toString().padLeft(2, '0')}',
                        style: TextStyle(color: colors.textMuted, fontSize: 11),
                      ),
                      const SizedBox(width: 6),
                    ],
                    if (onEditResend != null) ...[
                      Tooltip(
                        message: '编辑重发（截断本条及之后对话，文本回填输入框）',
                        child: InkWell(
                          onTap: onEditResend,
                          borderRadius: BorderRadius.circular(8),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 3,
                              vertical: 1,
                            ),
                            child: Icon(
                              Icons.edit_note_rounded,
                              size: 14,
                              color: colors.textMuted,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 2),
                    ],
                    Tooltip(
                      message: '复制内容',
                      child: InkWell(
                        onTap: () async {
                          await Clipboard.setData(
                            ClipboardData(text: userParts.text),
                          );
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('已复制到剪贴板')),
                            );
                          }
                        },
                        borderRadius: BorderRadius.circular(8),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 3,
                            vertical: 1,
                          ),
                          child: Icon(
                            Icons.copy_rounded,
                            size: 14,
                            color: colors.textMuted,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  // R1-D13：_formatTokens/_formatDuration 提取为 ui_format.dart 顶层函数，
  // 与 stats_panel 共用同一实现。
}

/// 对话气泡图片缩略：`asset:` 按项目 chat_assets 读文件，旧 dataUrl 直接解码。
/// 加载失败返回空占位（自动隐藏），不阻断消息展示。
/// StatefulWidget：读盘+base64 解码的 future 只创建一次并缓存，父级因流式
/// delta 重建时复用同一 future，不再每次 build 重复 IO。
class ChatImageThumb extends StatefulWidget {
  const ChatImageThumb({super.key, required this.ref});

  final String ref;

  @override
  State<ChatImageThumb> createState() => _ChatImageThumbState();
}

class _ChatImageThumbState extends State<ChatImageThumb> {
  Future<Uint8List?>? _future;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // WorkspaceScope（InheritedWidget）就绪后立刻读一次并缓存；后续 build
    // 直接复用同一 future，重复 build 不再触发磁盘读取/解码。
    _future ??= _loadBytes();
  }

  @override
  void didUpdateWidget(covariant ChatImageThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 引用换了（增量刷新时同一位置的缩略图被替换）：旧 future 缓存的是
    // 旧图，必须重载，否则一直显示上一张。
    if (oldWidget.ref != widget.ref) _future = _loadBytes();
  }

  Future<Uint8List?> _loadBytes() async {
    try {
      final trimmed = widget.ref.trim();
      if (trimmed.startsWith('data:')) {
        final comma = trimmed.indexOf(',');
        if (comma < 0) return null;
        var body = trimmed.substring(comma + 1).replaceAll(RegExp(r'\s+'), '');
        final mod = body.length % 4;
        if (mod != 0) body += '=' * (4 - mod);
        if (body.isEmpty || body.length > 12 * 1024 * 1024) return null;
        final bytes = base64Decode(body);
        if (bytes.isEmpty || bytes.length > 8 * 1024 * 1024) return null;
        return bytes;
      }
      if (!trimmed.startsWith('asset:')) return null;
      final rel = trimmed.substring('asset:'.length).trim();
      if (rel.isEmpty || rel.contains('..')) return null;
      final root = WorkspaceScope.of(context).rootPath;
      if (root == null) return null;
      final file = File(p.join(root, '.my_ide', rel));
      if (!await file.exists()) return null;
      if (await file.length() > 8 * 1024 * 1024) return null;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return null;
      return bytes;
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List?>(
      future: _future,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              color: IdeColors.of(context).panelHover,
              borderRadius: BorderRadius.circular(8),
            ),
          );
        }
        final bytes = snap.data;
        if (bytes == null) return const SizedBox.shrink();
        return ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Image.memory(
            bytes,
            width: 64,
            height: 64,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
          ),
        );
      },
    );
  }
}

class _ContextUsageRing extends StatelessWidget {
  const _ContextUsageRing({
    required this.ratio,
    this.tokenLabel,
    this.usedLabel,
  });

  final double ratio;

  /// 本轮 token 用量（↑输入 ↓输出），悬浮气泡第二行；null 不显示。
  final String? tokenLabel;

  /// 已用 / 窗口上限可读文本（如 `12.3k / 128k`），拼在占用率后；null 省略。
  final String? usedLabel;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final pct = (ratio * 100).round();
    final color = ratio >= 0.9
        // E14：语义状态色随亮暗主题切换。
        ? colors.statusError
        : ratio >= 0.75
        ? colors.statusWarn
        : colors.accent;
    final usageLine = usedLabel == null
        ? '上下文占用 $pct%'
        : '上下文占用 $pct%（$usedLabel tokens）';
    final message = tokenLabel == null
        ? usageLine
        : '$usageLine\n本轮 $tokenLabel';
    return Tooltip(
      message: message,
      child: SizedBox(
        width: 22,
        height: 22,
        child: Stack(
          alignment: Alignment.center,
          children: [
            CircularProgressIndicator(
              value: ratio.clamp(0.02, 1.0),
              strokeWidth: 2.4,
              backgroundColor: colors.border,
              color: color,
            ),
            Text(
              '$pct',
              // U3.7：环中心百分数 7.5px→9.5px——小字号在环内几乎不可读。
              style: TextStyle(
                color: colors.textMuted,
                fontSize: 9.5,
                fontWeight: FontWeight.w700,
                fontFamily: 'Menlo',
                height: 1,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// F12：用户消息长文本折叠——粘贴长日志此前直接撑爆会话流。
/// 默认最多展示 12 行，超出折叠并给"展开/收起"切换（与思考块/命令
/// 输出的折叠口径统一）。
class _CollapsibleUserText extends StatefulWidget {
  const _CollapsibleUserText({required this.text, required this.style});

  final String text;
  final TextStyle style;

  @override
  State<_CollapsibleUserText> createState() => _CollapsibleUserTextState();
}

class _CollapsibleUserTextState extends State<_CollapsibleUserText> {
  bool _expanded = false;
  // U3.4：折叠/展开入口 hover 态——纯文字手势此前悬停无反馈。
  bool _toggleHover = false;
  static const _maxLines = 12;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final lineCount = '\n'.allMatches(widget.text).length + 1;
    final collapsible = lineCount > _maxLines;
    if (!collapsible) {
      return Text(widget.text, style: widget.style);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GestureDetector(
          onTap: () => setState(() => _expanded = !_expanded),
          child: Text(
            widget.text,
            maxLines: _expanded ? null : _maxLines,
            overflow: _expanded ? null : TextOverflow.ellipsis,
            style: widget.style,
          ),
        ),
        const SizedBox(height: 4),
        // U3.4：包 MouseRegion + click 光标，hover 时文字变色给反馈。
        MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _toggleHover = true),
          onExit: (_) => setState(() => _toggleHover = false),
          child: GestureDetector(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Text(
              _expanded ? '收起' : '展开全部（共 $lineCount 行）',
              style: TextStyle(
                color: _toggleHover ? colors.textPrimary : colors.accent,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
