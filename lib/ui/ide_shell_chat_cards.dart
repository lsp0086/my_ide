part of 'ide_shell.dart';

/// 审批卡/提问卡

class _ApprovalCard extends StatelessWidget {
  const _ApprovalCard({
    required this.approval,
    required this.onDecision,
    this.onTrustRun,
    this.onTrustPermanently,
    this.onPersistRule,
  });

  final PendingApproval approval;
  final ValueChanged<bool> onDecision;
  // R2：安全命令"本轮都允许"，同类命令本轮不再弹窗。
  final VoidCallback? onTrustRun;
  // A3：永久信任并允许——写入持久白名单，跨轮次/重启后同类命令不再弹窗。
  final VoidCallback? onTrustPermanently;
  // G-R2-5：命令类审批"永久允许（入库规则）"——把命令信任键落库为持久
  // 自动审批规则（auto 档，重启后仍生效）；文件/写类审批不提供永久档，
  // 调用方传 null 即不渲染该按钮。
  final VoidCallback? onPersistRule;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.accentSoft,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.accent),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                approval.kind == 'command'
                    ? Icons.terminal_rounded
                    : Icons.edit_rounded,
                size: 15,
                color: colors.accent,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  approval.title,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          // 长审批文本可滚动+可选：此前固定 Text 高度无约束，
          // 超长命令摘要/文件预览会撑爆卡片溢出。
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 160),
            child: SingleChildScrollView(
              child: SelectableText(
                approval.detail,
                style: TextStyle(
                  color: colors.textSecondary,
                  fontSize: 12,
                  fontFamily: 'Menlo',
                ),
              ),
            ),
          ),
          if (approval.diffOld != null && approval.diffNew != null) ...[
            const SizedBox(height: 8),
            SizedBox(
              height: 140,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: _ApprovalDiff(
                  oldText: approval.diffOld!,
                  newText: approval.diffNew!,
                ),
              ),
            ),
          ],
          // F6：单行文本输入（MCP elicitation 审批卡）——输入经通知器实时
          // 回传调用方；按审批项身份加 key，队列泵出换卡时输入态不复用。
          if (approval.textInput != null) ...[
            const SizedBox(height: 8),
            TextField(
              key: ValueKey(approval),
              onChanged: (v) => approval.textInput!.value = v,
              maxLength: 4096,
              style: TextStyle(
                color: colors.textPrimary,
                fontSize: 12.5,
              ),
              decoration: InputDecoration(
                hintText: '请输入内容',
                counterText: '',
                isDense: true,
                border: const OutlineInputBorder(),
              ),
            ),
          ],
          const SizedBox(height: 8),
          // E1：操作行改 Wrap——最窄面板 236px 下五按钮（约 440px）用 Row
          // 必然溢出，右侧"允许"被裁剪不可点；Wrap 放不下自动换行，
          // 行尾对齐 + 行距 6，保证"允许"在窄面板同样可点。
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 6,
            runSpacing: 6,
            children: [
              // U3.1：操作行五按钮统一 _CodexSoftButton 软按钮——此前裸
              // TextButton/OutlinedButton/FilledButton 组件类型混用；「拒绝」
              // 为破坏性语义走 destructive 态。顺序/回调/语义不变。
              _CodexSoftButton(
                label: '拒绝',
                destructive: true,
                onTap: () => onDecision(false),
              ),
              if (onTrustRun != null)
                _CodexSoftButton(label: '本轮都允许', onTap: onTrustRun!),
              if (onTrustPermanently != null)
                // A3：与"本轮都允许"同形按钮，放在其后、"允许"之前。
                _CodexSoftButton(label: '永久信任', onTap: onTrustPermanently!),
              if (onPersistRule != null)
                // G-R2-5：仅命令类审批渲染——trustKey 入库为持久
                // AutoApprovalRule（auto 档），跨轮/重启后同命令免审。
                _CodexSoftButton(label: '永久允许（入库规则）', onTap: onPersistRule!),
              _CodexSoftButton(label: '允许', onTap: () => onDecision(true)),
            ],
          ),
        ],
      ),
    );
  }
}

/// G5：只读审批组卡（对照 Roo Code v3.48 分组块 Save All/Deny All）。
/// 标题显示 N 条同类只读，操作区两按钮（全部拒绝/全部允许，Wrap 行尾
/// 对齐沿用 E1 口径，窄面板不溢出），明细列表可展开逐条显示。
/// 决议交由 Gate 逐条结算：组允许逐条走 allow 路径（含逐条复检），
/// 组拒绝逐条 deny——单条复检失败只影响该条，不因组允许直放。
/// 生产接线：队首为只读类且组大小≥2 时由审批卡位置改渲本卡
/// （gate.pendingApprovalGroup / allowApprovalGroup / denyApprovalGroup），
/// 组大小 1 与非只读队首仍渲原 _ApprovalCard 普通单卡（向后兼容，
/// 信任键逻辑只作用于单卡路径）。公开导出供测试 pump 真交互校验。
class ApprovalGroupCard extends StatefulWidget {
  const ApprovalGroupCard({
    super.key,
    required this.approvals,
    required this.onDecision,
  });

  final List<PendingApproval> approvals;
  final ValueChanged<bool> onDecision;

  @override
  State<ApprovalGroupCard> createState() => _ApprovalGroupCardState();
}

class _ApprovalGroupCardState extends State<ApprovalGroupCard> {
  var _expanded = false;

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.accentSoft,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.accent),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.fact_check_rounded, size: 15, color: colors.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${widget.approvals.length} 条同类只读审批',
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              // 可展开明细开关：默认收起（与单卡信息密度一致），展开后
              // 逐条显示组内审批标题与摘要。
              IconButton(
                onPressed: () => setState(() => _expanded = !_expanded),
                visualDensity: VisualDensity.compact,
                tooltip: _expanded ? '收起明细' : '展开明细',
                icon: Icon(
                  _expanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  size: 18,
                  color: colors.textSecondary,
                ),
              ),
            ],
          ),
          if (_expanded) ...[
            const SizedBox(height: 4),
            // 明细列表同单卡口径：限高可滚动 + 可选中文本。
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 160),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final entry in widget.approvals)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Icon(
                                Icons.description_rounded,
                                size: 12,
                                color: colors.textMuted,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: SelectableText(
                                '${entry.title}\n${entry.detail}',
                                style: TextStyle(
                                  color: colors.textSecondary,
                                  fontSize: 12,
                                  fontFamily: 'Menlo',
                                  height: 1.3,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          // E1 口径：Wrap 行尾对齐 + runSpacing——"全部拒绝"在前（deny
          // 优先），"全部允许"最后，窄面板自动换行不溢出。
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 6,
            runSpacing: 6,
            children: [
              // U3.1：组卡两操作同样统一 _CodexSoftButton，「全部拒绝」
              // destructive 语义。顺序/回调不变。
              _CodexSoftButton(
                label: '全部拒绝',
                destructive: true,
                onTap: () => widget.onDecision(false),
              ),
              _CodexSoftButton(
                label: '全部允许',
                onTap: () => widget.onDecision(true),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ApprovalDiff extends StatelessWidget {
  const _ApprovalDiff({required this.oldText, required this.newText});

  final String oldText;
  final String newText;

  /// U3.5：diff 行逐行着色——+开头行 statusOk、-开头行 statusError、其余
  /// textSecondary，替代此前新旧两栏整段通染 statusError/statusOk。
  /// 仍以 SelectableText.rich 承载（保留可选中文本与 60 行截断口径）。
  TextSpan _diffSpan(BuildContext context, List<String> lines) {
    final colors = IdeColors.of(context);
    final children = <InlineSpan>[];
    var first = true;
    for (final line in lines.take(60)) {
      if (!first) children.add(const TextSpan(text: '\n'));
      first = false;
      children.add(
        TextSpan(
          text: line,
          style: TextStyle(
            color: line.startsWith('+')
                ? colors.statusOk
                : line.startsWith('-')
                ? colors.statusError
                : colors.textSecondary,
          ),
        ),
      );
    }
    return TextSpan(
      style: TextStyle(
        fontSize: 11,
        fontFamily: 'Menlo',
        height: 1.4,
        color: colors.textSecondary,
      ),
      children: children,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final oldLines = oldText.split('\n');
    final newLines = newText.split('\n');
    // 简化：新旧并排显示前 60 行
    return Container(
      color: colors.panelElevated,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(8),
              children: [
                Text(
                  '旧版（${oldLines.length} 行）',
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                ),
                const SizedBox(height: 4),
                SelectableText.rich(_diffSpan(context, oldLines)),
              ],
            ),
          ),
          Container(width: 1, color: colors.border),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(8),
              children: [
                Text(
                  '新版（${newLines.length} 行）',
                  style: TextStyle(color: colors.textMuted, fontSize: 11),
                ),
                const SizedBox(height: 4),
                SelectableText.rich(_diffSpan(context, newLines)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 接管命令卡（一行一对话）：Agent 请你在自己终端手动执行一条命令，
/// 执行完点"已完成/执行失败/跳过"之一，结果作为提问答案回流给 Agent
/// 继续对话。区别于普通提问卡：没有自由输入框——命令是核心信息，
/// 用户只需回报三态之一，避免把"复制命令/敲结果"混进对话输入。
/// 落点来源：request_manual_command 工具（tool_registry_exec_agent）。
class _ManualCommandCard extends StatelessWidget {
  const _ManualCommandCard({
    required this.question,
    required this.onAnswer,
    this.onCopy,
  });

  final AgentQuestion question;
  final ValueChanged<String> onAnswer;

  /// 复制命令到剪贴板（宿主注入；为空时不渲染复制钮）。
  final VoidCallback? onCopy;

  static const _doneLabel = '已完成';
  static const _failedLabel = '执行失败';
  static const _skipLabel = '跳过';

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    final cmd = question.manualCommand ?? '';
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.panelElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.accent),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.terminal_rounded, size: 15, color: colors.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  question.question,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (question.expected != null && question.expected!.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              '期望回报：${question.expected}',
              style: TextStyle(color: colors.textMuted, fontSize: 11.5),
            ),
          ],
          const SizedBox(height: 6),
          // 命令一行一对话：终端风等宽单行，可复制。长命令横向滚动而非
          // 换行撑高卡片（终端语义）。Menlo 与终端面板输出区一致。
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            decoration: BoxDecoration(
              color: colors.inputFill,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: colors.border),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SelectableText(
                '\$ $cmd',
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 12,
                  fontFamily: 'Menlo',
                  height: 1.35,
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          // 三态软按钮：执行完回报给 Agent 的答案就是按钮文案本身
          // （"已完成"/"执行失败"/"跳过"），Agent 侧拿到即知道进展。
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _CodexSoftButton(
                label: _doneLabel,
                onTap: () => onAnswer(_doneLabel),
              ),
              _CodexSoftButton(
                label: _failedLabel,
                destructive: true,
                onTap: () => onAnswer(_failedLabel),
              ),
              _CodexSoftButton(label: _skipLabel, onTap: () => onAnswer(_skipLabel)),
              if (onCopy != null)
                _CodexSoftButton(label: '复制命令', onTap: onCopy!),
            ],
          ),
        ],
      ),
    );
  }
}

class _QuestionCard extends StatefulWidget {
  const _QuestionCard({required this.question, required this.onAnswer});

  final AgentQuestion question;
  final ValueChanged<String?> onAnswer;

  @override
  State<_QuestionCard> createState() => _QuestionCardState();
}

class _QuestionCardState extends State<_QuestionCard> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.panelElevated,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.accent),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.help_outline_rounded, size: 15, color: colors.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  widget.question.question,
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (widget.question.options.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final opt in widget.question.options)
                  ActionChip(
                    label: Text(opt, style: const TextStyle(fontSize: 12)),
                    onPressed: () => widget.onAnswer(opt),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _controller,
                  style: TextStyle(color: colors.textPrimary, fontSize: 12.5),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '输入回答…',
                    hintStyle: TextStyle(
                      color: colors.textMuted,
                      fontSize: 12.5,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                  ),
                  onSubmitted: (v) => widget.onAnswer(v),
                ),
              ),
              const SizedBox(width: 6),
              // U3.1：发送键同步统一 _CodexSoftButton，与审批卡操作行同规格。
              _CodexSoftButton(
                label: '发送',
                onTap: () => widget.onAnswer(
                  _controller.text.trim().isEmpty
                      ? null
                      : _controller.text.trim(),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 运行中流式思考：trae 式底部遮罩，只露最新一截，不占满屏。
