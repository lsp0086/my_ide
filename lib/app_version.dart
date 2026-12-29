/// 应用对外声明的版本号（唯一来源）。
///
/// 为什么要这个常量：此前 MCP 的 `clientInfo.version` 在
/// `lib/mcp/mcp_client_setup.dart` 里硬编码 `'1.0.8'`，pubspec 已经走到
/// `1.0.9+8` 后它就永远停在旧值——对外自报的版本和实际构建不一致，而且
/// 没人发现。现在所有对外声明版本都从这里取，并由
/// `test/app_version_sync_test.dart` 守卫「常量 == pubspec version」，
/// 以后改 pubspec 忘了同步这里会直接测试失败。
library;

/// 语义版本（pubspec `version: X.Y.Z+N` 的 X.Y.Z）。
const String kAppVersion = '1.0.9';

/// 构建号（pubspec 的 `+N`），仅用于诊断/展示，不参与语义版本比较。
const int kAppBuildNumber = 8;
