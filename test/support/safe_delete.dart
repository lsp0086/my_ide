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