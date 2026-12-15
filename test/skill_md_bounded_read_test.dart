// C2 回归：SKILL.md 加载有界化——length()>1MB 门禁与 readAsString() 之间
// 存在 await 窗口，修前窗口内文件被外部涨大即全量进内存（门禁只护住读前
// 一刻）。修后改 openRead(0, cap+1) 有界读（与 agent_tools_paths
// ._readBoundedText / 版本库 CheckpointStore.readFileBounded 同款），读入
// 超 1MB 返回 null，按现有 too large 口径跳过（不崩、不加载）。
// 覆盖：①超大 SKILL.md（>1MB）扫描不崩、skill 不注册；
//      ②同目录正常 skill 不受影响（门禁无误杀）；
//      ③源码口径：读点改有界读，超限仍走 too large 跳过分支。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/skills/skill_manager.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('C2 SKILL.md 有界读', () {
    test('超大 SKILL.md（>1MB）扫描不崩、按 too large 跳过不注册', () async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      final root = await Directory.systemTemp.createTemp('skill_bounded_big_');
      addTearDown(() => root.delete(recursive: true));
      final bigDir = Directory(p.join(root.path, 'big-skill'));
      await bigDir.create(recursive: true);
      // frontmatter 合法 + 正文 >1MB：修前 readAsString 全量进内存。
      await File(p.join(bigDir.path, 'SKILL.md')).writeAsString(
        '---\nname: big-skill\ndescription: 超大文件门禁回归\n---\n\n'
        '# 超大正文\n${'x' * (1024 * 1024 + 4096)}\n',
      );
      final mgr = SkillManager.instance;
      await mgr.addExtraGlobalDir(root.path);
      addTearDown(() => mgr.removeExtraGlobalDir(root.path));
      // 扫描过程不得抛错（OOM/未捕获异常即失败）。
      await mgr.refresh();
      expect(mgr.findByName('big-skill'), isNull,
          reason: 'C2：超 1MB 的 SKILL.md 按 too large 跳过，不注册');
      // 同根下的小 skill 仍正常加载（门禁无误杀合法目录）。
      final okDir = Directory(p.join(root.path, 'small-skill'));
      await okDir.create(recursive: true);
      await File(p.join(okDir.path, 'SKILL.md')).writeAsString('''
---
name: small-skill
description: 同根正常 skill
---

# 正常正文
''');
      await mgr.refresh();
      expect(mgr.findByName('small-skill'), isNotNull,
          reason: '有界读不得影响正常 skill 加载');
    });

    test('源码口径：SKILL.md 读点改有界读，超限仍走 too large 跳过', () async {
      final src = await File(
        'lib/skills/skill_manager_scan.dart',
      ).readAsString();
      expect(src.contains('_readSkillBoundedText(file, 1024 * 1024)'), isTrue,
          reason: 'C2：读点必须走有界读入口');
      expect(src.contains('final raw = await file.readAsString();'), isFalse,
          reason: 'C2：不得保留 readAsString() 无上限全量读');
      // 有界读本体：cap+1 逐片 + 超限返 null。
      final helper = src.indexOf('Future<String?> _readSkillBoundedText(');
      expect(helper, greaterThanOrEqualTo(0));
      final helperBody = src.substring(helper);
      expect(helperBody.contains('file.openRead(0, cap + 1)'), isTrue);
      expect(helperBody.contains('if (total > cap) return null;'), isTrue);
      // 超限分支复用既有 too large 口径（不新增跳过语义）。
      final callIdx = src.indexOf('_readSkillBoundedText(file, 1024 * 1024)');
      final after = src.substring(callIdx, callIdx + 400);
      expect(after.contains('Skill too large, skip'), isTrue);
    });
  });
}