import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  /// 同进程多窗口：每个窗口独立 NSWindow + 独立 FlutterViewController/Engine。
  /// 新窗口与首窗口共用 MainMenu.xib 的 Window 菜单，系统自动列出各窗口标题，
  /// 与截图里“新建窗口”一致。项目互斥由 Dart 侧双锁保证（文件 PID 锁 + 进程内内存锁）。
  private var windowControllers: [NSWindowController] = []

  /// Finder 拖入 / "打开方式"：启动完成前先排队，避免与 MainMenu 首窗口时序竞争。
  private var pendingOpenPaths: [String] = []

  /// 启动完成前排队的「文件」路径（Dock 图标拖文件 / Finder 打开方式打开文件）。
  /// 与目录不同：文件一律按临时预览打开，不新开窗口、不当项目、不锁项目。
  private var pendingPreviewPaths: [String] = []
  private var didFinishLaunchingFlag = false

  /// MainMenu.xib 创建的首窗口（`applicationDidFinishLaunching` 时接管）。
  /// 冷启动带路径时把项目交给它，避免"空首窗口 + 新开的项目窗口"两个窗口。
  private var initialMainWindow: MainFlutterWindow?

  override func applicationWillFinishLaunching(_ notification: Notification) {
    super.applicationWillFinishLaunching(notification)
    // 必须在窗口/首帧之前注册：冷启动时 Finder 拖入的目录/文件走 odoc，
    // 早于 didFinishLaunching 到达，此时 handleExternalOpen 会排进 pending，
    // 由首窗口承接，不会多开一个窗口。
    NSAppleEventManager.shared().setEventHandler(
      self,
      andSelector: #selector(handleOpenDocuments(_:withReplyEvent:)),
      forEventClass: AEEventClass(0x6165_7674),  // 'aevt'
      andEventID: AEEventID(0x6F64_6F63)  // 'odoc'
    )
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    // 全局忽略 SIGPIPE：子进程 stdio 管道在命令快速退出（如 echo）后关闭、
    // 或中文输入法/ViewBridge 远程输入服务断开时，向已关闭管道 write 会由内核
    // 发 SIGPIPE，其默认处置是直接终止整个 IDE——Dart runZonedGuarded 与
    // FlutterError.onError 抓不到原生信号，表现为“执行命令/输入时无 Dart 错误、
    // 无 .ips 的闪退”（launchd 统一日志记录 exited due to SIGPIPE）。忽略后
    // write 返回 EPIPE，由 Dart IO/插件按异常处理，不再杀进程。SIG_IGN 会跨
    // exec 被子进程继承，但 sh/git 等短命令写关闭管道本就按 EPIPE 退出，无影响。
    signal(SIGPIPE, SIG_IGN)
    // 首窗口由 MainMenu.xib 创建；这里只接管引用，便于后续新建窗口时错峰摆放。
    for window in NSApp.windows {
      if let flutterVC = window.contentViewController as? FlutterViewController {
        window.delegate = self
        forceSemanticsEnabled(flutterVC)
        // xib 里 releasedWhenClosed=NO：关闭后窗口对象残留，系统认为“还有窗口”，
        // applicationShouldTerminateAfterLastWindowClosed 永不触发。
        // 改为 true 让关闭真正释放，配合下面的手动兜底退出。
        window.isReleasedWhenClosed = true
        // 首窗口引用：MainMenu.xib 是唯一的窗口定义，启动期只有它一个。
        if initialMainWindow == nil, let mainWindow = window as? MainFlutterWindow {
          initialMainWindow = mainWindow
        }
      }
    }
    didFinishLaunchingFlag = true
    // T-TERMINAL-MENU：系统菜单栏「终端」菜单（Trae 工具栏口径——终端入口
    // 在系统导航栏，不在应用内活动栏）。程序化构建，插在 Window 菜单之前。
    installTerminalMenu()
    // 原生 Edit 菜单复制/剪切/粘贴/全选/撤销/重做桥接：Flutter 输入插件未把
    // copy:/paste: 等 action 选择器暴露给 AppKit responder 链，标准菜单项
    // 点了不生效；劫持后经当前 key 窗口通道交给 Dart 焦点输入框派发编辑 Intent。
    installEditMenuBridge()
    // 应用级 ⌘ 快捷键统一入口（⌘S/⌘K/⌘F/⌥⌘F/⌘D/⌘⏎/⌘N/⌘W），与 Edit 菜单
    // 同源：只看事件自带 modifierFlags，不依赖 flagsChanged。
    installShortcutMonitor()

    // 冷启动带路径（`open -a my_ide --args <目录>` / Finder 打开方式 /
    // 命令行 open 一个目录）：首窗口还是空壳，直接让它开这个项目，
    // 不再另开窗口——此前的行为是"xib 空窗口 + 新项目窗口"两个 my_ide。
    // 剩余路径（一次开多个）仍按新窗口打开。
    // 启动期拖入的文件：首个交给首窗口（首帧 takePendingPreviewFile 取走），
    // 其余启动后逐个按预览打开。
    if let first = initialMainWindow, !pendingPreviewPaths.isEmpty {
      first.pendingPreviewFile = pendingPreviewPaths.removeFirst()
      first.notifyWindowReadyForPendingPath()
    }
    for path in pendingPreviewPaths {
      openFilePreview(path)
    }
    pendingPreviewPaths.removeAll()
    if let first = initialMainWindow, !pendingOpenPaths.isEmpty {
      let path = pendingOpenPaths.removeFirst()
      if let target = workspacePath(for: path) {
        first.pendingOpenPath = target
        // Dart 可能还没注册通道；首帧的 takePendingOpenPath 兜底会再取一次
        // （取走即清空，两条路径不会重复打开）。
        first.notifyWindowReadyForPendingPath()
      }
    }
    for path in pendingOpenPaths {
      openExternalPath(path)
    }
    pendingOpenPaths.removeAll()
  }

  /// T-TERMINAL-MENU：「终端」菜单只装一次（applicationDidFinishLaunching
  /// 理论上只跑一次，双保险防 Dock 重启等路径重复插入）。
  private var terminalMenuInstalled = false

  /// 系统菜单栏「终端」菜单：切换终端面板 / 新建终端会话。
  /// 菜单项点击经 'my_ide/window' 通道 menuCommand 送达当前 key 窗口的
  /// 引擎——Dart 侧 IdeShell 切换终端面板（仅与文件浏览器同宽的左下角
  /// 弹层，见 lib/ui/ide_shell_build.dart）。
  private func installTerminalMenu() {
    guard !terminalMenuInstalled, let mainMenu = NSApp.mainMenu else { return }
    terminalMenuInstalled = true
    let terminalMenu = NSMenu(title: "终端")
    let toggleItem = NSMenuItem(
      title: "切换终端面板",
      action: #selector(terminalMenuAction(_:)),
      keyEquivalent: ""
    )
    toggleItem.target = self
    toggleItem.tag = 0
    let consoleItem = NSMenuItem(
      title: "浏览器控制台",
      action: #selector(terminalMenuAction(_:)),
      keyEquivalent: ""
    )
    consoleItem.target = self
    consoleItem.tag = 2
    let newSessionItem = NSMenuItem(
      title: "新建终端会话",
      action: #selector(terminalMenuAction(_:)),
      keyEquivalent: ""
    )
    newSessionItem.target = self
    newSessionItem.tag = 1
    terminalMenu.addItem(toggleItem)
    terminalMenu.addItem(consoleItem)
    terminalMenu.addItem(newSessionItem)
    // 顶层菜单项：NSMenuItem 无 init(title:) 单参初始化器，action/keyEquivalent
    // 必填（action=nil 的顶层项由 submenu 承担展开，符合 AppKit 惯例）。
    let topItem = NSMenuItem(title: "终端", action: nil, keyEquivalent: "")
    topItem.submenu = terminalMenu
    // 插到 Window 菜单之前（与 VS Code「终端」菜单位置一致）；找不到则追加。
    if let windowIndex = mainMenu.items.firstIndex(where: {
      $0.hasSubmenu && $0.submenu?.title == "Window"
    }) {
      mainMenu.insertItem(topItem, at: windowIndex)
    } else {
      mainMenu.addItem(topItem)
    }
  }

  /// 标准 Edit 菜单 action 选择器名 → 通道动作名（与 Dart `_onNativeMenuEditAction` 对齐）。
  /// 选择器用字符串构造：cut:/undo:/redo: 等不在 NSResponder 的 Swift 成员里，
  /// #selector 无法直接解析，按选择器名匹配即可。
  private let editMenuActions: [(selectorName: String, name: String)] = [
    ("paste:", "paste"),
    ("copy:", "copy"),
    ("cut:", "cut"),
    ("selectAll:", "selectAll"),
    ("undo:", "undo"),
    ("redo:", "redo"),
  ]

  /// 递归劫持主菜单内标准 Edit 菜单项：target 改到本委托，动作经当前 key 窗口
  /// 通道转发给 Dart 焦点输入框。
  private func installEditMenuBridge() {
    guard let mainMenu = NSApp.mainMenu else { return }
    bridgeEditMenuItems(in: mainMenu)
  }

  private func bridgeEditMenuItems(in menu: NSMenu) {
    for item in menu.items {
      if let submenu = item.submenu {
        bridgeEditMenuItems(in: submenu)
        continue
      }
      guard let action = item.action else { continue }
      let selectorName = NSStringFromSelector(action)
      if let idx = editMenuActions.firstIndex(where: {
        $0.selectorName == selectorName
      }) {
        item.tag = idx
        item.target = self
        item.action = #selector(performMenuEdit(_:))
      }
    }
  }

  /// 被劫持菜单项的统一入口：按 tag 还原动作名并转发到当前 key 窗口引擎。
  @objc private func performMenuEdit(_ sender: NSMenuItem) {
    guard sender.tag >= 0, sender.tag < editMenuActions.count else { return }
    let name = editMenuActions[sender.tag].name
    windowChannelForKeyWindow()?.invokeMethod(
      "menuEditAction", arguments: ["action": name]
    )
  }

  /// 应用级 ⌘ 快捷键监听句柄（`NSEvent.addLocalMonitorForEvents` 返回值）。
  private var shortcutMonitor: Any?

  /// 应用级 ⌘ 快捷键统一入口：⌘S 保存 / ⌘K 命令面板 / ⌘F 查找 / ⌥⌘F 替换 /
  /// ⌘D 添加下一个匹配 / ⌘⏎ 发送 / ⌘N 新对话。⌘W 保持系统关窗语义，不在此列。
  ///
  /// 为什么用本地事件监听而不是 framework 快捷键：UU 远程、键位映射工具等
  /// 注入的按键只带 `event.modifierFlags`、不发 flagsChanged，Flutter 的
  /// HardwareKeyboard 修饰键状态因此为空，所有按 HardwareKeyboard / Shortcuts
  /// 判定的快捷键在远程下全部失灵（本地测试却正常）。NSEvent 监听读到的是
  /// 事件自带 flags，与 AppKit 菜单 keyEquivalent 匹配同源，是远程下唯一
  /// 可靠来源（豆包/Trae 这类应用能用的原因）。
  ///
  /// 命中即 return nil 吞掉事件：framework 收不到该 keyDown，HardwareKeyboard
  /// 路径不会重复触发，本地与远程行为一致。
  ///
  /// 分发口径改为**黑名单**：⌘ + 单个字母一律转发给 Dart 判定，只有系统级
  /// 保留键放行。这样新增应用命令只需要在 Dart 的 `_onNativeShortcut` 加
  /// case，不必再改这里——此前是白名单逐键登记，漏一个（例如 ⌘W）键就静默
  /// 落到系统，按 ⌘W 直接关掉整个窗口。
  /// 保留给系统/AX 的：q 退出、h 隐藏、m 最小化、z/x/c/v/a 撤销与剪贴板
  /// （已由 Edit 菜单 keyEquivalent × performMenuEdit 接通）。
  func installShortcutMonitor() {
    guard shortcutMonitor == nil else { return }
    shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
      [weak self] event in
      guard let self else { return event }
      return self.handleShortcutKeyDown(event) ? nil : event
    }
  }

  /// 设置页录入自定义快捷键期间暂停本监听：否则按下目标组合会被监听吞掉
  /// 并直接执行命令，录制永远收不到按键。由 Dart 侧 ShortcutController
  /// 的 capturingAction 变化经 'my_ide/window' 通道下发。
  private var shortcutMonitorSuspended = false

  func setShortcutMonitorSuspended(_ suspended: Bool) {
    shortcutMonitorSuspended = suspended
  }

  /// 返回 true 表示该 keyDown 已被应用快捷键消费（调用方返回 nil 吞键）。
  private func handleShortcutKeyDown(_ event: NSEvent) -> Bool {
    // 录制态一律放行（交给 framework 的录入通道）。
    guard !shortcutMonitorSuspended else { return false }
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    // ⌃Tab / ⌃⇧Tab：标签循环切换（VS Code / Trae 口径）。Tab 键码 48，
    // 必须放在下面的 ⌘ guard 之前——⌃ 组合其余仍放行给系统（⌃⌘F 等）。
    if event.keyCode == 48, flags.contains(.control), !flags.contains(.command) {
      windowChannelForKeyWindow()?.invokeMethod(
        "nativeShortcut",
        arguments: [
          "key": "tab",
          "shift": flags.contains(.shift),
          "alt": false,
        ]
      )
      return true
    }
    // ⌃`：切换底部面板（VS Code toggle terminal 口径）。反引号键码 50，
    // 与 ⌃Tab 同为"仅 ⌃ 修饰"的特殊键，必须在下面 ⌘ guard 之前处理。
    if event.keyCode == 50, flags.contains(.control), !flags.contains(.command) {
      windowChannelForKeyWindow()?.invokeMethod(
        "nativeShortcut",
        arguments: [
          "key": "backquote",
          "shift": flags.contains(.shift),
          "alt": false,
        ]
      )
      return true
    }
    // 只接 ⌘ 系组合；带 control 的（⌃⌘F 全屏等）放行给系统。
    guard flags.contains(.command), !flags.contains(.control) else {
      return false
    }

    /// 系统级保留键：退出/隐藏/最小化/编辑四键与撤销重做，绝不拦截。
    let systemReserved: Set<String> = ["q", "h", "m", "z", "x", "c", "v", "a"]

    let key: String
    if event.keyCode == 36 || event.keyCode == 76 {  // Return / 小键盘 Enter
      key = "enter"
    } else if event.keyCode == 33 || event.keyCode == 30 {  // [ / ]
      // Shift 下 charactersIgnoringModifiers 变 { / }，只能按键码判定；
      // 不带 ⇧ 的 ⌘[ / ⌘] 是编辑器缩进，必须放行（下面 return false）。
      key = event.keyCode == 33 ? "bracketLeft" : "bracketRight"
    } else if event.keyCode == 24 || event.keyCode == 69 {  // = / 小键盘 +
      // ⌘+ 实际按的是 ⇧⌘=，⇧ 已在 flags 里；小键盘 + 键码 69。
      key = "equal"
    } else if event.keyCode == 27 || event.keyCode == 78 {  // - / 小键盘 -
      key = "minus"
    } else if event.keyCode == 43 {  // ，：⌘, 打开设置（VS Code 口径）
      // 此前逗号刻意放行给系统（怕吞系统"偏好设置"菜单项），但本应用没有
      // 该系统菜单项，⌘, 等于按了没反应。IDE 习惯优先，转给 Dart。
      key = "comma"
    } else {
      guard let chars = event.charactersIgnoringModifiers?.lowercased(),
        chars.unicodeScalars.count == 1,
        let scalar = chars.unicodeScalars.first
      else { return false }
      let letter = String(scalar)
      // 只接 ASCII 单字母 a-z 与数字 1-9（数字给 ⌘1…⌘9 切标签）；标点/
      // 空格/中文输入等仍归系统（截图 ⌘⇧3/4/5、⌘, 设置，都不该被吞）。
      guard letter.count == 1,
        let ascii = letter.first, ascii.isASCII,
        ascii.isLetter || ascii.isNumber
      else { return false }
      guard !systemReserved.contains(letter) else { return false }
      key = letter
    }
    // ⌥ 只认 ⌥⌘F（查找条替换态），其余 ⌘⌥ 组合是系统/其它链路的。
    if flags.contains(.option) && key != "f" { return false }
    // ⌘T 显示符号（VS Code / Trae 口径，此前刻意放行给系统等于按了没反应），
    // ⇧⌘T 重开已关闭标签，两种都转给 Dart 判定。
    if (key == "t" && flags.contains(.option)) { return false }
    // ⇧⌘W 保持系统「关闭窗口」语义（⌘W 才关标签），放行。
    if (key == "w" && flags.contains(.shift)) { return false }
    // ⇧⌘[ / ⇧⌘] 才是"上一个/下一个标签"；⌘[ / ⌘] 留给编辑器缩进。
    if (key == "bracketLeft" || key == "bracketRight")
      && !flags.contains(.shift)
    {
      return false
    }

    windowChannelForKeyWindow()?.invokeMethod(
      "nativeShortcut",
      arguments: [
        "key": key,
        "shift": flags.contains(.shift),
        "alt": flags.contains(.option),
      ]
    )
    return true
  }

  /// 兜底强制开启语义/AX 桥接：macOS embedder 默认仅在系统增强 UI（VoiceOver/
  /// 切换控制等）通知后置 semanticsEnabled=YES 才建 AccessibilityBridge；常规
  /// 启动下 bridge 为空，自动化/读屏读不到 Flutter 控件。引擎私有属性不在公开头，
  /// 这里 KVC 兜底置位；选择器不存在则跳过，不崩溃。
  private func forceSemanticsEnabled(_ flutterVC: FlutterViewController) {
    let engine = flutterVC.engine
    let selector = NSSelectorFromString("setSemanticsEnabled:")
    guard engine.responds(to: selector) else { return }
    engine.setValue(true, forKey: "semanticsEnabled")
  }

  /// 「终端」菜单动作：tag 1=新建终端会话，其余=切换终端面板。
  /// 目标通道 = 当前 key/main 窗口（多窗口下命令只进焦点窗口的引擎）。
  @objc func terminalMenuAction(_ sender: NSMenuItem) {
    let command: String
    switch sender.tag {
    case 1: command = "terminalNewSession"
    case 2: command = "consoleToggle"
    default: command = "terminalToggle"
    }
    windowChannelForKeyWindow()?.invokeMethod(
      "menuCommand",
      arguments: ["command": command]
    )
  }

  /// key/main 窗口（兜底首个可见窗口）的 'my_ide/window' 通道：  /// 首窗口通道挂 MainFlutterWindow，新建窗口挂 MainFlutterWindowController
  /// （与 allShutdownChannels 的收集口径一致）。
  private func windowChannelForKeyWindow() -> FlutterMethodChannel? {
    let ordered = [NSApp.keyWindow, NSApp.mainWindow]
      .compactMap { $0 } + NSApp.windows
    for window in ordered {
      if let main = window as? MainFlutterWindow, let ch = main.shutdownChannel {
        return ch
      }
      for controller in windowControllers {
        if let c = controller as? MainFlutterWindowController,
          c.window === window,
          let ch = c.shutdownChannel
        {
          return ch
        }
      }
    }
    return nil
  }

  // 拖到 Dock 图标 / Finder "打开方式"。
  override func application(_ sender: NSApplication, openFile filename: String) -> Bool {
    handleExternalOpen([filename])
    return true
  }

  override func application(_ sender: NSApplication, openFiles filenames: [String]) {
    handleExternalOpen(filenames)
  }

  private func handleExternalOpen(_ paths: [String]) {
    for path in paths {
      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
      else { continue }
      if isDir.boolValue {
        // 目录 = 作为项目打开（保持既有语义：新窗口承接，启动期交给首窗口）。
        if didFinishLaunchingFlag {
          openExternalPath(path)
        } else {
          pendingOpenPaths.append(path)
        }
      } else {
        // 文件 = 临时预览：不新开项目窗口、不锁项目、不受"是否在项目内"影响。
        if didFinishLaunchingFlag {
          openFilePreview(path)
        } else {
          pendingPreviewPaths.append(path)
        }
      }
    }
  }

  /// kAEOpenDocuments 处理：把 event 里的文件/目录逐个交给 handleExternalOpen。
  @objc private func handleOpenDocuments(
    _ event: NSAppleEventDescriptor,
    withReplyEvent reply: NSAppleEventDescriptor
  ) {
    var paths: [String] = []
    if let direct = event.paramDescriptor(forKeyword: AEEventID(0x2D2D_2D2D)) {
      let count = direct.numberOfItems
      if count > 0 {
        for index in 1...count {
          if let item = direct.atIndex(index), let path = Self.path(from: item) {
            paths.append(path)
          }
        }
      } else if let path = Self.path(from: direct) {
        paths.append(path)
      }
    }
    if !paths.isEmpty { handleExternalOpen(paths) }
  }

  /// AppleEvent 里的文件描述符折成 POSIX 路径。
  ///
  /// 实测（macOS 26）`open -a my_ide.app <file>` 送来的是 `'bmrk'`（bookmark）
  /// 描述符，`stringValue` 即 `file:///...`；老系统/别的发送方会给 `'alis'`
  /// （alias），`coerce` 到 `'furl'` 得到的是 HFS 路径（`Macintosh HD:private:tmp:x`），
  /// 必须先按 HFS 口径转回 URL，直接 `URL(string:)` 会因空格返回 nil。
  private static func path(from descriptor: NSAppleEventDescriptor) -> String? {
    if let text = descriptor.stringValue {
      if text.hasPrefix("file://") {
        if let url = URL(string: text), url.isFileURL { return url.path }
      } else if text.hasPrefix("/") {
        return text
      }
    }
    guard let hfs = descriptor.coerce(toDescriptorType: 0x6675_726C)?.stringValue
    else { return nil }
    if hfs.hasPrefix("/") { return hfs }
    // HFS 路径 `卷名:a:b:file` → `/a/b/file`（CFURL 的 HFS 口径在 macOS 上
    // 已标记 unavailable，只能手工折）。
    guard let colon = hfs.firstIndex(of: ":") else { return nil }
    let rest = hfs[hfs.index(after: colon)...]
    return "/" + rest.replacingOccurrences(of: ":", with: "/")
  }

  /// 文件临时预览：优先交给当前 key 窗口（不改项目根，只加一个预览标签）；
  /// 没有可用窗口时才开一个空窗口承接。
  private func openFilePreview(_ path: String) {
    if let channel = windowChannelForKeyWindow() {
      channel.invokeMethod("openPreviewFile", arguments: ["path": path])
      NSApp.activate(ignoringOtherApps: true)
      NSApp.keyWindow?.makeKeyAndOrderFront(nil)
      return
    }
    openNewWindow(openPath: nil)
    // 新窗口刚创建时 Dart 通道还没挂好：先存到窗口上，由窗口在通道就绪后取走。
    if let main = NSApp.windows.compactMap({ $0 as? MainFlutterWindow }).last {
      main.pendingPreviewFile = path
      main.notifyWindowReadyForPendingPath()
    }
  }

  /// 目录直接作为工作区打开（Dart 侧按工作区组织）。
  private func openExternalPath(_ path: String) {
    guard let target = workspacePath(for: path) else { return }
    openNewWindow(openPath: target)
  }

  /// 把用户给的路径折算成工作区目录（文件取上级目录）；不存在返回 nil。
  private func workspacePath(for path: String) -> String? {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
    return isDir.boolValue ? path : (path as NSString).deletingLastPathComponent
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  /// 关掉 AppKit 的窗口状态恢复（Saved Application State）。
  ///
  /// 窗口尺寸/位置由我们自己的机制管理（`my_ide.windowSize` 记忆 +
  /// 「默认全屏打开」），系统的恢复只会在启动后把 frame 顶掉，甚至在
  /// 启动期额外恢复出一个空窗口——本轮"每次弹出两个 my_ide"排查中，
  /// 统一日志里就有 `Restoring windows … hasPersistentStateToRestore=1`。
  /// 两者叠在一起时，用户看到的就是"一个空窗口 + 一个项目窗口"。
  func applicationShouldSaveSecureApplicationState(_ app: NSApplication) -> Bool {
    return false
  }

  func applicationShouldRestoreSecureApplicationState(_ app: NSApplication) -> Bool {
    return false
  }

  /// 退出流程中（applicationShouldTerminate 已挂起等 Dart 清理）标记：
  /// 防窗口关闭链路的 terminateIfNoVisibleWindow 再入 NSApp.terminate。
  private var isTerminating = false

  /// 收集所有存活引擎的 my_ide/window 通道（首窗口挂窗口对象，新建窗口挂 Controller）。
  private var allShutdownChannels: [FlutterMethodChannel] {
    var channels: [FlutterMethodChannel] = []
    for window in NSApp.windows {
      if let w = window as? MainFlutterWindow, let ch = w.shutdownChannel {
        channels.append(ch)
      }
    }
    for controller in windowControllers {
      if let c = controller as? MainFlutterWindowController,
         let ch = c.shutdownChannel {
        channels.append(ch)
      }
    }
    return channels
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // 退出记忆：Cmd+Q / Dock 右键退出时统一按内容区尺寸落盘（同 windowWillClose）。
    // 「默认全屏打开」撑满过的窗口跳过（见 rememberWindowSize）。
    for window in NSApp.windows {
      MainFlutterWindow.rememberWindowSize(window)
    }
    // 与关窗（windowWillClose）同口径：先让 Dart 同步清理（快杀手机远控
    // 隧道——cloudflared 独立进程组不随进程退出终止），全部回执或 0.5s
    // 超时后再 reply 放行终止。此前直接 .terminateNow，killTunnelSync
    // 来不及跑，右键图标退出后隧道残留在后台（安全红线 4.7）。
    if isTerminating { return .terminateNow }
    isTerminating = true
    let channels = allShutdownChannels
    if channels.isEmpty {
      return .terminateNow
    }
    var finished = false
    let finish: () -> Void = {
      guard !finished else { return }
      finished = true
      NSApp.reply(toApplicationShouldTerminate: true)
    }
    // 0.5s 兜底：任一引擎回执丢失（已拆毁/卡死）时退出也不能被卡住。
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { finish() }
    var remaining = channels.count
    for channel in channels {
      channel.invokeMethod("prepareEngineShutdown", arguments: nil) { _ in
        DispatchQueue.main.async {
          remaining -= 1
          if remaining <= 0 { finish() }
        }
      }
    }
    return .terminateLater
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  /// Window 菜单 -> 新建窗口（各系统通用的原生多窗口入口）。
  @IBAction func newWindow(_ sender: Any?) {
    openNewWindow(openPath: nil)
  }

  /// Dock 图标右键菜单 -> 新建窗口：像其他多窗口应用一样一键直达，
  /// 不必先聚焦应用再进 Window 菜单。复用同一条 openNewWindow 链路
  /// （同进程新 NSWindow + 独立 Flutter Engine，空窗口由用户自行选项目）。
  override func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
    let menu = NSMenu()
    let item = NSMenuItem(
      title: "新建窗口",
      action: #selector(newWindow(_:)),
      keyEquivalent: ""
    )
    item.target = self
    menu.addItem(item)
    return menu
  }

  /// Dart 侧通过 MethodChannel 调用；openPath 由新窗口 Dart 经通道拉取直达。
  func openNewWindow(openPath: String?) {
    let controller = MainFlutterWindowController.create(openPath: openPath)
    // 新窗口相对当前主窗口错峰偏移，避免完全重叠。
    if let current = NSApp.mainWindow ?? NSApp.keyWindow {
      var frame = current.frame
      frame.origin.x += 36
      frame.origin.y -= 36
      controller.window?.setFrame(frame, display: true)
    }
    windowControllers.append(controller)
    // makeKey 由 Controller 在内容挂上后执行，保证 Dock/菜单可切换。
    controller.showWindow(self)
  }

  /// 窗口关闭后释放引用；最后一个窗口关闭时按原逻辑退出应用。
  func windowControllerDidClose(_ controller: NSWindowController) {
    windowControllers.removeAll { $0 === controller }
  }
}

extension AppDelegate: NSWindowDelegate {
  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    // 退出记忆：记录内容区尺寸（不含标题栏），下次启动恢复并夹紧到屏幕可视区域。
    // 「默认全屏打开」撑满过的窗口跳过（见 rememberWindowSize）。
    MainFlutterWindow.rememberWindowSize(window)
    // 主动释放 Dart 侧窗口资源（WorkspaceController.dispose 会释放项目锁）。
    // 关窗前先给 Dart 0.3s 清理窗口期（prepareEngineShutdown 通道回调：
    // 同步快杀手机远控隧道——cloudflared 独立进程组不随引擎退出而终止）；
    // 回执或超时后才 shutDownEngine，再走"无可见窗口则退出"判定。
    // 旧代码直接 shutDownEngine：Dart 的 dispose/detached 来不及跑，
    // 隧道进程残留在后台（安全红线 4.7）。
    if let controller = windowControllers
        .first(where: { $0.window === window }) as? MainFlutterWindowController {
      // 新建窗口：通道挂在 Controller 上（showWindow 注册）。
      controller.shutdownAfterDartCleanup { [weak self] in
        self?.terminateIfNoVisibleWindow()
      }
    } else if let mainWindow = window as? MainFlutterWindow {
      // 首窗口：通道挂在窗口对象上（awakeFromNib 注册）。
      mainWindow.shutdownAfterDartCleanup { [weak self] in
        self?.terminateIfNoVisibleWindow()
      }
    } else if let flutterVC = window.contentViewController as? FlutterViewController {
      // 兜底（通道未建立，如极端时序）：保持旧行为直接拆引擎。
      flutterVC.engine.shutDownEngine()
      terminateIfNoVisibleWindow()
    }
    windowControllers.removeAll { $0.window === window }
    // 所有窗口（含 xib 首窗口）都是 isReleasedWhenClosed=false，
    // 关闭后窗口对象仍残留在 NSApp.windows，系统会认为“还有窗口”，
    // applicationShouldTerminateAfterLastWindowClosed 因此不会被触发，
    // 表现为“没有窗口但 Dock 里进程还在”。下一 runloop 检查可见/最小化窗口，
    // 为空则主动退出；windowWillClose 时窗口还没真正关掉，所以必须 async。
    DispatchQueue.main.async {
      self.terminateIfNoVisibleWindow()
    }
  }

  /// 无可见/最小化窗口时主动退出（幂等；关窗前清理完成后也会调用一次）。
  /// 退出流程（isTerminating）中跳过：隧道已在 applicationShouldTerminate
  /// 的清理窗口期同步杀掉，且再入 NSApp.terminate 会与挂起的终止竞争。
  private func terminateIfNoVisibleWindow() {
    if isTerminating { return }
    let alive = NSApp.windows.contains { $0.isVisible || $0.isMiniaturized }
    if !alive {
      NSApp.terminate(nil)
    }
  }
}
