import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'agent_tools.dart';
import 'external_content.dart';

part 'agent_computer_tools_input.dart';

part 'agent_computer_tools_capture.dart';

/// 本机电脑操控工具（computer-use 执行层最小可用版）。
/// 原理对标开源路线（截图+坐标+系统动作，见任务清单 R1）：
/// grounding（坐标理解）由上层模型负责，本文件只做可信执行 —
/// 截图落盘 + 系统键鼠/按键/打开动作经系统命令执行。
/// 安全：调用方（ToolRegistry）必须先走审批，本层不再弹窗，
/// 只做参数复检与系统依赖缺失时的明确失败。
class AgentComputerTools {
  static const toolNames = <String>[
    'computer_screenshot',
    'computer_click',
    'computer_move',
    'computer_drag',
    'computer_scroll',
    'computer_press',
    'computer_type',
    'computer_open',
    // B3：动作补齐（Anthropic computer use 增强动作集口径）——
    // 修饰键按住/释放分离（ctrl+click 多选、shift+click 连选必需）、
    // 渲染等待（等 SPA/动画落定再观测，替代盲 sleep 截屏猜时机）。
    'computer_key',
    'computer_wait',
    // 第8轮-B1：批量动作（参考 dsh-computer-use computer_batch）——
    // 一次调用顺序执行多个子动作，遇错即停，结尾统一一张稳定截图。
    'computer_batch',
  ];

  /// 截图目录名单源（测试可见）：与 browser 的 myide-shots 同口径，
  /// 固定单目录复用 + 20 张轮转 + symlink 逃逸校验。
  static const shotsDirNameForTest = 'myide-computer-shots';

  /// 轮内上限与 browser 写通道同口径（20/轮），Registry 侧执行。
  static const turnLimitForTest = 20;

  static bool isToolNameForTest(String name) => toolNames.contains(name);

  // —— 第8轮：可配参数（设置页"电脑控制"分组注入，未注入走默认值） ——
  /// A3：动作后自动回传截图开关（默认开）。
  bool autoShotAfterAction = true;

  /// A3：动作后稳定等待首帧延迟（100~2500ms，默认400）。
  int shotSettleMs = defaultShotSettleMs;

  /// A2：回传截图最长边（640~2560，默认1366）。
  int shotMaxEdge = defaultShotMaxEdge;

  /// B2：禁止操控的前台应用列表；null=默认（自身+常见密码管理器）。
  List<String>? blockedApps;

  static const defaultShotSettleMs = 400;
  static const defaultShotMaxEdge = 1366;

  /// A2：回传截图总像素上限（dsh 1.15MP 口径）与 JPEG 质量。
  static const maxShotPixels = 1150000;
  static const shotJpegQuality = 70;

  /// A3：动作后稳定帧比较间隔与总预算（两帧相同即稳定提前结束）。
  static const stableFrameIntervalMs = 250;
  static const stableFrameBudgetMs = 2500;

  /// A3：成功后自动截图的动作集合（move 画面变化小不截；screenshot/batch
  /// 各自处理；batch 在 _batch 内部按 finish 决定）。
  static const _autoShotTools = <String>{
    'computer_click',
    'computer_drag',
    'computer_scroll',
    'computer_press',
    'computer_key',
    'computer_type',
    'computer_open',
    'computer_wait',
  };

  /// B2：输入类动作前台禁用守卫集合（截图/移动/等待/打开不拦）。
  static const _frontmostGuardTools = <String>{
    'computer_click',
    'computer_drag',
    'computer_scroll',
    'computer_press',
    'computer_type',
    'computer_key',
  };

  /// A4：执行前需确保屏幕分辨率缓存的坐标类工具。
  static const _coordTools = <String>{
    'computer_click',
    'computer_move',
    'computer_drag',
    'computer_scroll',
    'computer_screenshot',
  };

  /// B1：batch 允许的子动作（禁 screenshot/batch 嵌套）。
  static const batchAllowedToolsForTest = <String>{
    'computer_click',
    'computer_move',
    'computer_drag',
    'computer_scroll',
    'computer_press',
    'computer_type',
    'computer_key',
    'computer_wait',
    'computer_open',
  };

  /// A4：最近一张截图（缩放后）像素尺寸——屏幕逻辑分辨率未知时
  /// 归一化换算的兜底坐标系（dsh"截图即坐标系"口径）。
  int? _shotW;
  int? _shotH;

  /// A3：最近一张已回传截图内容 hash（sha256，缩放后文件口径）——
  /// 相同画面不重复附图，省 token。
  String? _lastShotHash;

  /// B1：batch 内递归执行标志（子动作不各自自动截图，结尾统一一张）。
  bool _inBatch = false;

  /// 按钮合法值（测试可见）。
  static bool isValidButtonForTest(String b) =>
      b == 'left' || b == 'right' || b == 'middle';

  /// 坐标钳制（测试可见）：屏幕像素 0~10000，非法回 null 由调用方拒绝。
  static int? clampCoordForTest(dynamic v) {
    final n = v is num ? v.toInt() : int.tryParse('$v'.trim());
    if (n == null) return null;
    if (n < 0 || n > 10000) return null;
    return n;
  }

  /// S3-1 校验钩子：cmd 元字符检测（Windows computer_open 拒绝口径，
  /// 纯函数便于跨平台单测）。`cmd /c start` 会对参数做命令语法二次解析：
  /// `&` 串命令、`|` 管道、`^` 转义、`%` 变量展开、`!` 延迟变量、
  /// `"` 引号重切、`< >` 重定向。
  static bool containsCmdMetacharsForTest(String target) =>
      RegExp(r'[&|^%!"<>]').hasMatch(target);

  /// S3-2：坐标解析（纯函数，测试可见）——归一化(≤1000)与像素(>1000)双口径。
  /// R-COORD-AMBIG：归一化换算仅在分辨率维度 >1000 时启用——小屏
  /// （≤1000 物理像素/逻辑点）下 (500,400) 像素坐标会被误换算为 (400,240)
  /// 点击错位；维度 ≤1000 时 ≤1000 的值直接按像素原样。
  /// raw>1000：按屏幕像素原样（向后兼容旧 0~10000 口径，仍钳屏幕范围）；
  /// 分辨率未知：维持旧口径（0~10000 像素）。x 轴用 screenW，y 轴用 screenH。
  /// F3：forcePixels（工具参数 coordinate_space='pixels'）时跳过归一化
  /// 换算，值直接按屏幕像素透传——高分屏上 ≤1000 的像素坐标不再被静默
  /// 错移为归一化换算结果。
  static int? resolveCoordinate(
    num raw,
    int? screenW,
    int? screenH, {
    bool yAxis = false,
    bool forcePixels = false,
    int? shotW,
    int? shotH,
  }) {
    if (raw < 0) return null;
    // 第8轮-A4：逻辑分辨率未知时用最近截图（缩放后）像素尺寸兜底——
    // 高分屏截图像素≠逻辑点，兜底为近似口径（输出已注明建议显式 pixels）。
    final dim = (yAxis ? screenH : screenW) ??
        (yAxis ? shotH : shotW) ??
        0;
    if (!forcePixels && dim > 1000 && raw <= 1000) {
      final v = ((raw * dim) / 1000).round();
      return v < 0 ? 0 : (v > dim ? dim : v);
    }
    if (raw > 10000) return null;
    if (dim > 0 && raw > dim) return dim;
    return raw.toInt();
  }

  /// F3：coordinate_space 参数解析（纯函数，测试可见）——
  /// 'pixels' → 像素口径；其余（含缺省/'normalized'/非法值）→ 归一化默认。
  static bool coordinateSpaceIsPixelsForTest(dynamic raw) =>
      '$raw'.trim().toLowerCase() == 'pixels';

  /// R-COORD-DPI：JPEG 尺寸解析（SOF0~SOF15 基线/渐进）——macOS
  /// screencapture 输出物理像素图，与 Finder bounds 逻辑点探测口径互斥，
  /// 需按实际图尺寸推 scale 透出给模型。
  static ({int w, int h})? jpegDimensionsForTest(List<int> bytes) {
    if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) return null;
    var i = 2;
    while (i + 9 < bytes.length) {
      if (bytes[i] != 0xFF) {
        i++;
        continue;
      }
      final marker = bytes[i + 1];
      final isSof = (marker >= 0xC0 && marker <= 0xCF) &&
          marker != 0xC4 &&
          marker != 0xC8 &&
          marker != 0xCC;
      if (isSof) {
        final h = (bytes[i + 5] << 8) | bytes[i + 6];
        final w = (bytes[i + 7] << 8) | bytes[i + 8];
        if (w > 0 && h > 0) return (w: w, h: h);
        return null;
      }
      if (marker == 0xD8 || (marker >= 0xD0 && marker <= 0xD9)) {
        i += 2;
        continue;
      }
      final len = (bytes[i + 2] << 8) | bytes[i + 3];
      if (len < 2) return null;
      i += 2 + len;
    }
    return null;
  }

  /// A10 校验钩子：直跑 _run（进程超时终止行为单测用）。
  @visibleForTesting
  Future<({int exitCode, String out, String err})> runForTest(
    String exe,
    List<String> args, {
    Duration timeout = const Duration(seconds: 15),
  }) =>
      _run(exe, args, timeout: timeout);

  /// C4 测试钩子：进程执行桩（recorder 断言 cliclick 动词映射用）——
  /// 非空时全部 _run 走此桩，不触真实系统命令。默认 null 走真实进程。
  @visibleForTesting
  Future<({int exitCode, String out, String err})> Function(
    String exe,
    List<String> args, {
    Duration timeout,
  })? runOverrideForTest;

  /// 第8轮-B6 测试钩子：pbcopy 写入桩——默认 null 走真实 pbcopy 进程；
  /// 非空时键入/剪贴板恢复的写入走此桩（返回进程退出码），便于断言
  /// "备份→写入→粘贴→恢复"顺序而不触真实剪贴板。
  @visibleForTesting
  Future<int> Function(String text)? clipboardWriterForTest;

  /// C4 校验钩子（纯函数）：macOS cliclick 点击动词按 button 映射——
  /// 此前恒 c:（左键），right/middle 在 cliclick 可用时静默执行左键，
  /// 右键菜单/中键开链全错。
  static String cliclickClickVerbForTest(String button) =>
      button == 'right' ? 'rc' : button == 'middle' ? 'mc' : 'c';

  Future<AgentToolResult> execute(
    String name,
    Map<String, dynamic> args,
  ) async {
    if (!toolNames.contains(name)) {
      return AgentToolResult(ok: false, output: '未知电脑操控工具：$name');
    }
    // B2：输入类动作前台禁用守卫（永不操作自身/密码管理器）——查询
    // 失败降级放行并附注（与焦点回读同口径，不把未授权环境整体锁死）。
    String? guardNote;
    if (_frontmostGuardTools.contains(name)) {
      final verdict = await _frontmostGuard();
      if (verdict.blocked != null) {
        return AgentToolResult(ok: false, output: verdict.blocked!);
      }
      guardNote = verdict.note;
    }
    // A4：坐标类动作执行前确保分辨率缓存（TTL 内直接命中不重复探测）。
    if (_coordTools.contains(name)) await _probeScreenResolution();
    AgentToolResult result;
    switch (name) {
      case 'computer_screenshot':
        result = await _screenshot(args);
      case 'computer_click':
        result = await _click(args);
      case 'computer_move':
        result = await _move(args);
      case 'computer_drag':
        result = await _drag(args);
      case 'computer_scroll':
        result = await _scroll(args);
      case 'computer_press':
        result = await _press(args);
      case 'computer_type':
        result = await _type(args);
      case 'computer_open':
        result = await _open(args);
      case 'computer_key':
        result = await _key(args);
      case 'computer_wait':
        result = await _wait(args);
      case 'computer_batch':
        _inBatch = true;
        try {
          result = await _batch(args);
        } finally {
          _inBatch = false;
        }
      default:
        return AgentToolResult(ok: false, output: '未知电脑操控工具：$name');
    }
    // A3：动作成功后自动回传稳定截图（batch 内部按 finish 自行处理，
    // 子动作经 _inBatch 不重复触发；截图失败/无变化只附注不掩盖动作成功）。
    if (result.ok &&
        autoShotAfterAction &&
        !_inBatch &&
        _autoShotTools.contains(name)) {
      result = await _attachAutoShot(name, result);
    }
    if (guardNote != null && result.ok) {
      result = _extendResult(result, note: guardNote);
    }
    return result;
  }

  /// A3/B2：结果扩展（保留原字段，追加说明/截图）。
  AgentToolResult _extendResult(
    AgentToolResult result, {
    String? note,
    AgentToolResult? shot,
  }) {
    final sb = StringBuffer(result.output);
    if (shot != null) {
      sb.write('\n\n[动作后观测] ${shot.output}');
    }
    if (note != null && note.isNotEmpty) sb.write('\n$note');
    return AgentToolResult(
      ok: result.ok,
      untrusted: result.untrusted || (shot?.untrusted ?? false),
      source: result.source,
      output: sb.toString(),
      touchedFiles: result.touchedFiles,
      modelImages: shot?.modelImages ?? result.modelImages,
    );
  }

  /// B1：批量动作——顺序执行、遇错即停、结尾统一一张稳定截图
  /// （finish='none' 可关）。子动作经 execute 递归（前台守卫逐步生效，
  /// _inBatch 抑制中间自动截图）。
  Future<AgentToolResult> _batch(Map<String, dynamic> args) async {
    final raw = args['actions'];
    if (raw is! List || raw.isEmpty || raw.length > 10) {
      return AgentToolResult(
        ok: false,
        output: 'computer_batch actions 须为 1~10 个动作的数组（[{name, args}]）',
      );
    }
    final steps = <Map<String, dynamic>>[];
    for (final item in raw) {
      if (item is! Map) {
        return AgentToolResult(
          ok: false,
          output: 'computer_batch 子动作须为对象 {name, args}',
        );
      }
      final name = '${item['name'] ?? ''}'.trim();
      if (!batchAllowedToolsForTest.contains(name)) {
        return AgentToolResult(
          ok: false,
          output: 'computer_batch 子动作不允许：$name（仅支持 ${batchAllowedToolsForTest.join('/')}，禁 screenshot/batch 嵌套）',
        );
      }
      final subArgs = item['args'];
      if (subArgs != null && subArgs is! Map) {
        return AgentToolResult(
          ok: false,
          output: 'computer_batch 子动作 $name 的 args 须为对象',
        );
      }
      steps.add({
        'name': name,
        'args': <String, dynamic>{
          if (subArgs is Map) ...subArgs.map((k, v) => MapEntry('$k', v)),
        },
      });
    }
    final summaries = <String>[];
    for (var i = 0; i < steps.length; i++) {
      final name = steps[i]['name'] as String;
      final subArgs = steps[i]['args'] as Map<String, dynamic>;
      final r = await execute(name, subArgs);
      if (!r.ok) {
        return AgentToolResult(
          ok: false,
          output: '批量在第 ${i + 1} 步（$name）失败，已停止（前 $i 步已完成）：${r.output}',
        );
      }
      summaries.add(batchStepSummaryForTest(name, subArgs));
    }
    var result = _untrusted(
      'computer_batch',
      '批量完成 ${steps.length} 步：${summaries.join(' → ')}',
    );
    final finish = '${args['finish'] ?? 'screenshot'}'.trim().toLowerCase();
    if (finish != 'none' && autoShotAfterAction) {
      result = await _attachAutoShot('computer_batch', result);
    }
    return result;
  }

  /// B1：子动作摘要（纯函数，测试可见）——名称+关键参数短形式。
  static String batchStepSummaryForTest(String name, Map<String, dynamic> args) {
    final short = name.replaceFirst('computer_', '');
    switch (name) {
      case 'computer_click':
      case 'computer_move':
        return '$short(${args['x']},${args['y']})';
      case 'computer_type':
        final t = '${args['text'] ?? ''}';
        return '$short(${t.length}字)';
      case 'computer_press':
        return '$short(${args['key']})';
      case 'computer_key':
        return '$short(${args['keys'] ?? args['key']})';
      case 'computer_scroll':
        return '$short(${args['direction'] ?? args['dir'] ?? 'down'})';
      case 'computer_wait':
        return '$short(${args['ms'] ?? 1000}ms)';
      case 'computer_open':
        final t = '${args['target'] ?? args['path'] ?? args['url'] ?? ''}';
        return '$short(${t.length > 32 ? '${t.substring(0, 32)}…' : t})';
      default:
        return short;
    }
  }

  int? _coord(dynamic v, {bool yAxis = false, bool pixels = false}) {
    final n = clampCoordForTest(v);
    if (n == null) return null;
    // S3-2：分辨率已知时 ≤1000 按归一化换算，>1000 按像素（向后兼容）。
    // F3：coordinate_space='pixels' 时跳过换算直接透传像素值。
    // A4：逻辑分辨率缺失时以最近截图尺寸兜底。
    return resolveCoordinate(
      n,
      _screenW,
      _screenH,
      yAxis: yAxis,
      forcePixels: pixels,
      shotW: _shotW,
      shotH: _shotH,
    );
  }

  // S3-2：屏幕分辨率缓存（实例级，5 分钟失效重取；探测失败保留旧值待下轮再试）。
  int? _screenW;
  int? _screenH;
  DateTime? _screenProbedAt;
  static const _screenProbeTtl = Duration(minutes: 5);

  // B2-9：连续交互计数（Anthropic computer-use「每步截图确认」口径，
  // https://docs.anthropic.com/en/docs/build-with-claude/computer-use）——
  // 动作间无"观测后再动"强制时，模型按失真屏幕状态连续盲操作。连续交互
  // N 次未 computer_screenshot 即在动作输出里提示先观测；screenshot 成功
  // 即重置计数。
  int _interactionsSinceObserve = 0;
  static const _observeNudgeAfter = 5;

  /// B2-9 观测提示纯函数（测试可见）：连续交互达阈值返回提示文案，否则空串。
  static String observeNudgeForTest(int steps) => steps >= _observeNudgeAfter
      ? '（已连续交互 $steps 步未观测，建议先 computer_screenshot 确认屏幕状态再继续）'
      : '';

  /// B2-9 测试钩子：登记一次交互，返回本次是否需要提示（与各动作方法
  /// 成功路径同口径：先计数后取提示）。
  @visibleForTesting
  String recordInteractionForTest() {
    _interactionsSinceObserve++;
    return observeNudgeForTest(_interactionsSinceObserve);
  }

  /// B2-9 测试钩子：观测（screenshot）重置计数。
  @visibleForTesting
  void resetObserveCounterForTest() => _interactionsSinceObserve = 0;

  /// B2-9 测试钩子：当前连续交互计数。
  @visibleForTesting
  int interactionsSinceObserveForTest() => _interactionsSinceObserve;

  /// B2-9 动作成功路径统一调用：计数 +1 并返回观测提示（无提示时空串）。
  String _noteInteraction() {
    _interactionsSinceObserve++;
    return observeNudgeForTest(_interactionsSinceObserve);
  }

  /// B2-9 焦点元素回读解析（测试可见）：osascript stdout → 焦点元素文本
  /// （前 80 字；空/missing value → null 由调用方降级说明）。
  static String? parseFocusedValueForTest(String out) {
    final t = out.trim();
    if (t.isEmpty || t == 'missing value') return null;
    return t.length > 80 ? '${t.substring(0, 80)}…' : t;
  }

  /// B2-9：键入后回读焦点元素值（macOS AXFocusedUIElement，5s 超时）。
  /// 需辅助功能授权；失败/非 macOS 返回 null，调用方降级为提示文案。
  Future<String?> _readFocusedValue() async {
    if (!Platform.isMacOS) return null;
    try {
      final r = await _run(
        'osascript',
        [
          '-e',
          'tell application "System Events" to get value of attribute '
              '"AXFocusedUIElement" of (first application process whose frontmost is true)',
        ],
        timeout: const Duration(seconds: 5),
      );
      if (r.exitCode != 0) return null;
      return parseFocusedValueForTest(r.out);
    } catch (_) {
      return null;
    }
  }

  /// S3-2 校验钩子：当前分辨率缓存（单测断言用）。
  @visibleForTesting
  ({int? w, int? h}) get screenResolutionForTest => (w: _screenW, h: _screenH);

  /// S3-2 校验钩子：osascript bounds 输出解析（"0, 0, 2560, 1440" → 尾两个数）。
  static ({int w, int h})? parseScreenBoundsForTest(String out) =>
      _lastTwoPositiveInts(out);

  /// S3-2 校验钩子：system_profiler "Resolution: 3024 x 1964 Retina" 解析。
  static ({int w, int h})? parseSystemProfilerResolutionForTest(String out) =>
      _firstWxHMatch(RegExp(r'Resolution:\s*(\d+)\s*[xX×]\s*(\d+)'), out);

  /// S3-2 校验钩子：PowerShell "2560x1440" / 通用 WxH 解析。
  static ({int w, int h})? parseWxHResolutionForTest(String out) =>
      _firstWxHMatch(RegExp(r'(\d+)\s*[xX×]\s*(\d+)'), out);

  /// S3-2 校验钩子：xdpyinfo "dimensions: 1920x1080 pixels" 解析。
  static ({int w, int h})? parseXdpyinfoDimensionsForTest(String out) =>
      _firstWxHMatch(RegExp(r'dimensions:\s*(\d+)\s*[xX×]\s*(\d+)'), out);

  /// S3-2 校验钩子：xrandr "current 2560 x 1440" 解析。
  static ({int w, int h})? parseXrandrCurrentForTest(String out) =>
      _firstWxHMatch(RegExp(r'current\s+(\d+)\s*[xX×]\s*(\d+)'), out);

  /// S3-2 校验钩子：wmic 表格输出解析（跳过表头行，取首个含两数的行）。
  static ({int w, int h})? parseWmicResolutionForTest(String out) {
    for (final line in out.split('\n')) {
      if (line.contains('Resolution')) continue;
      final nums = RegExp(r'\d+').allMatches(line).toList();
      if (nums.length >= 2) {
        final w = int.parse(nums[0].group(0)!);
        final h = int.parse(nums[1].group(0)!);
        if (w > 0 && h > 0) return (w: w, h: h);
      }
    }
    return null;
  }

  static ({int w, int h})? _firstWxHMatch(RegExp re, String out) {
    final m = re.firstMatch(out);
    if (m == null) return null;
    final w = int.parse(m.group(1)!);
    final h = int.parse(m.group(2)!);
    if (w <= 0 || h <= 0) return null;
    return (w: w, h: h);
  }

  static ({int w, int h})? _lastTwoPositiveInts(String out) {
    final nums = RegExp(r'\d+')
        .allMatches(out)
        .map((m) => int.parse(m.group(0)!))
        .toList();
    if (nums.length < 2) return null;
    final w = nums[nums.length - 2];
    final h = nums[nums.length - 1];
    if (w <= 0 || h <= 0) return null;
    return (w: w, h: h);
  }

  AgentToolResult _untrusted(
    String source,
    String body, {
    List<String> modelImages = const [],
  }) {
    final output = wrapUntrustedToolOutput(source: source, body: body);
    return AgentToolResult(
      ok: true,
      untrusted: true,
      source: source,
      output: output,
      modelImages: modelImages,
    );
  }

  /// A2：回传截图目标尺寸（纯函数，测试可见）——最长边与总像素双上限
  /// 等比缩放，无需缩放返回原尺寸。
  static ({int w, int h}) scaledShotSizeForTest(
    int w,
    int h, {
    int maxEdge = defaultShotMaxEdge,
    int maxPixels = maxShotPixels,
  }) {
    if (w <= 0 || h <= 0) return (w: w, h: h);
    var scale = 1.0;
    final edge = w > h ? w : h;
    if (edge > maxEdge) scale = maxEdge / edge;
    final pixels = w * h;
    if (pixels * scale * scale > maxPixels) {
      final s2 = math.sqrt(maxPixels / pixels);
      if (s2 < scale) scale = s2;
    }
    if (scale >= 1.0) return (w: w, h: h);
    return (
      w: math.max(1, (w * scale).round()),
      h: math.max(1, (h * scale).round()),
    );
  }

  /// B2：默认禁用列表（测试可见）——本 IDE 自身（可执行文件 basename）
  /// + 常见密码管理器（dsh"永不操作自身+密码管理器默认禁止"口径）。
  static List<String> defaultBlockedAppsForTest() {
    final self = p.basename(Platform.resolvedExecutable)
        .replaceAll(RegExp(r'\.exe$', caseSensitive: false), '');
    return [
      if (self.isNotEmpty) self,
      'my_ide',
      '1Password',
      'Bitwarden',
      'KeePassXC',
      'Enpass',
      'Dashlane',
      'LastPass',
      'Keychain Access',
    ];
  }

  /// B2：前台应用命中禁用判定（纯函数，测试可见）——忽略大小写，
  /// 相等或进程名包含列表项即命中；空列表项忽略。
  static bool isBlockedAppForTest(String processName, List<String> blocked) {
    final name = processName.trim().toLowerCase();
    if (name.isEmpty) return false;
    for (final raw in blocked) {
      final item = raw.trim().toLowerCase();
      if (item.isEmpty) continue;
      if (name == item || name.contains(item)) return true;
    }
    return false;
  }

  /// B3：region 解析（x/y/width/height 须同时给出且合法）——缺任一/越界
  /// 返回 null；全无 region 键返回 null（=全屏）。
  /// C8：坐标口径统一走 resolveCoordinate（归一化≤1000/像素>1000 双口径），
  /// 此前 _regionOf 用 clampCoordForTest 纯像素钳制，与点击的归一化换算
  /// 口径不一致——高分屏下截图按像素截屏幕一点、点击按归一化落另一点。
  /// judgeRegionForTest 暴露 [screenW]/[screenH] 供测试按分辨率验证双口径；
  /// 生产侧 _regionOf 透传实例探测到的分辨率缓存。
  static ({int x, int y, int width, int height})? judgeRegionForTest(
    Map<String, dynamic> args, {
    int? screenW,
    int? screenH,
    int? shotW,
    int? shotH,
  }) =>
      _regionResolve(args, screenW, screenH, shotW: shotW, shotH: shotH);

  ({int x, int y, int width, int height})? _regionOf(
    Map<String, dynamic> args,
  ) =>
      _regionResolve(args, _screenW, _screenH, shotW: _shotW, shotH: _shotH);

  static ({int x, int y, int width, int height})? _regionResolve(
    Map<String, dynamic> args,
    int? screenW,
    int? screenH, {
    int? shotW,
    int? shotH,
  }) {
    bool has(String k) => args[k] != null;
    if (!has('x') && !has('y') && !has('width') && !has('height')) {
      return null;
    }
    // C8：先过钳制（0~10000 像素域、非法回 null），再按分辨率双口径解析——
    // ≤1000 归一化换算、>1000 按像素原样，与 computer_click 的 _coord 同源。
    // F3：coordinate_space='pixels' 同口径透传。
    final pixels = AgentComputerTools.coordinateSpaceIsPixelsForTest(
      args['coordinate_space'],
    );
    int? at(String k, {bool yAxis = false}) {
      final n = clampCoordForTest(args[k]);
      if (n == null) return null;
      return resolveCoordinate(
        n,
        screenW,
        screenH,
        yAxis: yAxis,
        forcePixels: pixels,
        shotW: shotW,
        shotH: shotH,
      );
    }
    final x = at('x');
    final y = at('y', yAxis: true);
    final w = at('width');
    final h = at('height', yAxis: true);
    if (x == null || y == null || w == null || h == null) return null;
    if (w <= 0 || h <= 0) return null;
    return (x: x, y: y, width: w, height: h);
  }

  // —— B3：修饰键按住/释放分离 + 渲染等待 ——

  /// 修饰键集合（大小写不敏感）：按住/释放仅对修饰键做平台级 hold 语义；
  /// 组合键（如 ctrl+shift+a）既有修饰键也有主键。
  static const _modifierKeys = <String>{
    'cmd',
    'command',
    'ctrl',
    'control',
    'alt',
    'option',
    'shift',
    'fn',
    'super',
    'meta',
  };

  /// F1：已知特殊键集合（computer_press/computer_key 共用白名单口径）。
  static bool _isKnownSpecialKey(String key) {
    const known = {
      'enter',
      'escape',
      'esc',
      'tab',
      'space',
      'backspace',
      'delete',
      'up',
      'down',
      'left',
      'right',
      'home',
      'end',
      'pageup',
      'pagedown',
      'f1',
      'f2',
      'f3',
      'f4',
      'f5',
      'f6',
      'f7',
      'f8',
      'f9',
      'f10',
      'f11',
      'f12',
    };
    return known.contains(key.trim().toLowerCase());
  }

  /// F1 校验钩子（纯函数）：键名白名单——合法字符集或已知特殊键。
  /// Windows SendKeys 命令经 PowerShell 双引号串内插，`$(...)`/反引号
  /// 可执行任意命令，键名字符集必须先过闸（与 computer_press 同口径）。
  static bool isValidKeyNameForTest(String key) {
    if (key.isEmpty || key.length > 64) return false;
    return RegExp(r'^[A-Za-z0-9 _+\-.,;:/\\\[\]()]+$').hasMatch(key) ||
        _isKnownSpecialKey(key);
  }

  /// A13：SendKeys 元字符转义——SendKeys 把 `+^%~(){}[]` 当修饰符/分组/
  /// 特殊键语法（MS 文档口径），裸传 `+` 会被当 Shift、`~` 被当 Enter、
  /// `()` 被当分组。单字符键按官方转义包裹：`{`→`{{}`、`}`→`{}}`、
  /// `+`→`{ADD}`、`^`→`{^}`、`%`→`{%}`、`~`→`{~}`、`(`→`{(}`、`)`→`{)}`。
  /// 命名键（Enter/F5 等纯字母数字）不受影响，原样通过。
  static String escapeSendKeysForTest(String k) {
    const escapes = <String, String>{
      '{': '{{}',
      '}': '{}}',
      '+': '{ADD}',
      '^': '{^}',
      '%': '{%}',
      '~': '{~}',
      '(': '{(}',
      ')': '{)}',
    };
    final sb = StringBuffer();
    for (final ch in k.split('')) {
      sb.write(escapes[ch] ?? ch);
    }
    return sb.toString();
  }

  /// F1：SendKeys 修饰键前缀（Windows tap 组合键构造用）。
  static String winSendPrefixForTest(String m) {
    switch (m) {
      case 'shift':
        return '+';
      case 'control':
      case 'ctrl':
        return '^';
      case 'alt':
      case 'option':
        return '%';
      case 'command':
      case 'cmd':
      case 'super':
      case 'meta':
        return '^(%{F13})'; // Win 键无 SendKeys 直接前缀，映射到 F13 兜底
      default:
        return '';
    }
  }

  /// F1 校验钩子（纯函数）：Windows SendKeys 组合键 PowerShell 命令构造。
  /// 前置契约：main/mods 已过 [isValidKeyNameForTest]/修饰键集合校验，
  /// 元字符经 [escapeSendKeysForTest] 转义 + `"` 翻倍——`$(...)`/反引号
  /// 不可能出现在命令里。单测据此断言构造串（mac 上不真执行 PS）。
  static String windowsSendKeysCommandForTest(
    String main,
    List<String> mods,
  ) {
    final prefix = mods.map(winSendPrefixForTest).join();
    final body = escapeSendKeysForTest(main).replaceAll('"', '""');
    return 'Add-Type -AssemblyName System.Windows.Forms; '
        '[System.Windows.Forms.SendKeys]::SendWait("$prefix$body");';
  }

  /// B3：组合键解析（纯函数，测试可见）——'ctrl+shift+a' →
  /// (mods: [ctrl, shift], main: a)。空串/非法分段（超长/空段）返回 null。
  static ({List<String> mods, String main})? parseKeyComboForTest(String raw) {
    final parts = raw
        .split('+')
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toList();
    if (parts.isEmpty || parts.length > 4) return null;
    for (final p in parts) {
      if (p.length > 24) return null;
    }
    final mods = parts.where((p) => _modifierKeys.contains(p)).toList();
    final main = parts.where((p) => !_modifierKeys.contains(p)).toList();
    if (main.length > 1) return null; // 主键至多一个
    return (mods: mods, main: main.isEmpty ? '' : main.first);
  }


  AgentToolResult _ok() => AgentToolResult(ok: true, output: 'ok');
}
