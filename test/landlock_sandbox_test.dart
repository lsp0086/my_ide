import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ai/agent_runner.dart' show AgentMode, ApprovalAction;
import 'package:my_ide/ai/approval_gate.dart';
import 'package:my_ide/ai/provider_config.dart';
import 'package:my_ide/ai/tool_registry.dart';
import 'package:my_ide/fs/landlock_sandbox.dart';

/// F1 回归：Linux 原生 Landlock 沙箱档。
///
/// 校验口径（任务清单 F1）：规则集构建/降级探测纯函数单测、绑定层编排
/// 用假 libc（绝不真调 syscall）、非 Linux 平台 FFI 短路 no-op 不误伤、
/// profile（规则集）文本可审计、门禁探测失败降级标注（不静默，按现有
/// 本地通道执行）而运行时失败 fail-closed 拒绝不裸跑。
/// Windows 受限令牌本轮不采纳（lib/fs/landlock_sandbox.dart 头注记录理由）。

/// 假 libc：记录调用序列，可编程各 syscall 返回值。
/// fork 默认返回假 pid（父进程路径）；forkResult=0 时 run() 的子进程
/// 分支对假实现执行，用 _ChildExit 哨兵模拟 _exit 不返回语义。
class _ChildExit implements Exception {
  const _ChildExit(this.code);
  final int code;
}

class _FakeSyscalls implements LandlockSyscalls {
  _FakeSyscalls({this.probeResult, this.abi = 4});

  LandlockProbe? probeResult;
  int abi;

  final List<String> calls = <String>[];
  int createRulesetReturn = 7;
  int addPathBeneathReturn = 0;
  int restrictSelfReturn = 0;
  int prctlReturn = 0;
  int openPathReturn = 8;
  int forkResult = 424242;
  int execveReturn = 0;
  int waitpidReturn = -1; // ECHILD：模拟 VM 抢收，父侧走状态文件兜底
  bool failCreateRuleset = false;
  bool failAddPathBeneath = false;
  void Function(String wrapper)? onPrepareShellExec;

  int get countOf => calls.length;
  int indexOf(String prefix) =>
      calls.indexWhere((c) => c.startsWith(prefix));

  void mark(String call) => calls.add(call);

  @override
  LandlockProbe probe() {
    mark('probe');
    return probeResult ?? LandlockProbe.supported(abi);
  }

  @override
  int createRuleset(int handledFsRights, int handledNetRights) {
    mark(
      'createRuleset fs=$handledFsRights net=$handledNetRights',
    );
    return failCreateRuleset ? -1 : createRulesetReturn;
  }

  @override
  int addPathBeneath(int rulesetFd, int parentFd, int allowedRights) {
    mark('addPathBeneath fd=$rulesetFd parent=$parentFd rights=$allowedRights');
    return failAddPathBeneath ? -1 : addPathBeneathReturn;
  }

  @override
  int restrictSelf(int rulesetFd) {
    mark('restrictSelf fd=$rulesetFd');
    return restrictSelfReturn;
  }

  @override
  int prctlNoNewPrivs() {
    mark('prctlNoNewPrivs');
    return prctlReturn;
  }

  @override
  int openPathOpath(String path) {
    mark('openPathOpath $path');
    return openPathReturn;
  }

  @override
  void closeFd(int fd) => mark('closeFd $fd');

  @override
  int lastErrno() => 0;

  @override
  int fork() {
    mark('fork');
    return forkResult;
  }

  @override
  int setsid() {
    mark('setsid');
    return 0;
  }

  @override
  LandlockShellExec? prepareShellExec(String wrapper) {
    mark('prepareShellExec');
    onPrepareShellExec?.call(wrapper);
    return LandlockShellExec(
      executablePath: '/bin/sh',
      argv: const ['/bin/sh', '-c'],
      wrapperForTest: wrapper,
    );
  }

  @override
  int execvePrepared(LandlockShellExec prep) {
    mark('execvePrepared ${prep.executablePath}');
    return execveReturn;
  }

  @override
  void exitProcess(int code) {
    mark('exitProcess $code');
    // 模拟 _exit 不返回：哨兵向上抛，由测试捕获断言子进程链终止点。
    throw _ChildExit(code);
  }

  @override
  int waitpidNoHang(int pid) {
    mark('waitpidNoHang $pid');
    return waitpidReturn;
  }

  @override
  int killGroup(int pid) {
    mark('killGroup $pid');
    return 0;
  }

  @override
  void releaseShellExec(LandlockShellExec prep) {}
}

AiProviderConfig _provider() => AiProviderConfig(
  id: 't',
  name: 't',
  baseUrl: 'http://127.0.0.1',
  fullUrl: true,
);

/// A2-1：记录输出通道目录规则的添加时刻与当时目录存在性——断言
/// "createTemp 先于规则集构建"（规则添加时目录必须已存在）。
class _TmpDirProbeSyscalls extends _FakeSyscalls {
  _TmpDirProbeSyscalls({super.abi});

  final List<String> tmpDirRulePaths = <String>[];
  final List<bool> tmpDirExistsAtRuleTime = <bool>[];

  @override
  int openPathOpath(String path) {
    if (path.contains('my-ide-landlock-')) {
      tmpDirRulePaths.add(path);
      tmpDirExistsAtRuleTime.add(Directory(path).existsSync());
    }
    return super.openPathOpath(path);
  }
}

/// 从包装脚本解析输出/状态文件路径（包装格式契约：单引号包裹）。
(String, String, String)? parseWrapperPaths(String wrapper) {
  final reOut = RegExp(r"\} > '([^']*)' 2> '([^']*)'");
  final reStatus = RegExp(r"echo \$\? > '([^']*)'");
  final mOut = reOut.firstMatch(wrapper);
  final mStatus = reStatus.firstMatch(wrapper);
  if (mOut == null || mStatus == null) return null;
  return (mOut.group(1)!, mOut.group(2)!, mStatus.group(1)!);
}

/// 假 libc 的 happy-path 钩子：解析包装脚本路径并落 status/out，
/// 模拟"子进程已 exec 并完成"（真 fork 不在单测中发生）。
void _fakeCompleteViaStatusFiles(_FakeSyscalls fake, {String out = 'hello\n'}) {
  fake.onPrepareShellExec = (wrapper) {
    final paths = parseWrapperPaths(wrapper);
    if (paths == null) return;
    File(paths.$1).writeAsStringSync(out);
    File(paths.$3).writeAsStringSync('0\n');
  };
}

void main() {
  tearDown(() {
    // F1 静态注入点复位，避免跨用例污染。
    ToolRegistry.landlockPlatformSupportedForTest = null;
    ToolRegistry.landlockSyscallsForTest = null;
  });

  group('F1 降级探测表（纯函数）', () {
    test('FS 权限按 ABI v1-v4 降级：v1 基础 13 项、v2 +refer、v3 +truncate', () {
      // v1：bit 0..12，无 refer/truncate。
      final v1 = landlockFsRightsForAbi(1);
      expect(v1 & LandlockFsAccess.refer, 0);
      expect(v1 & LandlockFsAccess.truncate, 0);
      expect(v1 & LandlockFsAccess.execute, LandlockFsAccess.execute);
      expect(v1 & LandlockFsAccess.makeSym, LandlockFsAccess.makeSym);
      // v2/v3 逐级叠加，v4 的 FS 集与 v3 相同（网络另列）。
      expect(
        landlockFsRightsForAbi(2) & LandlockFsAccess.refer,
        LandlockFsAccess.refer,
      );
      expect(
        landlockFsRightsForAbi(2) & LandlockFsAccess.truncate,
        0,
      );
      expect(
        landlockFsRightsForAbi(3) & LandlockFsAccess.truncate,
        LandlockFsAccess.truncate,
      );
      expect(landlockFsRightsForAbi(4), landlockFsRightsForAbi(3));
      // 未探测（abi<1）返回 0，禁止构建。
      expect(landlockFsRightsForAbi(0), 0);
      expect(landlockFsRightsForAbi(-1), 0);
    });

    test('NET 权限仅 ABI v4+ 支持（禁 TCP），v1-v3 无网络能力', () {
      expect(landlockNetRightsForAbi(1), 0);
      expect(landlockNetRightsForAbi(2), 0);
      expect(landlockNetRightsForAbi(3), 0);
      expect(
        landlockNetRightsForAbi(4),
        LandlockNetAccess.bindTcp | LandlockNetAccess.connectTcp,
      );
    });

    test('权限渲染为可审计名称，未知位保留十六进制', () {
      expect(
        renderLandlockRights(
          LandlockFsAccess.readFile | LandlockFsAccess.refer,
        ),
        'refer,read_file',
      );
      expect(renderLandlockRights(0), '(none)');
      expect(renderLandlockRights(1 << 30), '0x40000000');
      expect(
        renderLandlockRights(LandlockNetAccess.connectTcp, net: true),
        'connect_tcp',
      );
    });
  });

  group('F1 规则集构建（纯函数）', () {
    test('workspace-write@v4：/ 只读、工作区读写（含 refer/truncate）、/dev/null 写、禁 TCP', () {
      final spec = LandlockProfile.build(
        tier: LandlockTier.workspaceWrite,
        workspaceRoot: '/tmp/f1-ws',
        abi: 4,
      );
      // handled 位 = 探测 ABI 的降级集。
      expect(spec.handledFsRights, landlockFsRightsForAbi(4));
      expect(
        spec.handledNetRights,
        LandlockNetAccess.bindTcp | LandlockNetAccess.connectTcp,
      );
      // '/' 规则只读可执行：不含任何写位。
      final rootRule = spec.rules.firstWhere((r) => r.path == '/');
      expect(
        rootRule.allowedRights & LandlockFsAccess.writeFile,
        0,
        reason: '系统面不得有写授权',
      );
      expect(
        rootRule.allowedRights,
        LandlockFsAccess.execute |
            LandlockFsAccess.readFile |
            LandlockFsAccess.readDir,
      );
      // 工作区规则：读 + 全量写集（abi>=3 含 truncate，>=2 含 refer）。
      final wsRule = spec.rules.firstWhere(
        (r) => r.path == '/tmp/f1-ws',
      );
      expect(wsRule.allowedRights & LandlockFsAccess.writeFile, isNot(0));
      expect(wsRule.allowedRights & LandlockFsAccess.truncate, isNot(0));
      expect(wsRule.allowedRights & LandlockFsAccess.refer, isNot(0));
      // /dev/null 丢弃型写。
      final devNull = spec.rules.firstWhere((r) => r.path == '/dev/null');
      expect(devNull.allowedRights, LandlockFsAccess.writeFile);
    });

    test('ABI 降级传导到规则集：v1 规则无 refer/truncate、handled 无网络', () {
      final spec = LandlockProfile.build(
        tier: LandlockTier.workspaceWrite,
        workspaceRoot: '/tmp/f1-ws',
        abi: 1,
      );
      expect(spec.handledNetRights, 0);
      final wsRule = spec.rules.firstWhere((r) => r.path == '/tmp/f1-ws');
      expect(wsRule.allowedRights & LandlockFsAccess.refer, 0);
      expect(wsRule.allowedRights & LandlockFsAccess.truncate, 0);
      expect(wsRule.allowedRights & LandlockFsAccess.writeFile, isNot(0));
      // 写规则同样收敛：/dev/null 只授 writeFile。
      final devNull = spec.rules.firstWhere((r) => r.path == '/dev/null');
      expect(devNull.allowedRights, LandlockFsAccess.writeFile);
    });

    test('read-only 档：全盘只读，仅 /dev/null 写例外（B8）', () {
      final spec = LandlockProfile.build(
        tier: LandlockTier.readOnly,
        workspaceRoot: '/tmp/f1-ws',
        abi: 4,
      );
      // B8：原断言"恒 1 条规则（'/' 无写）"对应的正是缺陷本身——漏授
      // /dev/null 写权使该档下一切 `2>/dev/null`、`> /dev/null` 恒
      // EACCES。现补 /dev/null writeFile 例外（与 workspaceWrite 档同
      // 口径），'/' 仍不含任何写权。
      final devNull = spec.rules.where((r) => r.path == '/dev/null');
      expect(devNull, hasLength(1));
      expect(devNull.single.allowedRights & LandlockFsAccess.writeFile,
          LandlockFsAccess.writeFile);
      final root = spec.rules.where((r) => r.path == '/');
      expect(root, hasLength(1));
      expect(root.single.allowedRights & LandlockFsAccess.writeFile, 0);
    });

    test('路径映射：词法绝对路径必在；存在目录的 realpath 变体在列；未探测拒绝构建', () async {
      // 不存在路径：只有词法变体，不得拼伪路径。
      final ghost = LandlockProfile.build(
        tier: LandlockTier.workspaceWrite,
        workspaceRoot: '/tmp/f1-ghost-no-such-dir',
        abi: 4,
      );
      expect(
        ghost.rules.any((r) => r.path == '/tmp/f1-ghost-no-such-dir'),
        isTrue,
      );
      expect(
        ghost.rules.where((r) => r.path.contains('f1-ghost')).length,
        1,
      );
      // 真实存在目录：realpath 变体并入（符号链接工作区写授权不静默落空）。
      final tmp = await Directory.systemTemp.createTemp('f1-landlock-ws-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final real = LandlockProfile.build(
        tier: LandlockTier.workspaceWrite,
        workspaceRoot: tmp.path,
        abi: 4,
      );
      final wsPaths = real.rules.map((r) => r.path).toSet();
      expect(
        wsPaths.contains(tmp.path),
        isTrue,
        reason: '词法路径必在',
      );
      // realpath 与词法不同（如 macOS /var→/private/var）时两变体都在。
      String realRealpath = tmp.path;
      try {
        realRealpath = Directory(tmp.path).resolveSymbolicLinksSync();
      } catch (_) {}
      if (realRealpath != tmp.path) {
        expect(
          wsPaths.contains(realRealpath),
          isTrue,
          reason: 'realpath 变体必在：$wsPaths',
        );
      }
      // abi<1（未探测/探测失败）不得构建（不裸跑兜底）。
      expect(
        () => LandlockProfile.build(
          tier: LandlockTier.workspaceWrite,
          workspaceRoot: tmp.path,
          abi: 0,
        ),
        throwsArgumentError,
      );
    });

    test('profile 文本可审计：tier/abi/handled/规则/拒绝语义齐备', () {
      final spec = LandlockProfile.build(
        tier: LandlockTier.workspaceWrite,
        workspaceRoot: '/tmp/f1-ws',
        abi: 4,
      );
      final text = spec.auditText;
      expect(text, contains('# tier: workspaceWrite'));
      expect(text, contains('# abi: v4'));
      expect(text, contains('# handled_fs:'));
      // 渲染按位降序（truncate,refer,...,read_file,...），两权限名不相邻，
      // 分别断言存在。
      expect(text, contains('refer'));
      expect(text, contains('read_file'));
      expect(text, contains('allow / -> '));
      expect(text, contains('allow /tmp/f1-ws -> '));
      expect(text, contains('allow /dev/null -> '));
      expect(text, contains('deny'));
      // v4 禁网口径；v1 明示网络能力缺口。
      expect(text, contains('bind_tcp'));
      final v1Text = LandlockProfile.build(
        tier: LandlockTier.workspaceWrite,
        workspaceRoot: '/tmp/f1-ws',
        abi: 1,
      ).auditText;
      expect(v1Text, contains('无法经 Landlock 禁网'));
    });
  });

  group('F1 绑定编排（假 libc，绝不真调 syscall）', () {
    test('happy path：建规则集→加规则→fork→prctl→restrict→exec，退出码走状态文件', () async {
      final fake = _FakeSyscalls(abi: 4);
      _fakeCompleteViaStatusFiles(fake);
      final r = await LandlockSandbox.run(
        command: 'echo hello',
        workspaceRoot: '/tmp/f1-ws',
        syscalls: fake,
        timeoutSec: 5,
      );
      expect(r.refused, isNull, reason: 'happy path 不得拒绝：${r.refused}');
      expect(r.exitCode, 0);
      expect(r.sandboxApplied, isTrue);
      expect(r.stdout, 'hello\n');
      // 编排顺序：探测→create→add→fork→(子)prctl→restrict→exec。
      expect(fake.indexOf('probe'), 0);
      expect(fake.indexOf('createRuleset'), greaterThan(fake.indexOf('probe')));
      expect(
        fake.indexOf('addPathBeneath'),
        greaterThan(fake.indexOf('createRuleset')),
      );
      expect(
        fake.indexOf('fork'),
        greaterThan(fake.indexOf('addPathBeneath')),
      );
      // 首条 add 规则为 '/'：允许集按 handled 收敛后只读（不含写位）。
      final firstAdd = fake.calls.firstWhere(
        (c) => c.startsWith('addPathBeneath'),
      );
      final rights = int.parse(firstAdd.split('rights=')[1]);
      expect(rights & LandlockFsAccess.writeFile, 0, reason: '/ 规则只读：$firstAdd');
      // 规则 fd 用后即关（无泄漏）。
      expect(fake.calls.contains('closeFd 8'), isTrue);
    });

    test('子进程链 fail-closed：restrict 失败 _exit(126)，绝不 exec（不裸跑）', () async {
      final fake = _FakeSyscalls(abi: 4);
      fake.restrictSelfReturn = -1;
      fake.forkResult = 0; // 走 run() 的子进程分支
      await LandlockSandbox.run(
        command: 'echo should-not-run',
        workspaceRoot: '/tmp/f1-ws',
        syscalls: fake,
        timeoutSec: 5,
      );
      expect(fake.indexOf('prctlNoNewPrivs'), greaterThanOrEqualTo(0));
      expect(
        fake.indexOf('restrictSelf'),
        greaterThan(fake.indexOf('prctlNoNewPrivs')),
      );
      final exitCall = fake.calls.firstWhere((c) => c.startsWith('exitProcess'));
      expect(exitCall, 'exitProcess 126');
      expect(
        fake.calls.any((c) => c.startsWith('execvePrepared')),
        isFalse,
        reason: 'restrict 失败不得 exec',
      );
    });

    test('子进程链 happy：prctl→restrict→close→setsid→exec 顺序固定', () async {
      final fake = _FakeSyscalls(abi: 4);
      fake.forkResult = 0; // 走子进程分支
      await LandlockSandbox.run(
        command: 'echo hi',
        workspaceRoot: '/tmp/f1-ws',
        syscalls: fake,
        timeoutSec: 5,
      );
      final prctl = fake.indexOf('prctlNoNewPrivs');
      final restrict = fake.indexOf('restrictSelf');
      final exec = fake.indexOf('execvePrepared');
      expect(prctl, greaterThanOrEqualTo(0));
      expect(restrict, greaterThan(prctl));
      expect(exec, greaterThan(restrict));
      expect(fake.calls.contains('closeFd 7'), isTrue, reason: 'ruleset fd 用后即关');
      expect(fake.calls.contains('setsid'), isTrue);
      // exec 后子进程必以 _exit 终止（真实 _exit 不返回；哨兵模拟）。
      expect(fake.calls.any((c) => c.startsWith('exitProcess')), isTrue);
    });

    test('探测失败：拒绝执行且不创建规则集（不裸跑）', () async {
      final fake = _FakeSyscalls(
        probeResult: const LandlockProbe.unsupported('内核未启用 Landlock'),
      );
      final r = await LandlockSandbox.run(
        command: 'echo should-not-run',
        workspaceRoot: '/tmp/f1-ws',
        syscalls: fake,
        timeoutSec: 5,
      );
      expect(r.refused, contains('内核未启用 Landlock'));
      expect(r.exitCode, isNull);
      expect(fake.calls.any((c) => c.startsWith('createRuleset')), isFalse);
      expect(fake.calls.any((c) => c.startsWith('fork')), isFalse);
    });

    test('create_ruleset 失败：拒绝执行且不加规则', () async {
      final fake = _FakeSyscalls(abi: 4)..failCreateRuleset = true;
      final r = await LandlockSandbox.run(
        command: 'echo should-not-run',
        workspaceRoot: '/tmp/f1-ws',
        syscalls: fake,
        timeoutSec: 5,
      );
      expect(r.refused, contains('landlock_create_ruleset 失败'));
      expect(fake.calls.any((c) => c.startsWith('addPathBeneath')), isFalse);
      expect(fake.calls.any((c) => c.startsWith('fork')), isFalse);
    });

    test('add_rule 失败：拒绝执行且 ruleset fd 与路径 fd 均关闭（无泄漏）', () async {
      final fake = _FakeSyscalls(abi: 4)..failAddPathBeneath = true;
      final r = await LandlockSandbox.run(
        command: 'echo should-not-run',
        workspaceRoot: '/tmp/f1-ws',
        syscalls: fake,
        timeoutSec: 5,
      );
      expect(r.refused, contains('landlock_add_rule'));
      expect(fake.calls.any((c) => c.startsWith('fork')), isFalse);
      expect(fake.calls.contains('closeFd 8'), isTrue, reason: '路径 fd 关闭');
      expect(fake.calls.contains('closeFd 7'), isTrue, reason: 'ruleset fd 关闭');
    });

    test('超时：组杀并返回 timedOut（无状态文件、子进程未退出）', () async {
      final fake = _FakeSyscalls(abi: 4)
        ..waitpidReturn = -2 // 一直在运行
        ..onPrepareShellExec = null; // 不写状态文件
      final r = await LandlockSandbox.run(
        command: 'sleep 100',
        workspaceRoot: '/tmp/f1-ws',
        syscalls: fake,
        timeoutSec: 1,
      );
      expect(r.timedOut, isTrue);
      expect(r.exitCode, isNull);
      expect(fake.calls.any((c) => c.startsWith('killGroup')), isTrue);
    });

    test('A5 轮询探测抛错：返回执行故障而非 refused，子进程组杀收割', () async {
      // 复现：轮询段 existsSync/readAsStringSync 抛错（文件系统瞬时故障）
      // 此前穿透外层 catch 被谎报 refused（refused=沙箱拒绝执行语义），
      // 且孤儿子进程无人组杀/收割。修复后局部捕获，按执行故障收尾。
      final fake = _FakeSyscalls(abi: 4)..waitpidReturn = -2; // 子进程在跑
      LandlockSandbox.debugStatusProbeForTest = (statusPath) =>
          throw StateError('fs glitch');
      try {
        final r = await LandlockSandbox.run(
          command: 'echo x',
          workspaceRoot: '/tmp/f1-ws',
          syscalls: fake,
          timeoutSec: 5,
        );
        expect(r.refused, isNull, reason: '轮询故障不得谎报沙箱拒绝执行');
        expect(r.sandboxApplied, isTrue,
            reason: '子进程 restrict 已生效，故障在父侧编排');
        expect(r.stderr, contains('轮询异常'));
        expect(r.stderr, contains('fs glitch'));
        expect(fake.calls.any((c) => c.startsWith('killGroup')), isTrue,
            reason: '故障路径必须组杀孤儿子进程');
        // 收割：killGroup 后仍有 waitpidNoHang 收尾调用（防僵尸）。
        final killIdx = fake.indexOf('killGroup');
        final reapAfter = fake.calls
            .sublist(killIdx + 1)
            .any((c) => c.startsWith('waitpidNoHang'));
        expect(reapAfter, isTrue, reason: '组杀后必须收割防僵尸');
      } finally {
        LandlockSandbox.debugStatusProbeForTest = null;
      }
    });

    test('包装脚本契约：stdin 接 /dev/null、输出重定向、退出码落状态文件', () async {
      String? captured;
      final fake = _FakeSyscalls(abi: 4)
        ..onPrepareShellExec = (w) {
          captured = w;
        };
      await LandlockSandbox.run(
        command: 'echo hi',
        workspaceRoot: '/tmp/f1-ws',
        syscalls: fake,
        timeoutSec: 5,
      );
      expect(captured, isNotNull);
      expect(captured, contains('exec 0</dev/null'));
      expect(captured, contains('echo hi'));
      expect(captured, contains("> '"));
      expect(captured, contains("echo \$? > '"));
    });
  });

  group('A2-1 输出通道授权（先建临时目录再构建规则集）', () {
    test('规则集纯函数：outputDir 授完整写集（词法+realpath 变体），两档生效', () async {
      final tmp = await Directory.systemTemp.createTemp('a21-outdir-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      for (final tier in LandlockTier.values) {
        final spec = LandlockProfile.build(
          tier: tier,
          workspaceRoot: '/tmp/f1-ws',
          abi: 4,
          outputDir: tmp.path,
        );
        // 词法变体必在且授写位。
        final wsRule = spec.rules.firstWhere((r) => r.path == tmp.path);
        expect(wsRule.allowedRights & LandlockFsAccess.writeFile, isNot(0),
            reason: '$tier：输出通道必须授写权（wrapper 重定向落盘）');
        expect(wsRule.allowedRights & LandlockFsAccess.truncate, isNot(0),
            reason: '$tier：预建 out/err 的 O_TRUNC 需 truncate（abi>=3）');
        expect(wsRule.allowedRights & LandlockFsAccess.makeReg, isNot(0),
            reason: '$tier：status 不预创建，O_CREAT 需 make_reg');
        // realpath 变体（macOS /var→/private/var 等场景）不静默落空。
        String real = tmp.path;
        try {
          real = tmp.resolveSymbolicLinksSync();
        } catch (_) {}
        if (real != tmp.path) {
          expect(spec.rules.any((r) => r.path == real), isTrue,
              reason: '$tier：realpath 变体必在：${spec.rules.map((r) => r.path)}');
        }
      }
      // 不传 outputDir：规则集不含临时目录规则（既有行为不变）。
      final plain = LandlockProfile.build(
        tier: LandlockTier.workspaceWrite,
        workspaceRoot: '/tmp/f1-ws',
        abi: 4,
      );
      expect(
        plain.rules.any((r) => r.path.contains('my-ide-landlock-')),
        isFalse,
      );
    });

    test('编排顺序：临时目录创建先于规则集构建，目录规则授 writeFile 且 wrapper 落该目录', () async {
      final fake = _TmpDirProbeSyscalls(abi: 4);
      final wrapperPaths = <(String, String, String)>[];
      fake.onPrepareShellExec = (wrapper) {
        final paths = parseWrapperPaths(wrapper);
        if (paths == null) return;
        wrapperPaths.add(paths);
        File(paths.$1).writeAsStringSync('hello-a21\n');
        File(paths.$3).writeAsStringSync('0\n');
      };
      final r = await LandlockSandbox.run(
        command: 'echo hello-a21',
        workspaceRoot: '/tmp/f1-ws',
        syscalls: fake,
        timeoutSec: 5,
      );
      expect(r.refused, isNull, reason: '${r.refused}');
      expect(r.exitCode, 0);
      expect(r.sandboxApplied, isTrue);
      expect(r.stdout, 'hello-a21\n');
      // 规则集含输出通道目录规则，且 openPathOpath（规则添加）时目录已
      // 真实存在——证明 createTemp 先于规则集构建（原序目录后建，规则集
      // 永远不含其授权，真实内核上命令必 EACCES）。
      expect(fake.tmpDirRulePaths, isNotEmpty,
          reason: '规则集必须包含输出通道目录规则');
      expect(fake.tmpDirExistsAtRuleTime, everyElement(isTrue),
          reason: '规则集构建时临时目录必须已创建（先建目录后构建）');
      // 目录规则的 addPathBeneath 权限含 writeFile。
      final openIdx = fake.calls.indexWhere(
        (c) => c.startsWith('openPathOpath ') && c.contains('my-ide-landlock-'),
      );
      expect(openIdx, greaterThanOrEqualTo(0));
      final addAfter = fake.calls
          .sublist(openIdx)
          .firstWhere((c) => c.startsWith('addPathBeneath'));
      final rights = int.parse(addAfter.split('rights=')[1]);
      expect(rights & LandlockFsAccess.writeFile, isNot(0),
          reason: '输出目录规则必须含 writeFile：$addAfter');
      // wrapper 的 out/err/status 落在该目录。
      expect(wrapperPaths, hasLength(1));
      expect(wrapperPaths.single.$1, startsWith(fake.tmpDirRulePaths.first),
          reason: 'out 必须落在已授权的临时目录：${wrapperPaths.single.$1}');
      expect(wrapperPaths.single.$3, startsWith(fake.tmpDirRulePaths.first),
          reason: 'status 必须落在已授权的临时目录：${wrapperPaths.single.$3}');
    });
  });

  group('F1 非 Linux no-op 与门禁', () {
    test('FFI 真实类在非 Linux 短路：探测失败、不触发 syscall', () {
      if (Platform.isLinux) return; // Linux 真机不做本断言（会真探测）
      final sc = LandlockFfiSyscalls();
      expect(LandlockFfiSyscalls.isPlatformSupported, isFalse);
      final p = sc.probe();
      expect(p.supported, isFalse);
      expect(p.reason, contains('仅 Linux'));
      // 全部绑定方法短路安全值，不触碰 libc。
      expect(sc.createRuleset(0, 0), -1);
      expect(sc.fork(), -1);
      expect(sc.prctlNoNewPrivs(), -1);
      expect(sc.restrictSelf(7), -1);
      expect(sc.prepareShellExec('x'), isNull);
      expect(sc.waitpidNoHang(1), -1);
    });

    test('档位校验：landlock 合法且命中判定精确匹配', () {
      expect(ToolRegistry.isValidSandboxModeForTest('landlock'), isTrue);
      expect(ToolRegistry.isLandlockModeForTest('landlock'), isTrue);
      expect(ToolRegistry.isLandlockModeForTest('Landlock '), isTrue);
      expect(ToolRegistry.isLandlockModeForTest('seatbelt'), isFalse);
      expect(ToolRegistry.isLandlockModeForTest('docker'), isFalse);
      expect(ToolRegistry.isLandlockModeForTest('local'), isFalse);
      expect(ToolRegistry.isLandlockModeForTest(null), isFalse);
    });

    test('非 Linux 平台降级：探测安全跳过不误伤，命令按现有通道执行并标注', () async {
      if (Platform.isLinux) return; // Linux 上平台门禁放行，本用例不适用
      final dir = await Directory.systemTemp.createTemp('f1-nolinux-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      // 不注入平台/假 libc：真 LandlockFfiSyscalls 在非 Linux 全短路，
      // 探测安全返回不支持 → 降级（不抛未捕获异常、不误伤）。
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..sandboxMode = 'landlock'
        ..approveCommand = ApprovalAction.ask;
      final pending = reg.executeWithGuards(
        toolName: 'run_command',
        args: {'command': 'echo f1-degraded'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 'f1-nolinux',
      );
      for (var i = 0; i < 500 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // 审批弹窗明示降级（不声称仍有沙箱，不静默）。
      expect(gate.pendingApproval, isNotNull, reason: '审批未在 5s 内弹出');
      expect(gate.pendingApproval?.title, contains('Landlock 不可用已降级'));
      gate.resolveApproval(true);
      final r = await pending;
      // 降级走现有本地通道：命令真实执行（现有行为），输出带降级标注。
      expect(r?.ok, isTrue, reason: '降级后命令应正常执行：${r?.output}');
      expect(r?.output, contains('landlock 不可用已降级'));
      expect(r?.output, contains('仅 Linux'));
      expect(r?.output, contains('f1-degraded'));
      await reg.dispose();
    });

    test('内核探测失败降级（注入假 libc，旧内核口径）：标注含原因且命令执行', () async {
      final dir = await Directory.systemTemp.createTemp('f1-probe-fail-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      ToolRegistry.landlockPlatformSupportedForTest = true;
      ToolRegistry.landlockSyscallsForTest = _FakeSyscalls(
        probeResult: const LandlockProbe.unsupported(
          'EOPNOTSUPP：需内核 cmdline lsm= 加 landlock',
        ),
      );
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..sandboxMode = 'landlock'
        ..approveCommand = ApprovalAction.ask;
      final pending = reg.executeWithGuards(
        toolName: 'run_command',
        args: {'command': 'echo f1-probe-degraded'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 'f1-probe-fail',
      );
      for (var i = 0; i < 500 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(gate.pendingApproval, isNotNull, reason: '审批未在 5s 内弹出');
      expect(gate.pendingApproval?.title, contains('Landlock 不可用已降级'));
      gate.resolveApproval(true);
      final r = await pending;
      expect(r?.ok, isTrue, reason: '降级后命令应正常执行：${r?.output}');
      expect(r?.output, contains('landlock 不可用已降级'));
      expect(r?.output, contains('EOPNOTSUPP'));
      expect(r?.output, contains('f1-probe-degraded'));
      await reg.dispose();
    });

    test('探测通过但运行时失败仍拒绝（不降级不裸跑）：create_ruleset 失败', () async {
      final dir = await Directory.systemTemp.createTemp('f1-runtime-fail-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      // 门禁探测可用（假 libc 支持但 create_ruleset 失败）→ 走 landlock
      // 通道 → run() refused → fail-closed 拒绝；降级仅限探测不可用。
      ToolRegistry.landlockPlatformSupportedForTest = true;
      ToolRegistry.landlockSyscallsForTest = _FakeSyscalls(abi: 4)
        ..failCreateRuleset = true;
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..sandboxMode = 'landlock'
        ..approveCommand = ApprovalAction.ask;
      final pending = reg.executeWithGuards(
        toolName: 'run_command',
        args: {'command': 'echo f1-should-not-run'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 'f1-runtime-fail',
      );
      for (var i = 0; i < 500 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // 未降级：标题仍是 Landlock 沙箱。
      expect(gate.pendingApproval, isNotNull, reason: '审批未在 5s 内弹出');
      expect(gate.pendingApproval?.title, contains('Landlock 沙箱'));
      gate.resolveApproval(true);
      final r = await pending;
      expect(r?.ok, isFalse);
      expect(r?.output, contains('landlock_create_ruleset 失败'));
      expect(r?.output, isNot(contains('landlock 不可用已降级')));
      expect(r?.output, isNot(contains('[exit')), reason: '命令未执行');
      await reg.dispose();
    });

    test('沙箱期常驻终端拒绝（与 docker/seatbelt 档同口径）', () async {
      final dir = await Directory.systemTemp.createTemp('f1-term-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      ToolRegistry.landlockPlatformSupportedForTest = true;
      ToolRegistry.landlockSyscallsForTest = _FakeSyscalls(abi: 4);
      final reg = ToolRegistry(gate: ApprovalGate())..sandboxMode = 'landlock';
      final r = await reg.executeWithGuards(
        toolName: 'terminal_create',
        args: {'command': 'echo hi'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 'f1-term',
      );
      expect(r?.ok, isFalse);
      expect(r?.output, contains('沙箱模式仅覆盖单次 run_command'));
      await reg.dispose();
    });

    test('审批标题标注 Landlock 沙箱；全链路执行走假 libc 完成并回传输出', () async {
      final dir = await Directory.systemTemp.createTemp('f1-happy-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final fake = _FakeSyscalls(abi: 4);
      _fakeCompleteViaStatusFiles(fake, out: 'hello-landlock\n');
      ToolRegistry.landlockPlatformSupportedForTest = true;
      ToolRegistry.landlockSyscallsForTest = fake;
      final gate = ApprovalGate();
      final reg = ToolRegistry(gate: gate)
        ..sandboxMode = 'landlock'
        ..approveCommand = ApprovalAction.ask;
      final pending = reg.executeWithGuards(
        toolName: 'run_command',
        args: {'command': 'echo hello-landlock'},
        mode: AgentMode.agent,
        provider: _provider(),
        model: AiModelOption(id: 'm'),
        rootPath: dir.path,
        sessionId: 'f1-happy',
      );
      for (var i = 0; i < 500 && gate.pendingApproval == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // 显式 ask；标题标注 Landlock 沙箱。
      expect(gate.pendingApproval, isNotNull, reason: '审批未在 5s 内弹出');
      expect(gate.pendingApproval?.title, contains('Landlock 沙箱'));
      gate.resolveApproval(true);
      final r = await pending;
      expect(r?.ok, isTrue, reason: '假 libc happy path 应成功：${r?.output}');
      expect(r?.output, contains('hello-landlock'));
      expect(r?.output, contains('[exit 0]'));
      await reg.dispose();
    });
  });

  group('B1 _readTail 有界读取', () {
    test('>64KB 文件只读尾部 64KB（不全量进内存）', () async {
      final f = File(
        '${Directory.systemTemp.path}/b1-tail-${DateTime.now().microsecondsSinceEpoch}.log',
      );
      addTearDown(() async {
        if (await f.exists()) await f.delete();
      });
      // 头部放唯一标记+200KB 填充，尾部放唯一标记：64KB 尾窗必然排除
      // 头标记（此前 readAsBytesSync 全量读入时头标记必出现）。
      final head = utf8.encode('B1-HEAD-MARKER') + List.filled(200 * 1024, 65);
      final tail = 'B1-TAIL-MARKER'.codeUnits;
      await f.writeAsBytes([...head, ...tail]);
      final out = LandlockSandbox.readTailForTest(f);
      expect(out, contains('B1-TAIL-MARKER'), reason: '尾部内容保留');
      expect(out.contains('B1-HEAD-MARKER'), isFalse,
          reason: '头部不再被读入（有界）');
      expect(out.length, lessThanOrEqualTo(64 * 1024 + 40));
    });

    test('小文件原样返回；不存在/目录错误路径回空串（语义不变）', () async {
      final f = File(
        '${Directory.systemTemp.path}/b1-small-${DateTime.now().microsecondsSinceEpoch}.log',
      );
      addTearDown(() async {
        try {
          await f.delete();
        } catch (_) {}
      });
      await f.writeAsString('small-content');
      expect(LandlockSandbox.readTailForTest(f), 'small-content');
      expect(
        LandlockSandbox.readTailForTest(
          File('${Directory.systemTemp.path}/b1-not-exist-xyz'),
        ),
        '',
      );
      expect(
        LandlockSandbox.readTailForTest(File(Directory.systemTemp.path)),
        '',
        reason: '打开目录抛错按错误口径回空串',
      );
    });

    test('64KB 截断边界切在多字节中点：容错解码不抛错', () async {
      final f = File(
        '${Directory.systemTemp.path}/b1-utf8-${DateTime.now().microsecondsSinceEpoch}.log',
      );
      addTearDown(() async {
        if (await f.exists()) await f.delete();
      });
      // '中' 三字节：64KB-1 处起留 4 个 '中'（12B），截断点必切在中间字节。
      final bytes = <int>[
        ...List.filled(64 * 1024 - 1, 65),
        ...utf8.encode('中中中中'),
      ];
      await f.writeAsBytes(bytes);
      final out = LandlockSandbox.readTailForTest(f);
      expect(out, contains('中'), reason: 'allowMalformed 容错解码语义保留');
    });
  });
}
