import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:re_editor/re_editor.dart';

/// 帧安全的编辑控制器代理：拦截 re_editor 在 build/layout 阶段的强制通知。
///
/// 背景（crash.log 2026-12-25 20:16 真实堆栈）：re_editor 的
/// `CodeEditor.initState`（code_editor.dart:366）在子树首次 mount（实测发生在
/// `flushLayout` 阶段）执行 `_editingController.delegate = widget.controller`；
/// delegate setter（_code_line.dart:2100）末尾**无条件** `notifyListeners()`，
/// 代理实现再转发给真实 controller（_code_line.dart:2425 `_delegate.notifyListeners()`）。
/// 真实 controller 上挂着的框架 `ListenableBuilder`/`AnimatedBuilder`
/// （`_AnimatedState._handleChange` → `setState`，transitions.dart:133）被同步重入，
/// 而 framework 正在 build/layout，于是抛
/// `setState() or markNeedsBuild() called during build`（当前正在 build 的是
/// `_ActionsScope`，出问题的 ListenableBuilder 并非其当前构建子树）。
///
/// 仅在我方 `_onChanged` 里做 value 身份过滤挡不住其他 listener（ChangeNotifier
/// 会遍历全部监听者）。本代理在 `notifyListeners` 出口统一收口：
/// * 帧进行中（[SchedulerPhase] 非 idle，即 build/layout/paint 等）——re_editor
///   delegate 重绑的强制通知不换 value，合并延迟到当前帧 postFrame 再补分发一次；
///   那时 build 阶段已结束，`setState`/`markNeedsBuild` 只会安排下一帧，合法。
/// * 帧外（idle，真实键盘/编辑/选区事件）——立即 `super.notifyListeners()`，
///   编辑器同步语义（render/painter/查找/补全监听）完全不变。
///
/// 去重状态用静态 [Expando] 而不是实例字段：父类 `CodeLineEditingControllerDelegate`
/// 构造体里 `super.delegate = delegate` 会在本子类字段初始化器执行**之前**虚调用
/// `notifyListeners`，访问子类普通/late 字段会触发未初始化错误；Expando 是类加载
/// 即就绪的顶层静态，构造期以 `this` 为键安全可用。
class FrameSafeEditingControllerDelegate
    extends CodeLineEditingControllerDelegate {
  FrameSafeEditingControllerDelegate({required super.delegate});

  static final Expando<bool> _frameNotifyQueued = Expando<bool>(
    'frameSafeNotifyQueued',
  );

  @override
  void notifyListeners() {
    final SchedulerPhase phase = SchedulerBinding.instance.schedulerPhase;
    // 帧间空闲：真实用户输入/程序编辑都走这里，同步分发，保持编辑器即时响应。
    if (phase == SchedulerPhase.idle) {
      super.notifyListeners();
      return;
    }
    // 同一帧内 re_editor 可能因 delegate 初始化/重设多次强制通知，合并为帧后一次。
    if (_frameNotifyQueued[this] ?? false) {
      return;
    }
    _frameNotifyQueued[this] = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _frameNotifyQueued[this] = false;
      try {
        // postFrame 时 build/layout 已结束，向真实 controller 的监听者补分发是
        // 安全的；delegate 重绑通知不换 value，各监听者幂等。
        super.notifyListeners();
      } catch (_) {
        // 代理或真实 controller 已在帧间被 dispose：忽略迟到通知，不影响退出。
      }
    });
  }
}
