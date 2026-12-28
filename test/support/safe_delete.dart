import 'dart:io';

/// 测试临时目录清理助手：Windows 上句柄释放有延迟（errno 32
/// "The process cannot access the file because it is being used by
/// another process"），`delete(recursive: true)` 直接调用会在清理期
/// 抛错并把用例染红。带短重试的删除让清理在 POSIX 之外平台同样
/// 幂等静默；多轮仍失败则放弃（临时目录，不影响断言）。
Future<void> safeDeleteDir(Directory dir) async {
  for (var attempt = 0; attempt < 6; attempt++) {
    try {
      if (!await dir.exists()) return;
      await dir.delete(recursive: true);
      return;
    } catch (_) {
      await Future<void>.delayed(Duration(milliseconds: 50 * (attempt + 1)));
    }
  }
}
/// 同 [safeDeleteDir] 的同步版：给 tearDown / finally 这类同步收尾用。
/// 首次失败按 50·n ms 退避重试（最多 6 轮，总约 1s），仍失败则放弃
/// （临时目录，不影响断言）。Windows 上句柄释放延迟是常态，直接
/// `deleteSync` 会把用例染红。
void safeDeleteDirSync(Directory dir) {
  for (var attempt = 0; attempt < 6; attempt++) {
    try {
      if (!dir.existsSync()) return;
      dir.deleteSync(recursive: true);
      return;
    } catch (_) {
      sleep(Duration(milliseconds: 50 * (attempt + 1)));
    }
  }
}
