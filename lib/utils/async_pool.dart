/// 有界并发映射：按输入顺序返回结果，避免一次性向 IO 调度大量并发操作。
///
/// 适用于批量读文件、网络请求等场景。[concurrency] 会被钳制到至少 1；
/// 每一批内仍通过 [Future.wait] 并发，批次之间等待完成，从而把同时持有的
/// 文件句柄/连接数限制在固定范围内。
Future<List<R>> mapWithConcurrency<T, R>(
  List<T> items,
  Future<R> Function(T item) mapper, {
  int concurrency = 16,
}) async {
  if (items.isEmpty) return <R>[];

  final limit = concurrency < 1 ? 1 : concurrency;
  final results = <R>[];

  for (var start = 0; start < items.length; start += limit) {
    final end = start + limit > items.length ? items.length : start + limit;
    final batch = <Future<R>>[];
    for (var i = start; i < end; i++) {
      batch.add(mapper(items[i]));
    }
    results.addAll(await Future.wait(batch));
  }

  return results;
}
