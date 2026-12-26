import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/ui/frame_safe_editing_controller.dart';
import 'package:re_editor/re_editor.dart';

/// 帧安全代理回归：复现 crash.log 2026-12-25 20:16 的真实堆栈——
/// re_editor `CodeEditor.initState` 在 build/layout（sliver lazy inflate 发生在
/// flushLayout）阶段重挂 editing delegate，delegate setter 末尾无条件
/// `notifyListeners()` 并转发真实 controller，同步重入监听 controller 的框架
/// `ListenableBuilder`（`_AnimatedState._handleChange`→setState）。该 ListenableBuilder
/// 是触发通知的子节点的旁支（当前 build target 为 `_ActionsScope`），于是抛
/// setState()/markNeedsBuild during build。
///
/// 修复口径：FrameSafeEditingControllerDelegate 在 notifyListeners 出口按
/// SchedulerPhase 收口——帧中（非 idle）合并延迟到 postFrame 补分发，帧外 idle
/// （真实键盘/程序编辑）立即同步放行。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('build 期 delegate 强制 notify 延迟到帧后，不重入旁支 ListenableBuilder', (
    tester,
  ) async {
    final controller = CodeLineEditingController.fromText('hello');
    addTearDown(controller.dispose);
    final guard = FrameSafeEditingControllerDelegate(delegate: controller);

    var listenerCalls = 0;
    controller.addListener(() => listenerCalls++);

    int? syncCallsDuringInit;

    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            // 模拟真实崩溃里监听 editing controller 的框架 ListenableBuilder
            // （_AnimatedState._handleChange -> setState）。它是下方 initState
            // 触发通知的子节点的兄弟（旁支）：build 期同步 markNeedsBuild 且其
            // ancestor 非当前 build target 时，framework 抛 during build。
            ListenableBuilder(
              listenable: guard,
              builder: (context, _) => const SizedBox.shrink(),
            ),
            _InitStateNotify(
              onInit: () {
                // 模拟 re_editor CodeEditor.initState -> delegate setter 强制通知。
                guard.notifyListeners();
                // 帧中应被守卫延迟：controller listener 此刻不应被同步调用。
                syncCallsDuringInit = listenerCalls;
              },
            ),
          ],
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(
      syncCallsDuringInit,
      0,
      reason: 'build/layout 阶段的 delegate 强制通知不得同步分发到 controller listeners',
    );

    // postFrame 补分发：帧结束后 listener 收到一次（delegate 重绑不换 value，幂等），
    // ListenableBuilder 被标脏安排下一帧——此时 build 已结束，setState 合法。
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(
      listenerCalls,
      greaterThanOrEqualTo(1),
      reason: 'postFrame 应补分发被延迟的强制通知',
    );
  });

  testWidgets('帧外 idle 的 notify 同步放行，不延迟编辑器正常输入语义', (tester) async {
    final controller = CodeLineEditingController.fromText('a');
    addTearDown(controller.dispose);
    final guard = FrameSafeEditingControllerDelegate(delegate: controller);

    var calls = 0;
    controller.addListener(() => calls++);

    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: guard,
          builder: (context, _) => const SizedBox.shrink(),
        ),
      ),
    );
    expect(tester.takeException(), isNull);

    // pumpWidget 结束后帧已收尾、schedulerPhase 回到 idle；帧外 notify 必须同步转发。
    final before = calls;
    guard.notifyListeners();
    expect(calls, before + 1, reason: 'idle 帧外通知应立即 super.notifyListeners 同步分发');
    expect(tester.takeException(), isNull);
  });
}

/// 在 State.initState（build 阶段）执行回调，模拟 re_editor CodeEditor 子 State
/// 首次 mount 时重挂 delegate 并强制 notify 的时序。
class _InitStateNotify extends StatefulWidget {
  final void Function() onInit;
  const _InitStateNotify({required this.onInit});

  @override
  State<_InitStateNotify> createState() => _InitStateNotifyState();
}

class _InitStateNotifyState extends State<_InitStateNotify> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
