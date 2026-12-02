part of 'ide_shell.dart';

/// 对话气泡/图片缩略/上下文环

/// D11：气泡最大宽度随面板宽自适应——原固定 420 在宽面板留白；现取
/// "可用宽与 560 的较小值"（窄面板行为不变：仍充满可用宽，≤420 时与
/// 原口径一致）。公开纯函数供测试断言上限。
double chatBubbleMaxWidthForTest(double availableWidth) =>
    availableWidth.isFinite && availableWidth < 560
    ? availableWidth
    : 560.0;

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


class _ChatBubble extends StatelessWidget {
  const _ChatBubble({
    super.key,
    required this.isUser,
    required this.text,
    this.thinking,
    // 主 Agent 思考默认折叠：只露最后一截，展开看全文。
    this.thinkingCollapsed = true,
    // 子 Agent 嵌套记录：任务标题常显主列表，摘要默认折叠。
    this.subAgents = const [],
    // 命令执行记录：命令常显主列表，输出默认折叠。
    this.commands = const [],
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
    this.onRevert,
    this.onRevertFile,
    // B1-7：仅截断对话入口（Cline Restore Task Only）——删本条之后的
    // 对话、文件改动全部保留，与"回撤对话"（文件+对话）解耦。
    this.onTruncateHere,
    // R20-F2：编辑重发入口（user 气泡）——截断本条及之后 + 文本回填。
    this.onEditResend,
    // 断点续跑入口（assistant 中断气泡）——从首个未完成的工具调用重放。
    this.onResumeRun,
    // H13：命令块 Rerun 回灌对话发送链（assistant 气泡；null 不显示按钮）。
    this.onRerunCommand,
    // B1-6：plan 模式完成消息的"切到 Agent 执行此方案"（Plan→Act 一键
    // 延续）；非空即渲染按钮，null 时不占位。
    this.onExecutePlan,
  });

  final bool isUser;
  final String text;
  final String? thinking;
  final bool thinkingCollapsed;
  final List<({String task, String step, String output, bool running})>
  subAgents;

  /// 命令执行记录：与 subAgents 同级嵌套显示，命令常显主列表、输出默认折叠。
  final List<
  ({String command, String output, bool ok, int? exitCode, List<String> imageRefs})>
  commands;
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
  final VoidCallback? onRevert;
  final ValueChanged<String>? onRevertFile;
  final VoidCallback? onTruncateHere;
  // R20-F2：编辑重发（见构造处注释）。
  final VoidCallback? onEditResend;
  // 断点续跑：中断轮「继续」入口（见构造处注释）。
  final VoidCallback? onResumeRun;
  // H13：命令块 Rerun 回调（见构造处注释）。
  final ValueChanged<String>? onRerunCommand;
  // B1-6：见构造函数处注释。
  final VoidCallback? onExecutePlan;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    // B1-11：每轮 token 展示（Aider /tokens 口径）——本轮 assistant 气泡
    // 尾部分开展示 prompt（↑）与 completion（↓）用量，两者皆缺显示 —。
    final tokenLabel = (promptTokens == null && completionTokens == null)
        ? '—'
        : '↑${formatTokens(promptTokens ?? 0)} '
              '↓${formatTokens(completionTokens ?? 0)} tokens';
    final ratio =
        (contextUsed != null && contextLimit != null && contextLimit! > 0)
        ? (contextUsed! / contextLimit!).clamp(0.0, 1.0)
        : null;

    // D11：外层 LayoutBuilder 取面板可用宽，气泡 maxWidth 自适应（≤560）。
    return LayoutBuilder(
      builder: (context, box) {
        final maxWidth = chatBubbleMaxWidthForTest(box.maxWidth);
        return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(maxWidth: maxWidth),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          // 用户消息保留底色；助手回复透明，便于区分输入与机器回复
          color: isUser ? colors.accentSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          border: isUser ? Border.all(color: colors.userBubbleBorder) : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            // 主 Agent 思考：默认折叠只露最后一截，参考 trae 底部遮罩从上到下收敛。
            if (thinking != null && thinking!.isNotEmpty)
              _ThinkingBlock(text: thinking!, collapsed: thinkingCollapsed),
            // 子 Agent 嵌套：任务标题常显主列表，摘要/思考默认折叠。
            if (!isUser && subAgents.isNotEmpty)
              for (final sub in subAgents)
                _SubAgentBlock(
                  task: sub.task,
                  step: sub.step,
                  output: sub.output,
                  running: sub.running,
                ),
            // 命令执行嵌套：命令常显主列表，输出默认折叠。
            // R-折叠：4 条以上默认只露前 4 条，可展开看全部，防长轮刷屏。
            // H13：onRerunCommand 非空时块内提供复制/Rerun/块间跳转。
            if (!isUser && commands.isNotEmpty)
              CommandsGroup(commands: commands, onRerun: onRerunCommand),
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
                      _ChatImageThumb(ref: ref),
                  ],
                ),
              ),
            if (isUser)
              _CollapsibleUserText(
                text: text,
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 13,
                  height: 1.45,
                ),
              )
            else
              MarkdownBody(
                data: linkifyChatFileRefs(
                  text.isEmpty ? ' ' : text,
                  rootPath: chatFileLinkRootPath(context),
                ),
                selectable: true,
                softLineBreak: true,
                styleSheet: _chatMarkdownStyle(context, colors),
                // 聊天内文件引用高亮可点（参考 Trae）：命中 myide-open 即
                // 打开并定位；普通 href 行为同接入前（不可点）。
                onTapLink: (_, href, _) => openChatFileLink(context, href),
              ),
            // R20-F2：编辑重发入口（Cline 历史消息编辑重生成口径）——user
            // 气泡右上小图标：截断本条及之后对话、文本回填输入框重发。
            // U3.7：图标视觉尺寸不变，padding 四向外扩把热区抬到 ≥24px。
            if (isUser && onEditResend != null)
              Align(
                alignment: Alignment.centerRight,
                child: Tooltip(
                  message: '编辑重发（截断本条及之后对话，文本回填输入框）',
                  child: InkWell(
                    onTap: onEditResend,
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.all(5),
                      child: Icon(
                        Icons.edit_note_rounded,
                        size: 15,
                        color: colors.textMuted,
                      ),
                    ),
                  ),
                ),
              ),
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
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: colors.panelHover.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(8),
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
                        horizontal: 8,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: colors.panelHover.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(8),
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
                                      isLastFileInTurn: isLastFileInTurn,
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
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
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
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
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
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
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
                                horizontal: 8,
                                vertical: 7,
                              ),
                              decoration: BoxDecoration(
                                color: colors.accentSoft.withValues(
                                  alpha: 0.55,
                                ),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: colors.accent.withValues(alpha: 0.35),
                                ),
                              ),
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.list_alt_rounded,
                                    size: 13,
                                    color: colors.accent,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    '本轮共改动 ${visible.length} 个文件，点击查看全部',
                                    style: TextStyle(
                                      color: colors.accent,
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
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
            const SizedBox(height: 8),
            Row(
              children: [
                // R1-D3：meta 文本段包 Flexible+ellipsis，AI 面板拖窄到
                // 280px 时 token/耗时/截断原因收缩省略，不再溢出。
                if (showFooterMeta && !isUser)
                  Flexible(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            tokenLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: colors.textMuted,
                              fontSize: 11,
                              fontFamily: 'Menlo',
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
                        if (stopReason != null && stopReason!.isNotEmpty) ...[
                          const SizedBox(width: 8),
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
                        ],
                        if (ratio != null) ...[
                          const SizedBox(width: 8),
                          _ContextUsageRing(ratio: ratio),
                        ],
                      ],
                    ),
                  ),
                const Spacer(),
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
                Tooltip(
                  message: '复制内容',
                  child: InkWell(
                    onTap: () async {
                      final buf = StringBuffer();
                      if (thinking != null && thinking!.isNotEmpty) {
                        buf.writeln(thinking);
                        buf.writeln();
                      }
                      buf.write(text);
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
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.copy_rounded,
                        size: 15,
                        color: colors.textMuted,
                      ),
                    ),
                  ),
                ),
                if (showFooterMeta && !isUser && onRevert != null) ...[
                  const SizedBox(width: 2),
                  Tooltip(
                    message: '回撤对话',
                    child: InkWell(
                      onTap: onRevert,
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: Icon(
                          Icons.undo_rounded,
                          size: 16,
                          color: colors.textMuted,
                        ),
                      ),
                    ),
                  ),
                ],
                // B1-7：仅截断对话——删本条之后的对话、保留全部文件改动
                // （换提示词重试但保留已写代码）。
                if (showFooterMeta && !isUser && onTruncateHere != null) ...[
                  const SizedBox(width: 2),
                  Tooltip(
                    message: '截断到此（保留文件改动）',
                    child: InkWell(
                      onTap: onTruncateHere,
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: Icon(
                          Icons.content_cut_rounded,
                          size: 16,
                          color: colors.textMuted,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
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
class _ChatImageThumb extends StatefulWidget {
  const _ChatImageThumb({required this.ref});

  final String ref;

  @override
  State<_ChatImageThumb> createState() => _ChatImageThumbState();
}

class _ChatImageThumbState extends State<_ChatImageThumb> {
  Future<Uint8List?>? _future;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // WorkspaceScope（InheritedWidget）就绪后立刻读一次并缓存；后续 build
    // 直接复用同一 future，重复 build 不再触发磁盘读取/解码。
    _future ??= _loadBytes();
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
  const _ContextUsageRing({required this.ratio});
  final double ratio;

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
    return Tooltip(
      message: '上下文占用 $pct%',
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
