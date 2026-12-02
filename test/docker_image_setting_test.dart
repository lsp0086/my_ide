import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 规则1 #16：Docker 沙箱镜像设置化——此前仅 DOCKER_IMAGE 环境变量可配，
/// 设置 UI 无入口。本测试覆盖 store 层持久化语义；解析优先级
/// （设置 > env > 内置默认）由 workspace_fs.dockerWrap 读侧保证
/// （源码口径断言同文件末尾）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await SettingsStore.init();
  });

  test('dockerImage：trim 后为空即 null，写读一致', () async {
    expect(SettingsStore.instance.dockerImage, isNull);
    await SettingsStore.instance.setDockerImage('ubuntu:24.04');
    expect(SettingsStore.instance.dockerImage, 'ubuntu:24.04');
    await SettingsStore.instance.setDockerImage('   ');
    expect(SettingsStore.instance.dockerImage, isNull,
        reason: '全空白按未配置处理（读侧回落 env/默认）');
    await SettingsStore.instance.setDockerImage(' debian:12 ');
    expect(SettingsStore.instance.dockerImage, 'debian:12', reason: '持久化前 trim');
  });

  test('dockerWrap 读侧优先级：设置 > DOCKER_IMAGE 环境变量', () {
    final src = File('lib/fs/workspace_fs.dart').readAsStringSync();
    final settingIdx = src.indexOf('SettingsStore.maybeInstance?.dockerImage');
    final envIdx = src.indexOf("Platform.environment['DOCKER_IMAGE']");
    expect(settingIdx, greaterThan(-1), reason: '读侧须先问设置');
    expect(settingIdx, lessThan(envIdx),
        reason: '设置优先于 DOCKER_IMAGE 环境变量');
  });
}