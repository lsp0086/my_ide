part of 'tool_registry.dart';

/// H8（测试可见）：mcp_output_read 分页参数口径——单页默认 20000 字符、
/// 上限 65536（与 MCP 输出 64k 截断线同量级，单页不撑爆上下文）；
/// artifacts 全文上限 8MB（B6 全文缓冲上限，同口径防异常大文件全量读）。
const int mcpOutputPageDefaultChars = 20000;
const int mcpOutputPageMaxChars = 65536;
const int mcpArtifactMaxBytes = 8 * 1024 * 1024;

/// R1-2（规则1#2，测试可见）：MCP 只读工具轮内调用配额——mcp__ read 级
/// 工具经 approveMcp 档位直放、resources/prompts 聚合只读执行同样无审批
/// 直达，幻觉循环此前可无限调用烧上下文。与 fetch_url 20/轮同口径（R3-01），
/// 按 sessionId 分账、beginTurn 每轮清零，超限直接拒绝（不弹审批）。
const int mcpReadPerTurnLimit = 20;

/// MCP resources/prompts 只读执行与路径判定
extension ToolRegistryMcp on ToolRegistry {
  /// R7：MCP resources/prompts 只读执行。输出按 untrusted 包裹，
  /// 与 mcp__ 工具输出同等对待（外部数据不可信）。
  /// R2-10：长MCP读加取消复检+30s超时——此前全程无取消点，
  /// 挂死时取消仍等返回烧token。
  Future<AgentToolResult> _executeMcpRp(
    String toolName,
    Map<String, dynamic> args, {
    String? rootPath,
    String sessionId = '',
  }) async {
    void throwIfCancelled() {
      if (_gate.isSessionCancelled(sessionId)) {
        throw StateError('用户中断，已取消。');
      }
    }

    Future<T> withCancel<T>(Future<T> Function() fn) {
      throwIfCancelled();
      return fn().timeout(
        const Duration(seconds: 30),
        onTimeout: () => throw StateError('$toolName 执行超时（30s）已熔断。'),
      );
    }

    // R1-2（规则1#2）：resources/prompts 聚合只读轮内配额——本路径无审批
    // 直达（deny 规则/参数门禁拒绝已在 executeWithGuards 前段返回，不计
    // 配额），幻觉循环此前可无限列举/整段读取烧上下文。与 mcp__ read 级
    // 工具、fetch_url 20/轮同口径按会话分账，beginTurn 每轮清零。
    _bumpTurnCount(sessionId, _mcpReadsBySession, () {
      _mcpReadsThisTurn++;
    });
    if (_overTurnLimit(
      sessionId,
      _mcpReadsBySession,
      _mcpReadsThisTurn,
      mcpReadPerTurnLimit,
    )) {
      return AgentToolResult(
        ok: false,
        output:
            '本轮 MCP 只读调用已达上限（$mcpReadPerTurnLimit 次/轮），已拒绝：$toolName。'
            '请改用已有结果或下轮再试。',
      );
    }

    try {
      switch (toolName) {
        case 'mcp_list_resources':
          {
            final all = await withCancel(
              () => McpManager.instance.listAllResources(),
            );
            if (all.isEmpty) {
              return AgentToolResult(ok: true, output: '无可用 MCP resources');
            }
            final buf = StringBuffer();
            all.forEach((serverId, list) {
              buf.writeln('[$serverId]');
              for (final r in list) {
                buf.writeln(
                  '- ${r['uri'] ?? ''}（${r['name'] ?? r['title'] ?? ''}）',
                );
              }
            });
            return _untrustedMcp(
              toolName,
              buf.toString().trim(),
              sessionId: sessionId,
            );
          }
        case 'mcp_list_prompts':
          {
            final all = await withCancel(
              () => McpManager.instance.listAllPrompts(),
            );
            if (all.isEmpty) {
              return AgentToolResult(ok: true, output: '无可用 MCP prompts');
            }
            final buf = StringBuffer();
            all.forEach((serverId, list) {
              buf.writeln('[$serverId]');
              for (final r in list) {
                buf.writeln('- ${r['name'] ?? ''}：${r['description'] ?? ''}');
              }
            });
            return _untrustedMcp(
              toolName,
              buf.toString().trim(),
              sessionId: sessionId,
            );
          }
        case 'mcp_read_resource':
          {
            final serverId = '${args['serverId'] ?? ''}';
            final uri = '${args['uri'] ?? ''}';
            final session = McpManager.instance.sessionOf(serverId);
            if (session == null || !session.connected) {
              return AgentToolResult(ok: false, output: 'MCP 服务器未连接：$serverId');
            }
            final text = await withCancel(() => session.readResource(uri));
            if (text.isEmpty) {
              return AgentToolResult(ok: true, output: '（空 resource）');
            }
            return _untrustedMcp(toolName, text, sessionId: sessionId);
          }
        case 'mcp_get_prompt':
          {
            final serverId = '${args['serverId'] ?? ''}';
            final name = '${args['name'] ?? ''}';
            final session = McpManager.instance.sessionOf(serverId);
            if (session == null || !session.connected) {
              return AgentToolResult(ok: false, output: 'MCP 服务器未连接：$serverId');
            }
            // C4：带参 prompt 透传 arguments（无参传空对象）。
            final promptArgs = args['arguments'];
            final text = await withCancel(
              () => session.getPrompt(
                name,
                promptArgs is Map
                    ? promptArgs.map((k, v) => MapEntry('$k', v))
                    : const {},
              ),
            );
            if (text.isEmpty) {
              return AgentToolResult(ok: true, output: '（空 prompt）');
            }
            return _untrustedMcp(toolName, text, sessionId: sessionId);
          }
        case 'mcp_output_read':
          // H8：MCP 超长输出分页续读——本地 artifacts 只读，不走网络，
          // 无需取消/超时包装。
          return _readMcpArtifactPage(
            args: args,
            rootPath: rootPath,
            sessionId: sessionId,
          );
      }
      return AgentToolResult(ok: false, output: '未知工具：$toolName');
    } catch (e) {
      return AgentToolResult(ok: false, output: 'MCP 读取失败：$e');
    }
  }

  /// H8 MCP 超长输出分页续读（Cline 4.1.23 口径）：_execMcpTool 把超 64k
  /// 被截断的 MCP 输出全文落盘 `<工作区>/.my_ide/artifacts/` 后，模型用
  /// 本工具按 offset/limit 分页回读全文。只读本地文件、无副作用、无需审批；
  /// 内容源自 MCP server，输出统一按 untrusted 包裹。
  /// 门禁：path 只认 artifacts 目录直下文件名（basename 剥离任何目录成分，
  /// 防 `../` 穿越/子目录符号链接），文件须真实存在且 ≤8MB。
  Future<AgentToolResult> _readMcpArtifactPage({
    required Map<String, dynamic> args,
    required String? rootPath,
    String sessionId = '',
  }) async {
    if (rootPath == null || rootPath.isEmpty) {
      return AgentToolResult(
        ok: false,
        output: 'mcp_output_read 需要已打开的工作区'
            '（artifact 位于 <工作区>/.my_ide/artifacts/）。',
      );
    }
    final rawPath = '${args['path'] ?? ''}'.trim();
    if (rawPath.isEmpty) {
      return AgentToolResult(
        ok: false,
        output: 'mcp_output_read 缺少 path'
            '（artifact 相对路径，见截断输出中的 [artifact] 注记）。',
      );
    }
    // basename 剥离目录成分：任何穿越/子目录尝试都只会落到"文件不存在"。
    final name = p.basename(rawPath);
    if (name.isEmpty || name == '.' || name == '..') {
      return AgentToolResult(ok: false, output: 'mcp_output_read path 非法：$rawPath');
    }
    final file = File(p.join(rootPath, '.my_ide', 'artifacts', name));
    try {
      // B2：目录链逐级拒符号链接——只查最终文件时，.my_ide 或 artifacts
      // 目录本身被替换为外链仍会被跟随，读穿工作区边界。逐级
      // followLinks:false 要求真实目录（不存在/链接/异常均 fail-closed）。
      final dirChain = [
        p.join(rootPath, '.my_ide'),
        p.join(rootPath, '.my_ide', 'artifacts'),
      ];
      for (final dir in dirChain) {
        final t = await FileSystemEntity.type(dir, followLinks: false);
        if (t != FileSystemEntityType.directory) {
          return AgentToolResult(
            ok: false,
            output: 'mcp_output_read 拒绝非真实目录（疑似符号链接）：'
                '${p.relative(dir, from: rootPath)}',
          );
        }
      }
      // 符号链接 fail-closed：artifacts 目录内预埋外链时拒绝跟随
      //（与 skill 扫描/项目规则拒链接同口径）。
      if (await FileSystemEntity.type(file.path, followLinks: false) ==
          FileSystemEntityType.link) {
        return AgentToolResult(
          ok: false,
          output: 'mcp_output_read 拒绝符号链接：.my_ide/artifacts/$name',
        );
      }
      if (!await file.exists()) {
        return AgentToolResult(
          ok: false,
          output: '未找到 artifact：.my_ide/artifacts/$name'
              '（请使用截断输出 [artifact] 注记里的路径）。',
        );
      }
      // realpath 围栏兜底：目录真实存在但内部路径解析到工作区外时拒绝
      //（放在存在性检查之后：resolveSymbolicLinks 对不存在路径会抛）。
      final realFile = await file.resolveSymbolicLinks();
      if (!WorkspaceFs.insideAnyRootReal(realFile, rootPath)) {
        return AgentToolResult(
          ok: false,
          output: 'mcp_output_read 拒绝工作区外路径：.my_ide/artifacts/$name',
        );
      }
      if (await file.length() > mcpArtifactMaxBytes) {
        return AgentToolResult(
          ok: false,
          output: 'artifact 超过 8MB 上限，已拒绝整读：.my_ide/artifacts/$name',
        );
      }
      // TOCTOU 纵深：length 预检与读之间文件可能被并发写大，按字节有界读，
      // 超过 mcpArtifactMaxBytes 即停并拒绝整读（与 readFileBounded 同口径），
      // 不再裸 readAsString 无界整读。
      final artifactBytes = <int>[];
      var artifactTotal = 0;
      var artifactTooBig = false;
      await for (final chunk in file.openRead(0, mcpArtifactMaxBytes + 1)) {
        artifactBytes.addAll(chunk);
        artifactTotal += chunk.length;
        if (artifactTotal > mcpArtifactMaxBytes) {
          artifactTooBig = true;
          break;
        }
      }
      if (artifactTooBig) {
        return AgentToolResult(
          ok: false,
          output: 'artifact 超过 8MB 上限，已拒绝整读：.my_ide/artifacts/$name',
        );
      }
      final full = utf8.decode(artifactBytes);
      final total = full.length;
      final offset = args['offset'] is int
          ? args['offset'] as int
          : int.tryParse('${args['offset'] ?? ''}') ?? 0;
      final limitRaw = args['limit'] is int
          ? args['limit'] as int
          : int.tryParse('${args['limit'] ?? ''}') ?? mcpOutputPageDefaultChars;
      final limit = limitRaw.clamp(1, mcpOutputPageMaxChars);
      if (offset < 0 || offset >= total) {
        return _untrustedMcp(
          'mcp_output_read',
          '[artifact 分页] .my_ide/artifacts/$name\n'
              '全文共 $total 字符；offset=$offset 超出范围（0~${total - 1 < 0 ? 0 : total - 1}），本页为空。\n'
              '（无内容）',
          sessionId: sessionId,
        );
      }
      var end = offset + limit > total ? total : offset + limit;
      // 不在 UTF-16 代理对中间截断（与 mcp_client._clipSurrogateSafe 同因）。
      if (end > offset && end < total) {
        final cu = full.codeUnitAt(end - 1);
        if (cu >= 0xD800 && cu <= 0xDBFF) end--;
      }
      final page = full.substring(offset, end);
      final remaining = total - end;
      final header = StringBuffer()
        ..writeln('[artifact 分页] .my_ide/artifacts/$name')
        ..write('全文共 $total 字符；本页 offset=$offset 起 ${page.length} 字符；')
        ..writeln(remaining > 0 ? '剩余 $remaining 字符。' : '已到末尾。');
      if (remaining > 0) {
        header.writeln('继续读取：再次调用 mcp_output_read（path 不变，offset=$end）。');
      }
      return _untrustedMcp(
        'mcp_output_read',
        '${header.toString().trimRight()}\n$page',
        sessionId: sessionId,
      );
    } catch (e) {
      return AgentToolResult(ok: false, output: 'mcp_output_read 读取失败：$e');
    }
  }

  AgentToolResult _untrustedMcp(
    String toolName,
    String body, {
    String sessionId = '',
  }) {
    final wrapped = wrapUntrustedToolOutput(
      source: 'mcp:$toolName',
      body: body,
    );
    final result = AgentToolResult(
      ok: true,
      untrusted: true,
      source: 'mcp:$toolName',
      output: wrapped,
    );
    // R12R3：按会话归因——此前无 sessionId 只置全局兜底，并行下归因错位。
    _markUntrusted(result, sessionId: sessionId);
    return result;
  }

  /// MCP 参数里疑似路径的值：按工具 inputSchema 的 key 语义识别 +
  /// 通用启发式（盘符/URI/环境变量/穿越），防漏检。
  /// MCP 参数里疑似路径的值：按工具 inputSchema 的 key 语义识别 +
  /// 通用启发式（盘符/URI/环境变量/穿越），防漏检。
  List<String> _mcpPathArgs(Map<String, dynamic> args) {
    final out = <String>[];
    void collect(dynamic v, {String? key, int depth = 0}) {
      if (depth > 32) return; // 深度上限：超深不再下钻（防栈溢出）
      if (v is String) {
        final s = v.trim();
        if (s.isEmpty) return;
        final k = (key ?? '').toLowerCase();
        // 键名扩充：target/dest/output/src 否则区外直放漏检。
        final looksPathKey =
            k.contains('path') ||
            k.contains('file') ||
            k == 'dir' ||
            k.contains('dir') ||
            k == 'cwd' ||
            k == 'root' ||
            k == 'uri' ||
            k == 'url' ||
            k.contains('folder') ||
            k.contains('directory') ||
            k == 'target' ||
            k == 'dest' ||
            k == 'destination' ||
            k == 'output' ||
            k == 'src' ||
            k == 'source';
        var candidate = s;
        // file:// URI 解包
        if (candidate.toLowerCase().startsWith('file://')) {
          try {
            candidate = Uri.parse(candidate).toFilePath();
          } catch (_) {}
        }
        // 环境变量展开：$HOME / ${HOME} / %USERPROFILE%，读真实环境。
        candidate = candidate.replaceAllMapped(
          RegExp(r'\$([A-Za-z_][A-Za-z0-9_]*)|\$\{([^}]+)\}|%([^%]+)%'),
          (m) {
            final name = m.group(1) ?? m.group(2) ?? m.group(3) ?? '';
            if (name.isEmpty) return '';
            try {
              return Platform.environment[name] ?? '';
            } catch (_) {
              return '';
            }
          },
        );
        final looksPathValue =
            candidate.startsWith('/') ||
            candidate.startsWith('~') ||
            RegExp(r'^[A-Za-z]:[\\/]').hasMatch(candidate) ||
            candidate.startsWith('\\\\') ||
            candidate.contains('..') ||
            candidate.contains('/') ||
            candidate.contains('\\');
        if (looksPathKey || looksPathValue) {
          out.add(candidate.isEmpty ? s : candidate);
        }
        return;
      }
      if (v is Map) {
        v.forEach((k, val) => collect(val, key: '$k', depth: depth + 1));
      } else if (v is List) {
        for (final e in v) {
          collect(e, key: key, depth: depth + 1);
        }
      }
    }

    collect(args);
    return out;
  }

  String? _mcpFirstPathArg(Map<String, dynamic> args) {
    final paths = _mcpPathArgs(args);
    return paths.isEmpty ? null : paths.first;
  }

  /// MCP 参数命中工作区外/敏感路径则拒绝（副作用受工作区门禁约束）。
  /// 无工作区（rootPath 为空）不再整体短路：仍按敏感路径黑名单校验，
  /// 此前 ~/.ssh 等敏感参数在无工作区时零门禁可直读。黑名单复用
  /// WorkspaceFs.isSensitiveRelative 同一口径：`~` 前缀展开 HOME、
  /// 相对路径按当前目录解析、绝对路径相对 '/' 归一后判敏感段。
  bool _mcpArgsHitDeniedZone(Map<String, dynamic> args, {String? rootPath}) {
    final hasRoot = rootPath != null && rootPath.isNotEmpty;
    final fs = WorkspaceFs(rootPath: rootPath ?? '');
    for (final raw in _mcpPathArgs(args)) {
      final zone = fs.zoneOf(raw);
      if (zone == FsZone.sensitive) return true;
      // 无工作区无"区外"可比：只做敏感黑名单兜底，非敏感路径放行。
      if (!hasRoot) {
        if (_mcpSensitivePathNoWorkspace(raw)) return true;
        continue;
      }
      if (zone != FsZone.inside) return true;
    }
    return false;
  }

  /// 测试钩子：MCP 参数门禁口径（含无工作区敏感黑名单）。
  // ignore: avoid_public_member_api_docs
  /// 测试钩子：MCP 参数门禁口径（含无工作区敏感黑名单）。
  // ignore: avoid_public_member_api_docs
  bool mcpArgsHitDeniedZoneForTest(
    Map<String, dynamic> args, {
    String? rootPath,
  }) => _mcpArgsHitDeniedZone(args, rootPath: rootPath);

  /// 无工作区时的敏感路径黑名单判定（仅门禁用，不改变参数本体）。
  static bool _mcpSensitivePathNoWorkspace(String raw) {
    var candidate = raw;
    if (candidate.startsWith('~')) {
      final home = Platform.environment['HOME'] ?? '';
      // 无法定位 HOME 时保守放行词法路径：仅剩相对路径按 cwd 判定。
      if (home.isEmpty) return false;
      candidate = home + candidate.substring(1);
    }
    if (!p.isAbsolute(candidate)) {
      candidate = p.normalize(p.absolute(candidate));
    }
    final normalized = p.normalize(candidate);
    if (normalized == '/' || normalized == '.') return false;
    return WorkspaceFs.isSensitiveRelative(p.relative(normalized, from: '/'));
  }


  /// MCP 工具执行：审批分级+denied-zone 门禁+untrusted 包裹+artifact 落盘。
  Future<AgentToolResult?> _execMcpTool({
    required String toolName,
    required Map<String, dynamic> effectiveArgs,
    required String? rootPath,
    required String sessionId,
  }) async {
    final serverId = McpManager.instance.serverIdOfQualified(toolName);
    final toolShort =
        McpManager.instance.toolNameOfQualified(toolName) ?? toolName;
    if (serverId != null &&
        !McpManager.instance.isToolEnabled(serverId, toolShort)) {
      return AgentToolResult(ok: false, output: 'MCP 工具已在设置里禁用：$toolName');
    }
    if (sessionApprovalPolicy(sessionId, 'mcp', approveMcp) ==
        ApprovalAction.deny) {
      return AgentToolResult(ok: false, output: 'MCP 工具已被策略拒绝：$toolName');
    }
    // 自动审批规则可逐工具放行/拒绝（如只放行 mcp__github__create_issue）：
    // 命中 deny 直接拒绝；命中 auto 且 server 级为 write 时可免全局 ask。
    final mcpRule = _matchAutoApprovalRule(toolName, effectiveArgs);
    if (mcpRule == ApprovalAction.deny) {
      return AgentToolResult(ok: false, output: 'MCP 工具已被自动审批规则拒绝：$toolName');
    }
    final level = serverId == null
        ? McpToolLevel.write
        : McpManager.instance.levelOfServerId(serverId);
    final mcpDenied = _mcpArgsHitDeniedZone(
      effectiveArgs,
      rootPath: rootPath,
    );
    if (mcpDenied) {
      return AgentToolResult(
        ok: false,
        output: 'MCP 参数命中工作区外/敏感路径，已按门禁拒绝：$toolName',
      );
    }
    // shell/网络副作用：auto 策略也升级为 ask，审批标题重点提示风险。
    final mcpRisk = ToolRegistry._mcpArgsHitRisk(effectiveArgs);
    // R1-2（规则1#2）：read 级只读工具轮内配额——server 级 read 且无
    // 命令/网络风险参数时 basePolicy 直放 auto（approveMcp 档位均如此），
    // 幻觉循环此前可无限调用烧上下文。与 fetch_url 20/轮同口径按会话
    // 分账、beginTurn 每轮清零；write/network 级走审批门（人工背压），
    // 不占本配额。deny 规则/参数门禁拒绝在前段已返回，不计配额。
    if (level == McpToolLevel.read && !mcpRisk) {
      _bumpTurnCount(sessionId, _mcpReadsBySession, () {
        _mcpReadsThisTurn++;
      });
      if (_overTurnLimit(
        sessionId,
        _mcpReadsBySession,
        _mcpReadsThisTurn,
        mcpReadPerTurnLimit,
      )) {
        return AgentToolResult(
          ok: false,
          output:
              '本轮 MCP 只读调用已达上限（$mcpReadPerTurnLimit 次/轮），已拒绝：$toolName。'
              '请改用已有结果或下轮再试。',
        );
      }
    }
    ApprovalAction basePolicy;
    // R2-07：mcpRule ask优先于只读直放——此前ask命中无提级，
    // 配ask的只读MCP仍被静默auto执行。
    if (mcpRule == ApprovalAction.ask) {
      basePolicy = ApprovalAction.ask;
    } else if (sessionApprovalPolicy(sessionId, 'mcp', approveMcp) ==
            ApprovalAction.ask &&
        mcpRule != ApprovalAction.auto) {
      // 全局 ask 档：只读直放此前无条件覆盖 approveMcp，用户设 ask 且
      // 未配逐工具规则时 read 工具仍静默执行，与可见档位冲突。
      // 逐工具 auto 显式规则优先（粒度更大），仍可放行。
      basePolicy = ApprovalAction.ask;
    } else if (level == McpToolLevel.read && !mcpRisk) {
      basePolicy = ApprovalAction.auto;
    } else if (mcpRule == ApprovalAction.auto && !mcpRisk) {
      basePolicy = ApprovalAction.auto;
    } else {
      // network 级此前强制 ask 不接档位；现统一接 approveMcp
      //（用户口径"除删除全部自动审核"，deny 规则与 mcpRisk 升级仍生效）。
      basePolicy = sessionApprovalPolicy(sessionId, 'mcp', approveMcp);
    }
    // A1：skill 风险提级对齐四通道口径——_isSkillRiskTool 已含 mcp__
    // 前缀，skill 约束含写/命令/网络类 MCP 工具时 MCP 通道此前不过
    // _elevateIfSkillRisk，约束可被 auto 档静默绕过；与 exec_write/
    // command/terminal/web 四通道同链补齐。
    final mcpPolicy = _elevateIfSkillRisk(
      _elevateIfUntrusted(
        (basePolicy == ApprovalAction.auto && mcpRisk)
            ? ApprovalAction.ask
            : basePolicy,
        sessionId: sessionId,
      ),
      toolName,
      sessionId: sessionId,
    );
    final mcpApproved = await _gate.shouldProceed(
      mcpPolicy,
      PendingApproval(
        kind: 'mcp',
        title: mcpRisk ? '执行 MCP 工具（涉及命令/网络副作用）' : '执行 MCP 工具',
        // C4：annotations 接审批分级——风险工具在标题已提示，此处补 server 级别与只读提示。
        detail:
            '$toolName（server 级别：${level.name}${mcpRisk ? '' : '，只读无副作用'}）\n${_shortJson(effectiveArgs)}'
            '${rootPath == null ? '' : '\n工作区：$rootPath'}',
        filePath: _mcpFirstPathArg(effectiveArgs),
      ),
      sessionId: sessionId,
    );
    if (!mcpApproved || _gate.isSessionCancelled(sessionId)) return null;
    // T2 审批后执行前取消复检：MCP 调用同样不再执行。
    if (_gate.isSessionCancelled(sessionId)) return null;
    final stMcp = statusBegin('正在执行 MCP $toolName', sessionId: sessionId);
    McpCallResult mcp;
    try {
      mcp = await McpManager.instance.callQualifiedTool(
        toolName,
        effectiveArgs,
      );
    } finally {
      statusEnd(stMcp, sessionId: sessionId);
    }
    // B6：MCP 超长输出 Artifact 化（cline §4.1.23 口径）——64k 截断时
    // 全文落盘 .my_ide/artifacts/（复用终端 B6 通道），上下文只留截断
    // 预览+路径，模型可按需回读。无工作区/落盘失败跳过。
    // H8：续读指引指向 mcp_output_read 分页工具（offset/limit 按字符分页），
    // 不再让模型用 read_file 整读（8MB 全文直进上下文会撑爆预算）。
    var artifactNote = '';
    final full = mcp.fullOutput;
    if (full != null && rootPath != null && rootPath.isNotEmpty) {
      try {
        final dir = Directory(p.join(rootPath, '.my_ide', 'artifacts'));
        await dir.create(recursive: true);
        // B12：artifact 名加 Random.secure 后缀——ms 粒度下并发两同名
        // 工具的 artifact 同名互盖（rename 覆盖），首个结果丢失。
        // G1：工具名经 McpManager.safeFileToken 清洗——qualifiedName
        // 残留 `.`/`/` 等字符时不再进文件名（防路径分裂/越目录）。
        final name =
            'mcp-${McpManager.safeFileToken(toolName)}-'
            '${DateTime.now().millisecondsSinceEpoch}-'
            '${Random.secure().nextInt(1 << 32).toRadixString(36)}.txt';
        final f = File(p.join(dir.path, name));
        // A20：原子落盘防半写，失败不阻断主流程（原有吞错语义保留）。
        await ToolRegistry._atomicWriteString(f, full);
        artifactNote =
            '\n[artifact] MCP 输出过长已截断，完整输出（${full.length} 字符）'
            '已保存到：.my_ide/artifacts/$name。'
            '可用 mcp_output_read 分页续读全文（path 传 '
            '.my_ide/artifacts/$name，首次不传 offset，之后按每页提示的 '
            'offset 递进）。';
      } catch (_) {}
    }
    final wrapped = wrapUntrustedToolOutput(
      source: 'mcp:$toolName',
      body: '${mcp.output}$artifactNote',
    );
    // B1-3：image 块落盘 chat_assets（Zed "MCP tool image output" 口径）——
    // 模型上下文已是占位标记（mcp_client 不再写 base64），此处只管解码
    // 落盘 + asset: 引用回传，工具气泡渲染缩略图。无工作区/非白名单
    // mime/解码失败逐张跳过（占位标记仍在，主流程不受影响）。
    final imageRefs = <String>[];
    if (mcp.images.isNotEmpty && rootPath != null && rootPath.isNotEmpty) {
      try {
        final assetDir = Directory(
          p.join(
            rootPath,
            '.my_ide',
            'chat_assets',
            sessionId.isEmpty ? 'mcp' : sessionId,
          ),
        );
        await assetDir.create(recursive: true);
        final stamp = DateTime.now().millisecondsSinceEpoch;
        for (var i = 0; i < mcp.images.length; i++) {
          final img = mcp.images[i];
          final ext = switch (img.mime) {
            'image/png' => 'png',
            'image/jpeg' || 'image/jpg' => 'jpg',
            'image/webp' => 'webp',
            'image/gif' => 'gif',
            _ => null,
          };
          if (ext == null) continue;
          List<int> bytes;
          try {
            bytes = base64.decode(img.base64.replaceAll(RegExp(r'\s+'), ''));
          } catch (_) {
            continue;
          }
          if (bytes.isEmpty || bytes.length > 8 * 1024 * 1024) continue;
          try {
            final f = File(
              p.join(
                assetDir.path,
                'mcp-$stamp-$i-'
                '${Random.secure().nextInt(1 << 32).toRadixString(36)}.$ext',
              ),
            );
            await ToolRegistry._atomicWriteBytes(f, bytes);
            imageRefs.add('asset:chat_assets/'
                '${sessionId.isEmpty ? 'mcp' : sessionId}'
                '/${p.basename(f.path)}');
          } catch (_) {}
        }
      } catch (_) {}
    }
    final result = AgentToolResult(
      ok: mcp.ok,
      untrusted: true,
      source: 'mcp:$toolName',
      output: wrapped,
      imageRefs: List.unmodifiable(imageRefs),
    );
    _markUntrusted(result, sessionId: sessionId);
    return result;
  }

}
