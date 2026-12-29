part of 'agent_runner.dart';

/// 防休眠进程
extension AgentRunnerCaffeinate on AgentRunner {
  @visibleForTesting
  bool get caffeinateActiveForTest => _caffeinate != null;
  /// A1 校验钩子：wanted 原始位（区分"句柄在册"与"启动在途/wanted 脱钩"）。
  @visibleForTesting
  bool get caffeinateWantedForTest => _caffeinateWanted;
  /// B11 校验钩子：直接驱动启停（生命周期单测用）。
  @visibleForTesting
  void startCaffeinateForTest() => _startCaffeinate();
  @visibleForTesting
  void stopCaffeinateForTest() => _stopCaffeinate();
  void _startCaffeinate() {
    // 非 macOS 只有默认 caffeinate 通道被门禁（Linux/Windows 无此命令）；
    // 测试注入的可执行（caffeinateCommandForTest 非默认值）不受门禁，
    // 否则跨平台 CI 上生命周期单测在 Linux/Windows 恒失败。
    final injected = caffeinateCommandForTest != 'caffeinate';
    if (!Platform.isMacOS && !injected) return;
    if (_caffeinateWanted) return;
    _caffeinateWanted = true;
    // A1：spawn 代次自增——快速 start→stop→start 时两次 spawn 的 then 回调
    // 都见 wanted==true，旧代次进程后到即覆盖 _caffeinate（先到的句柄被
    // 顶成孤儿永不 kill）。仅当前代次的 spawn 结果可接手句柄。
    final gen = ++_caffeinateGen;
    try {
      unawaited(
        Process.start(caffeinateCommandForTest, caffeinateArgsForTest)
            .then((proc) {
          // 竞态兜底：start 期间已 stop（快速 run），或已被新一代次取代
          //（快速 start→stop→start），旧代次进程直接杀。
          if (!_caffeinateWanted || gen != _caffeinateGen) {
            try {
              proc.kill();
            } catch (_) {}
            return;
          }
          _caffeinate = proc;
          // 退出兜底登记：防休眠进程不随 IDE 退出死，不登记就永久挂着。
          ChildProcessRegistry.register(proc, label: 'caffeinate');
          unawaited(proc.exitCode.whenComplete(() {
            // A1：仅当该 proc 仍是当前句柄才复位 wanted——此前无条件复位，
            // 旧代次/孤儿进程后退出即误复位，spawn 在途的新进程被 then 回调
            // 误杀，防休眠静默失效。
            if (identical(_caffeinate, proc)) {
              _caffeinate = null;
              // D1-S3：进程死亡必须连同复位 wanted——此前 exitCode 回调只清
              // _caffeinate，wanted 常驻 true，外部杀进程后 _startCaffeinate
              // 首行 `if (_caffeinateWanted) return` 直接返回，防休眠永久
              // 失效且无迹象。自然退出（stop 已置 false）与异常死亡（ wanted
              // 仍 true）都由这里统一复位，保证再次 start 能重新拉起。
              _caffeinateWanted = false;
            }
          }));
        }).catchError((Object e) {
          // A9-R2：Process.start 异步失败（命令不存在/权限不足等）必须复位
          // wanted——此前 catchError 空吞，wanted 卡 true：_startCaffeinate
          // 首行 `if (_caffeinateWanted) return` 永久短路，防休眠静默失效
          // 且无法重试 spawn。复位后下次 start 可重新拉起；失败留痕可观测。
          // A1：仅当前代次失败才复位——旧代次 spawn 迟到失败不得误复位
          // 新代次在途启动的 wanted。
          if (gen == _caffeinateGen) _caffeinateWanted = false;
          try {
            AppLogger.instance.warn('agent', 'caffeinate 启动失败，防休眠未生效：$e');
          } catch (_) {}
        }),
      );
    } catch (_) {
      _caffeinateWanted = false;
    }
  }
  void _stopCaffeinate() {
    _caffeinateWanted = false;
    final proc = _caffeinate;
    _caffeinate = null;
    try {
      proc?.kill();
    } catch (_) {}
  }
}
