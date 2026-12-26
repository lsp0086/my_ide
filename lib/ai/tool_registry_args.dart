part of 'tool_registry.dart';

/// 工具参数校验模型
/// 参数校验+归一化：缺参拒收不落空文件，timeout/长度分页钳制。
class ToolArgs {
  ToolArgs._();

  // ignore: library_private_types_in_public_api
  static _ToolArgsCheck validate(String toolName, Map<String, dynamic> args) {
    final out = Map<String, dynamic>.from(args);

    String str(String key, {bool required = false, int maxLen = 0}) {
      final v = out[key];
      // 标量口径（C9）：Map/List 入参此前经 '$v' 转成 "{...}" 乱码串
      // 通过必填/长度检查直达工具层（乱码路径/命令）。仅 String/num/bool
      // 标量可转字符串，复合类型显式拒绝回填模型。
      if (v is Map || v is List) {
        throw _ArgsError('$toolName $key 必须为字符串（收到复合类型），已拒绝');
      }
      final s = v == null ? '' : '$v';
      if (required && s.trim().isEmpty) {
        throw _ArgsError('$toolName 缺少必填参数：$key');
      }
      // 超长直接拒绝：此前静默 substring 截断，write content/edit old-new
      // 截断后落盘即静默半写，path/command 截断即错文件/变义，
      // 与 apply_patch 拒绝口径对齐（开源 Resilient Write：fail transparently）。
      if (maxLen > 0 && s.length > maxLen) {
        throw _ArgsError(
          '$toolName $key 过长（${s.length}>$maxLen），已拒绝（防截断半写），请分片/缩短后重试',
        );
      } else if (v != null && v is! String) {
        out[key] = s;
      }
      return out[key] == null ? '' : '${out[key]}';
    }

    // 数字参数类型校验（20h/20j）：缺省放行（可选参），给出时必须是
    // 可解析数字——防幻觉对象/字符串直发 CDP。
    void numOf(String key, {bool required = false}) {
      final v = out[key];
      if (v == null) {
        if (required) throw _ArgsError('$toolName 缺少必填参数：$key');
        return;
      }
      if (v is num) {
        if (!v.isFinite) {
          throw _ArgsError('$toolName $key 非法（需有限数字）');
        }
        return;
      }
      final n = num.tryParse('$v'.trim());
      if (n == null || !n.isFinite) {
        throw _ArgsError('$toolName $key 非法（需有限数字）');
      }
      out[key] = n;
    }

    int boundedInt(String key, int def, int min, int max) {
      final v = out[key];
      // A8：不可解析字符串显式拒绝而非静默回落 def——幻觉数字参数
      // （read_file offset="abc"）此前被悄悄吞成 0，与 numOf/computerCoord
      // 的拒绝口径分裂，错误无法回填给模型。合法 num 才按 def 缺省。
      if (v == null) {
        out[key] = def.clamp(min, max);
        return out[key] as int;
      }
      if (v is num && !v.isFinite) {
        throw _ArgsError('$toolName $key 非法（需有限整数）');
      }
      // 浮点口径统一（C9）：非整数 num 此前 toInt 静默取整（200.9→200），
      // 与字符串 "1.5" 拒绝口径分裂。非整数值一律拒绝回填模型。
      if (v is num && v.toInt() != v) {
        throw _ArgsError('$toolName $key 非法（需整数）');
      }
      final n = v is num ? v.toInt() : int.tryParse('$v'.trim());
      if (n == null) {
        throw _ArgsError('$toolName $key 非法（需整数）');
      }
      out[key] = n.clamp(min, max);
      return out[key] as int;
    }

    // C9：coordinate_space 枚举校验——仅 normalized/pixels 合法（归一小写），
    // 非法值（如 "pixel"）此前静默回落 normalized 致高分屏坐标错移。
    _ToolArgsCheck? checkCoordinateSpace(Map<String, dynamic> m) {
      final raw = m['coordinate_space'];
      if (raw == null) return null;
      final v = '$raw'.trim().toLowerCase();
      if (v != 'normalized' && v != 'pixels') {
        return _ToolArgsCheck.fail(
          'coordinate_space 非法：$raw（仅 normalized/pixels）',
        );
      }
      m['coordinate_space'] = v;
      return null;
    }

    // computer-use 屏幕坐标：必填时必须为 0~10000 整数，缺参/越界直接拒绝
    // （防模型幻觉负坐标或归一化小数直透到底层误点）。
    // A7：num 形态也校验整数性——0.6→0 / 99.9→99 的静默 toInt 取整会
    // 把取整误差直透底层点击坐标（与防误点初衷相悖），非整数值一律拒绝。
    void computerCoord(String key) {
      final v = out[key];
      final int? n;
      if (v is num) {
        if (!v.isFinite) {
          throw _ArgsError('$toolName $key 非法（需 0~10000 整数屏幕像素）');
        }
        n = v is int ? v : (v.toInt() == v ? v.toInt() : null);
      } else {
        final s = '$v'.trim();
        n = s.isEmpty ? null : int.tryParse(s);
      }
      if (n == null || n < 0 || n > 10000) {
        throw _ArgsError('$toolName $key 非法（需 0~10000 整数屏幕像素）');
      }
      out[key] = n;
    }

    try {
      switch (toolName) {
        case 'read_file':
          str('path', required: true, maxLen: 1024);
          // 默认 2000 行：此前默认 200，读 300 行的文件就要多轮往返，模型索性
          // 改用 run_command cat（既绕开审批语义又丢行号锚定）。Cline / Roo /
          // Claude Code 的 read_file 默认同为 2000 行，这里对齐。
          boundedInt('limit', 2000, 1, 2000);
          boundedInt('offset', 0, 0, 1000000);
          // 第6轮-B11：anchor/refresh 补钳制——schema（core:16-19）声明
          // integer/boolean，此前校验层缺失：字符串 "12" 经 as num? 静默变
          // null，锚定读退化为普通切片（与 A7/A8 显式拒绝口径分裂）。
          boundedInt('anchor', 0, 0, 1 << 30);
          if (out['refresh'] != null && out['refresh'] is! bool) {
            return _ToolArgsCheck.fail('read_file refresh 必须为布尔值');
          }
          break;
        case 'list_files':
          // A1：此前缺分支，validate 走 default 直接报“未知工具”，
          // Registry 层 list_files 恒被拒绝（直调 AgentTools 可用，经 Registry 全拦）。
          // 与 read_media/git_status 同口径：path 可选，仅钳长度。
          str('path', maxLen: 1024);
          break;
        case 'write_file':
          str('path', required: true, maxLen: 1024);
          final content = str('content', maxLen: 500000);
          if (content.isEmpty) {
            return _ToolArgsCheck.fail('write_file 缺少 content，拒绝落空文件');
          }
          break;
        case 'edit_file':
          str('path', required: true, maxLen: 1024);
          str('oldText', required: true, maxLen: 100000);
          // newText 必填对齐 schema required——缺失/null 拒（此前漏传以
          // 空串静默删除原文）；显式空串为合法删除意图，放行。
          if (out['newText'] == null) {
            return _ToolArgsCheck.fail('edit_file 缺少 newText');
          }
          str('newText', maxLen: 100000);
          break;
        case 'apply_patch':
          if (out['patches'] is! List || (out['patches'] as List).isEmpty) {
            return _ToolArgsCheck.fail('apply_patch 缺少 patches');
          }
          // R1-补丁上限统一20——此前此处允50而执行层限20，
          // 21-50补丁可过校验过预览过审批，到执行才失败浪费人工审批。
          // 与 _planPatch(20) 同口径，预览期即拒（Aider undo口径：小批量可回滚）。
          if ((out['patches'] as List).length > 20) {
            return _ToolArgsCheck.fail('apply_patch patches 过多（>20），已拒绝，请分批');
          }
          // 补丁子项校验：单文件 newText 上限，
          // 避免绕过 write_file 500k 落超大文件。
          // B4：path 可由 diff 头解析（schema 描述"path 可省略取 diff 头"）
          // ——此前强制 path 非空使 _planPatch 的 diff 头路径回退成死代码。
          // path 为空但 diff 含 +++ 文件头路径时放行，执行层 _planPatch
          // 仍按 ---/+++ + @@ 完整解析并兜底拒绝（无路径即报错）。
          for (final item in (out['patches'] as List)) {
            if (item is! Map) {
              return _ToolArgsCheck.fail('apply_patch patches 项必须是对象');
            }
            final path = '${item['path'] ?? ''}'.trim();
            if (path.isEmpty) {
              final diff = '${item['diff'] ?? ''}';
              final head = RegExp(
                r'^\+\+\+[ \t]+(.+)$',
                multiLine: true,
              ).firstMatch(diff)?.group(1)?.trim();
              if (diff.trim().isEmpty || head == null || head.isEmpty) {
                return _ToolArgsCheck.fail(
                  'apply_patch patch 缺少合法 path（diff 需含 +++ 文件头路径）',
                );
              }
            } else if (path.length > 1024) {
              return _ToolArgsCheck.fail('apply_patch patch path 过长（>1024）');
            }
            // diff 体积钳制：此前仅 path 为空时读取 diff 提取路径，无长度
            // 上限，20 项 × 数 MB diff 可穿透校验直达执行层内存放大。
            final diffText = '${item['diff'] ?? ''}';
            if (diffText.length > 100000) {
              return _ToolArgsCheck.fail('apply_patch $path diff 过大（>100k）');
            }
            final newText = '${item['newText'] ?? ''}';
            if (newText.length > 100000) {
              return _ToolArgsCheck.fail('apply_patch $path newText 过大（>100k）');
            }
            final oldText = '${item['oldText'] ?? ''}';
            if (oldText.length > 100000) {
              return _ToolArgsCheck.fail('apply_patch $path oldText 过大（>100k）');
            }
          }
          break;
        case 'delete_file':
        case 'move_file':
          if (toolName == 'move_file') {
            str('from', required: true, maxLen: 1024);
            str('to', required: true, maxLen: 1024);
            str('path', maxLen: 1024);
            str('newPath', maxLen: 1024);
          } else {
            str('path', required: true, maxLen: 1024);
          }
          break;
        case 'make_dir':
          str('path', required: true, maxLen: 1024);
          break;
        case 'copy_file':
          str('from', required: true, maxLen: 1024);
          str('to', required: true, maxLen: 1024);
          break;
        case 'set_executable':
          str('path', required: true, maxLen: 1024);
          break;
        case 'read_media':
          // schema required path（exec:264）——此前可选致缺参直达工具层。
          str('path', required: true, maxLen: 1024);
          break;
        case 'git_status':
        case 'git_diff':
        case 'git_preflight':
          str('path', maxLen: 1024);
          if (toolName == 'git_diff') boundedInt('contextLines', 3, 0, 20);
          // C10：字符串布尔漂移——staged:"false" 经 ==true 判假、
          // includeUntracked:"false" 经 !=false 判真，语义反转。
          for (final k in const ['staged', 'includeUntracked']) {
            if (out[k] != null && out[k] is! bool) {
              return _ToolArgsCheck.fail('$toolName $k 必须为 bool');
            }
          }
          break;
        case 'git_blame':
          // 第6轮-B13：path 对齐 schema required（core:124 声明 required:
          // ['path']）——此前校验层全可选，缺 path 直到工具层才失败，
          // 两层契约反向分裂。git_blame 从组合 case 拆出单独收紧。
          str('path', required: true, maxLen: 1024);
          boundedInt('startLine', 1, 1, 1 << 30);
          boundedInt('lineCount', 20, 1, 200);
          break;
        case 'repo_map':
          break;
        case 'semantic_search':
          str('query', required: true, maxLen: 500);
          boundedInt('maxResults', 20, 1, 50);
          break;
        case 'lsp_definition':
        case 'lsp_references':
          str('path', required: true, maxLen: 1024);
          // schema required line/character（write:200,218）——缺省填 0
          // 会静默跳到文件头误导模型，改为必填（有参零值仍合法）。
          if (out['line'] == null) {
            return _ToolArgsCheck.fail('$toolName 缺少 line');
          }
          if (out['character'] == null) {
            return _ToolArgsCheck.fail('$toolName 缺少 character');
          }
          boundedInt('line', 0, 0, 1 << 30);
          boundedInt('character', 0, 0, 1 << 30);
          break;
        case 'terminal_create':
          break;
        case 'terminal_write':
          str('sessionId', maxLen: 128);
          str('id', maxLen: 128);
          str('input', maxLen: 8000);
          str('command', maxLen: 8000);
          // C4：原始存在性先存——boundedInt 回填后 cols/rows 永不为 null，
          // 纯 resize 分支此前恒假不可达。
          final hasResize = out['cols'] != null || out['rows'] != null;
          boundedInt('cols', 0, 0, 500);
          boundedInt('rows', 0, 0, 200);
          if ('${out['input'] ?? out['command'] ?? ''}'.trim().isEmpty &&
              hasResize) {
            // 纯 resize（仅 cols/rows）合法；既无输入也无尺寸才是空写。
          } else if ('${out['input'] ?? out['command'] ?? ''}'.trim().isEmpty) {
            return _ToolArgsCheck.fail('terminal_write 缺少 input（写入内容）');
          }
          if ('${out['sessionId'] ?? out['id'] ?? ''}'.trim().isEmpty) {
            return _ToolArgsCheck.fail('terminal_write 缺少 sessionId');
          }
          break;
        case 'terminal_poll':
        case 'terminal_kill':
          str('sessionId', maxLen: 128);
          str('id', maxLen: 128);
          if (toolName == 'terminal_poll') boundedInt('tail', 60, 1, 200);
          if ('${out['sessionId'] ?? out['id'] ?? ''}'.trim().isEmpty) {
            return _ToolArgsCheck.fail('$toolName 缺少 sessionId');
          }
          break;
        case 'run_command':
          str('command', required: true, maxLen: 8000);
          boundedInt('timeout', 60, 5, 300);
          // B20：background 必须为布尔——字符串 "true" 语义漂移且此前
          // 绕过沙箱期后台拒绝判据（'true' == true 恒 false），显式拒绝。
          if (out['background'] != null && out['background'] is! bool) {
            return _ToolArgsCheck.fail('run_command background 必须为布尔值');
          }
          // 第6轮-B2：run_in_background 别名同口径校验并归一到 background——
          // schema 声明该别名、执行层（terminal wantBackground）也认，
          // 此前 ToolArgs 不校验：别名字符串 "true" 既逃过类型检查又逃过
          // 沙箱期后台拒绝判据（判据只读 background），沙箱外起后台进程。
          if (out['run_in_background'] != null &&
              out['run_in_background'] is! bool) {
            return _ToolArgsCheck.fail('run_command run_in_background 必须为布尔值');
          }
          if (out['run_in_background'] != null && out['background'] == null) {
            out['background'] = out['run_in_background'];
          }
          break;
        case 'poll_task':
          str('taskId', required: true, maxLen: 128);
          boundedInt('tail', 60, 1, 200);
          // schema 口径：wait 为 boolean（true=阻塞等结束）、waitSeconds
          // 缺省 30。此前 boundedInt('wait') 使 wait:true 被拒、wait:1
          // 静默不等待（执行层 ==true 判假）。现统一归一：bool 原样、
          // 正数秒视为 true 并钳制到 waitSeconds，两形态同效。
          final waitRaw = out['wait'];
          if (waitRaw is bool) {
            out['wait'] = waitRaw;
          } else if (waitRaw is num && waitRaw.isFinite) {
            final secs = waitRaw.toInt().clamp(0, 300);
            out['wait'] = secs > 0;
            out['waitSeconds'] ??= secs;
          } else if (waitRaw != null) {
            return _ToolArgsCheck.fail('poll_task wait 必须为布尔或秒数');
          }
          boundedInt('waitSeconds', 30, 0, 300);
          if (out['kill'] != null && out['kill'] is! bool) {
            return _ToolArgsCheck.fail('poll_task kill 必须为布尔值');
          }
          break;
        case 'switch_mode':
          // T37：mode 必填且仅 agent/plan；reason 可选 ≤200。
          final m = '${out['mode'] ?? ''}'.trim().toLowerCase();
          if (m != 'agent' && m != 'plan') {
            return _ToolArgsCheck.fail('switch_mode mode 仅支持 agent / plan');
          }
          out['mode'] = m;
          str('reason', maxLen: 200);
          break;
        case 'search_text':
          str('query', required: true, maxLen: 500);
          str('path', maxLen: 1024);
          str('include', maxLen: 500);
          boundedInt('contextLines', 0, 0, 5);
          boundedInt('maxResults', 50, 1, 200);
          // 第6轮-B12：excludeDirs 数组元素钳制（schema core:59 声明
          // string 数组，此前 ToolArgs 不校验——非字符串元素直达
          // 搜索层按路径拼接即类型异常）。
          final excludeDirs = out['excludeDirs'];
          if (excludeDirs != null) {
            if (excludeDirs is! List) {
              return _ToolArgsCheck.fail('search_text excludeDirs 必须是数组');
            }
            if (excludeDirs.length > 50) {
              return _ToolArgsCheck.fail('search_text excludeDirs 最多 50 项');
            }
            for (final d in excludeDirs) {
              if (d is! String || d.trim().isEmpty) {
                return _ToolArgsCheck.fail(
                  'search_text excludeDirs 元素必须为非空字符串',
                );
              }
            }
          }
          break;
        case 'web_search':
          // I6：query 必填（schema 同步声明）；限长防超大查询。
          str('query', required: true, maxLen: 2000);
          break;
        case 'fetch_url':
          str('url', required: true, maxLen: 2048);
          boundedInt('maxChars', 8000, 500, 20000);
          break;
        case 'browser_open':
          // C1：html= 本地渲染（≤256KB）与 url 二选一——传 html 时 url 可省
          // （导航 about:blank 后 Page.setDocumentContent 挂内容）。
          final openHtml = '${out['html'] ?? ''}';
          if (openHtml.trim().isNotEmpty) {
            if (openHtml.length > 256 * 1024) {
              return _ToolArgsCheck.fail('browser_open html 超限（>256KB），已拒绝');
            }
            str('url', maxLen: 2048);
          } else {
            str('url', required: true, maxLen: 2048);
          }
          // R2-M4：waitFrames 可选 bool，不传默认关。
          if (out['waitFrames'] != null && out['waitFrames'] is! bool) {
            return _ToolArgsCheck.fail('browser_open waitFrames 必须为 bool');
          }
          // G-B9：waitUntil 档位（默认 load）。
          final wu = '${out['waitUntil'] ?? 'load'}'.trim().toLowerCase();
          if (wu != 'load' &&
              wu != 'commit' &&
              wu != 'domcontentloaded' &&
              wu != 'networkidle') {
            return _ToolArgsCheck.fail(
              'browser_open waitUntil 非法（load/commit/domcontentloaded/networkidle）',
            );
          }
          out['waitUntil'] = wu;
          // G-B3：newContext 可选 bool（配 newTab 建独立上下文）。
          if (out['newContext'] != null && out['newContext'] is! bool) {
            return _ToolArgsCheck.fail('browser_open newContext 必须为 bool');
          }
          // G-B2：certBypass 可选 bool（默认关，开启记审计）。
          if (out['certBypass'] != null && out['certBypass'] is! bool) {
            return _ToolArgsCheck.fail('browser_open certBypass 必须为 bool');
          }
          // 第6轮-B12：newTab/initScript/bindingName/basicAuth* 补钳制——
          // schema（browser.dart:41-65）声明但此前 ToolArgs 无校验，
          // 错类型/超长值直达执行层（bindingName 进 JS 标识符位）。
          if (out['newTab'] != null && out['newTab'] is! bool) {
            return _ToolArgsCheck.fail('browser_open newTab 必须为 bool');
          }
          str('initScript', maxLen: 8000);
          str('bindingName', maxLen: 64);
          final openBinding = '${out['bindingName'] ?? ''}';
          if (openBinding.isNotEmpty &&
              !RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$').hasMatch(openBinding)) {
            return _ToolArgsCheck.fail('browser_open bindingName 必须是合法 JS 标识符');
          }
          str('basicAuthUser', maxLen: 512);
          str('basicAuthPassword', maxLen: 512);
          break;
        case 'browser_read':
          boundedInt('maxChars', 8000, 500, 20000);
          // 第6轮-B12：view/output_schema/frameId/frameUrl 补钳制。
          final readView = '${out['view'] ?? ''}'.trim().toLowerCase();
          if (readView.isNotEmpty) {
            if (readView != 'text' && readView != 'ax') {
              return _ToolArgsCheck.fail('browser_read view 仅支持 text/ax');
            }
            out['view'] = readView;
          }
          str('output_schema', maxLen: 8000);
          str('frameId', maxLen: 128);
          str('frameUrl', maxLen: 2048);
          break;
        // C15：browser_attach——连接外部已运行浏览器。cdpEndpoint 必填，
        // 长度与 schema/execute 同口径（300 上限，形态由 dispatch 校验）。
        case 'browser_attach':
          str('cdpEndpoint', maxLen: 300);
          final attachEp = '${out['cdpEndpoint'] ?? ''}'.trim();
          if (attachEp.isEmpty) {
            return _ToolArgsCheck.fail('browser_attach 缺少 cdpEndpoint');
          }
          break;
        case 'browser_wait':
          str('selector', maxLen: 500);
          str('text', maxLen: 500);
          str('waitValue', maxLen: 500);
          str('condition', maxLen: 32);
          str('waitMode', maxLen: 32);
          str('urlPattern', maxLen: 500);
          boundedInt('timeout', 10, 1, 30);
          final cond = '${out['condition'] ?? ''}'.trim();
          if (cond.isNotEmpty && cond != 'networkIdle') {
            return _ToolArgsCheck.fail(
              'browser_wait 不支持的 condition：$cond（可选 networkIdle）',
            );
          }
          // C3：waitMode 事件档（request/response/networkIdleEvent）单独
          // 合法——此前校验层强制 selector/text，事件档在 Registry 层
          // 恒不可达。枚举与互斥在此拦截，工具层保持同口径复检。
          final waitMode = '${out['waitMode'] ?? ''}'.trim();
          if (waitMode.isNotEmpty) {
            const modes = {'request', 'response', 'networkIdleEvent'};
            if (!modes.contains(waitMode)) {
              return _ToolArgsCheck.fail(
                'browser_wait waitMode 非法：$waitMode（request/response/networkIdleEvent）',
              );
            }
            if (cond.isNotEmpty ||
                '${out['selector'] ?? ''}'.trim().isNotEmpty ||
                '${out['text'] ?? ''}'.trim().isNotEmpty ||
                '${out['waitValue'] ?? ''}'.trim().isNotEmpty) {
              return _ToolArgsCheck.fail(
                'browser_wait waitMode 不与 selector/text/waitValue/condition 组合',
              );
            }
            break;
          }
          if (cond.isEmpty &&
              '${out['selector'] ?? ''}'.trim().isEmpty &&
              '${out['text'] ?? ''}'.trim().isEmpty) {
            return _ToolArgsCheck.fail('browser_wait 缺少 selector/text（至少其一）');
          }
          break;
        case 'browser_pdf':
          str('pageRanges', maxLen: 200);
          final pdfScale = out['scale'];
          if (pdfScale != null &&
              (pdfScale is! num ||
                  !pdfScale.isFinite ||
                  pdfScale < 0.1 ||
                  pdfScale > 2.0)) {
            return _ToolArgsCheck.fail('browser_pdf scale 必须为 0.1~2.0 的有限数值');
          }
          if (out['landscape'] != null && out['landscape'] is! bool) {
            return _ToolArgsCheck.fail('browser_pdf landscape 必须为 bool');
          }
          // 第6轮-B12：headerTemplate/footerTemplate/margin*/preferCSSPageSize
          // 补钳制（schema browser.dart:286-314 声明 0~2 英寸数值）。
          str('headerTemplate', maxLen: 8000);
          str('footerTemplate', maxLen: 8000);
          for (final m in const [
            'marginTop',
            'marginBottom',
            'marginLeft',
            'marginRight',
          ]) {
            final mv = out[m];
            if (mv != null) {
              if (mv is! num || !mv.isFinite) {
                return _ToolArgsCheck.fail('browser_pdf $m 必须为有限数值');
              }
              if (mv < 0 || mv > 2) {
                return _ToolArgsCheck.fail('browser_pdf $m 必须在 0~2（英寸）');
              }
            }
          }
          if (out['preferCSSPageSize'] != null &&
              out['preferCSSPageSize'] is! bool) {
            return _ToolArgsCheck.fail(
              'browser_pdf preferCSSPageSize 必须为 bool',
            );
          }
          break;
        case 'browser_snapshot':
          boundedInt('maxNodes', 120, 20, 300);
          // 第6轮-B12：full/query/regex/boxes 补钳制（C6 隐藏模式参数）。
          if (out['full'] != null && out['full'] is! bool) {
            return _ToolArgsCheck.fail('browser_snapshot full 必须为 bool');
          }
          str('query', maxLen: 500);
          if (out['regex'] != null && out['regex'] is! bool) {
            return _ToolArgsCheck.fail('browser_snapshot regex 必须为 bool');
          }
          str('boxes', maxLen: 500);
          break;
        case 'browser_css':
          // C1：selector 必填，200 字符上限（querySelector 语义）。
          str('selector', required: true, maxLen: 200);
          // C9：pseudo 限长（forcePseudoState 条目，超长直透 CDP）。
          str('pseudo', maxLen: 64);
          str('frameId', maxLen: 256);
          str('frameUrl', maxLen: 2048);
          break;
        case 'browser_eval':
          str('js', required: true, maxLen: 8000);
          // R3-M9：userGesture 可选 bool。
          if (out['userGesture'] != null && out['userGesture'] is! bool) {
            return _ToolArgsCheck.fail('browser_eval userGesture 必须为 bool');
          }
          // C2：read_only 必须布尔——字符串 "true" 此前经 ==true 判假
          // 静默关闭只读保护（副作用表达式照常执行）。
          if (out['read_only'] != null && out['read_only'] is! bool) {
            return _ToolArgsCheck.fail('browser_eval read_only 必须为 bool');
          }
          str('frameId', maxLen: 256);
          str('frameUrl', maxLen: 2048);
          // 清单高1：contextId 可选 int（iframe 内 eval 用）。
          final evalContextId = out['contextId'];
          if (evalContextId is num &&
              (!evalContextId.isFinite ||
                  evalContextId.toInt() != evalContextId)) {
            return _ToolArgsCheck.fail('browser_eval contextId 需为有限整数');
          }
          if (evalContextId != null && evalContextId is! num) {
            final parsed = int.tryParse('$evalContextId'.trim());
            if (parsed == null) {
              return _ToolArgsCheck.fail('browser_eval contextId 非法');
            }
            out['contextId'] = parsed;
          }
          break;
        case 'browser_click':
          // A3-b：ref 与 selector 二选一（schema 与工具层 _click 口径）——
          // ref 非空（browser_snapshot 的 eN 编号）时 selector 不再必需，
          // 此前恒要求 selector 使 ref-only 定位被误拒。
          final clickRef = '${out['ref'] ?? ''}'.trim();
          str('selector', required: clickRef.isEmpty, maxLen: 500);
          str('ref', maxLen: 500);
          // R2-M5：force 可选 bool（跳过遮挡检查）。
          if (out['force'] != null && out['force'] is! bool) {
            return _ToolArgsCheck.fail('browser_click force 必须为 bool');
          }
          // 第6轮-B12：autoSnapshot 布尔钳制（工具层 _click 已消费
          // args['autoSnapshot']==true，schema 此前未声明、ToolArgs 未
          // 校验——类型漂移直达执行层）。
          if (out['autoSnapshot'] != null && out['autoSnapshot'] is! bool) {
            return _ToolArgsCheck.fail('browser_click autoSnapshot 必须为 bool');
          }
          str('frameId', maxLen: 256);
          str('frameUrl', maxLen: 2048);
          final chooser = out['fileChooserFiles'];
          if (chooser != null) {
            if (chooser is! List || chooser.length > 10) {
              return _ToolArgsCheck.fail(
                'browser_click fileChooserFiles 须为 ≤10 项数组',
              );
            }
          }
          break;
        case 'browser_fill':
          // A3-a：fields 批量填表时 selector 非必需——schema、工具层 _fill
          // （fields 数组逐项填充）与审批摘要均按 fields 形态放行，
          // ToolArgs 此前恒要求 selector，批量路径被误拒。
          final fillFields = out['fields'];
          str(
            'selector',
            required: !(fillFields is List && fillFields.isNotEmpty),
            maxLen: 500,
          );
          str('text', maxLen: 4000);
          // C9：批量/逐字/敏感参数——字符串布尔此前执行层 ==true 静默判假；
          // sensitive 真值进审批摘要须先结构校验（键≤64/值≤200/≤8 项）。
          if (out['slowly'] != null && out['slowly'] is! bool) {
            return _ToolArgsCheck.fail('browser_fill slowly 必须为 bool');
          }
          final fillSensitive = out['sensitive'];
          if (fillSensitive != null) {
            if (fillSensitive is! Map || fillSensitive.length > 8) {
              return _ToolArgsCheck.fail('browser_fill sensitive 必须是 ≤8 项的对象');
            }
            for (final e in fillSensitive.entries) {
              if ('${e.key}'.length > 64 || '${e.value}'.length > 200) {
                return _ToolArgsCheck.fail('browser_fill sensitive 键≤64、值≤200');
              }
            }
          }
          str('frameId', maxLen: 256);
          str('frameUrl', maxLen: 2048);
          if (fillFields is List) {
            if (fillFields.length > 20) {
              return _ToolArgsCheck.fail('browser_fill fields 最多 20 项');
            }
            for (final f in fillFields) {
              if (f is! Map) {
                return _ToolArgsCheck.fail('browser_fill fields 项必须为对象');
              }
              if (f['slowly'] != null && f['slowly'] is! bool) {
                return _ToolArgsCheck.fail(
                  'browser_fill fields[].slowly 必须为 bool',
                );
              }
            }
          } else if (fillFields != null) {
            return _ToolArgsCheck.fail('browser_fill fields 必须为数组');
          }
          break;
        case 'browser_console':
        case 'browser_network':
          boundedInt('tail', 60, 1, 200);
          // C5：分页归一（执行层钳 1~500 / ≥0）；字符串数字归一、浮点拒。
          boundedInt('limit', 500, 1, 500);
          boundedInt('offset', 0, 0, 1 << 30);
          // R4-BR2：urlContains 子串过滤（多 iframe 只看某页）。
          if (out['urlContains'] != null) {
            str('urlContains', maxLen: 512);
          }
          // G-B10：action=body（按 requestId/url 查响应体）。
          if (out['action'] != null) {
            final na = '${out['action']}'.trim().toLowerCase();
            if (na != 'body') {
              return _ToolArgsCheck.fail('browser_network action 仅支持 body');
            }
            out['action'] = na;
            str('requestId', maxLen: 128);
            str('url', maxLen: 2048);
          }
          break;
        case 'browser_screenshot':
          // G-B8：format/quality 参数面。
          if (out['format'] != null) {
            final fmt = '${out['format']}'.trim().toLowerCase();
            // A3-e：放行 webp——schema（enum jpeg/png/webp）与工具层
            // （agent_browser_tools_capture format webp，quality 生效）
            // 早已支持，Registry 此前仅放行 jpeg/png。
            if (fmt != 'jpeg' && fmt != 'png' && fmt != 'webp') {
              return _ToolArgsCheck.fail(
                'browser_screenshot format 非法（jpeg/png/webp）',
              );
            }
            out['format'] = fmt;
          }
          if (out['quality'] != null) {
            final qv = out['quality'];
            if (qv is num && !qv.isFinite) {
              return _ToolArgsCheck.fail('browser_screenshot quality 需为有限整数');
            }
            final q = qv is num ? qv.toInt() : int.tryParse('$qv'.trim());
            if (q == null || q < 1 || q > 100) {
              return _ToolArgsCheck.fail(
                'browser_screenshot quality 越界（1~100）',
              );
            }
            out['quality'] = q;
          }
          // C10：clip 尺寸上限（≤20000，页面坐标口径）+ 形状。
          final shotClip = out['clip'];
          if (shotClip != null) {
            if (shotClip is! Map) {
              return _ToolArgsCheck.fail('browser_screenshot clip 必须为对象');
            }
            for (final k in const ['x', 'y', 'width', 'height']) {
              final v = shotClip[k];
              if (v is num && (!v.isFinite || v < 0 || v > 20000)) {
                return _ToolArgsCheck.fail(
                  'browser_screenshot clip.$k 越界（0~20000）',
                );
              }
            }
          }
          if (out['optimizeForSpeed'] != null &&
              out['optimizeForSpeed'] is! bool) {
            return _ToolArgsCheck.fail(
              'browser_screenshot optimizeForSpeed 必须为 bool',
            );
          }
          break;
        case 'browser_reload':
        case 'browser_go_back':
        case 'browser_stop_loading':
        case 'browser_status':
        case 'browser_targets':
          break;
        case 'browser_switch':
          str('targetId', required: true, maxLen: 128);
          break;
        case 'browser_viewport':
          // R4-11：clear 可选 bool；非 clear 时 width/height 必填（缺参拒收，
          // 不用 boundedInt 默认值填充——缺参填 390x844 会静默模拟非预期视口）。
          if (out['clear'] != null && out['clear'] is! bool) {
            return _ToolArgsCheck.fail('browser_viewport clear 必须为 bool');
          }
          if (out['clear'] == true) break;
          int? viewportInt(String key) {
            final v = out[key];
            if (v == null) return null;
            if (v is num) {
              if (!v.isFinite) return null;
              return v.toInt();
            }
            final d = double.tryParse('$v'.trim());
            if (d == null || !d.isFinite) return null;
            return d.toInt();
          }

          final vw = viewportInt('width');
          final vh = viewportInt('height');
          if (vw == null || vh == null) {
            return _ToolArgsCheck.fail(
              'browser_viewport 需同时提供 width/height（或 clear:true 清除）',
            );
          }
          if (vw < 1 || vw > 10000 || vh < 1 || vh > 10000) {
            return _ToolArgsCheck.fail('browser_viewport 尺寸越界（宽高 1~10000）');
          }
          out['width'] = vw;
          out['height'] = vh;
          if (out['mobile'] != null && out['mobile'] is! bool) {
            return _ToolArgsCheck.fail('browser_viewport mobile 必须为 bool');
          }
          final viewportDsf = out['deviceScaleFactor'];
          if (viewportDsf != null &&
              (viewportDsf is! num ||
                  !viewportDsf.isFinite ||
                  viewportDsf < 0.1 ||
                  viewportDsf > 5)) {
            return _ToolArgsCheck.fail(
              'browser_viewport deviceScaleFactor 非法（0.1~5）',
            );
          }
          // 第6轮-B12：touch/maxTouchPoints 补钳制（schema browser.dart:723-730）。
          if (out['touch'] != null && out['touch'] is! bool) {
            return _ToolArgsCheck.fail('browser_viewport touch 必须为 bool');
          }
          boundedInt('maxTouchPoints', 5, 1, 10);
          break;

        case 'browser_user_agent':
          str('userAgent', required: true, maxLen: 500);
          break;
        case 'browser_emulate':
          // G2-5：kind 子命令（cpu/network）；clear 可选 bool；
          // cpu 模式 rate 必填 1~20；network 模式 kbps/latency 可选非负，
          // 全缺省=清除模拟（与 browser_viewport 缺参拒收口径不同——
          // emulate 全缺省语义即"恢复默认"，工具层实现一致）。
          // H2：kind 白名单与工具层对齐（lower 比对同口径）——offline/
          // timezone/locale/device/hideScrollbars/reducedMotion/forcedColors
          // 与新增 colorScheme/autoDark 此前在 Registry 侧仅放行 cpu/network
          // 被全拒（schema/工具层早已支持），现按工具层全量 kind 放行，
          // 精确参数校验仍归工具层。
          if (out['clear'] != null && out['clear'] is! bool) {
            return _ToolArgsCheck.fail('browser_emulate clear 必须为 bool');
          }
          final kind = '${out['kind'] ?? ''}'.trim().toLowerCase();
          // A3-d：kind 白名单补齐到与 schema（agent_tool_schemas_browser
          // 19 项）/工具层（agent_browser_tools_emulate）一致——
          // idle/csp/cache/script/orientation/vision/virtualTime 此前在
          // Registry 侧被全拒（schema/工具层早已支持）。
          const kinds = {
            'cpu',
            'network',
            'offline',
            'timezone',
            'locale',
            'device',
            'hidescrollbars',
            'reducedmotion',
            'forcedcolors',
            'colorscheme',
            'autodark',
            'idle',
            'csp',
            'cache',
            'script',
            'orientation',
            'vision',
            'virtualtime',
          };
          if (!kinds.contains(kind)) {
            return _ToolArgsCheck.fail(
              'browser_emulate kind 非法（cpu/network/offline/timezone/locale/'
              'device/hideScrollbars/reducedMotion/forcedColors/colorScheme/'
              'autoDark/idle/csp/cache/script/orientation/vision/virtualTime）',
            );
          }
          out['kind'] = kind;
          num? optNum(String key) {
            final v = out[key];
            if (v == null) return null;
            if (v is num) return v.isFinite ? v : null;
            final parsed = double.tryParse('$v'.trim());
            return parsed != null && parsed.isFinite ? parsed : null;
          }

          if (out['clear'] != null && out['clear'] is! bool) {
            return _ToolArgsCheck.fail('browser_emulate clear 必须为 bool');
          }
          if (kind == 'cpu') {
            // C8：clear=true 豁免 rate 必填（执行层 clear 恢复 rate=1）。
            final rate = optNum('rate');
            if (rate == null && out['clear'] != true) {
              return _ToolArgsCheck.fail(
                'browser_emulate cpu 模式需提供 rate（1~20）',
              );
            }
            if (rate != null && (rate < 1 || rate > 20)) {
              return _ToolArgsCheck.fail('browser_emulate rate 越界（1~20）');
            }
            if (rate != null) out['rate'] = rate;
          } else {
            for (final key in const [
              'downloadKbps',
              'uploadKbps',
              'latencyMs',
            ]) {
              final v = optNum(key);
              if (v != null && v < 0) {
                return _ToolArgsCheck.fail('browser_emulate $key 不能为负');
              }
            }
            // C10：device 模式数值收敛（preset 覆盖项极大值此前直达 CDP）。
            if (kind == 'device' && out['clear'] != true) {
              for (final k in const ['width', 'height']) {
                final v = optNum(k);
                if (v != null && (v <= 0 || v > 20000 || v.toInt() != v)) {
                  return _ToolArgsCheck.fail(
                    'browser_emulate $k 非法（正整数≤20000）',
                  );
                }
              }
              final dsf = optNum('deviceScaleFactor');
              if (dsf != null && (dsf < 0.1 || dsf > 5)) {
                return _ToolArgsCheck.fail(
                  'browser_emulate deviceScaleFactor 越界（0.1~5）',
                );
              }
              if (out['touch'] != null && out['touch'] is! bool) {
                return _ToolArgsCheck.fail('browser_emulate touch 必须为 bool');
              }
              str('device', maxLen: 128);
              str('userAgent', maxLen: 2048);
            }
          }
          break;
        case 'browser_close_target':
          str('targetId', required: true, maxLen: 128);
          break;
        case 'browser_geolocate':
          // R13R1：此前缺分支，validate 走 default 直接报“未知工具”，
          // Registry 层 browser_geolocate 恒被拒绝（直调 AgentBrowserTools 可用，
          // 经 Registry 全被拦）。补齐后与 browser_reload 同口径：轻量钳制，
          // 范围判定仍由 setGeolocation 做精确拒绝。
          // R4-B1：范围前置——此前只验finite，9999过校验进审批白耗人工，
          // 到底层才拒。现registry层先验lat/lng范围+成对，越界直接失败。
          if (out['clear'] != null && out['clear'] is! bool) {
            return _ToolArgsCheck.fail('browser_geolocate clear 必须为 bool');
          }
          if (out['clear'] == true) break;
          double? lat;
          double? lng;
          for (final k in const ['latitude', 'longitude']) {
            final v = out[k];
            if (v == null) continue;
            double? d;
            if (v is num) {
              if (!v.isFinite) {
                return _ToolArgsCheck.fail('browser_geolocate $k 非法（NaN/Inf）');
              }
              d = v.toDouble();
            } else {
              final s = '$v';
              if (s.length > 32) {
                return _ToolArgsCheck.fail('browser_geolocate $k 过长，已拒绝');
              }
              d = double.tryParse(s.trim());
              if (d == null || !d.isFinite) {
                return _ToolArgsCheck.fail('browser_geolocate $k 非法数字');
              }
            }
            if (k == 'latitude') {
              lat = d;
            } else {
              lng = d;
            }
          }
          if (lat == null || lng == null) {
            return _ToolArgsCheck.fail(
              'browser_geolocate 需同时提供 latitude/longitude（或 clear:true 清除）',
            );
          }
          if (lat < -90 || lat > 90 || lng < -180 || lng > 180) {
            return _ToolArgsCheck.fail(
              'browser_geolocate 经纬度越界（lat -90~90，lng -180~180）',
            );
          }
          break;
        case 'browser_drag':
          // A3-c：from/to 或 fromRef/toRef 双端各一即放行（schema 与
          // 工具层 _drag 口径）——任一端有定位即可；两端都缺定位才拒。
          str('from', maxLen: 500);
          str('fromRef', maxLen: 500);
          str('to', maxLen: 500);
          str('toRef', maxLen: 500);
          final dragFrom = '${out['from'] ?? ''}'.trim();
          final dragFromRef = '${out['fromRef'] ?? ''}'.trim();
          final dragTo = '${out['to'] ?? ''}'.trim();
          final dragToRef = '${out['toRef'] ?? ''}'.trim();
          if ((dragFrom.isEmpty && dragFromRef.isEmpty) ||
              (dragTo.isEmpty && dragToRef.isEmpty)) {
            return _ToolArgsCheck.fail(
              'browser_drag 缺少 from/to（或 fromRef/toRef）',
            );
          }
          // 第6轮-B12：dataTransfer 对象钳制（schema interact:24 声明
          // string→string 映射、最多 16 项）。
          final dataTransfer = out['dataTransfer'];
          if (dataTransfer != null) {
            if (dataTransfer is! Map) {
              return _ToolArgsCheck.fail('browser_drag dataTransfer 必须是对象');
            }
            if (dataTransfer.length > 16) {
              return _ToolArgsCheck.fail('browser_drag dataTransfer 最多 16 项');
            }
            for (final e in dataTransfer.entries) {
              if (e.value is! String) {
                return _ToolArgsCheck.fail('browser_drag dataTransfer 值必须是字符串');
              }
            }
          }
          break;
        // 20h/20j：参数类型校验（坐标/尺寸数字，windowState 白名单在
        // 工具层二次校验；此处挡类型错误防幻觉参数直发 CDP）。
        case 'browser_touch':
          final action = '${args['action'] ?? ''}'.trim().toLowerCase();
          if (action != 'tap' && action != 'swipe') {
            return _ToolArgsCheck.fail('browser_touch action 仅支持 tap / swipe');
          }
          if (action == 'tap') {
            numOf('x', required: true);
            numOf('y', required: true);
          } else {
            numOf('fromX', required: true);
            numOf('fromY', required: true);
            numOf('toX', required: true);
            numOf('toY', required: true);
          }
          // 第6轮-B12：steps 补钳制（swipe 插值步数 2~100，默认 8）。
          boundedInt('steps', 8, 2, 100);
          // 坐标上限（C9）：页面 CSS 像素口径，极大值此前先消耗审批后
          // 在 CDP 层失败。非负且 ≤20000，越界在校验层拒绝。
          for (final k in const ['x', 'y', 'fromX', 'fromY', 'toX', 'toY']) {
            final v = out[k];
            if (v is num && (v < 0 || v > 20000)) {
              return _ToolArgsCheck.fail('browser_touch $k 越界（0~20000）');
            }
          }
          break;

        case 'browser_window':
          numOf('x');
          numOf('y');
          numOf('width');
          numOf('height');
          // 数值上限（C9）：窗口几何正整数 ≤20000，极大值此前消耗审批
          // 后才在 CDP 失败。
          for (final k in const ['x', 'y', 'width', 'height']) {
            final v = out[k];
            if (v is num && (!v.isFinite || v.toInt() != v)) {
              return _ToolArgsCheck.fail('browser_window $k 需为正整数');
            }
            if (v is num && (v <= 0 || v > 20000)) {
              return _ToolArgsCheck.fail('browser_window $k 越界（1~20000）');
            }
          }
          // 第6轮-B12：windowState 白名单校验上移（此前仅工具层二次
          // 校验，错值直达 CDP 报无上下文错误；schema interact:516 声明
          // normal/minimized/maximized/fullscreen 四档）。
          final windowState = '${out['windowState'] ?? ''}'
              .trim()
              .toLowerCase();
          if (windowState.isNotEmpty) {
            const kWindowStates = {
              'normal',
              'minimized',
              'maximized',
              'fullscreen',
            };
            if (!kWindowStates.contains(windowState)) {
              return _ToolArgsCheck.fail(
                'browser_window windowState 仅支持 normal/minimized/maximized/fullscreen',
              );
            }
            out['windowState'] = windowState;
          }
          break;
        case 'browser_select':
          // A3-b：ref 与 selector 二选一（schema 与工具层 _select 口径）。
          final selectRef = '${out['ref'] ?? ''}'.trim();
          str('selector', required: selectRef.isEmpty, maxLen: 500);
          str('ref', maxLen: 500);
          str('value', maxLen: 4000);
          break;
        case 'browser_upload':
          // A3-b：ref 与 selector 二选一（schema 与工具层 _upload 口径）；
          // file 恒必需。
          final uploadRef = '${out['ref'] ?? ''}'.trim();
          str('selector', required: uploadRef.isEmpty, maxLen: 500);
          str('ref', maxLen: 500);
          str('file', required: true, maxLen: 1024);
          // C9：dropzone 布尔（字符串 "true" 此前静默不走拖放分支）。
          if (out['dropzone'] != null && out['dropzone'] is! bool) {
            return _ToolArgsCheck.fail('browser_upload dropzone 必须为 bool');
          }
          break;
        case 'browser_press':
          str('key', required: true, maxLen: 64);
          // C3：modifiers 缺省不回填——此前回填 0 使执行层以 0 覆盖
          // ctrl:true 等布尔合成位（裸按 c）。有值时钳 0~15，布尔合成
          // 在执行层优先（见 _press）。
          if (out['modifiers'] != null) boundedInt('modifiers', 0, 0, 15);
          for (final k in const [
            'ctrl',
            'control',
            'meta',
            'cmd',
            'shift',
            'alt',
          ]) {
            if (out[k] != null && out[k] is! bool) {
              return _ToolArgsCheck.fail('browser_press $k 必须为 bool');
            }
          }
          break;
        case 'browser_scroll':
        case 'browser_hover':
          // A3-b：ref 与 selector 二选一（schema 与工具层 _scroll/_hover
          // 口径）。
          final scrollRef = '${out['ref'] ?? ''}'.trim();
          str('selector', required: scrollRef.isEmpty, maxLen: 500);
          str('ref', maxLen: 500);
          // R2-M5：hover force 可选 bool（跳过遮挡检查）。
          if (toolName == 'browser_hover' &&
              out['force'] != null &&
              out['force'] is! bool) {
            return _ToolArgsCheck.fail('browser_hover force 必须为 bool');
          }
          // C9：scroll gesture 布尔 + 来源枚举；hover/click frame 参数限长。
          if (toolName == 'browser_scroll') {
            if (out['gesture'] != null && out['gesture'] is! bool) {
              return _ToolArgsCheck.fail('browser_scroll gesture 必须为 bool');
            }
            final src = '${out['gestureSourceType'] ?? 'mouse'}'
                .trim()
                .toLowerCase();
            if (src != 'mouse' && src != 'touch') {
              return _ToolArgsCheck.fail(
                'browser_scroll gestureSourceType 非法（mouse/touch）',
              );
            }
            out['gestureSourceType'] = src;
          }
          str('frameId', maxLen: 256);
          str('frameUrl', maxLen: 2048);
          break;
        case 'browser_wait_network_idle':
          // R2-M6：timeout 1~30s 默认 10s，与 browser_wait 同口径。
          boundedInt('timeout', 10, 1, 30);
          break;
        case 'browser_dialog':
          // R6-02：accept显式bool——此前无校验，字符串"true"穿透到底层判accept!=false误接受。
          if (out['accept'] != null && out['accept'] is! bool) {
            return _ToolArgsCheck.fail('browser_dialog accept 必须为 bool');
          }
          if (out['promptText'] != null) {
            str('promptText', maxLen: 2000);
          }
          break;
        case 'browser_download_dir':
          str('dir', required: true, maxLen: 1024);
          break;
        case 'browser_frames':
          break;
        case 'browser_assert':
          // F1：mode 必填四选一；text/value 需 expected；ref/selector 至少其一。
          final assertMode = '${out['mode'] ?? ''}'.trim().toLowerCase();
          const assertModes = {'visible', 'text', 'value', 'exists'};
          if (!assertModes.contains(assertMode)) {
            return _ToolArgsCheck.fail(
              'browser_assert mode 必须为 visible/text/value/exists',
            );
          }
          out['mode'] = assertMode;
          final assertRef = '${out['ref'] ?? ''}'.trim();
          final assertSel = '${out['selector'] ?? ''}'.trim();
          if (assertRef.isEmpty && assertSel.isEmpty) {
            return _ToolArgsCheck.fail('browser_assert 需要 ref 或 selector');
          }
          if ((assertMode == 'text' || assertMode == 'value') &&
              '${out['expected'] ?? ''}'.trim().isEmpty) {
            return _ToolArgsCheck.fail(
              'browser_assert mode=$assertMode 需要 expected',
            );
          }
          break;
        case 'browser_highlight':
          // F2：ref/selector 至少其一，或 clear=true 显式清除。
          final hlRef = '${out['ref'] ?? ''}'.trim();
          final hlSel = '${out['selector'] ?? ''}'.trim();
          final hlClear = out['clear'] == true;
          if (!hlClear && hlRef.isEmpty && hlSel.isEmpty) {
            return _ToolArgsCheck.fail(
              'browser_highlight 需要 ref 或 selector（或 clear=true）',
            );
          }
          break;
        case 'browser_record':
          // F4：action 必填且仅 start/stop。
          final recAction = '${out['action'] ?? ''}'.trim().toLowerCase();
          if (recAction != 'start' && recAction != 'stop') {
            return _ToolArgsCheck.fail('browser_record action 必须为 start/stop');
          }
          out['action'] = recAction;
          break;
        case 'browser_metrics':
        case 'browser_mhtml':
          // B6/B10：无参数校验（只读、无副作用）。
          break;
        case 'browser_trace':
          // B7：action 必填且仅 start/end；categories 可选（数组或逗号串）。
          final action = '${out['action'] ?? ''}'.trim().toLowerCase();
          if (action != 'start' && action != 'end') {
            return _ToolArgsCheck.fail('browser_trace action 必须为 start/end');
          }
          out['action'] = action;
          final rawCats = out['categories'];
          if (rawCats != null && rawCats is! List && rawCats is! String) {
            return _ToolArgsCheck.fail('browser_trace categories 必须为数组或字符串');
          }
          // C10：条数/单项限长（超长串直达 CDP categories 入参）。
          if (rawCats is List) {
            if (rawCats.length > 32) {
              return _ToolArgsCheck.fail('browser_trace categories 最多 32 项');
            }
            for (final c in rawCats) {
              if ('$c'.length > 128) {
                return _ToolArgsCheck.fail(
                  'browser_trace categories 单项过长（≤128）',
                );
              }
            }
          } else if (rawCats is String && rawCats.length > 2048) {
            return _ToolArgsCheck.fail('browser_trace categories 过长（≤2048）');
          }
          break;
        case 'browser_coverage':
          // G1：action 必填且仅 start/stop。
          final covAction = '${out['action'] ?? ''}'.trim().toLowerCase();
          if (covAction != 'start' && covAction != 'stop') {
            return _ToolArgsCheck.fail(
              'browser_coverage action 必须为 start/stop',
            );
          }
          out['action'] = covAction;
          break;
        case 'browser_heap_diff':
          // G4：topN 钳 1~20（任务书：输出有界 20 项）；reset/gc 显式 bool。
          if (out['reset'] != null && out['reset'] is! bool) {
            return _ToolArgsCheck.fail('browser_heap_diff reset 必须为 bool');
          }
          if (out['gc'] != null && out['gc'] is! bool) {
            return _ToolArgsCheck.fail('browser_heap_diff gc 必须为 bool');
          }
          if (out['topN'] != null) {
            final t = out['topN'];
            if (t is num && !t.isFinite) {
              return _ToolArgsCheck.fail('browser_heap_diff topN 需为有限整数');
            }
            if (t is num && t.toInt() != t) {
              return _ToolArgsCheck.fail('browser_heap_diff topN 需为整数');
            }
            final n = t is num ? t.toInt() : int.tryParse('$t'.trim());
            if (n == null || n < 1 || n > 20) {
              return _ToolArgsCheck.fail('browser_heap_diff topN 非法（1~20）');
            }
            out['topN'] = n;
          }
          break;
        case 'browser_storage_export':
          // G3：无必填参数。C2：includeIdb 可选 bool（IndexedDB 只读盘点）。
          if (out['includeIdb'] != null && out['includeIdb'] is! bool) {
            return _ToolArgsCheck.fail(
              'browser_storage_export includeIdb 必须为 bool',
            );
          }
          break;
        case 'browser_storage_import':
          // G3：path 必填（≤4096，工具层再做 zone 门禁）。
          final impPath = str('path', required: true, maxLen: 4096);
          if (impPath.trim().isEmpty) {
            return _ToolArgsCheck.fail('browser_storage_import 缺少 path');
          }
          break;
        case 'computer_screenshot':
          final csFail1 = checkCoordinateSpace(out);
          if (csFail1 != null) return csFail1;
          // B3：region 区域截图——x/y/width/height 可选，给任一即须四者
          // 齐备且 0<w,h≤10000（computerCoord 语义：0~10000 屏幕像素）。
          final hasRegionKey =
              out['x'] != null ||
              out['y'] != null ||
              out['width'] != null ||
              out['height'] != null;
          if (hasRegionKey) {
            computerCoord('x');
            computerCoord('y');
            computerCoord('width');
            computerCoord('height');
            final w = (out['width'] as num?)?.toInt() ?? 0;
            final h = (out['height'] as num?)?.toInt() ?? 0;
            if (w <= 0 || h <= 0) {
              return _ToolArgsCheck.fail(
                'computer_screenshot region 非法：width/height 须 >0',
              );
            }
          }
          break;
        case 'computer_click':
        case 'computer_move':
          final csFail2 = checkCoordinateSpace(out);
          if (csFail2 != null) return csFail2;
          computerCoord('x');
          computerCoord('y');
          if (out['button'] != null && out['button'] is! String) {
            return _ToolArgsCheck.fail('computer_click button 必须为字符串');
          }
          if ('${out['button'] ?? 'left'}'.trim().isNotEmpty) {
            final b = '${out['button'] ?? 'left'}'.trim().toLowerCase();
            if (b != 'left' && b != 'right' && b != 'middle') {
              return _ToolArgsCheck.fail(
                'computer_click button 非法（left/right/middle）',
              );
            }
            out['button'] = b;
          }
          // B3：times 双击/三击钳 1~3。
          if (out['times'] != null) {
            final tv = out['times'];
            if (tv is num && !tv.isFinite) {
              return _ToolArgsCheck.fail('computer_click times 需为有限整数');
            }
            if (tv is num && tv.toInt() != tv) {
              return _ToolArgsCheck.fail('computer_click times 需为整数');
            }
            final t = tv is num ? tv.toInt() : int.tryParse('$tv'.trim());
            if (t == null || t < 1 || t > 3) {
              return _ToolArgsCheck.fail('computer_click times 非法（1~3）');
            }
            out['times'] = t;
          }
          break;
        case 'computer_key':
          // B3：组合键 down/up 分离 + hold。keys ≤64；action 白名单；
          // holdMs 钳 50~60000。
          str('keys', maxLen: 64);
          if ('${out['keys'] ?? ''}'.trim().isEmpty) {
            return _ToolArgsCheck.fail('computer_key 缺少 keys');
          }
          if (out['action'] != null) {
            str('action', maxLen: 8);
            final a = '${out['action'] ?? 'tap'}'.trim().toLowerCase();
            if (a != 'tap' && a != 'down' && a != 'up' && a != 'hold') {
              return _ToolArgsCheck.fail(
                'computer_key action 非法（tap/down/up/hold）',
              );
            }
            out['action'] = a;
          }
          if (out['holdMs'] != null) {
            final hv = out['holdMs'];
            if (hv is num && !hv.isFinite) {
              return _ToolArgsCheck.fail('computer_key holdMs 需为有限整数');
            }
            if (hv is num && hv.toInt() != hv) {
              return _ToolArgsCheck.fail('computer_key holdMs 需为整数');
            }
            final h = hv is num ? hv.toInt() : int.tryParse('$hv'.trim());
            if (h == null || h < 50 || h > 60000) {
              return _ToolArgsCheck.fail('computer_key holdMs 非法（50~60000）');
            }
            out['holdMs'] = h;
          }
          break;
        case 'computer_wait':
          // B3：渲染等待——ms 钳 100~30000。
          if (out['ms'] != null) {
            final mv = out['ms'];
            if (mv is num && !mv.isFinite) {
              return _ToolArgsCheck.fail('computer_wait ms 需为有限整数');
            }
            if (mv is num && mv.toInt() != mv) {
              return _ToolArgsCheck.fail('computer_wait ms 需为整数');
            }
            final m = mv is num ? mv.toInt() : int.tryParse('$mv'.trim());
            if (m == null || m < 100 || m > 30000) {
              return _ToolArgsCheck.fail('computer_wait ms 非法（100~30000）');
            }
            out['ms'] = m;
          }
          // 第8轮-C1：until_app 条件等待目标应用名（仅 macOS 生效）。
          if (out['until_app'] != null) str('until_app', maxLen: 128);
          break;
        case 'computer_batch':
          // 第8轮-B1：批量动作——actions 必填 1~10，子动作名白名单
          // （与执行层 batchAllowedToolsForTest 同口径），finish 枚举。
          final actions = out['actions'];
          if (actions is! List || actions.isEmpty || actions.length > 10) {
            return _ToolArgsCheck.fail('computer_batch actions 须为 1~10 个动作的数组');
          }
          for (final item in actions) {
            if (item is! Map) {
              return _ToolArgsCheck.fail('computer_batch 子动作须为对象 {name, args}');
            }
            final name = '${item['name'] ?? ''}'.trim();
            if (!AgentComputerTools.batchAllowedToolsForTest.contains(name)) {
              return _ToolArgsCheck.fail('computer_batch 子动作不允许：$name');
            }
            final subArgs = item['args'];
            if (subArgs is Map) {
              final csFailSub = checkCoordinateSpace(
                Map<String, dynamic>.from(subArgs),
              );
              if (csFailSub != null) return csFailSub;
              // C10：子坐标整数口径（浮点截断此前直达执行层错移点击）。
              for (final k in const [
                'x',
                'y',
                'fromX',
                'fromY',
                'toX',
                'toY',
                'x1',
                'y1',
                'x2',
                'y2',
              ]) {
                final v = subArgs[k];
                if (v is num &&
                    (!v.isFinite || v.toInt() != v || v < 0 || v > 10000)) {
                  return _ToolArgsCheck.fail(
                    'computer_batch 子动作 $name $k 非法（0~10000 整数）',
                  );
                }
              }
            }
          }
          final csFailBatch = checkCoordinateSpace(out);
          if (csFailBatch != null) return csFailBatch;
          if (out['finish'] != null) {
            final f = '${out['finish']}'.trim().toLowerCase();
            if (f != 'screenshot' && f != 'none') {
              return _ToolArgsCheck.fail(
                'computer_batch finish 非法（screenshot/none）',
              );
            }
            out['finish'] = f;
          }
          break;
        case 'browser_cookies':
          // G-B4：action 必填且仅 get/set/clear；set 需 name+value 与
          // url/domain 之一；值有界（name≤256、value≤4096，service 同口径）。
          final ckAction = '${out['action'] ?? ''}'.trim().toLowerCase();
          if (ckAction.isEmpty) {
            return _ToolArgsCheck.fail(
              'browser_cookies 缺少 action（get/set/clear）',
            );
          }
          if (ckAction != 'get' && ckAction != 'set' && ckAction != 'clear') {
            return _ToolArgsCheck.fail(
              'browser_cookies action 非法（get/set/clear）',
            );
          }
          out['action'] = ckAction;
          str('url', maxLen: 2048);
          str('domain', maxLen: 255);
          str('path', maxLen: 512);
          if (ckAction == 'set') {
            final name = str('name', maxLen: 256);
            if (name.trim().isEmpty) {
              return _ToolArgsCheck.fail('browser_cookies set 缺少 name');
            }
            final value = str('value', maxLen: 4096);
            if (value.isEmpty) {
              return _ToolArgsCheck.fail('browser_cookies set 缺少 value');
            }
            if ('${out['url'] ?? ''}'.trim().isEmpty &&
                '${out['domain'] ?? ''}'.trim().isEmpty) {
              return _ToolArgsCheck.fail(
                'browser_cookies set 需要 url 或 domain 之一（origin 限定）',
              );
            }
            if (out['secure'] != null && out['secure'] is! bool) {
              return _ToolArgsCheck.fail('browser_cookies secure 必须为 bool');
            }
            if (out['httpOnly'] != null && out['httpOnly'] is! bool) {
              return _ToolArgsCheck.fail('browser_cookies httpOnly 必须为 bool');
            }
            if (out['sameSite'] != null) {
              final ss = '${out['sameSite']}'.trim().toLowerCase();
              if (ss != 'strict' && ss != 'lax' && ss != 'none') {
                return _ToolArgsCheck.fail(
                  'browser_cookies sameSite 非法（Strict/Lax/None）',
                );
              }
              // C10：归一回写（执行层按规范大小写消费，大小写变体不再自创第二口径）。
              out['sameSite'] = ss == 'strict'
                  ? 'Strict'
                  : ss == 'lax'
                  ? 'Lax'
                  : 'None';
            }
            final cookieExpires = out['expires'];
            if (cookieExpires != null &&
                (cookieExpires is! num || !cookieExpires.isFinite)) {
              return _ToolArgsCheck.fail('browser_cookies expires 必须为有限数值');
            }
          }
          break;
        case 'browser_permissions':
          // G-B11：grant 需非空 permissions 数组；clear 可选 origin。
          final pmAction = '${out['action'] ?? ''}'.trim().toLowerCase();
          if (pmAction != 'grant' && pmAction != 'clear') {
            return _ToolArgsCheck.fail(
              'browser_permissions action 非法（grant/clear）',
            );
          }
          out['action'] = pmAction;
          str('origin', maxLen: 2048);
          if (pmAction == 'grant') {
            final perms = out['permissions'];
            if (perms is! List || perms.isEmpty) {
              return _ToolArgsCheck.fail(
                'browser_permissions grant 需要非空 permissions 数组',
              );
            }
            if (perms.length > 20) {
              return _ToolArgsCheck.fail(
                'browser_permissions permissions 过多（>20）',
              );
            }
          }
          break;
        case 'browser_route':
          // B6：路由规则管理。action=add/remove/list/clear；
          // add 须 pattern（≤512）+ action（fulfill/abort/headers）；
          // fulfill 时 status 钳 100~599，body ≤256KB，headers ≤16 对；
          // abort 时 errorReason ≤64。
          final routeAction = '${out['action'] ?? ''}'.trim().toLowerCase();
          if (routeAction.isEmpty) {
            return _ToolArgsCheck.fail('browser_route 缺少 action');
          }
          const routeActions = {'add', 'remove', 'list', 'clear'};
          if (!routeActions.contains(routeAction)) {
            return _ToolArgsCheck.fail(
              'browser_route action 非法（add/remove/list/clear）',
            );
          }
          out['action'] = routeAction;
          if (routeAction == 'add') {
            final pattern = '${out['pattern'] ?? ''}'.trim();
            if (pattern.isEmpty || pattern.length > 512) {
              return _ToolArgsCheck.fail(
                'browser_route add 缺少合法 pattern（≤512）',
              );
            }
            final ruleAction =
                '${out['ruleAction'] ?? out['action2'] ?? 'abort'}'
                    .trim()
                    .toLowerCase();
            const ruleKinds = {'fulfill', 'abort', 'headers'};
            if (!ruleKinds.contains(ruleAction)) {
              return _ToolArgsCheck.fail(
                'browser_route 规则动作非法（fulfill/abort/headers）',
              );
            }
            out['ruleAction'] = ruleAction;
            if (ruleAction == 'fulfill') {
              final sv = out['status'];
              if (sv is num && !sv.isFinite) {
                return _ToolArgsCheck.fail(
                  'browser_route fulfill status 需为有限整数',
                );
              }
              if (sv is num && sv.toInt() != sv) {
                return _ToolArgsCheck.fail('browser_route fulfill status 需为整数');
              }
              final s = sv is num ? sv.toInt() : int.tryParse('$sv'.trim());
              if (s == null || s < 100 || s > 599) {
                return _ToolArgsCheck.fail(
                  'browser_route fulfill status 非法（100~599）',
                );
              }
              out['status'] = s;
              if (out['body'] != null && '${out['body']}'.length > 256 * 1024) {
                return _ToolArgsCheck.fail('browser_route body 过大（>256KB）');
              }
              // G-B7：二进制 mock（base64 同预算）。
              if (out['bodyBase64'] != null && out['bodyBase64'] is! String) {
                return _ToolArgsCheck.fail('browser_route bodyBase64 必须为字符串');
              }
              if (out['bodyBase64'] != null &&
                  '${out['bodyBase64']}'.length > 256 * 1024) {
                return _ToolArgsCheck.fail(
                  'browser_route bodyBase64 过大（>256KB）',
                );
              }
            }
            if (out['headers'] != null && out['headers'] is! Map) {
              return _ToolArgsCheck.fail('browser_route headers 须为对象');
            }
            if (out['headers'] is Map && (out['headers'] as Map).length > 16) {
              return _ToolArgsCheck.fail('browser_route headers 过多（>16）');
            }
          }
          break;
        case 'computer_drag':
          final csFailDrag = checkCoordinateSpace(out);
          if (csFailDrag != null) return csFailDrag;
          // 别名归一：执行层认 fromX/fromY/x/y/toX/toY，校验层同样归一，
          // 否则别名调用在预览期即被误拒。
          for (final a in const [
            ('x1', ['fromX', 'x']),
            ('y1', ['fromY', 'y']),
            ('x2', ['toX']),
            ('y2', ['toY']),
          ]) {
            if (out[a.$1] == null) {
              for (final src in a.$2) {
                if (out[src] != null) {
                  out[a.$1] = out[src];
                  break;
                }
              }
            }
          }
          computerCoord('x1');
          computerCoord('y1');
          computerCoord('x2');
          computerCoord('y2');
          break;
        case 'computer_scroll':
          final csFailScroll = checkCoordinateSpace(out);
          if (csFailScroll != null) return csFailScroll;
          if (out['direction'] != null) str('direction', maxLen: 16);
          final dir = '${out['direction'] ?? 'down'}'.trim().toLowerCase();
          if (dir != 'up' && dir != 'down' && dir != 'left' && dir != 'right') {
            return _ToolArgsCheck.fail(
              'computer_scroll direction 非法（up/down/left/right）',
            );
          }
          out['direction'] = dir;
          boundedInt('amount', 3, 1, 20);
          if (out['x'] != null) computerCoord('x');
          if (out['y'] != null) computerCoord('y');
          break;
        case 'computer_press':
          str('key', required: true, maxLen: 64);
          break;
        case 'computer_type':
          str('text', required: true, maxLen: 4000);
          break;
        case 'computer_open':
          // 别名归一：执行层认 path/url，缺 target 时回填。
          if (out['target'] == null) {
            out['target'] = out['path'] ?? out['url'];
          }
          str('target', required: true, maxLen: 2048);
          break;
        case 'todo_write':
          // 总量钳制（C9）：此前校验层空分支，大载荷先穿过校验与审批
          // 预览才在工具层截断。与工具层 50 条/200 字兜底同口径，此处
          // 显式拒绝超限（fail-transparent 不静默截断任务语义）。
          final todosRaw = out['todos'];
          if (todosRaw != null) {
            if (todosRaw is! List) {
              return _ToolArgsCheck.fail('todo_write todos 必须为数组');
            }
            if (todosRaw.length > 50) {
              return _ToolArgsCheck.fail('todo_write todos 过多（>50），已拒绝');
            }
          }
          break;
        case 'ask_question':
          str('question', required: true, maxLen: 2000);
          // options 零校验修复：条数/单条长度此前无上限，超大数组直透
          // 审批 UI 撑爆弹窗。钳制：条数≤8、单条≤200 字符；超限截断并
          // 在末位注明（用户与模型均可感知，不静默丢弃）。
          if (out['options'] is List) {
            final raw = (out['options'] as List).map((e) => '$e').toList();
            final clipped = <String>[];
            for (final o in raw.take(8)) {
              clipped.add(o.length > 200 ? '${o.substring(0, 200)}…（截断）' : o);
            }
            if (raw.length > 8) {
              clipped.add('（options 超限已截断：仅保留前 8 项，其余 ${raw.length - 8} 项丢弃）');
            }
            out['options'] = clipped;
          }
          break;
        case 'request_manual_command':
          // 命令必填且限长（与 run_command 同口径防截断半执行——命令被
          // 截断即变义/错执行）。reason/expected 可截断（仅展示文案）。
          str('command', required: true, maxLen: 4000);
          str('reason', maxLen: 500);
          str('expected', maxLen: 500);
          break;
        case 'spawn_subagent':
          str('task', required: true, maxLen: 4000);
          // E5-MODEL：子任务模型 id 钳制（防超长串撑爆日志/上下文）。
          str('model', maxLen: 128);
          // G-R2-9：角色模板名钳制（防超长串撑爆日志/上下文）；
          // 命中判定在 Registry spawn case（需读工作区模板目录）。
          str('role', maxLen: 128);
          // inherit_context 布尔（C9）：此前无校验，字符串 "true" 在执行层
          // ==true 判假静默丢弃继承语义。非布尔显式拒绝回填模型。
          if (out['inherit_context'] != null &&
              out['inherit_context'] is! bool) {
            return _ToolArgsCheck.fail('spawn_subagent inherit_context 必须为布尔值');
          }
          // T36：async 仅接受布尔——字符串 'true' 语义漂移，显式钳成布尔。
          if (out['async'] != null) {
            final a = out['async'];
            if (a is! bool) {
              return _ToolArgsCheck.fail('spawn_subagent async 必须为布尔值');
            }
          }
          // R4-Ext2 Aider Architect：mode=plan 时任务前置方案约束，
          // 子 Agent 只出方案不落 diff（弱模型执行前强模型先审）。
          // B1-3：architect→executor 分层——mode='architect'（或 task 以
          // 'architect:' 前缀，归一见 SubagentRuntime
          // .normalizeSubagentModeForTest）时子 Agent 只做规划：工具快照
          // 只含只读工具 + 方案约束提示词，写入由主循环走现行审批执行。
          // 工具描述 schema 属 agent_tool_schemas.dart（不在本文件所有权），
          // 此处以注释与行为体现 mode='architect' 语义。
          if (out['mode'] != null && out['mode'] is! String) {
            return _ToolArgsCheck.fail('spawn_subagent mode 必须为字符串');
          }
          if (out['mode'] is String) {
            final m = '${out['mode']}'.trim();
            final normalized = m.toLowerCase();
            // B1：mode='write' 与 schema 枚举/Registry spawn case/Runtime
            // 归一对齐（写档子 Agent 每笔写盘走守卫链审批）——此前 args
            // 校验漏放行 write，模型路径的写档派生恒被拒（死配置）。
            if (normalized.isNotEmpty &&
                normalized != 'research' &&
                normalized != 'plan' &&
                normalized != 'architect' &&
                normalized != 'write') {
              return _ToolArgsCheck.fail(
                'spawn_subagent mode 非法（research/plan/architect/write）',
              );
            }
            out['mode'] = normalized.isEmpty ? 'research' : normalized;
          }
          // files 逐项钳制：此前仅 task 限长，files 超长/超多可撑爆子 Agent 预载
          // 与 _runSubagent 文件预算（take(5)+8000 token）。
          if (out['files'] != null && out['files'] is! List) {
            return _ToolArgsCheck.fail('spawn_subagent files 必须为数组');
          }
          if (out['files'] is List) {
            final files = (out['files'] as List).map((e) => '$e').toList();
            if (files.length > 10) {
              return _ToolArgsCheck.fail('spawn_subagent files 过多（>10），已拒绝');
            }
            for (final f in files) {
              if (f.length > 1024) {
                return _ToolArgsCheck.fail(
                  'spawn_subagent files 项过长（>1024），已拒绝',
                );
              }
            }
            out['files'] = files;
          }
          // R6-01：todos 逐项钳制（最多10条各120字），超量撑爆子代理上下文。
          if (out['todos'] != null && out['todos'] is! List) {
            return _ToolArgsCheck.fail('spawn_subagent todos 必须为数组');
          }
          if (out['todos'] is List) {
            final todos = (out['todos'] as List).map((e) => '$e').toList();
            if (todos.length > 10) {
              return _ToolArgsCheck.fail('spawn_subagent todos 过多（>10），已拒绝');
            }
            for (final t in todos) {
              if (t.length > 512) {
                return _ToolArgsCheck.fail(
                  'spawn_subagent todos 项过长（>512），已拒绝',
                );
              }
            }
            out['todos'] = todos;
          }
          break;
        case 'load_skill':
          str('name', required: true, maxLen: 128);
          break;
        // B5：run_evals——skill 名必填（对应 .my_ide/evals/<skill>/ 用例目录）。
        case 'run_evals':
          str('skill', required: true, maxLen: 128);
          break;
        // B4：set_goal——goal/verify_command 必填；轮数与 token 预算钳制
        // （防幻觉负数/超大值撑爆自驱循环）。
        case 'set_goal':
          str('goal', required: true, maxLen: 4000);
          str('verify_command', required: true, maxLen: 2000);
          boundedInt('max_rounds', 5, 1, 50);
          boundedInt('token_budget', 200000, 1, 100000000);
          break;
        case 'get_diagnostics':
          str('path', maxLen: 1024);
          break;
        case 'lsp_hover':
          str('path', maxLen: 1024);
          // C10：line/character 必填（与 definition/references 同口径）——
          // 缺省填 0,0 查文件头与"当前光标"语义不一致且误导模型。
          if (out['line'] == null) {
            return _ToolArgsCheck.fail('lsp_hover 缺少 line');
          }
          if (out['character'] == null) {
            return _ToolArgsCheck.fail('lsp_hover 缺少 character');
          }
          boundedInt('line', 0, 0, 1000000);
          boundedInt('character', 0, 0, 100000);
          break;
        case 'mcp_list_resources':
        case 'mcp_list_prompts':
          break;
        case 'mcp_read_resource':
          str('serverId', required: true, maxLen: 128);
          str('uri', required: true, maxLen: 2048);
          break;
        case 'mcp_get_prompt':
          str('serverId', required: true, maxLen: 128);
          str('name', required: true, maxLen: 256);
          break;
        // 第6轮-B10：删除 mcp_read_output 死分支——该名无 schema 注册、
        // dispatch 只认 mcp_output_read（exec_web:204），非测试路径不可达。
        case 'mcp_output_read':
          // H8：MCP 超长输出分页续读（只读本地归档）。此前 mcp_output_read
          // 无校验分支，恒被 default 判"未知工具"拒收——分页工具从未真正
          // 可达；现补齐钳制口径（path/offset/limit 与工具层一致）。
          str('path', required: true, maxLen: 1024);
          boundedInt('offset', 0, 0, 1 << 30);
          boundedInt(
            'limit',
            mcpOutputPageDefaultChars,
            1,
            mcpOutputPageMaxChars,
          );
          break;
        default:
          // MCP 动态工具同样钳制：此前直接 break 无长度校验，
          // 超大 args 直透 McpManager.callQualifiedTool。
          if (toolName.toLowerCase().startsWith('mcp__')) {
            var total = 0;
            // 深度上限：此前仅总量钳制，深嵌套可在达限前耗尽栈
            // （StackOverflowError 穿透 _ArgsError catch）。超限按
            // 参数过大拒绝（fail-closed）。
            void measure(dynamic v, [int depth = 0]) {
              if (depth > 32) {
                throw _ArgsError('MCP 工具参数嵌套过深（>$depth 层），已拒绝');
              }
              if (v is String) {
                total += v.length;
              } else if (v is Map) {
                v.forEach((k, val) {
                  total += '$k'.length;
                  measure(val, depth + 1);
                });
              } else if (v is List) {
                for (final e in v) {
                  measure(e, depth + 1);
                }
              } else if (v != null) {
                total += '$v'.length;
              }
            }

            measure(args);
            if (total > 100000) {
              return _ToolArgsCheck.fail('MCP 工具参数过大（>$total>100k），已拒绝');
            }
            break;
          }
          return _ToolArgsCheck.fail('未知工具：$toolName');
      }
    } on _ArgsError catch (e) {
      return _ToolArgsCheck.fail(e.message);
    }
    return _ToolArgsCheck.ok(out);
  }
}

class _ArgsError implements Exception {
  _ArgsError(this.message);
  final String message;
}

class _ToolArgsCheck {
  _ToolArgsCheck.ok(this.args) : ok = true, error = '';
  _ToolArgsCheck.fail(this.error) : ok = false, args = const {};

  final bool ok;
  final String error;
  final Map<String, dynamic> args;
}
