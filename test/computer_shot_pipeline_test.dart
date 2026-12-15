// 第8轮 截图管线回归（参考 dsh-computer-use）：
// A2 截图缩放（最长边/总像素/JPEG70 纯函数与缩放后回传）；
// A3 动作后自动稳定截图（成功附图/同图去重/开关关闭/失败降级）；
// A4 坐标换算截图尺寸兜底与低分屏防误换算；
// B7 Linux 区域截图如实标注（源码口径）。
// macOS 上经 runOverrideForTest 桩模拟系统命令，不触真实屏幕/键鼠。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_computer_tools.dart';

/// 执行路径为 macOS 专属（screencapture/sips/cliclick 等桩序列）；Linux
/// 走 xdotool/gnome-screenshot、Windows 走 PowerShell，命令与文案不同，
/// 三平台 CI 下仅 macOS 有效，其余平台跳过。
final _macOnlySkip = Platform.isMacOS
    ? false
    : 'macOS 专属执行路径断言（系统命令桩），其他平台跳过';

/// 伪 JPEG：SOI + SOF0（含宽高）+ 填充 + EOI，供尺寸解析与 hash 使用。
List<int> fakeJpeg({int w = 3024, int h = 1964, int seed = 0}) => [
      0xFF, 0xD8, //
      0xFF, 0xC0, 0x00, 0x11, 0x08, //
      (h >> 8) & 0xFF, h & 0xFF, (w >> 8) & 0xFF, w & 0xFF, //
      0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01, //
      ...List<int>.filled(24, seed & 0xFF),
      0xFF, 0xD9,
    ];

/// 读取 lib 源码（主文件 + `_` 前缀 part 文件整库）。
String readLibSourceSync(String relPath) {
  final base = File('lib/$relPath');
  var out = base.readAsStringSync();
  final stem = relPath.split('/').last.replaceAll('.dart', '');
  final parts = base.parent
      .listSync()
      .whereType<File>()
      .where((f) {
        final name = f.uri.pathSegments.last;
        return name.startsWith('${stem}_') && name.endsWith('.dart');
      })
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in parts) {
    out += f.readAsStringSync();
  }
  return out;
}

/// 通用系统命令桩：截图写伪 JPEG、sips 重写为缩放后伪图、其余按脚本应答。
AgentComputerTools makeTools({
  required List<String> log,
  int Function()? seed,
  bool screenshotFails = false,
  String frontmost = 'Safari',
  bool probeFails = false,
}) {
  final tools = AgentComputerTools();
  tools.shotSettleMs = 100;
  tools.runOverrideForTest = (exe, args,
      {Duration timeout = const Duration(seconds: 15)}) async {
    log.add('$exe ${args.join(' ')}');
    if (exe == 'screencapture') {
      if (screenshotFails) return (exitCode: 1, out: '', err: 'denied');
      final s = seed?.call() ?? 0;
      await File(args.last).writeAsBytes(fakeJpeg(seed: s));
      return (exitCode: 0, out: '', err: '');
    }
    if (exe == 'sips') {
      final s = seed?.call() ?? 0;
      await File(args.last).writeAsBytes(fakeJpeg(w: 1331, h: 864, seed: s));
      return (exitCode: 0, out: '', err: '');
    }
    if (exe == 'osascript') {
      final script = args.join(' ');
      if (script.contains('bounds of window of desktop')) {
        return probeFails
            ? (exitCode: 1, out: '', err: 'x')
            : (exitCode: 0, out: '0, 0, 2560, 1440', err: '');
      }
      if (script.contains('frontmost')) {
        return (exitCode: 0, out: frontmost, err: '');
      }
      return (exitCode: 0, out: '', err: '');
    }
    if (exe == 'system_profiler' && probeFails) {
      return (exitCode: 1, out: '', err: 'x');
    }
    return (exitCode: 0, out: '', err: '');
  };
  return tools;
}

void main() {
  group('A2 截图缩放目标尺寸（纯函数）', () {
    test('最长边等比缩：2000x1000 → 1366x683', () {
      final s = AgentComputerTools.scaledShotSizeForTest(2000, 1000);
      expect(s.w, 1366);
      expect(s.h, 683);
    });
    test('总像素二次收敛：3024x1964 缩放后 ≤1.15MP 且最长边 ≤1366', () {
      final s = AgentComputerTools.scaledShotSizeForTest(3024, 1964);
      expect(s.w, lessThanOrEqualTo(1366));
      expect(s.h, lessThanOrEqualTo(1366));
      expect(s.w * s.h, lessThanOrEqualTo(1150100));
      expect(s.w, greaterThan(1000));
    });
    test('小图不缩放；非法尺寸原样', () {
      final s = AgentComputerTools.scaledShotSizeForTest(800, 600);
      expect(s.w, 800);
      expect(s.h, 600);
      final bad = AgentComputerTools.scaledShotSizeForTest(0, -5);
      expect(bad.w, 0);
      expect(bad.h, -5);
    });
  });

  group('A4 坐标换算截图尺寸兜底（纯函数）', () {
    test('逻辑分辨率缺失时用截图像素尺寸归一化换算', () {
      expect(
        AgentComputerTools.resolveCoordinate(500, null, null,
            shotW: 1366, shotH: 864),
        683,
      );
      // 屏幕分辨率优先于截图兜底。
      expect(
        AgentComputerTools.resolveCoordinate(500, 2560, 1440,
            shotW: 1366, shotH: 864),
        1280,
      );
      // forcePixels 跳过一切换算。
      expect(
        AgentComputerTools.resolveCoordinate(500, null, null,
            forcePixels: true, shotW: 1366, shotH: 864),
        500,
      );
      // 低分屏防误换算规则不变：轴维度 ≤1000 时按像素原样。
      expect(AgentComputerTools.resolveCoordinate(500, 800, 600), 500);
      expect(
        AgentComputerTools.resolveCoordinate(500, null, null,
            yAxis: true, shotW: 1366, shotH: 864),
        500,
        reason: '截图高 864≤1000：y 轴按既有规则不归一化，防低分屏错位',
      );
    });
  });

  group('A3 动作后自动稳定截图', () {
    test('点击成功自动附图（缩放后 dataUrl），输出含动作后观测', () async {
      final log = <String>[];
      final tools = makeTools(log: log);
      final r = await tools.execute('computer_click', {
        'x': 500,
        'y': 400,
        'coordinate_space': 'pixels',
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(r.modelImages.length, 1);
      expect(r.modelImages.first, startsWith('data:image/jpeg;base64,'));
      expect(r.output, contains('[动作后观测]'));
      expect(r.output, contains('图片附件回传'));
      expect(r.output, contains('已缩放至 1331 x 864'));
      expect(log.any((l) => l.startsWith('screencapture')), isTrue);
      expect(log.any((l) => l.startsWith('sips')), isTrue);
      expect(log.any((l) => l.contains('cliclick c:500,400')), isTrue);
    }, skip: _macOnlySkip);

    test('同图去重：第二次相同画面不再附图，注明无可见变化', () async {
      final log = <String>[];
      final tools = makeTools(log: log);
      final args = {'x': 500, 'y': 400, 'coordinate_space': 'pixels'};
      final first = await tools.execute('computer_click', args);
      expect(first.modelImages.length, 1);
      final second = await tools.execute('computer_click', args);
      expect(second.ok, isTrue);
      expect(second.modelImages, isEmpty);
      expect(second.output, contains('无可见变化'));
    }, skip: _macOnlySkip);

    test('开关关闭时不触发动作后截图', () async {
      final log = <String>[];
      final tools = makeTools(log: log)..autoShotAfterAction = false;
      final r = await tools.execute('computer_click', {
        'x': 500,
        'y': 400,
        'coordinate_space': 'pixels',
      });
      expect(r.ok, isTrue);
      expect(r.modelImages, isEmpty);
      expect(log.any((l) => l.startsWith('screencapture')), isFalse);
    });

    test('截图失败不掩盖动作成功，降级附注', () async {
      final log = <String>[];
      final tools = makeTools(log: log, screenshotFails: true);
      final r = await tools.execute('computer_click', {
        'x': 500,
        'y': 400,
        'coordinate_space': 'pixels',
      });
      expect(r.ok, isTrue);
      expect(r.modelImages, isEmpty);
      expect(r.output, contains('自动截图失败'));
    });

    test('computer_screenshot 直调附图；分辨率探测失败走截图尺寸兜底', () async {
      final log = <String>[];
      final tools = makeTools(log: log, probeFails: true);
      final shot = await tools.execute('computer_screenshot', const {});
      expect(shot.ok, isTrue, reason: shot.output);
      expect(shot.modelImages.length, 1);
      expect(shot.output, contains('逻辑分辨率未知'));
      // 兜底：x 轴按截图宽 1331 归一化（500→666），y 轴 864≤1000 不换算。
      final click = await tools.execute('computer_click', {
        'x': 500,
        'y': 500,
      });
      expect(click.ok, isTrue, reason: click.output);
      expect(log.any((l) => l.contains('cliclick c:666,500')), isTrue,
          reason: log.join('\n'));
    }, skip: _macOnlySkip);
  });

  group('B7 Linux 区域截图如实标注（源码口径）', () {
    test('gnome-screenshot/scrot 区域未生效时经 notes 标注全屏图', () {
      final src = readLibSourceSync('ai/agent_computer_tools.dart');
      expect(src.contains('区域参数未生效（gnome-screenshot 无区域参数）'), isTrue);
      expect(src.contains('区域参数未生效（scrot 未传区域参数）'), isTrue);
      // JPEG 尺寸解析改有界读：不再有 readAsBytes 整文件取头逻辑。
      expect(src.contains('head.sublist(0, 256 * 1024)'), isFalse);
      expect(src.contains('raf.read(256 * 1024)'), isTrue);
    });
  });
}
