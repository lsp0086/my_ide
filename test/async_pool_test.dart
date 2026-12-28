import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/utils/async_pool.dart';

void main() {
  test('mapWithConcurrency 保序返回全部结果', () async {
    final result = await mapWithConcurrency<int, int>(
      List<int>.generate(40, (i) => i),
      (item) async => item * 2,
      concurrency: 7,
    );

    expect(result, [for (var i = 0; i < 40; i++) i * 2]);
  });

  test('mapWithConcurrency 同时执行数不超过上限', () async {
    var active = 0;
    var maxActive = 0;

    await mapWithConcurrency<int, void>(
      List<int>.generate(50, (i) => i),
      (_) async {
        active++;
        if (active > maxActive) maxActive = active;
        await Future<void>.delayed(const Duration(milliseconds: 2));
        active--;
      },
      concurrency: 8,
    );

    expect(maxActive, 8);
    expect(active, 0);
  });

  test('mapWithConcurrency 非法并发数钳制为 1', () async {
    var active = 0;
    var maxActive = 0;

    await mapWithConcurrency<int, void>(
      List<int>.generate(6, (i) => i),
      (_) async {
        active++;
        if (active > maxActive) maxActive = active;
        await Future<void>.delayed(Duration.zero);
        active--;
      },
      concurrency: 0,
    );

    expect(maxActive, 1);
  });
}
