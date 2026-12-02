part of 'tool_registry.dart';

/// Skill 工具桶
extension ToolRegistrySkills on ToolRegistry {
  /// R1-05：按会话取白名单——sessionId 非空走分桶，否则走全局兜底。
  /// R1-D6：非空无桶返回null不读全局——此前回退读全局，A硬路由后
  /// B无桶继承A约束或旧全局残留致误拒/误放。
  Set<String>? skillAllowedFor(String sessionId) => sessionId.isEmpty
      ? activeSkillAllowedTools
      : (_skillAllowedBySession.containsKey(sessionId)
            ? _skillAllowedBySession[sessionId]
            : null);
  /// R1-05：按会话写白名单——sessionId 非空只写分桶，不再同步全局兜底
  /// （R1-A1 跨会话污染：A set 后 B 无桶回退读到 A 的约束）。
  /// 空 sessionId 才写全局（旧单测/关窗异常路径显式全局）。
  void setSkillAllowed(String sessionId, Set<String>? allowed) {
    if (sessionId.isEmpty) {
      activeSkillAllowedTools = allowed;
      return;
    }
    _skillAllowedBySession[sessionId] = allowed;
  }
  /// R1-3（规则1#3）：清理会话 skill 白名单——_skillAllowedBySession 此前
  /// 只增不摘：会话删除/结束后同 id 新会话（远端恢复/重连复用 id）会继承
  /// 旧白名单，工具面被旧 skill 约束误拒。由会话结束钩子 endSession 调用
  /// （ChatStore 删除会话→AgentRunner.dropSessionState→endSession；取消
  /// 轮收尾同样走 endSession）。正常轮收尾 endSessionLedger 不清理——
  /// skill 约束按设计跨轮持续到会话结束。空 sessionId 同步复位全局兜底桶
  /// （旧单测/关窗异常路径）。
  void clearSessionSkills(String sessionId) {
    if (sessionId.isEmpty) {
      activeSkillAllowedTools = null;
      return;
    }
    _skillAllowedBySession.remove(sessionId);
  }

  /// load_skill：加载 skill 并联动本轮 allowed-tools 约束。
  Future<AgentToolResult?> _execLoadSkill({
    required String toolName,
    required Map<String, dynamic> effectiveArgs,
    required String? rootPath,
    required String sessionId,
  }) async {
    final name = '${effectiveArgs['name'] ?? ''}'.trim();
    final stSkill = statusBegin('正在加载 skill $name', sessionId: sessionId);
    SkillLoadResult result;
    try {
      await SkillManager.instance.ensureLoaded(workspaceRoot: rootPath);
      result = await SkillManager.instance.loadSkillResult(name);
    } finally {
      statusEnd(stSkill, sessionId: sessionId);
    }
    if (result.ok) {
      final resolved = SkillManager.instance.allowedToolNames(name);
      if (resolved != null) {
        // 未知工具直接收紧：从约束里剔除不在白名单的条目。
        final unknown = SkillManager.instance.validateAllowedTools(name);
        final tightened = resolved.where((t) => !unknown.contains(t)).toSet();
        // R1-05：按会话写桶。
        setSkillAllowed(
          sessionId,
          tightened.isEmpty && unknown.isNotEmpty ? <String>{} : tightened,
        );
      } else {
        setSkillAllowed(sessionId, null);
      }
    }
    final wrapped = wrapUntrustedToolOutput(
      source: 'skill:$name',
      body: result.body,
    );
    final skillResult = AgentToolResult(
      ok: result.ok,
      untrusted: true,
      source: 'skill:$name',
      output: wrapped,
    );
    _markUntrusted(skillResult, sessionId: sessionId);
    return skillResult;
  }

  /// B5：run_evals——本地 skill 评测（离线、零 token）。用例取工作区
  /// `.my_ide/evals/<skill>/`（YAML/JSON），评测对象=SKILL.md 渲染后的
  /// prompt 构造结果（SkillEvalPromptBuilder，与 load_skill 注入文本同
  /// 主体口径）；分数经 SkillEvalScoreArchive 原子写到 evals 目录下的
  /// `<skill>.last_results.json`，供"与上次相比 ±N" diff。
  /// 只读档归类：唯一落盘是该有界存档（storage_export artifacts 先例）。
  /// 输出为渲染后的 skill 正文（外部不可信内容），恒 untrusted 围栏。
  Future<AgentToolResult?> _execRunEvals({
    required Map<String, dynamic> effectiveArgs,
    required String rootPath,
    required String sessionId,
  }) async {
    final name = '${effectiveArgs['skill'] ?? ''}'.trim();
    if (name.isEmpty) {
      return AgentToolResult(ok: false, output: 'run_evals 缺少 skill');
    }
    final st = statusBegin('正在运行 skill 评测 $name', sessionId: sessionId);
    try {
      await SkillManager.instance.ensureLoaded(workspaceRoot: rootPath);
      final skill = SkillManager.instance.findByName(name);
      if (skill == null) {
        final names = SkillManager.instance.enabledSkills
            .map((e) => e.name)
            .join(', ');
        return AgentToolResult(
          ok: false,
          output:
              '未找到 skill「$name」。可用：${names.isEmpty ? '（无）' : names}',
        );
      }
      if (!SkillManager.instance.isEnabled(skill)) {
        return AgentToolResult(
          ok: false,
          output: 'skill「${skill.name}」已禁用，请在设置 → Skills 中启用。',
        );
      }
      final evalsDir = p.join(rootPath, '.my_ide', 'evals');
      final cases = await SkillEvalCaseSource.loadFromDir(
        Directory(p.join(evalsDir, name)),
      );
      if (cases.isEmpty) {
        return AgentToolResult(
          ok: false,
          output: '无用例：${p.join(evalsDir, name)}'
              '（放 *.yaml/*.yml/*.json，input + expect 断言）',
        );
      }
      final runner = SkillEvalRunner(
        execute: (_, input) => SkillEvalPromptBuilder.buildForSkillDir(
          skillDir: skill.directoryPath,
          input: input,
        ),
        loadLastScore: () => SkillEvalScoreArchive.load(evalsDir, name),
        saveLastScore: (passed) => SkillEvalScoreArchive.save(evalsDir, name, passed),
      );
      final report = await runner.run(skillName: name, cases: cases);
      final result = AgentToolResult(
        ok: true,
        untrusted: true,
        source: 'run_evals:$name',
        output: wrapUntrustedToolOutput(
          source: 'run_evals:$name',
          body: report.render(),
        ),
      );
      _markUntrusted(result, sessionId: sessionId);
      return result;
    } catch (e) {
      return AgentToolResult(ok: false, output: '评测运行失败：$e');
    } finally {
      statusEnd(st, sessionId: sessionId);
    }
  }
}
