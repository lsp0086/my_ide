# my_ide 项目约定（给 AI Agent）

Flutter 3.38.6 桌面 AI IDE。本文件每轮会被注入系统提示（超 8K 截断），只写**必须遵守、写了会直接导致返工**的约定。

## 1. 测试：必须分文件串行，禁止一次跑全部

**一次 `flutter test` 跑全部测试必然超时/卡死**（本项目 test/ 下上百个文件，含 Agent 长轮次、并发、真实 IO 用例）。任何时候都不允许这么跑。

```bash
# 正确：一次只跑一个文件，串行；输出落日志，用 tail/grep 看结果
cd /Users/mir002/liuyang/my_ide
flutter test test/<单个文件>_test.dart > /tmp/ft_<关键字>.log 2>&1
tail -5 /tmp/ft_<关键字>.log | tr '\r' '\n' | tail -6
```

- 一次调用只跑**一个**测试文件；批量时逐个串行，跑完一个再跑下一个，或用 `bash scripts/test_serial.sh [文件...]`（独立进程+日志）。
- 别用 `flutter test test/`、别用 `flutter test`（无参数）、别把多个文件塞进同一条命令。
- 长任务放后台跑（`run_in_background`），再用 `tail`/`grep` 读日志，不要前台死等。
- 先跑与改动直接相关的文件；全量复核只能按"分批清单"逐个过。
- `test/flutter_test_config.dart` 统一隔离 path_provider 临时目录并逐用例清空 SharedPreferences；偏好只能 clear 当前单例，不要逐用例替换 platform/resetStatic，避免 `setUpAll` 初始化的长生命周期 SettingsStore 持有旧实例。不要为纯 Dart 测试全局初始化 `TestWidgetsFlutterBinding`，否则本地 HttpServer 会被 Flutter 测试 HTTP mock 统一返回 400。

## 2. 测试卡死/无输出时的恢复

`flutter test` 并发会卡在 `build/test_cache`（进程 0% CPU，永不结束）：

```bash
pkill -9 -f "flutter_tools.snapshot test"
pkill -9 -f frontend_server_aot
pkill -9 -f flutter_tester
rm -rf build/test_cache
```

然后回到单文件串行。另：文件名必须带 `_test` 后缀，否则会显示 `Does not exist` 且 `+0 -1`。

## 3. 改完必须过的门禁

```bash
export PATH=/Users/mir002/liuyang/flutter_3.38.6/bin:/opt/homebrew/opt/ruby/bin:/opt/homebrew/lib/ruby/gems/3.4.0/bin:$PATH
flutter analyze --no-pub     # 必须 "No issues found!"
```

测试断言过期时，**迁移到新实现口径**，不要放宽断言或删用例来让它变绿。

## 4. 构建与真机验证

```bash
flutter build macos --debug
rm -rf /Applications/my_ide.app
ditto build/macos/Build/Products/Debug/my_ide.app /Applications/my_ide.app
bash -c 'source scripts/macos_sign_identity.sh; my_ide_sign_framework /Applications/my_ide.app; my_ide_sign_app /Applications/my_ide.app'
rm -rf /Users/mir002/liuyang/my_ide/.my_ide   # 每次编译后删，冷启动重测
open -a /Applications/my_ide.app --args /Users/mir002/liuyang/my_ide
```

- 缺 `/opt/homebrew/opt/ruby/bin` 会报 CocoaPods not installed。
- UI / AX / 自动化 / 审批 / 排队类改动必须真机验证（computer-use），不能只靠 analyze 或静态推断。
- bundle id `com.example.myIde`；Preferences 域同名，供应商配置存 `flutter.aiProviders`。

## 4.5 版本号：唯一来源 + 三处对齐

- 未发布版本号就是 `pubspec.yaml` 的 `version:`（当前 `1.0.9+8`），不要自己另起新版本号。
- 对外自报版本（MCP `clientInfo`、UA、握手等）只能取 `lib/app_version.dart` 的 `kAppVersion`/`kAppBuildNumber`，**禁止在源码里写死 `'1.0.x'`**。
- 每轮收尾三处必须一致：`pubspec.yaml`、`lib/app_version.dart`、`README.md` 最新版本段；`test/app_version_sync_test.dart` 会扫源码字面量并与 pubspec 比对，不同步直接红。

## 5. 轮次与任务清单

- 一条用户消息 = 一轮；**本轮提出的 A/B/C 问题必须在这一轮全部解决**，不许拆到后续轮次。
- 每轮开始先读 `my_ide_readme/任务清单.md`：有未完成项 = 上一轮未完成，先承接再做新的。
- 工作项必须落到 `my_ide_readme/任务清单.md`（`# 任务清单` 段），不要只留在对话里；拍板不做的写进 `## 不做项`，避免下轮又当缺口。
- 已完成轮次收尾时，`# 任务清单` 段内的执行记录、验证过程、收尾总结和历史待办全部清空，只保留 `# 任务清单` 标题；不要自作主张保留“本轮已完成”。仍未完成、需要下轮承接的条目除外。`# 迭代规则`、`# 执行流程`、`# 最终检查项` 和独立的 `## 不做项` 不得删除。
- 轮次定义与执行流程见 `my_ide_readme/AI流程.md`。

## 6. 改文件的安全约定

- 改写 Markdown / 源码前先 `Read` 确认锚点；禁止 `split('# 任务清单')` 之类粗暴切片（曾截断文档丢 90 行）。
- 不删除、不移动用户自己的文件；只覆盖自己产出的文件。
- 审批闸门口径：「全部允许」默认关、开启时提示风险相当于完全访问，开启后不得再有任何 my_ide 侧阻拦；auto 档仍按白名单/链式/参数风险判断。
