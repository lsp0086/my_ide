// 第8轮 动作正确性与安全回归（参考 dsh-computer-use）：
// B1 computer_batch 批量动作（顺序/遇错即停/非法子动作/结尾截图/摘要）；
// B2 前台禁用名单（自身+密码管理器默认、命中拒绝、查询失败降级放行）；
// B4 滚动 x/y 先生效（先移鼠标再滚动）；
// B5 computer_wait 与单主键 key tap 的 untrusted 围栏补齐；
// B6 macOS 键入剪贴板备份→写入→粘贴→恢复；
// C1 computer_wait until_app 条件等待（提前返回/超时）。
// macOS 上经 runOverrideForTest/clipboardWriterForTest 桩，不触真实系统。
// 用例断言的是 macOS 执行路径（cliclick/osascript/剪贴板桩序列）；Linux
// 走 xdotool、Windows 走 PowerShell，命令序列与文案不同，故仅在 macOS 跑。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_computer_tools.dart';

final _macOnlySkip = Platform.isMacOS
    ? false
    : 'macOS 专属执行路径断言（cliclick/osascript/剪贴板桩），其他平台跳过';

List<int> fakeJpeg({int seed = 0}) => [
      0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08, //
      0x07, 0xAC, 0x0B, 0xD0, // h=1964 w=3024
      0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01, //
      ...List<int>.filled(24, seed & 0xFF),
      0xFF, 0xD9,
    ];

class Harness {
  Harness({this.frontmostNames, this.pbpasteText, this.pbCopyExit = 0}) {
    tools = AgentComputerTools()..autoShotAfterAction = false;
    tools.runOverrideForTest = (exe, args,
        {Duration timeout = const Duration(seconds: 15)}) async {
      log.add('$exe ${args.join(' ')}');
      if (exe == 'osascript') {
        final script = args.join(' ');
        if (script.contains('bounds of window of desktop')) {
          return (exitCode: 0, out: '0, 0, 2560, 1440', err: '');
        }
        if (script.contains('frontmost')) {
          final names = frontmostNames;
          if (names == null) return (exitCode: 1, out: '', err: 'denied');
          final idx = frontmostCalls < names.length
              ? frontmostCalls
              : names.length - 1;
          frontmostCalls++;
          return (exitCode: 0, out: names[idx], err: '');
        }
        if (script.contains('AXFocusedUIElement')) {
          return (exitCode: 0, out: 'missing value', err: '');
        }
        return (exitCode: 0, out: '', err: '');
      }
      if (exe == 'pbpaste') {
        final text = pbpasteText;
        if (text == null) return (exitCode: 1, out: '', err: '');
        return (exitCode: 0, out: text, err: '');
      }
      if (exe == 'screencapture') {
        await File(args.last).writeAsBytes(fakeJpeg());
        return (exitCode: 0, out: '', err: '');
      }
      if (exe == 'sips') {
        await File(args.last).writeAsBytes(fakeJpeg());
        return (exitCode: 0, out: '', err: '');
      }
      return (exitCode: 0, out: '', err: '');
    };
    tools.clipboardWriterForTest = (text) async {
      writes.add(text);
      return pbCopyExit;
    };
  }

  late final AgentComputerTools tools;
  final List<String> log = [];
  final List<String> writes = [];
  final List<String>? frontmostNames;
  final String? pbpasteText;
  final int pbCopyExit;
  int frontmostCalls = 0;
}

void main() {
  group('B1 computer_batch 批量动作', () {
    test('顺序执行+摘要输出，finish=none 不截图', () async {
      final h = Harness(frontmostNames: ['Safari']);
      final r = await h.tools.execute('computer_batch', {
        'actions': [
          {
            'name': 'computer_click',
            'args': {'x': 100, 'y': 200, 'coordinate_space': 'pixels'},
          },
          {
            'name': 'computer_type',
            'args': {'text': '你好'},
          },
          {
            'name': 'computer_key',
            'args': {'keys': 'enter'},
          },
          {
            'name': 'computer_wait',
            'args': {'ms': 100},
          },
        ],
        'finish': 'none',
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(r.output, contains('批量完成 4 步'));
      expect(r.output, contains('click(100,200)'));
      expect(r.output, contains('type(2字)'));
      expect(r.output, contains('key(enter)'));
      expect(r.output, contains('wait(100ms)'));
      // 顺序：点击 → pbcopy 键入 → key code 36（Enter）。
      final clickIdx = h.log.indexWhere((l) => l.contains('cliclick c:100,200'));
      final keyIdx = h.log.indexWhere((l) => l.contains('key code 36'));
      expect(clickIdx, greaterThanOrEqualTo(0));
      expect(keyIdx, greaterThan(clickIdx));
      expect(h.writes, ['你好']);
      expect(h.log.any((l) => l.startsWith('screencapture')), isFalse);
    }, skip: _macOnlySkip);

    test('遇错即停：第 2 步失败则后续不执行', () async {
      final h = Harness(frontmostNames: ['Safari'], pbCopyExit: 1);
      final r = await h.tools.execute('computer_batch', {
        'actions': [
          {
            'name': 'computer_click',
            'args': {'x': 100, 'y': 200, 'coordinate_space': 'pixels'},
          },
          {
            'name': 'computer_type',
            'args': {'text': 'x'},
          },
          {
            'name': 'computer_key',
            'args': {'keys': 'enter'},
          },
        ],
        'finish': 'none',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('第 2 步'));
      expect(r.output, contains('computer_type'));
      expect(h.log.any((l) => l.contains('key code 36')), isFalse);
    }, skip: _macOnlySkip);

    test('非法子动作/嵌套/空列表/超 10 步一律拒绝', () async {
      final h = Harness(frontmostNames: ['Safari']);
      for (final actions in [
        <Object>[],
        [
          {'name': 'computer_screenshot'},
        ],
        [
          {'name': 'computer_batch'},
        ],
        List.generate(11, (i) => {'name': 'computer_wait'}),
      ]) {
        final r = await h.tools.execute('computer_batch', {'actions': actions});
        expect(r.ok, isFalse, reason: '$actions 应拒绝');
      }
    });

    test('结尾默认统一一张稳定截图', () async {
      final h = Harness(frontmostNames: ['Safari']);
      h.tools.autoShotAfterAction = true;
      h.tools.shotSettleMs = 100;
      final r = await h.tools.execute('computer_batch', {
        'actions': [
          {
            'name': 'computer_click',
            'args': {'x': 100, 'y': 200, 'coordinate_space': 'pixels'},
          },
        ],
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(r.modelImages.length, 1);
      // 中间子动作不各自截图：仅结尾一轮稳定帧（2 帧相同即稳定）。
      final shots = h.log.where((l) => l.startsWith('screencapture')).length;
      expect(shots, lessThanOrEqualTo(3));
    }, skip: _macOnlySkip);
  });

  group('B2 前台禁用名单', () {
    test('纯函数：忽略大小写、包含匹配、空项忽略', () {
      expect(AgentComputerTools.isBlockedAppForTest('1Password', ['1password']),
          isTrue);
      expect(AgentComputerTools.isBlockedAppForTest('Safari', ['1Password']),
          isFalse);
      expect(AgentComputerTools.isBlockedAppForTest('KeePassXC',
          AgentComputerTools.defaultBlockedAppsForTest()), isTrue);
      expect(AgentComputerTools.isBlockedAppForTest('my_ide', ['my_ide']),
          isTrue);
      expect(AgentComputerTools.isBlockedAppForTest('Safari', ['', '  ']),
          isFalse);
      expect(AgentComputerTools.defaultBlockedAppsForTest(),
          contains('1Password'));
    });

    test('命中禁用名单拒绝输入类动作，不触系统点击', () async {
      final h = Harness(frontmostNames: ['1Password']);
      final r = await h.tools.execute('computer_click', {
        'x': 100,
        'y': 200,
        'coordinate_space': 'pixels',
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('禁止操控'));
      expect(h.log.any((l) => l.contains('cliclick')), isFalse);
    }, skip: _macOnlySkip);

    test('前台查询失败降级放行并附注', () async {
      final h = Harness(frontmostNames: null);
      final r = await h.tools.execute('computer_click', {
        'x': 100,
        'y': 200,
        'coordinate_space': 'pixels',
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(r.output, contains('前台应用未确认'));
      expect(h.log.any((l) => l.contains('cliclick c:100,200')), isTrue);
    }, skip: _macOnlySkip);
  });

  group('B4 滚动 x/y 先生效', () {
    test('macOS 先 m:x,y 再 w:delta', () async {
      final h = Harness(frontmostNames: ['Safari']);
      final r = await h.tools.execute('computer_scroll', {
        'direction': 'down',
        'amount': 3,
        'x': 100,
        'y': 200,
        'coordinate_space': 'pixels',
      });
      expect(r.ok, isTrue, reason: r.output);
      final mv = h.log.indexWhere((l) => l.contains('cliclick m:100,200'));
      final wheel = h.log.indexWhere((l) => l.contains('cliclick w:-3'));
      expect(mv, greaterThanOrEqualTo(0));
      expect(wheel, greaterThan(mv));
    }, skip: _macOnlySkip);
  });

  group('B5 untrusted 围栏补齐', () {
    test('单主键 computer_key tap 输出带围栏与交互计数', () async {
      final h = Harness(frontmostNames: ['Safari']);
      final r = await h.tools.execute('computer_key', {'keys': 'enter'});
      expect(r.ok, isTrue, reason: r.output);
      expect(r.untrusted, isTrue);
      expect(r.output, contains('已按键 enter'));
    }, skip: _macOnlySkip);

    test('computer_wait 输出带围栏', () async {
      final h = Harness(frontmostNames: ['Safari']);
      final r = await h.tools.execute('computer_wait', {'ms': 100});
      expect(r.ok, isTrue);
      expect(r.untrusted, isTrue);
      expect(r.output, contains('已等待 100ms'));
    });
  });

  group('B6 剪贴板备份与恢复', () {
    test('有原文本：备份→写入新文本→粘贴→恢复原文本', () async {
      final h = Harness(frontmostNames: ['Safari'], pbpasteText: '原文本');
      final r = await h.tools.execute('computer_type', {'text': '新文本'});
      expect(r.ok, isTrue, reason: r.output);
      expect(h.writes, ['新文本', '原文本']);
      expect(r.output, contains('原剪贴板文本已恢复'));
    }, skip: _macOnlySkip);

    test('无原文本：只写入新文本并注明未执行恢复', () async {
      final h = Harness(frontmostNames: ['Safari'], pbpasteText: null);
      final r = await h.tools.execute('computer_type', {'text': '新文本'});
      expect(r.ok, isTrue, reason: r.output);
      expect(h.writes, ['新文本']);
      expect(r.output, contains('无文本内容'));
    }, skip: _macOnlySkip);
  });

  group('C1 computer_wait until_app 条件等待', () {
    test('目标应用成为前台即提前返回', () async {
      final h = Harness(frontmostNames: ['Finder', 'Safari']);
      final r = await h.tools.execute('computer_wait', {
        'until_app': 'Safari',
        'ms': 5000,
      });
      expect(r.ok, isTrue, reason: r.output);
      expect(r.output, contains('已等到 "Safari" 成为前台'));
    }, skip: _macOnlySkip);

    test('超时明确失败并给当前前台', () async {
      final h = Harness(frontmostNames: ['Finder']);
      final r = await h.tools.execute('computer_wait', {
        'until_app': 'Safari',
        'ms': 100,
      });
      expect(r.ok, isFalse);
      expect(r.output, contains('超时'));
      expect(r.output, contains('Finder'));
    }, skip: _macOnlySkip);
  });
}
