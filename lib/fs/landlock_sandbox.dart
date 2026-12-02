import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

// 基线编译错误修复：Utf8 由 package:ffi 提供（dart:ffi 不含该类型）。
import 'package:ffi/ffi.dart' show Utf8;

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'workspace_fs.dart';

/// F1：Linux 原生沙箱档（Landlock LSM，对标 OpenAI Codex 沙箱，
/// https://developers.openai.com/codex/security 与内核
/// Documentation/userspace-api/landlock.rst 官方样例）。
///
/// 机制（为什么必须 fork+exec，而不是 restrict IDE 自身线程）：
/// landlock_restrict_self 对"调用线程"生效且不可逆，子进程继承。本应用是
/// Flutter 桌面进程，Dart VM 的 isolate 与 OS 线程是 M:N 复用（存活空闲
/// isolate 的线程会被其它 isolate 抢用，实测验证），restrict 任何 VM 线程
/// 都会污染线程池、静默弄坏 IDE 自身的区外写（设置/日志/缓存）。因此把
/// restrict 放进 fork 出的短命子进程：子进程仅做"零 Dart 分配的内核调用链"
/// （prctl → restrict_self → setsid → execve），restrict 失败一律 _exit(126)
/// 不 exec（不裸跑，fail-closed）。
///
/// 收割口径：VM 会在 SIGCHLD 处理里 waitpid(-1) 抢收未知子进程，父侧
/// waitpid 可能拿到 ECHILD，故退出码走"状态文件"兜底（sh 包装在命令结束
/// 后 `echo $? > status`），waitpid 成功时以其为准；僵尸由父侧
/// waitpid(WNOHANG) 兜底回收（被 VM 抢收时 ECHILD 忽略）。超时按进程组
/// SIGKILL（子进程 setsid 后 pgid==pid，组杀含命令派生的孙进程）。
///
/// 注入边界：LandlockSyscalls 抽象出全部 libc 调用，单测注入假实现，绝不
/// 真 syscall；LandlockFfiSyscalls 每个方法在非 Linux 平台短路返回安全
/// 值（macOS/Windows 上构造本类、调用任何方法都不触发 syscall）。
///
/// Windows 受限令牌本轮明确不采纳（任务清单 F1 记录）：win32 受限令牌
/// 需 JobObject + CreateRestrictedToken + 句柄 SD 重写整套子进程改造，
/// 成本远超本轮；landlock 档在 Windows 下按"平台不支持"显式拒绝。
///
/// 内核能力边界（与 docker/seatbelt 档的口径差，审计文本同步声明）：
/// Landlock v1-v4 只能禁 TCP（v4 起，LANDLOCK_RULE_NET_PORT），UDP/ICMP
/// 禁不了（UDP 网络规则是 ABI v10，超出探测范围）；ABI < 4 时连 TCP 也
/// 禁不了，此时仍生效 FS 限制并在探测结果中声明该缺口。

// ---------------------------------------------------------------------------
// ABI v1-v4 访问权限与降级表（纯 Dart，可单测）
// 对齐内核 uapi linux/landlock.h 与官方兼容样例：
// v1（Linux 5.19）基础 13 项 FS 权限；v2（6.2）+REFER；v3（6.7）+TRUNCATE；
// v4（6.12）+NET_BIND_TCP/NET_CONNECT_TCP。IOCTL_DEV 是 ABI v5，超出
// v1-v4 探测范围不纳入（handled 不含它 = 内核侧不限制该项，与官方
// best-effort 兼容口径一致：只声明已知权限）。
// ---------------------------------------------------------------------------

/// 文件系统访问权限位（linux/landlock.h uapi 常量）。
abstract final class LandlockFsAccess {
  static const int execute = 1 << 0;
  static const int writeFile = 1 << 1;
  static const int readFile = 1 << 2;
  static const int readDir = 1 << 3;
  static const int removeDir = 1 << 4;
  static const int removeFile = 1 << 5;
  static const int makeChar = 1 << 6;
  static const int makeDir = 1 << 7;
  static const int makeReg = 1 << 8;
  static const int makeSock = 1 << 9;
  static const int makeFifo = 1 << 10;
  static const int makeBlock = 1 << 11;
  static const int makeSym = 1 << 12;
  static const int refer = 1 << 13; // ABI v2
  static const int truncate = 1 << 14; // ABI v3
}

/// 网络访问权限位（ABI v4 起，LANDLOCK_RULE_NET_PORT）。
abstract final class LandlockNetAccess {
  static const int bindTcp = 1 << 0;
  static const int connectTcp = 1 << 1;
}

const Map<int, String> _fsRightNames = {
  LandlockFsAccess.execute: 'execute',
  LandlockFsAccess.writeFile: 'write_file',
  LandlockFsAccess.readFile: 'read_file',
  LandlockFsAccess.readDir: 'read_dir',
  LandlockFsAccess.removeDir: 'remove_dir',
  LandlockFsAccess.removeFile: 'remove_file',
  LandlockFsAccess.makeChar: 'make_char',
  LandlockFsAccess.makeDir: 'make_dir',
  LandlockFsAccess.makeReg: 'make_reg',
  LandlockFsAccess.makeSock: 'make_sock',
  LandlockFsAccess.makeFifo: 'make_fifo',
  LandlockFsAccess.makeBlock: 'make_block',
  LandlockFsAccess.makeSym: 'make_sym',
  LandlockFsAccess.refer: 'refer',
  LandlockFsAccess.truncate: 'truncate',
};

const Map<int, String> _netRightNames = {
  LandlockNetAccess.bindTcp: 'bind_tcp',
  LandlockNetAccess.connectTcp: 'connect_tcp',
};

/// 按 ABI 版本降级的 FS handled 权限集（纯函数，探测后调用）。
/// abi<1 视为不支持，返回 0（调用方应先探测、不构建）。
int landlockFsRightsForAbi(int abi) {
  if (abi < 1) return 0;
  // v1 基础 13 项（bit 0..12）。
  var rights = 0;
  for (var bit = 0; bit <= 12; bit++) {
    rights |= 1 << bit;
  }
  if (abi >= 2) rights |= LandlockFsAccess.refer;
  if (abi >= 3) rights |= LandlockFsAccess.truncate;
  return rights;
}

/// 按 ABI 版本降级的 NET handled 权限集（纯函数）：仅 ABI v4+ 支持禁 TCP。
int landlockNetRightsForAbi(int abi) {
  if (abi < 4) return 0;
  return LandlockNetAccess.bindTcp | LandlockNetAccess.connectTcp;
}

/// 权限位渲染为可审计名称（按位降序），未知位保留十六进制字面量。
String renderLandlockRights(int rights, {bool net = false}) {
  final names = (net ? _netRightNames : _fsRightNames).entries.toList()
    ..sort((a, b) => b.key - a.key);
  final parts = <String>[];
  var rest = rights;
  for (final e in names) {
    if (rest & e.key != 0) {
      parts.add(e.value);
      rest &= ~e.key;
    }
  }
  if (rest != 0) parts.add('0x${rest.toRadixString(16)}');
  return parts.isEmpty ? '(none)' : parts.join(',');
}

// ---------------------------------------------------------------------------
// 规则集结构（纯 Dart，可单测）
// ---------------------------------------------------------------------------

/// 命令沙箱档位（R4-Ext4 Codex 三档中的沙箱语义；'full' 不进沙箱不构建）。
enum LandlockTier {
  /// 全盘只读 + 禁网（等价 docker --read-only + --network none）。
  readOnly,

  /// 工作区可写、其余只读、禁网（等价 docker 档挂载语义，Codex
  /// workspace-write 对照）。
  workspaceWrite,
}

/// 单条 path_beneath 规则：对 [path] 子树允许 [allowedRights]。
class LandlockPathRule {
  const LandlockPathRule(this.path, this.allowedRights);
  final String path;
  final int allowedRights;
}

/// H3-b：单条 NET_PORT 规则（ABI v4+）：对 [port] 允许 [allowedRights]
/// （出口策略场景仅 connectTcp；bind 维持全禁）。
class LandlockNetPortRule {
  const LandlockNetPortRule(this.port, this.allowedRights);
  final int port;
  final int allowedRights;
}

/// 规则集规格：create_ruleset 的 handled 位 + path_beneath 规则列表 +
/// H3-b NET_PORT 规则列表。未被任何规则允许的 handled 权限 = 拒绝
/// （Landlock deny-by-default）。
class LandlockRulesetSpec {
  const LandlockRulesetSpec({
    required this.tier,
    required this.abi,
    required this.handledFsRights,
    required this.handledNetRights,
    required this.rules,
    this.netPortRules = const [],
  });
  final LandlockTier tier;
  final int abi;
  final int handledFsRights;
  final int handledNetRights;
  final List<LandlockPathRule> rules;

  /// H3-b：出口策略端口级 connect 放行规则（空 = 全禁 TCP，既有语义）。
  final List<LandlockNetPortRule> netPortRules;

  /// 可审计生成文本（对标 seatbelt profile 的文本审计口径）。
  String get auditText {
    final workspacePaths = rules
        .where((r) => r.path != '/' && r.path != '/dev/null')
        .map((r) => r.path)
        .join(' ');
    final buf = StringBuffer()
      ..writeln('# my-ide Landlock 沙箱规则集（生成文本，可审计）')
      ..writeln('# tier: ${tier.name}')
      ..writeln('# abi: v$abi')
      ..writeln('# workspace: $workspacePaths')
      ..writeln('# handled_fs: ${renderLandlockRights(handledFsRights)}')
      ..writeln(
        '# handled_net: ${renderLandlockRights(handledNetRights, net: true)}',
      );
    for (final r in rules) {
      buf.writeln('allow ${r.path} -> ${renderLandlockRights(r.allowedRights)}');
    }
    if (netPortRules.isNotEmpty) {
      buf.writeln(
        'allow net-port: '
        '${netPortRules.map((r) => '${r.port}(${renderLandlockRights(r.allowedRights, net: true)})').join(' ')}'
        '（H3 出口策略端口级放行；Landlock 无 host/IP 粒度——端口对任意'
        '远端放开，deny 域名与隐式外联由命令预检层承担）',
      );
    }
    buf.writeln(
      'deny 其余一切 handled_fs 路径（Landlock deny-by-default，无规则即拒绝）',
    );
    buf.writeln(
      handledNetRights != 0
          ? 'deny net: ${renderLandlockRights(handledNetRights, net: true)}'
              '（无 NET_PORT 规则即全禁 TCP；UDP 超出 Landlock v1-v4 能力，本档不承诺）'
          : 'deny net: ABI v<4 无法经 Landlock 禁网（内核能力缺口，本档不承诺禁网）',
    );
    return buf.toString();
  }
}

/// 档位 → 规则集构建（纯函数；abi 必须来自真实探测且 >=1，防未探测即构建）。
class LandlockProfile {
  /// 只读可执行集：系统面（含工作区）读取与执行；写面单独授。
  /// 修复（基线编译错误）：原为 static getter，被 `const LandlockPathRule`
  /// 引用即非常量表达式；权限位均为 const int，改 const 组合语义不变。
  static const int _readExecuteRights =
      LandlockFsAccess.execute |
      LandlockFsAccess.readFile |
      LandlockFsAccess.readDir;

  /// 写集（按 ABI 含 refer/truncate；应用时再按 handled 收敛）。
  static int _writeRightsFor(int abi) {
    var w =
        LandlockFsAccess.writeFile |
        LandlockFsAccess.removeDir |
        LandlockFsAccess.removeFile |
        LandlockFsAccess.makeChar |
        LandlockFsAccess.makeDir |
        LandlockFsAccess.makeReg |
        LandlockFsAccess.makeSock |
        LandlockFsAccess.makeFifo |
        LandlockFsAccess.makeBlock |
        LandlockFsAccess.makeSym;
    if (abi >= 2) w |= LandlockFsAccess.refer;
    if (abi >= 3) w |= LandlockFsAccess.truncate;
    return w;
  }

  static LandlockRulesetSpec build({
    required LandlockTier tier,
    required String workspaceRoot,
    required int abi,
    EgressPolicy? egress,

    /// A2-1：输出通道目录（out/err/status 所在临时目录），由调用方在构建
    /// 规则集之前创建并传入；非空时规则集追加其写授权（词法+realpath
    /// 双变体），否则 restrict 后 sh 重定向 open 即 EACCES。
    String? outputDir,
  }) {
    if (abi < 1) {
      // 不裸跑兜底：未探测/探测失败不得构建规则集。
      throw ArgumentError('Landlock ABI 未探测或不可用（abi=$abi），拒绝构建');
    }
    final handledFs = landlockFsRightsForAbi(abi);
    final handledNet = landlockNetRightsForAbi(abi);
    // H3-b：出口策略 allow 白名单转端口级 connect 放行（80/443 + 显式
    // 端口）。局限（如实声明）：Landlock NET_PORT 仅端口维度，无 host/IP
    // 粒度——allow 非空时这些端口对任意远端放开，deny 域名在内核层不可
    // 表达，由通用预检层（CommandPolicy.checkEgress）承担；allow 为空
    // 不放宽（deny-only 配置不打开沙箱出口，保持既有全禁语义）。端口集
    // 排序保证审计文本确定性。
    final egressPorts = (egress?.landlockAllowPorts() ?? const <int>{}).toList()
      ..sort();
    final netPortRules = <LandlockNetPortRule>[
      for (final port in egressPorts)
        LandlockNetPortRule(port, LandlockNetAccess.connectTcp),
    ];
    // A2-1：完整写集在两档共用（readOnly 档的输出通道同样需要写授权）。
    final write = _writeRightsFor(abi);
    switch (tier) {
      case LandlockTier.readOnly:
        // 全盘只读：'/' 只授读/执行 + 输出通道写（A2-1，wrapper 重定向
        // 所必需）；TCP 全禁（abi>=4）。
        // B8：补授 /dev/null 写权（与 workspaceWrite 档同口径）——漏授时
        // 该档下一切 `2>/dev/null`、`> /dev/null` 恒 EACCES（命令无故
        // 失败、输出/状态文件为空，排查成本极高）。
        final rules = <LandlockPathRule>[
          const LandlockPathRule('/', _readExecuteRights),
          const LandlockPathRule('/dev/null', LandlockFsAccess.writeFile),
        ];
        _appendOutputDirRules(rules, outputDir, write);
        return LandlockRulesetSpec(
          tier: tier,
          abi: abi,
          handledFsRights: handledFs,
          handledNetRights: handledNet,
          rules: rules,
          netPortRules: netPortRules,
        );
      case LandlockTier.workspaceWrite:
        // 工作区可写、其余只读：'/' 读执行 + 工作区子树（含 realpath
        // 变体，landlock 按规范路径判定，缺变体写授权静默落空）读写 +
        // /dev/null 丢弃型写（`2>/dev/null` 常见用法，非落盘语义）+
        // 输出通道目录写（A2-1）。
        final rules = <LandlockPathRule>[
          const LandlockPathRule('/', _readExecuteRights),
          for (final wsp in _workspaceSubpaths(workspaceRoot))
            LandlockPathRule(wsp, _readExecuteRights | write),
          // B10：F7 附加根并入写授权（词法+realpath 双变体，与主根同
          // 口径）——附加根内路径审批侧判"区内"，规则集缺变体时
          // Landlock 档命令对附加根写/删被内核 deny-by-default 拒绝。
          for (final extra in WorkspaceFs.additionalRootsOf(workspaceRoot))
            for (final wsp in _workspaceSubpaths(extra))
              LandlockPathRule(wsp, _readExecuteRights | write),
          const LandlockPathRule('/dev/null', LandlockFsAccess.writeFile),
        ];
        _appendOutputDirRules(rules, outputDir, write);
        return LandlockRulesetSpec(
          tier: tier,
          abi: abi,
          handledFsRights: handledFs,
          handledNetRights: handledNet,
          rules: rules,
          netPortRules: netPortRules,
        );
    }
  }

  /// A2-1：向规则集追加输出通道目录写授权。wrapper 在 restrict 之后由 sh
  /// 执行 `> out`、`2> err`、`echo $? > status`，输出/状态文件落 [outputDir]
  /// （系统临时目录）——不授写权时真实内核上 open 即 EACCES：命令不执行、
  /// 输出恒空、status 永不产生。词法 + realpath 双变体（$TMPDIR 含符号
  /// 链接时授权不静默落空）；授完整写集（含 abi>=3 truncate：对预建
  /// out/err 的 O_TRUNC 落盘必需；status 不预创建需 makeReg）。
  static void _appendOutputDirRules(
    List<LandlockPathRule> rules,
    String? outputDir,
    int write,
  ) {
    if (outputDir == null) return;
    final paths = <String>[outputDir];
    try {
      final real = WorkspaceFs.realpathOf(outputDir);
      if (!paths.contains(real)) paths.add(real);
    } catch (_) {}
    for (final path in paths) {
      rules.add(LandlockPathRule(path, write));
    }
  }

  /// 工作区写允许子路径集：词法绝对路径 + realpath（存在时解析符号链接）。
  /// 与 seatbelt `_seatbeltRootSubpaths` 同口径（无 macOS /private 变体，
  /// Linux 的 /tmp 直达真实目录）。
  static List<String> _workspaceSubpaths(String rootPath) {
    final out = <String>[];
    void add(String cand) {
      if (cand.isEmpty) return;
      final v = p.posix.normalize(p.posix.absolute(cand));
      if (!out.contains(v)) out.add(v);
    }

    add(rootPath);
    try {
      final lex = p.posix.normalize(p.posix.absolute(rootPath));
      // realpath 仅对真实存在的路径解析；词法路径不存在时不逐级向上拼
      // 存在父目录（防伪路径混进规则集）。
      if (FileSystemEntity.typeSync(lex, followLinks: false) !=
          FileSystemEntityType.notFound) {
        add(WorkspaceFs.realpathOf(lex));
      }
    } catch (_) {}
    return out;
  }
}

// ---------------------------------------------------------------------------
// libc 绑定层（接口抽象 + dart:ffi 实现）
// ---------------------------------------------------------------------------

/// 探测结果：supported=false 时 reason 说明降级原因（留日志用）。
class LandlockProbe {
  const LandlockProbe.supported(this.abiVersion)
    : supported = true,
      reason = null;
  const LandlockProbe.unsupported(this.reason)
    : supported = false,
      abiVersion = 0;
  final bool supported;
  final int abiVersion;
  final String? reason;
}

/// prepareShellExec 产物：子进程 execve 所需参数束。
class LandlockShellExec {
  const LandlockShellExec({
    required this.executablePath,
    required this.argv,
    this.wrapperForTest,
  });

  /// 纯 Dart 描述（假实现/测试用）；FFI 实现另持预编码原生内存。
  final String executablePath;
  final List<String> argv;

  /// 包装脚本全文（含输出/状态文件路径约定），供假实现/测试消费。
  final String? wrapperForTest;
}

/// libc / landlock 绑定接口：单测注入假实现，不真调 syscall。
/// 返回值口径：int 型 syscall 方法 -1/非零 = 失败（errno 经 lastErrno）；
/// waitpidNoHang：>=0 已收割并解码退出码（0..255，信号死为 128+sig），
/// -1 出错/已被他处收割（ECHILD），-2 仍在运行。
abstract class LandlockSyscalls {
  // ---- 绑定层（探测/规则集/restrict）----
  LandlockProbe probe();
  int createRuleset(int handledFsRights, int handledNetRights);
  int addPathBeneath(int rulesetFd, int parentFd, int allowedRights);
  int restrictSelf(int rulesetFd);
  int prctlNoNewPrivs();
  int openPathOpath(String path);
  void closeFd(int fd);
  int lastErrno();

  // ---- launcher 原语（fork/exec 子进程链用；父侧预编码防子进程分配）----
  int fork();
  int setsid();

  /// 父进程调用：预编码 `/bin/sh -c <wrapper>` 的 argv/envp 原生指针束。
  /// 子进程 execve 前不得分配（malloc 锁可能被 fork 杀死的线程持有）。
  LandlockShellExec? prepareShellExec(String wrapper);

  /// 子进程调用：零分配 exec；成功不返回，失败返回 -1。
  int execvePrepared(LandlockShellExec prep);

  /// A2-6：父进程释放预编码缓冲——fork 后父侧即释（COW 保证子进程仍见
  /// fork 时刻内容：父侧 free 触发的写时复制只为父进程产生私有页，子进程
  /// 映射保持 fork 时刻原字节）。此前任何路径都不释放，每次命令执行泄漏
  /// pathBuf/cBuf/wBuf/argvBuf 四块原生内存，长会话持续累积。
  /// 假实现为空操作（测试无原生内存）。
  void releaseShellExec(LandlockShellExec prep);

  /// _exit（不走 atexit/stdio flush，防子进程 malloc 锁死锁）。
  void exitProcess(int code);
  int waitpidNoHang(int pid);
  int killGroup(int pid); // kill(-pid, SIGKILL)，子进程 setsid 后 pgid==pid
}

/// H3-b：NET_PORT 规则绑定能力（LandlockSyscalls 的可选扩展接口）——
/// 独立接口使既有假实现注入面零破坏（implements 全成员强实现语义下，
/// 未配置出口策略的旧用例不感知本能力）；编排层在需要加 NET_PORT 规则
/// 而绑定层未实现时 fail-closed 拒绝，不静默放宽。
abstract class LandlockNetPortSyscalls {
  /// landlock_add_rule(rulesetFd, LANDLOCK_RULE_NET_PORT, &attr, 0)。
  int addNetPortRule(int rulesetFd, int port, int allowedRights);
}

/// dart:ffi 真实现。仅在 Linux 上发起 syscall；其余平台所有方法短路返回
/// 安全值（macOS/Windows 单测可安全构造本类，不触发任何 syscall）。
/// syscall 号 x86_64/aarch64/riscv64 通用表：create=444/add=445/restrict=446。
class LandlockFfiSyscalls implements LandlockSyscalls, LandlockNetPortSyscalls {
  LandlockFfiSyscalls() {
    if (!Platform.isLinux) return; // 非 Linux：保持空绑定，方法内短路
    _bindFailed = false;
    try {
      _c ??= _Libc.instance();
    } catch (_) {
      // F1：libc 打开或符号解析失败（musl/精简发行版）不外泄构造异常，
      // 置绑定失败标记由 probe 显式报不支持 → 门禁按降级口径处理。
      _c = null;
      _bindFailed = true;
    }
  }

  static _Libc? _c;

  /// 最近一次构造是否绑定失败（probe 报不支持的依据）。
  static bool _bindFailed = false;

  /// 平台能力（测试断言非 Linux no-op 用）。
  static bool get isPlatformSupported => Platform.isLinux;

  // ---- 绑定层 ----

  @override
  LandlockProbe probe() {
    if (!Platform.isLinux) {
      return const LandlockProbe.unsupported('Landlock 仅 Linux 支持');
    }
    if (_bindFailed) {
      return const LandlockProbe.unsupported(
        'libc 绑定失败（动态库打开或符号解析失败，Landlock 不可用）',
      );
    }
    // landlock_create_ruleset(NULL, 0, VERSION) → 最高支持 ABI 版本；
    // ENOSYS=38 内核未编入 Landlock，EOPNOTSUPP=95 启动参数未启用。
    final r = _c!.syscallCreateProbe();
    if (r >= 0) return LandlockProbe.supported(r);
    final errno = _c!.errnoValue;
    if (errno == 38) {
      return const LandlockProbe.unsupported(
        '内核未启用 Landlock（ENOSYS：内核 < 5.19 或未编译 CONFIG_SECURITY_LANDLOCK）',
      );
    }
    if (errno == 95) {
      return const LandlockProbe.unsupported(
        'Landlock 已编译但未在内核启用（EOPNOTSUPP：需内核 cmdline lsm= 加 landlock）',
      );
    }
    return LandlockProbe.unsupported('landlock_create_ruleset 失败 errno=$errno');
  }

  @override
  int createRuleset(int handledFsRights, int handledNetRights) {
    if (!Platform.isLinux) return -1;
    return _c!.createRuleset(handledFsRights, handledNetRights);
  }

  @override
  int addPathBeneath(int rulesetFd, int parentFd, int allowedRights) {
    if (!Platform.isLinux) return -1;
    return _c!.addPathBeneath(rulesetFd, parentFd, allowedRights);
  }

  @override
  int addNetPortRule(int rulesetFd, int port, int allowedRights) {
    if (!Platform.isLinux) return -1;
    return _c!.addNetPortRule(rulesetFd, port, allowedRights);
  }

  @override
  int restrictSelf(int rulesetFd) {
    if (!Platform.isLinux) return -1;
    return _c!.restrictSelf(rulesetFd);
  }

  @override
  int prctlNoNewPrivs() {
    if (!Platform.isLinux) return -1;
    return _c!.prctlNoNewPrivs();
  }

  @override
  int openPathOpath(String path) {
    if (!Platform.isLinux) return -1;
    return _c!.openOpath(path);
  }

  @override
  void closeFd(int fd) {
    if (!Platform.isLinux || fd < 0) return;
    _c!.close(fd);
  }

  @override
  int lastErrno() {
    if (!Platform.isLinux) return 0;
    return _c!.errnoValue;
  }

  // ---- launcher 原语 ----

  @override
  int fork() {
    if (!Platform.isLinux) return -1;
    return _c!.fork();
  }

  @override
  int setsid() {
    if (!Platform.isLinux) return -1;
    return _c!.setsid();
  }

  @override
  LandlockShellExec? prepareShellExec(String wrapper) {
    if (!Platform.isLinux) return null;
    return _c!.prepareShellExec(wrapper);
  }

  @override
  int execvePrepared(LandlockShellExec prep) {
    if (!Platform.isLinux) return -1;
    return _c!.execvePrepared(prep);
  }

  @override
  void releaseShellExec(LandlockShellExec prep) {
    if (!Platform.isLinux) return;
    _c!.releaseShellExec(prep);
  }

  @override
  void exitProcess(int code) {
    if (!Platform.isLinux) return;
    _c!.exitProcess(code);
  }

  @override
  int waitpidNoHang(int pid) {
    if (!Platform.isLinux) return -1;
    return _c!.waitpidNoHang(pid);
  }

  @override
  int killGroup(int pid) {
    if (!Platform.isLinux) return -1;
    return _c!.killGroup(pid);
  }
}

/// libc 单例封装：懒加载符号；跨 fork 使用的原生内存全部在父进程预编码。
final class _Libc {
  _Libc._() {
    final lib = _openLibc();
    // 变参 syscall 固定成 3 种实参形态（变参经 ABI 寄存器传参，指针/整型
    // 同宽，NULL 以 0 传入）。
    _syscall3 = lib
        .lookupFunction<
          Int64 Function(Int64, VarArgs<(IntPtr, IntPtr, IntPtr)>),
          int Function(int, int, int, int)
        >('syscall');
    _syscall4 = lib
        .lookupFunction<
          Int64 Function(Int64, VarArgs<(IntPtr, IntPtr, IntPtr, IntPtr)>),
          int Function(int, int, int, int, int)
        >('syscall');
    _syscall2 = lib
        .lookupFunction<
          Int64 Function(Int64, VarArgs<(IntPtr, IntPtr)>),
          int Function(int, int, int)
        >('syscall');
    _prctlFn = lib
        .lookupFunction<
          Int32 Function(Int32, VarArgs<(Uint64, Uint64, Uint64, Uint64)>),
          int Function(int, int, int, int, int)
        >('prctl');
    _openFn = lib
        .lookupFunction<
          Int32 Function(Pointer<Utf8>, Int32, VarArgs<(Int32,)>),
          int Function(Pointer<Utf8>, int, int)
        >('open');
    _closeFn = lib.lookupFunction<Int32 Function(Int32), int Function(int)>(
      'close',
    );
    _mallocFn = lib
        .lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(
          int
        )>('malloc');
    _freeFn = lib
        .lookupFunction<Void Function(Pointer<Void>), void Function(
          Pointer<Void>
        )>('free');
    _forkFn = lib.lookupFunction<Int64 Function(), int Function()>('fork');
    _setsidFn = lib.lookupFunction<Int32 Function(), int Function()>('setsid');
    _execveFn = lib
        .lookupFunction<
          Int32 Function(
            Pointer<Utf8>,
            Pointer<Pointer<Utf8>>,
            Pointer<Pointer<Utf8>>,
          ),
          int Function(
            Pointer<Utf8>,
            Pointer<Pointer<Utf8>>,
            Pointer<Pointer<Utf8>>,
          )
        >('execve');
    _exitFn = lib.lookupFunction<Void Function(Int32), void Function(int)>(
      '_exit',
    );
    _waitpidFn = lib
        .lookupFunction<
          Int64 Function(Int64, Pointer<Int32>, Int32),
          int Function(int, Pointer<Int32>, int)
        >('waitpid');
    _killFn = lib
        .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
          'kill',
        );
    _errnoLoc = lib
        // 修复（基线编译错误）：`int *__errno_location(void)` 的 FFI 签名
        // 应为 `Pointer<Int32> Function()`，原 `Pointer<Int32>()` 非类型。
        .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
          '__errno_location',
        );
    // environ 为 char** 数据符号：lookup 取符号地址（Pointer<Pointer<Utf8>>
    // 指向它），.value 读出 char** 供 execve envp 用。
    _environ = lib.lookup<Pointer<Pointer<Utf8>>>('environ').value;
  }

  static _Libc? _instance;
  static _Libc instance() => _instance ??= _Libc._();

  /// libc 加载 fallback 链（F1 口径）：先 DynamicLibrary.open 显式候选
  /// （'libc.so.6' 走 ldconfig 缓存最通用；x86_64/aarch64 发行版全路径
  /// 兜底 multiarch/merged-usr 变体），全部失败回退 .process()——宿主
  /// 进程自身已链接 libc 的常规情形（含静态链接 VM 内嵌 glibc 符号）。
  static DynamicLibrary _openLibc() {
    const candidates = <String>[
      'libc.so.6',
      '/usr/lib/x86_64-linux-gnu/libc.so.6',
      '/lib/x86_64-linux-gnu/libc.so.6',
      '/usr/lib/aarch64-linux-gnu/libc.so.6',
      '/lib/aarch64-linux-gnu/libc.so.6',
    ];
    for (final c in candidates) {
      try {
        return DynamicLibrary.open(c);
      } catch (_) {}
    }
    return DynamicLibrary.process();
  }

  late final int Function(int, int, int, int) _syscall3;
  late final int Function(int, int, int, int, int) _syscall4;
  late final int Function(int, int, int) _syscall2;
  late final int Function(int, int, int, int, int) _prctlFn;
  late final int Function(Pointer<Utf8>, int, int) _openFn;
  late final int Function(int) _closeFn;
  late final Pointer<Void> Function(int) _mallocFn;
  late final void Function(Pointer<Void>) _freeFn;
  late final int Function() _forkFn;
  late final int Function() _setsidFn;
  late final int Function(
    Pointer<Utf8>,
    Pointer<Pointer<Utf8>>,
    Pointer<Pointer<Utf8>>,
  ) _execveFn;
  late final void Function(int) _exitFn;
  late final int Function(int, Pointer<Int32>, int) _waitpidFn;
  late final int Function(int, int) _killFn;
  late final Pointer<Int32> Function() _errnoLoc;
  late final Pointer<Pointer<Utf8>> _environ;

  // Linux syscall 号（通用表）与常量。
  static const int _nrCreate = 444; // landlock_create_ruleset
  static const int _nrAdd = 445; // landlock_add_rule
  static const int _nrRestrict = 446; // landlock_restrict_self
  static const int _createVersionFlag = 1; // LANDLOCK_CREATE_RULESET_VERSION
  static const int _rulePathBeneath = 1; // LANDLOCK_RULE_PATH_BENEATH
  static const int _ruleNetPort = 2; // LANDLOCK_RULE_NET_PORT（ABI v4+）
  static const int _prSetNoNewPrivs = 38;
  static const int _oPath = 0x200000;
  static const int _oCloexec = 0x80000;
  static const int _wnohang = 1;
  static const int _sigkill = 9;
  // ENOSYS=38/EOPNOTSUPP=95 的探测判定在 probe()（跨层共用 errno 字面量
  // 带注释），此处不重复定义未用常量。
  static const int _eintr = 4;

  int get errnoValue => _errnoLoc().value;

  /// landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION)。
  int syscallCreateProbe() => _syscall3(_nrCreate, 0, 0, _createVersionFlag);

  int createRuleset(int handledFs, int handledNet) {
    final attr = _mallocFn(16).cast<_LandlockRulesetAttr>();
    attr.ref.handledAccessFs = handledFs;
    attr.ref.handledAccessNet = handledNet;
    final fd = _syscall3(_nrCreate, attr.address, 16, 0);
    _freeFn(attr.cast());
    return fd;
  }

  int addPathBeneath(int rulesetFd, int parentFd, int allowed) {
    final attr = _mallocFn(16).cast<_LandlockPathBeneathAttr>();
    attr.ref.allowedAccess = allowed;
    attr.ref.parentFd = parentFd;
    final rc = _syscall4(_nrAdd, rulesetFd, _rulePathBeneath, attr.address, 0);
    _freeFn(attr.cast());
    return rc;
  }

  /// H3-b：landlock_add_rule(rulesetFd, LANDLOCK_RULE_NET_PORT, &attr, 0)。
  /// attr 为 landlock_net_port_attr { __u64 allowed_access; __u16 port; }
  /// （8 字节对齐，sizeof 16）。
  int addNetPortRule(int rulesetFd, int port, int allowed) {
    final attr = _mallocFn(16).cast<_LandlockNetPortAttr>();
    attr.ref.allowedAccess = allowed;
    attr.ref.port = port;
    final rc = _syscall4(_nrAdd, rulesetFd, _ruleNetPort, attr.address, 0);
    _freeFn(attr.cast());
    return rc;
  }

  int restrictSelf(int rulesetFd) => _syscall2(_nrRestrict, rulesetFd, 0);

  int prctlNoNewPrivs() => _prctlFn(_prSetNoNewPrivs, 1, 0, 0, 0);

  int openOpath(String path) {
    final buf = _mallocUtf8(path);
    // O_PATH|O_CLOEXEC：仅取 fd 做规则父句柄，不打开文件内容；mode 0 占位。
    final fd = _openFn(buf.cast(), _oPath | _oCloexec, 0);
    _freeFn(buf.cast());
    return fd;
  }

  void close(int fd) => _closeFn(fd);

  int fork() => _forkFn();
  int setsid() => _setsidFn();

  /// 父进程预编码：argv = ['/bin/sh', '-c', wrapper, NULL]，envp 直接用
  /// 进程 environ（fork COW 拷贝后子进程零分配）。
  LandlockShellExec prepareShellExec(String wrapper) {
    final pathBuf = _mallocUtf8('/bin/sh');
    final cBuf = _mallocUtf8('-c');
    final wBuf = _mallocUtf8(wrapper);
    final argv = _mallocFn(4 * sizeOf<Pointer<Utf8>>()).cast<Pointer<Utf8>>();
    argv[0] = pathBuf.cast();
    argv[1] = cBuf.cast();
    argv[2] = wBuf.cast();
    argv[3] = nullptr;
    // A2-6：cBuf/wBuf 一并登记到 exec 束——此前不入束导致 releaseShellExec
    // 无从释放（每次执行泄漏两块）。
    return _FfiShellExec(
      executablePath: '/bin/sh',
      argv: const ['/bin/sh', '-c'],
      wrapperForTest: wrapper,
      pathBuf: pathBuf,
      cBuf: cBuf,
      wBuf: wBuf,
      argvBuf: argv,
    );
  }

  int execvePrepared(LandlockShellExec prep) {
    if (prep is! _FfiShellExec) return -1;
    return _execveFn(prep.pathBuf.cast(), prep.argvBuf, _environ);
  }

  /// A2-6：父进程 fork 后即释预编码缓冲（全路径：fork 失败/成功均释放）。
  void releaseShellExec(LandlockShellExec prep) {
    if (prep is! _FfiShellExec) return;
    _freeFn(prep.pathBuf.cast());
    _freeFn(prep.cBuf.cast());
    _freeFn(prep.wBuf.cast());
    _freeFn(prep.argvBuf.cast());
  }

  void exitProcess(int code) => _exitFn(code);

  /// WEXITSTATUS/WIFSIGNALED 解码：正常退出 0..255；信号死 128+sig。
  /// EINTR（VM 的 SIGCHLD 处理器会让 waitpid 频繁被打断）按仍在运行返回
  /// -2 由调用方重试；仅 ECHILD 等终态错误返回 -1。
  int waitpidNoHang(int pid) {
    final st = _mallocFn(4).cast<Int32>();
    final r = _waitpidFn(pid, st, _wnohang);
    final status = st.value;
    _freeFn(st.cast());
    if (r == 0) return -2; // 仍在运行
    if (r < 0) {
      final errno = errnoValue;
      return errno == _eintr ? -2 : -1; // EINTR 重试；ECHILD/其它终态
    }
    if ((status & 0x7f) == 0) return (status >> 8) & 0xff; // WIFEXITED
    if ((status & 0x7f) != 0x7f) return 128 + (status & 0x7f); // WIFSIGNALED
    return -1; // 停止态等异常，按失败处理
  }

  int killGroup(int pid) => _killFn(-pid, _sigkill);

  Pointer<Utf8> _mallocUtf8(String s) {
    final bytes = utf8.encode(s);
    final buf = _mallocFn(bytes.length + 1).cast<Uint8>();
    buf.asTypedList(bytes.length + 1)
      ..setRange(0, bytes.length, bytes)
      ..[bytes.length] = 0;
    // 修复（基线编译错误）：调用方（_FfiShellExec.pathBuf/_openFn）以
    // Pointer<Utf8> 持有，此处对齐返回（malloc 语义不变，仍零拷贝单缓冲）。
    return buf.cast();
  }
}

// dart:ffi 结构体（uapi linux/landlock.h 布局）。
final class _LandlockRulesetAttr extends Struct {
  @Uint64()
  external int handledAccessFs;

  @Uint64()
  external int handledAccessNet;
}

final class _LandlockPathBeneathAttr extends Struct {
  @Uint64()
  external int allowedAccess;

  @Int32()
  external int parentFd;
}

/// H3-b：landlock_net_port_attr（uapi linux/landlock.h，8 字节对齐）。
final class _LandlockNetPortAttr extends Struct {
  @Uint64()
  external int allowedAccess;

  @Uint16()
  external int port;
}

final class _FfiShellExec extends LandlockShellExec {
  _FfiShellExec({
    required super.executablePath,
    required super.argv,
    required super.wrapperForTest,
    required this.pathBuf,
    required this.cBuf,
    required this.wBuf,
    required this.argvBuf,
  });
  final Pointer<Utf8> pathBuf;

  /// A2-6：'-c' 与 wrapper 缓冲一并持有，releaseShellExec 全部释放。
  final Pointer<Utf8> cBuf;
  final Pointer<Utf8> wBuf;
  final Pointer<Pointer<Utf8>> argvBuf;
}

// ---------------------------------------------------------------------------
// 编排：探测 → 构建 → 建规则集 → fork/exec → 收割（run 全链路）
// ---------------------------------------------------------------------------

/// Landlock 档单次命令执行结果。refused != null 表示拒绝执行（不裸跑）。
class LandlockRunResult {
  const LandlockRunResult({
    this.refused,
    this.exitCode,
    this.timedOut = false,
    this.sandboxApplied = false,
    this.stdout = '',
    this.stderr = '',
  });
  final String? refused;
  final int? exitCode;
  final bool timedOut;
  final bool sandboxApplied;
  final String stdout;
  final String stderr;
}

class LandlockSandbox {
  LandlockSandbox._();

  /// A5 测试钩子：替换轮询段的状态探测（可抛错模拟 existsSync/
  /// readAsStringSync 文件系统故障）。null = 走真实探测。
  @visibleForTesting
  static void Function(String statusPath)? debugStatusProbeForTest;

  /// 探测当前内核 Landlock 支持情况（默认真实 FFI；测试注入假实现）。
  static LandlockProbe probe({LandlockSyscalls? syscalls}) =>
      (syscalls ?? LandlockFfiSyscalls()).probe();

  /// 探测不可用时的拒绝理由（null = 可用），供门禁快速失败留日志。
  static String? probeRefusalReason({LandlockSyscalls? syscalls}) {
    // 局部变量不得与静态方法 probe 同名（遮蔽即"引用先于声明"编译错）。
    final result = probe(syscalls: syscalls);
    if (result.supported && result.abiVersion >= 1) return null;
    return result.reason ?? 'Landlock 不可用';
  }

  /// 沙箱内执行单条命令（对标 Codex workspace-write：工作区可写、其余
  /// 只读、TCP 全禁）。任何一环失败都返回 refused（调用方拒绝执行，
  /// 不裸跑）。输出取尾部 64KB（与前台环形缓冲同量级）。
  static Future<LandlockRunResult> run({
    required String command,
    required String workspaceRoot,
    LandlockTier tier = LandlockTier.workspaceWrite,
    LandlockSyscalls? syscalls,
    int timeoutSec = 60,
    EgressPolicy? egress,
  }) async {
    final sc = syscalls ?? LandlockFfiSyscalls();
    final probe = sc.probe();
    if (!probe.supported || probe.abiVersion < 1) {
      return LandlockRunResult(
        refused: 'Landlock 不可用：${probe.reason ?? '探测失败'}',
      );
    }
    // A2-1：先建临时输出目录再构建规则集——out/err/status 建在该目录，
    // 规则集必须授其写权。原序"先建规则集后建目录"在真实 Linux 内核上
    // restrict 后 sh 重定向 open(out) 即 EACCES：命令不执行、输出恒空、
    // status 永不产生，而 launchFailed 只认 exit 126/childDied，误报
    // sandboxApplied + 空结果。
    final Directory tmpDir;
    try {
      tmpDir = await Directory.systemTemp.createTemp('my-ide-landlock-');
    } catch (e) {
      return LandlockRunResult(refused: 'Landlock 输出临时目录创建失败：$e');
    }
    final spec = LandlockProfile.build(
      tier: tier,
      workspaceRoot: workspaceRoot,
      abi: probe.abiVersion,
      egress: egress,
      outputDir: tmpDir.path,
    );
    final rulesetFd = sc.createRuleset(
      spec.handledFsRights,
      spec.handledNetRights,
    );
    if (rulesetFd < 0) {
      await _cleanup(tmpDir); // A2-1：早退路径回收输出目录
      return LandlockRunResult(
        refused: 'landlock_create_ruleset 失败 errno=${sc.lastErrno()}',
      );
    }
    for (final rule in spec.rules) {
      // 规则权限按 handled 收敛（官方 best-effort 口径），收敛后为空跳过。
      final masked = rule.allowedRights & spec.handledFsRights;
      if (masked == 0) continue;
      final pfd = sc.openPathOpath(rule.path);
      if (pfd < 0) {
        sc.closeFd(rulesetFd);
        await _cleanup(tmpDir); // A2-1：早退路径回收输出目录
        return LandlockRunResult(
          refused: 'open(${rule.path}) 失败 errno=${sc.lastErrno()}',
        );
      }
      final rc = sc.addPathBeneath(rulesetFd, pfd, masked);
      sc.closeFd(pfd);
      if (rc != 0) {
        sc.closeFd(rulesetFd);
        await _cleanup(tmpDir); // A2-1：早退路径回收输出目录
        return LandlockRunResult(
          refused:
              'landlock_add_rule(${rule.path}) 失败 errno=${sc.lastErrno()}',
        );
      }
    }
    // H3-b：出口策略端口规则。ABI<4（handled_net=0）或绑定层未实现
    // NET_PORT 时 fail-closed 拒绝——用户已显式配置 allow 白名单，静默
    // 无网络限制执行（ABI<4 现状）或静默放宽都违背策略语义，不裸跑。
    if (spec.netPortRules.isNotEmpty) {
      if (spec.handledNetRights == 0) {
        sc.closeFd(rulesetFd);
        await _cleanup(tmpDir); // A2-1：早退路径回收输出目录
        return const LandlockRunResult(
          refused:
              'Landlock ABI<4 无 NET_PORT 能力，网络出口策略无法生效'
              '（拒绝执行，不放宽不裸跑）',
        );
      }
      // 显式能力局部变量（LandlockNetPortSyscalls 非LandlockSyscalls子类型，
      // is 判定不可提升类型，须显式 as 收窄）。
      final LandlockNetPortSyscalls? netPortCap = sc is LandlockNetPortSyscalls
          ? sc as LandlockNetPortSyscalls
          : null;
      if (netPortCap == null) {
        sc.closeFd(rulesetFd);
        await _cleanup(tmpDir); // A2-1：早退路径回收输出目录
        return const LandlockRunResult(
          refused:
              'Landlock 绑定层未实现 NET_PORT 规则，网络出口策略无法生效'
              '（拒绝执行，不放宽不裸跑）',
        );
      }
      for (final nr in spec.netPortRules) {
        final rc = netPortCap.addNetPortRule(rulesetFd, nr.port, nr.allowedRights);
        if (rc != 0) {
          sc.closeFd(rulesetFd);
          await _cleanup(tmpDir); // A2-1：早退路径回收输出目录
          return LandlockRunResult(
            refused:
                'landlock_add_rule(NET_PORT ${nr.port}) 失败 '
                'errno=${sc.lastErrno()}',
          );
        }
      }
    }
    // 输出/状态落系统临时目录（.my_ide 会被命令护栏误伤，与 seatbelt
    // profile 落盘口径一致；目录与规则集授权在上方 A2-1 已先行建立）；
    // status 不预创建：出现即命令完成。
    var rulesetClosed = false;
    try {
      final outPath = p.join(tmpDir.path, 'out');
      final errPath = p.join(tmpDir.path, 'err');
      final statusPath = p.join(tmpDir.path, 'status');
      await File(outPath).create();
      await File(errPath).create();
      final wrapper = _wrapCommand(command, outPath, errPath, statusPath);
      final prep = sc.prepareShellExec(wrapper);
      if (prep == null) {
        await _cleanup(tmpDir);
        sc.closeFd(rulesetFd);
        rulesetClosed = true;
        return const LandlockRunResult(refused: 'launcher 预编码失败');
      }
      final child = sc.fork();
      if (child < 0) {
        // A2-6：fork 失败同样释放预编码缓冲（此前该路径泄漏 4 块）。
        sc.releaseShellExec(prep);
        await _cleanup(tmpDir);
        sc.closeFd(rulesetFd);
        rulesetClosed = true;
        return LandlockRunResult(refused: 'fork 失败 errno=${sc.lastErrno()}');
      }
      if (child == 0) {
        // ---- 子进程：仅内核调用链，零 Dart 分配/无循环/无 await。
        // fork 后 VM 其余线程不复存在，任何分配/GC/safepoint 等待都可能
        // 死锁，故只做实参全为整型/指针的 FFI 调用，然后 execve 或 _exit。
        if (sc.prctlNoNewPrivs() != 0) sc.exitProcess(126);
        // 不裸跑：restrict 失败绝不 exec。
        if (sc.restrictSelf(rulesetFd) != 0) sc.exitProcess(126);
        sc.closeFd(rulesetFd);
        sc.setsid(); // pgid==pid，父侧超时可组杀；失败仅影响追杀不阻断
        if (sc.execvePrepared(prep) != 0) sc.exitProcess(126);
        sc.exitProcess(126); // execve 成功不返回；此处不可达兜底
      }
      // ---- 父进程：关 ruleset fd（子进程 restrict 后同样自行关闭）。
      // A2-6：预编码缓冲 fork 后父侧即释——COW 保证子进程仍见 fork 时刻
      // 内容（父侧 free 触发的写时复制只为父进程产生私有页）。此前不释放，
      // 每次命令执行泄漏 pathBuf/cBuf/wBuf/argvBuf 四块原生内存。
      sc.releaseShellExec(prep);
      sc.closeFd(rulesetFd);
      rulesetClosed = true;
      final deadline = DateTime.now().add(Duration(seconds: timeoutSec));
      int? exitCode;
      var sawStatus = false;
      var childDied = false;
      var graceTicks = 0;
      // A5：轮询段故障锚点——状态探测（existsSync/readAsStringSync）抛错
      // 时置位，循环退出后按执行故障收尾（组杀+收割），不再穿透外层
      // catch 被谎报 refused（refused=沙箱拒绝执行的语义，非执行故障），
      // 也不再遗留孤儿子进程。
      Object? pollError;
      while (true) {
        final w = sc.waitpidNoHang(child);
        if (w >= 0) {
          exitCode = w; // waitpid 权威
          break;
        }
        if (w == -1) childDied = true; // ECHILD：VM 抢收或异常
        // 状态文件兜底：sh 在退出前写 status，VM 抢收时它必已存在。
        final st = File(statusPath);
        try {
          final injected = LandlockSandbox.debugStatusProbeForTest;
          if (injected != null) {
            injected(statusPath); // 测试注入：可抛错模拟探测故障
          }
          if (st.existsSync()) {
            sawStatus = true;
            exitCode = int.tryParse(st.readAsStringSync().trim());
            break;
          }
        } catch (probeErr) {
          pollError = probeErr;
          break;
        }
        if (childDied) {
          // 子进程已死却无状态文件：留 300ms 余量等 sh 落盘竞态，
          // 仍无即启动失败（exec 前死亡）。
          graceTicks++;
          if (graceTicks > 10) break;
        }
        if (DateTime.now().isAfter(deadline)) break;
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      if (pollError != null) {
        // A5：轮询故障按执行故障收尾——组杀（setsid 后 pgid==child，含
        // 命令派生孙进程）+收割防僵尸+清理，返回非 refused 结果（子进程
        // restrict 已生效，故障在父侧编排，不谎报"沙箱拒绝执行"）。
        sc.killGroup(child);
        for (var i = 0; i < 25; i++) {
          final w = sc.waitpidNoHang(child);
          if (w >= 0 || w == -1) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        await _cleanup(tmpDir);
        return LandlockRunResult(
          sandboxApplied: true,
          stderr: 'Landlock 轮询异常（子进程已组杀收割）：$pollError',
        );
      }
      var timedOut = false;
      if (exitCode == null && !sawStatus && !childDied) {
        // 超时：组杀（setsid 后 pgid==child，含命令派生孙进程）。
        timedOut = true;
        sc.killGroup(child);
      }
      // 收尾收割防僵尸（被 VM 抢收时 -1，忽略）。
      for (var i = 0; i < 25; i++) {
        final w = sc.waitpidNoHang(child);
        if (w >= 0 || w == -1) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      // sandboxApplied：子进程 prctl/restrict/exec 失败统一 _exit(126)
      // 且无 status 文件；waitpid 权威拿到 126 或死亡无状态 = 未生效。
      final launchFailed =
          !sawStatus && ((exitCode != null && exitCode == 126) || childDied);
      final stdout = _readTail(File(outPath));
      final stderr = _readTail(File(errPath));
      await _cleanup(tmpDir);
      return LandlockRunResult(
        exitCode: exitCode,
        timedOut: timedOut,
        sandboxApplied: !launchFailed,
        stdout: stdout,
        stderr: stderr,
      );
    } catch (e) {
      await _cleanup(tmpDir); // A2-1：tmpDir 已非空可空，统一回收
      if (!rulesetClosed) sc.closeFd(rulesetFd);
      return LandlockRunResult(refused: 'Landlock 执行编排异常：$e');
    }
  }

  /// sh 包装脚本：stdin 接 /dev/null（防挂起等输入），组内命令输出重定向
  /// 落盘，完成后 `echo $? > status`。注入安全不依赖包装文本——landlock
  /// 限制作用于整个 sh 进程，命令无论怎么改写解析都在受限域内。
  /// （修复基线 bug：_shQuote 已含单引号包裹，模板外层不得再套引号，
  /// 否则生成 '''path''' 三连引号——sh 词法虽仍可解，但测试钩子与审计
  /// 解析器对引号计数的契约被破坏。）
  static String _wrapCommand(
    String command,
    String outPath,
    String errPath,
    String statusPath,
  ) {
    return 'exec 0</dev/null\n'
        '{ $command\n'
        "; } > ${_shQuote(outPath)} 2> ${_shQuote(errPath)}\n"
        "echo \$? > ${_shQuote(statusPath)}\n";
  }

  /// POSIX sh 单引号转义（'\'' 模式），路径含单引号/元字符时原样进沙箱。
  static String _shQuote(String s) {
    final buf = StringBuffer("'");
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (c == "'") {
        buf.write("'\\''");
      } else {
        buf.write(c);
      }
    }
    buf.write("'");
    return buf.toString();
  }

  /// 输出尾部截断（64KB，多字节切包容错解码）。
  /// B1：RandomAccessFile 有界读——wrapper 把命令 stdout/stderr 重定向到
  /// 该文件，刷屏命令可产出 GB 级文件，readAsBytesSync 全量进内存即 OOM。
  /// 现取长度后从 max(0, len-64KB) setPosition 只读有界尾部。
  static String _readTail(File f) {
    RandomAccessFile? raf;
    try {
      if (!f.existsSync()) return '';
      const cap = 64 * 1024;
      raf = f.openSync();
      final len = raf.lengthSync();
      final start = len > cap ? len - cap : 0;
      raf.setPositionSync(start);
      final total = len - start;
      final buf = BytesBuilder();
      // readSync 单次可能少读（EOF/信号中断）：循环补齐到请求量。
      while (buf.length < total) {
        final chunk = raf.readSync(total - buf.length);
        if (chunk.isEmpty) break;
        buf.add(chunk);
      }
      return const Utf8Decoder(allowMalformed: true).convert(buf.takeBytes());
    } catch (_) {
      return '';
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {}
    }
  }

  /// B1 测试钩子：尾部截断读取（有界读语义回归）。
  @visibleForTesting
  static String readTailForTest(File f) => _readTail(f);

  static Future<void> _cleanup(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }
}
