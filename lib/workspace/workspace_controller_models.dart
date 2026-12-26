part of 'workspace_controller.dart';

enum FileKind { text, image, svg, unsupported, browser, document }

class WorkspaceFile {
  const WorkspaceFile({
    required this.path,
    required this.name,
    required this.isDirectory,
    this.children = const [],
    this.childrenLoaded = true,
  });

  final String path;
  final String name;
  final bool isDirectory;
  final List<WorkspaceFile> children;
  /// 懒加载标记：false 表示子目录尚未展开，占位空 children。
  final bool childrenLoaded;
}

class RevealTarget {
  const RevealTarget({required this.line, required this.character});

  final int line;
  final int character;
}

class OpenEditorTab {
  const OpenEditorTab({
    required this.path,
    required this.name,
    required this.kind,
    this.isDirty = false,
    this.url,
    this.isPreview = false,
    this.isTransient = false,
  });

  final String path;
  final String name;
  final FileKind kind;
  final bool isDirty;

  /// 临时预览标签（Dock 图标拖入 / Finder 打开方式打开的项目外文件）：
  /// 不受工作区围栏约束、不改项目根、不写回 session（恢复时按围栏过滤，
  /// 外部路径自然不回来）。区内文件不会用这个标记。
  final bool isPreview;

  /// 单击预览标签（VS Code / Trae 口径）：文件树单击打开的区内文件先进预览位，
  /// 下一次单击替换它；一旦编辑（dirty）或再次点击同一文件即「转正」为普通标签。
  /// 与 [isPreview] 的区别：[isPreview] 是「项目外临时查看」，本字段是「区内
  /// 还没决定要不要留下」。
  final bool isTransient;

  /// 页面标签页（FileKind.browser）的完整 URL；文件标签页为 null。
  final String? url;

  OpenEditorTab copyWith({bool? isDirty, bool? isTransient}) {
    return OpenEditorTab(
      path: path,
      name: name,
      kind: kind,
      isDirty: isDirty ?? this.isDirty,
      url: url,
      isPreview: isPreview,
      isTransient: isTransient ?? this.isTransient,
    );
  }
}

/// 进程内项目锁：同进程多窗口（macOS 原生多窗口）共用一个 PID，
/// 文件 PID 锁区分不开自己人，所以进程内再按窗口持有者记一层。
/// key 为归一化项目路径，value 为持有该项目的控制器。
class _ProcessProjectLocks {
  static final Map<String, WorkspaceController> _owners = {};

  static WorkspaceController? ownerOf(String normalizedPath) =>
      _owners[normalizedPath];

  static void acquire(String normalizedPath, WorkspaceController owner) {
    _owners[normalizedPath] = owner;
  }

  static void release(String normalizedPath, WorkspaceController owner) {
    if (_owners[normalizedPath] == owner) {
      _owners.remove(normalizedPath);
    }
  }
}

class WorkspaceScope extends InheritedNotifier<WorkspaceController> {
  const WorkspaceScope({
    super.key,
    required WorkspaceController controller,
    required super.child,
  }) : super(notifier: controller);

  static WorkspaceController of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<WorkspaceScope>();
    assert(scope != null, 'WorkspaceScope not found in widget tree');
    return scope!.notifier!;
  }

  static WorkspaceController? maybeOf(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<WorkspaceScope>();
    return scope?.notifier;
  }
}
