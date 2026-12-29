import 'dart:async';
import 'dart:convert';

/// B3：流预算配额超限专用异常——累计字节/未换行缓冲/单行/工具参数四类
/// 本地配额烧尽属预期终态（关连接即可），不是编程缺陷。此前抛裸
/// StateError：整轮 catch 的 isTransientTurnErrorStatic 只认"消息含中断"
/// 的 StateError，配额超限被落到"疑似实现缺陷"error 日志；流重试侧
/// isTransientStreamErrorStatic 也不识别，网络型重试规则套不上。
/// 独立类型供两个分类函数显式分流（归"本地配额熔断"类）。
/// 继承 StateError：既有以 StateError 捕获/断言的调用方与测试口径不变
/// （StateError 本身 implements Exception，本类同属 Exception）。
class StreamBudgetExceededException extends StateError implements Exception {
  StreamBudgetExceededException(super.message);

  /// 文案直出（不带 StateError 的 "Bad state: " 前缀）——落用户气泡与
  /// 日志时保持可读。
  @override
  String toString() => message;
}

/// 流式请求的时间与内存上限。超限抛错，调用方必须关连接。
class StreamBudget {
  StreamBudget({
    this.connectTimeout = const Duration(seconds: 15),
    this.idleTimeout = const Duration(seconds: 45),
    this.maxLineBytes = 256 * 1024,
    this.maxBufferBytes = 1024 * 1024,
    this.maxToolArgsBytes = 256 * 1024,
    this.maxErrorBytes = 64 * 1024,
    this.maxTotalBytes = 0,
  });

  final Duration connectTimeout;
  final Duration idleTimeout;
  final int maxLineBytes;
  final int maxBufferBytes;
  final int maxToolArgsBytes;
  final int maxErrorBytes;

  /// 整轮累计响应字节上限：`<= 0` 表示不限（默认）。
  ///
  /// 此前默认 8MiB，长任务（几十步工具往返 + 大日志/大 diff 回读）正常
  /// 就会触顶，被掐成一句「请求失败：响应累计超过 8388608 字节」，把
  /// 一个跑了一小时、改过十几个文件的轮次整轮作废。累计字节不是缺陷
  /// 信号：单行/未换行缓冲/工具参数/错误体仍各自设限，空闲超时仍在，
  /// 内存也随 chunk 解析即释放，没必要再压一条总量闸。需要兜底时显式
  /// 传正数开启。
  final int maxTotalBytes;

  var totalBytes = 0;

  void addBytes(int n) {
    totalBytes += n;
    if (maxTotalBytes > 0 && totalBytes > maxTotalBytes) {
      throw StreamBudgetExceededException('响应累计超过 $maxTotalBytes 字节');
    }
  }

  void checkBuffer(int n) {
    if (n > maxBufferBytes) {
      throw StreamBudgetExceededException('未换行缓冲超过 $maxBufferBytes 字节');
    }
  }

  void checkLine(int n) {
    if (n > maxLineBytes) {
      throw StreamBudgetExceededException('单行超过 $maxLineBytes 字节');
    }
  }

  void checkToolArgs(int n) {
    if (n > maxToolArgsBytes) {
      throw StreamBudgetExceededException('工具参数超过 $maxToolArgsBytes 字节');
    }
  }

  String clipError(String raw) {
    // A17：按 UTF-8 字节截断——maxErrorBytes 是字节上限，此前按
    // UTF-16 字符数 substring（中文错误体最多被多留 3 倍字节）。
    final bytes = utf8.encode(raw);
    if (bytes.length <= maxErrorBytes) return raw;
    // 不截在多字节字符中间：回退到边界前最近的字符起始（lead byte）。
    var cut = maxErrorBytes;
    while (cut > 0 && (bytes[cut] & 0xC0) == 0x80) {
      cut--;
    }
    return utf8.decode(bytes.sublist(0, cut), allowMalformed: true);
  }
}

/// 给字节流加上空闲超时：超过 [idle] 没有新数据就报错。
Stream<List<int>> withIdleTimeout(
  Stream<List<int>> source,
  Duration idle,
) {
  return source.timeout(
    idle,
    onTimeout: (sink) {
      sink.addError(TimeoutException('流空闲超时'));
      sink.close();
    },
  );
}
