// B2：AI 行内补全（FIM 小模型，OpenAI 兼容 /v1/completions，默认关闭）。
// 校验标准（对标 Continue Autocomplete）：
// a) FIM 模板拼接纯函数（qwen/codestarp/none 三口径）；
// b) 输入停顿 300ms 才发起请求，300ms 内连续输入只发 1 次（防抖+在途取消）；
// c) 未启用（默认关）时零请求；
// d) 响应解析 choices[0].text → 首行、≤200 字符；
// e) ghost 建议 Tab 接受插入编辑器缓冲。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:my_ide/ai/fim_completion_service.dart';
import 'package:my_ide/settings/settings_store.dart';
import 'package:my_ide/theme/app_colors.dart';
import 'package:my_ide/theme/theme_controller.dart';
import 'package:my_ide/ui/code_editor.dart';
import 'package:my_ide/ui/inline_ghost_text.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 记录型假 HTTP 客户端：返回固定 OpenAI completions JSON，记录请求。
class _FakeFimHttpClient extends http.BaseClient {
  _FakeFimHttpClient(this.body);

  final String body;
  final List<http.Request> requests = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request is http.Request) requests.add(request);
    return http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      200,
      headers: const {'content-type': 'application/json'},
    );
  }
}

const _fimResponse = '{"choices":[{"text":"  return a + b;\\n"}]}';
const _code = 'int add(int a, int b) {\n  return a + b;\n}\n';

/// 初始化 SettingsStore：enabled=true 写入 ai.autocomplete.* 三键
///（模板默认 qwen 不写，校验读侧默认值）；enabled=false 保持全默认。
Future<void> initSettings({required bool fimEnabled}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    if (fimEnabled) ...<String, Object>{
      'ai.autocomplete.enabled': true,
      'ai.autocomplete.endpoint': 'http://127.0.0.1:11434',
      'ai.autocomplete.model': 'qwen2.5-coder:1.5b',
    },
  });
  await SettingsStore.init();
}

/// 临时目录与文件写入是真实 IO：widget 测试体（FakeAsync）内必须经
/// runAsync 执行，否则 await 永不完成。
Future<(Directory, File)> _makeFile(WidgetTester tester) async {
  final dir = await tester.runAsync(
    () => Directory.systemTemp.createTemp('b2_fim_'),
  );
  final f = File('${dir!.path}/a.dart');
  await tester.runAsync(() async {
    await f.create(recursive: true);
    await f.writeAsString(_code, flush: true);
  });
  return (dir, f);
}

/// 真实磁盘 IO 需在 runAsync 内完成；不用 pumpAndSettle（编辑器光标闪烁
/// 动画会永不 settle），轮询到条件满足。
Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  int maxMs = 5000,
}) async {
  var waited = 0;
  while (waited < maxMs) {
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    waited += 50;
    await tester.pump();
    if (condition()) return;
  }
  fail('等待条件超时');
}

Future<CodeEditorPaneState> pumpLoadedEditor(
  WidgetTester tester,
  File file,
  FimCompletionService fim,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildIdeTheme(Brightness.dark),
      home: ThemeScope(
        controller: ThemeController(),
        child: Scaffold(
          body: CodeEditorPane(path: file.path, fimCompletions: fim),
        ),
      ),
    ),
  );
  final pane = find.byType(CodeEditorPane);
  await pumpUntil(
    tester,
    () =>
        tester.stateList<CodeEditorPaneState>(pane).isNotEmpty &&
        !tester.state<CodeEditorPaneState>(pane).isDirty &&
        tester
                .state<CodeEditorPaneState>(pane)
                .controllerForTest
                .codeLines
                .length >=
            3,
  );
  return tester.state<CodeEditorPaneState>(pane);
}

/// 测试收尾：失焦摘除光标闪烁周期 Timer，并让延迟 Timer 触发完毕。
Future<void> settleEditor(WidgetTester tester) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('B2 FIM 模板拼接纯函数', () {
    test('qwen（默认）：<|fim_prefix|>/<|fim_suffix|>/<|fim_middle|> 包夹', () {
      expect(
        FimCompletionService.fimPromptForTest(
          prefix: 'int add() {',
          suffix: '\n}',
          model: 'qwen2.5-coder:1.5b',
          fimTemplate: 'qwen',
        ),
        '<|fim_prefix|>int add() {<|fim_suffix|>\n}<|fim_middle|>',
      );
    });

    test('codestarp：StarCoder 系 <fim_prefix>/<fim_suffix>/<fim_middle>', () {
      expect(
        FimCompletionService.fimPromptForTest(
          prefix: 'P',
          suffix: 'S',
          model: 'qwen2.5-coder:1.5b',
          fimTemplate: 'codestarp',
        ),
        '<fim_prefix>P<fim_suffix>S<fim_middle>',
      );
    });

    test('none：不套分隔标记，prefix+suffix 原样拼接交端点自行处理', () {
      expect(
        FimCompletionService.fimPromptForTest(
          prefix: 'P',
          suffix: 'S',
          model: 'qwen2.5-coder:1.5b',
          fimTemplate: 'none',
        ),
        'PS',
      );
    });

    test('空模板（历史口径）按模型名启发回退，未知模型走 qwen 风格', () {
      expect(
        FimCompletionService.fimPromptForTest(
          prefix: 'P',
          suffix: 'S',
          model: 'unknown-model',
        ),
        '<|fim_prefix|>P<|fim_suffix|>S<|fim_middle|>',
      );
    });
  });

  group('B2 响应解析', () {
    test('多行建议保留：至多 8 行、单行 ≤300、总量 ≤1200 rune', () {
      final body = jsonEncode({
        'choices': [
          {'text': '${'a' * 300}\nsecond line\nthird'},
        ],
      });
      final out = FimCompletionService.parseSuggestionForTest(body);
      // 旧口径（首行+200 截断）已升级为多行：三行全保留，首行 300 字符
      // 恰在单行上限内。
      expect(out, '${'a' * 300}\nsecond line\nthird');
    });

    test('超过 8 行的建议截断到 8 行；尾部空行剔除', () {
      final body = jsonEncode({
        'choices': [
          {'text': 'l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n\n\n'},
        ],
      });
      final out = FimCompletionService.parseSuggestionForTest(body);
      expect(out, 'l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8');
    });

    test('chat 端点 message.content 多行保留；行首缩进保留', () {
      final body = jsonEncode({
        'choices': [
          {
            'message': {'content': '  keep indent\nbar'},
          },
        ],
      });
      expect(
        FimCompletionService.parseSuggestionForTest(body),
        '  keep indent\nbar',
      );
    });

    test('首部空行剔除；全空白响应返回空串', () {
      final body = jsonEncode({
        'choices': [
          {'text': '\n\n  real line'},
        ],
      });
      expect(FimCompletionService.parseSuggestionForTest(body), '  real line');
      final blank = jsonEncode({
        'choices': [
          {'text': '   \n  \n'},
        ],
      });
      expect(FimCompletionService.parseSuggestionForTest(blank), '');
    });
  });

  group('B2 编辑器 FIM 链路', () {
    testWidgets('输入停顿 300ms 才请求；300ms 内连续输入只发 1 次（防抖）',
        (tester) async {
      await initSettings(fimEnabled: true);
      final fake = _FakeFimHttpClient(_fimResponse);
      final (dir, file) = await _makeFile(tester);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final state = await pumpLoadedEditor(tester, file,
          FimCompletionService(client: fake));
      expect(fake.requests, isEmpty, reason: '加载阶段不应有请求');

      // 光标折叠在 (0,0)，连续三次输入（间隔 <300ms）：每次输入取消旧
      // 防抖重排，只有最后一次停顿到期触发请求。
      state.controllerForTest.replaceSelection('A');
      await tester.pump(const Duration(milliseconds: 100));
      state.controllerForTest.replaceSelection('B');
      await tester.pump(const Duration(milliseconds: 100));
      state.controllerForTest.replaceSelection('C');
      await tester.pump(const Duration(milliseconds: 400));

      expect(fake.requests, hasLength(1));
      final sent = fake.requests.single;
      // 端点归一：裸 11434 补 /v1/completions；prompt 携带 qwen 模板与
      // 最后一次输入后的内容；max_tokens=128。
      expect(sent.url.toString(), contains('/v1/completions'));
      expect(sent.body, contains('<|fim_prefix|>ABC'));
      expect(sent.body, contains('"max_tokens":128'));
      // 建议回包后挂 ghost（"  return a + b;" 首行）。
      await pumpUntil(tester, () => state.hasInlineSuggestionForTest);
      expect(state.hasInlineSuggestionForTest, isTrue);
      await settleEditor(tester);
    });

    testWidgets('未启用（默认关）时零请求', (tester) async {
      await initSettings(fimEnabled: false);
      final fake = _FakeFimHttpClient(_fimResponse);
      final (dir, file) = await _makeFile(tester);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final state = await pumpLoadedEditor(tester, file,
          FimCompletionService(client: fake));
      state.controllerForTest.replaceSelection('A');
      await tester.pump(const Duration(milliseconds: 500));
      state.controllerForTest.replaceSelection('B');
      await tester.pump(const Duration(milliseconds: 500));

      expect(fake.requests, isEmpty);
      expect(state.hasInlineSuggestionForTest, isFalse);
      await settleEditor(tester);
    });

    testWidgets('只开 FIM 开关但端点/模型未填：不误走 chat 补全、零请求', (
      tester,
    ) async {
      // R-FIM-FALLBACK：此前 `_inlineEnabled` 只看 `fimAutocompleteEnabled`
      // 开关，开关开而端点空时 ghost 永远不出（用户观感"补全彻底坏了"）；
      // 现在按 `_fimAutocompleteActive`（开关+端点+模型齐备）判定，开关开
      // 但没配好 → 不算启用，chat 补全开关也关着 → 零请求。
      SharedPreferences.setMockInitialValues(<String, Object>{
        'ai.autocomplete.enabled': true,
      });
      await SettingsStore.init();
      expect(SettingsStore.instance.fimAutocompleteEnabled, isTrue);
      expect(SettingsStore.instance.fimAutocompleteEndpoint ?? '', isEmpty);

      final fake = _FakeFimHttpClient(_fimResponse);
      final (dir, file) = await _makeFile(tester);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final state = await pumpLoadedEditor(tester, file,
          FimCompletionService(client: fake));
      state.controllerForTest.replaceSelection('A');
      await tester.pump(const Duration(milliseconds: 800));

      expect(fake.requests, isEmpty, reason: '未配好端点不应有任何补全请求');
      expect(state.hasInlineSuggestionForTest, isFalse);
      await settleEditor(tester);
    });

    testWidgets('ghost 建议 Tab 接受插入文本', (tester) async {
      await initSettings(fimEnabled: false); // 注入式建议不依赖开关。
      final fake = _FakeFimHttpClient(_fimResponse);
      final (dir, file) = await _makeFile(tester);
      addTearDown(() => dir.delete(recursive: true).catchError((_) => dir));

      final state = await pumpLoadedEditor(tester, file,
          FimCompletionService(client: fake));
      state.focusEditorForTest();
      await tester.pump();
      state.setInlineSuggestionForTest('  return a + b;');
      await tester.pump();
      expect(state.hasInlineSuggestionForTest, isTrue);
      expect(find.byType(InlineGhostText), findsOneWidget);

      final before = state.controllerForTest.text;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();

      expect(state.controllerForTest.text, '  return a + b;$before',
          reason: '光标 (0,0) 处接受：建议文本插入光标处，原文完整保留');
      expect(state.hasInlineSuggestionForTest, isFalse, reason: '接受后建议清空');
      expect(fake.requests, isEmpty, reason: '注入式建议不应触发网络请求');
      await settleEditor(tester);
    });
  });
}
