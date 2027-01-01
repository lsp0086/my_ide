import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ai/provider_config.dart';
import '../ai/remote_channel.dart' show clipRunes;
import '../diagnostics/app_logger.dart';
import '../fs/workspace_fs.dart' show CommandPolicy;
import 'secret_vault.dart';

/// R17-01（A4-1）providersResolved API 契约——供需要解密真值的消费方
/// （发送链路拉模型/请求头、设置页 Token 回填、WebDAV 备份脱敏）对接：
///
/// - 形态：`Future<List<Map<String, dynamic>>> providersResolved()`，
///   逐条目异步解密 token 与 extraHeaders/mcpHeaders；兼容明文、旧
///   v2/v3/v4 密文与当前 v5 密文（v5 同步 decryptSync 必抛错，只能异步解）。
/// - 失败语义：单条解密失败（坏 key）不抛不跳条——保留该条目原密文值并
///   置 `_secretUnreadable: true`，调用方据此走「沿用盘上原密文」分支，
///   不会把密文抹成空串（同 R5-P1 口径）。
/// - 内存缓存：解密结果按 `_providersJson` 快照键缓存；同一份盘上数据的
///   重复调用直接命缓存，不再逐条跑 AEAD 解密。
/// - 缓存失效时机：任何写盘路径（_saveProvidersLocked / saveProviders /
///   updateModelOption / migrateSecretsToDeviceKey 内部保存体）落盘后立即
///   置空缓存；缓存键同时与 `_providersJson` 比对兜底（外部改 prefs 后
///   源值变化也会自动重算）。缓存只存解密明文，进程退出即消失。
/// - 返回值为深拷贝，调用方 mutate 不影响缓存；嵌套 models/headers 亦为
///   拷贝，可安全改写。
/// - providersRaw（同步 getter）保留不删：解密缓存就绪时优先返回缓存
///   解密真值（同步调用方 ide_shell/code_editor 零改动即拿到 v5 token）；
///   缓存未就绪时命中 v4/v5 密文不再降级空串（E12）——保留原密文并标记
///   `_secretPendingDecrypt: true`，同时 fire-and-forget 预热异步解密缓存；
///   真"坏 key"（同步可判失败）仍按空串+`_secretUnreadable` 降级。
/// R-PROVIDERS-CORRUPT-GUARD：保存被拒绝时抛出，调用方（设置页）需
/// 提示用户而非静默吞掉——否则 UI 以为保存成功，实际数据未动。
class SettingsStoreException implements Exception {
  const SettingsStoreException(this.message);
  final String message;
  @override
  String toString() => 'SettingsStoreException: $message';
}

/// 当前「供应商/模型」选择（activeProviderId/activeModelId）相对供应商表的
/// 引用完整性状态。id 与 enabled 都是明文 JSON 字段，诊断无需解密 token。
enum ActiveSelectionIssue {
  /// 选择有效：供应商存在，且选中的模型 id 存在并启用。
  valid,

  /// 尚未选择供应商（activeProviderId 为空）——正常初始态。
  none,

  /// 选了供应商，但该供应商已从表中删除（悬空外键）。
  providerMissing,

  /// 供应商在，但选中的模型 id 已不存在（模型被删/拉取后下线）。
  modelMissing,

  /// 模型 id 仍在，但被停用（enabled != true）；保留选择，重新启用即恢复。
  modelDisabled,

  /// 供应商在，但未选具体模型（activeModelId 为空）。
  modelUnselected,
}

/// 诊断当前 active 选择相对 [providers]（供应商表 JSON，含 id/models/enabled）
/// 的引用状态。纯函数，不读 prefs、不解密，便于单测。
ActiveSelectionIssue diagnoseActiveSelection(
  List<Map<String, dynamic>> providers,
  String? providerId,
  String? modelId,
) {
  final pid = providerId?.trim() ?? '';
  if (pid.isEmpty) return ActiveSelectionIssue.none;
  Map<String, dynamic>? provider;
  for (final p in providers) {
    if ('${p['id'] ?? ''}' == pid) {
      provider = p;
      break;
    }
  }
  if (provider == null) return ActiveSelectionIssue.providerMissing;
  final mid = modelId?.trim() ?? '';
  if (mid.isEmpty) return ActiveSelectionIssue.modelUnselected;
  final models = provider['models'];
  if (models is! List) return ActiveSelectionIssue.modelMissing;
  Map<String, dynamic>? model;
  for (final m in models.whereType<Map>()) {
    if ('${m['id'] ?? ''}' == mid) {
      model = Map<String, dynamic>.from(m);
      break;
    }
  }
  if (model == null) return ActiveSelectionIssue.modelMissing;
  // 与 AiModelOption.fromJson 同口径：旧数据无 enabled 字段时默认启用，
  // 只有显式 enabled != true 才算停用，避免把旧配置误判成停用。
  final enabled = model.containsKey('enabled')
      ? model['enabled'] == true
      : true;
  if (!enabled) return ActiveSelectionIssue.modelDisabled;
  return ActiveSelectionIssue.valid;
}

/// 写时/启动收敛判据：仅当 active 指向「已不存在」的供应商或模型 id 时才
/// 应清空选择；模型仅被停用（enabled=false）不清，保留用户选择意图。
bool activeSelectionShouldClear(
  List<Map<String, dynamic>> providers,
  String? providerId,
  String? modelId,
) {
  final issue = diagnoseActiveSelection(providers, providerId, modelId);
  return issue == ActiveSelectionIssue.providerMissing ||
      issue == ActiveSelectionIssue.modelMissing;
}

/// 发送/续跑/回退重发被拦时的精确提示文案（与 [diagnoseActiveSelection]
/// 一一对应），替代此前无论「未配置 / 被删除 / 被停用」都同一句的误导提示。
String activeSelectionHintMessage(
  ActiveSelectionIssue issue, {
  required bool hasAnyProvider,
}) {
  switch (issue) {
    case ActiveSelectionIssue.providerMissing:
      return '当前选择的供应商已被删除，请重新选择模型';
    case ActiveSelectionIssue.modelMissing:
      return '当前选择的模型已被删除，请重新选择模型';
    case ActiveSelectionIssue.modelDisabled:
      return '当前模型已停用，请在模型选择中重新勾选启用';
    case ActiveSelectionIssue.modelUnselected:
      return hasAnyProvider ? '请先选择一个模型' : '请先添加供应商并启用模型';
    case ActiveSelectionIssue.none:
      return hasAnyProvider ? '请先选择模型' : '请先添加供应商并启用模型';
    case ActiveSelectionIssue.valid:
      return '';
  }
}

/// 全局设置落盘：主题、高亮、语言、供应商、当前模型。
class SettingsStore extends ChangeNotifier {
  SettingsStore._(this._prefs) {
    _themeMode = _parseTheme(_prefs.getString('themeMode'));
    _highlightStyleId =
        _prefs.getString('highlightStyleId') ?? 'atom-one-light';
    _localeCode = _prefs.getString('localeCode') ?? 'zh';
    _markdownSkinName = _prefs.getString('markdownSkin') ?? 'trae';
    // 供应商配置防丢：磁盘上写空（清空/坏写/换签名后重建）时，只要留底
    // `aiProviders.last` 还在，就自动回滚，避免"配置突然没了要重填"。
    final storedProviders = _prefs.getString('aiProviders') ?? '[]';
    final lastGood = _prefs.getString('aiProviders.last');
    final storedEmpty =
        storedProviders.trim().isEmpty || storedProviders.trim() == '[]';
    final lastGoodUsable =
        lastGood != null &&
        lastGood.trim().isNotEmpty &&
        lastGood.trim() != '[]';
    if (storedEmpty && lastGoodUsable) {
      _providersJson = lastGood;
      _providersRestoredFromBackup = true;
      // 回滚落盘失败不影响本次内存可用（下次启动还有留底）。
      unawaited(
        _prefs
            .setString('aiProviders', lastGood)
            .catchError((Object _) => false),
      );
    } else {
      _providersJson = storedProviders;
    }
    _activeProviderId = _prefs.getString('activeProviderId');
    _activeModelId = _prefs.getString('activeModelId');
    // T38：inline ghost-text 补全开关——默认关（未写入即 false），
    // 用户显式开启后才由编辑器发起补全请求。
    _inlineCompletionEnabled =
        _prefs.getBool('editorInlineCompletion') ?? false;
    // E1：inline 补全独立小模型配置——null/空即"跟随主模型"（回退语义
    // 在 InlineCompletionService 内承接，行为与未引入该配置前完全一致）。
    _inlineCompletionProviderId = _prefs.getString(
      'inlineCompletionProviderId',
    );
    _inlineCompletionModelId = _prefs.getString('inlineCompletionModelId');
    _inlineCompletionApiStyle = _prefs.getString('inlineCompletionApiStyle');
    // B2：FIM 行内补全（本地 FIM 端点，OpenAI 兼容 /v1/completions）——
    // 开关+端点+模型+FIM 模板四键（ai.autocomplete.* 命名空间，Continue
    // Autocomplete 口径），默认关/qwen（未写入即 false/空/qwen）。
    _fimAutocompleteEnabled =
        _prefs.getBool('ai.autocomplete.enabled') ?? false;
    _fimAutocompleteEndpoint = _prefs.getString('ai.autocomplete.endpoint');
    _fimAutocompleteModel = _prefs.getString('ai.autocomplete.model');
    _fimAutocompleteTemplate = _normalizeFimTemplate(
      _prefs.getString('ai.autocomplete.fimTemplate'),
    );
    // H14：语音听写 LLM 清洗开关（默认关）。
    _voiceDictationLlmCleanup =
        _prefs.getBool('voiceDictationLlmCleanup') ?? false;
  }

  static SettingsStore? _instance;
  static SettingsStore get instance => _instance!;
  static SettingsStore? get maybeInstance => _instance;

  static Future<SettingsStore> init() async {
    final prefs = await SharedPreferences.getInstance();
    _instance = SettingsStore._(prefs);
    // 启动先做一次 active 引用自愈：旧版本/跨设备恢复可能留下指向已删
    // 供应商或模型的悬空 active（构造函数已完成 aiProviders.last 回滚，
    // 此时 _providersJson 为最终值）。await 完成再返回，测试可直接断言。
    await _instance!.reconcilePersistedActiveSelectionForStartup();
    // B8：初始化后 fire-and-forget 一次性密钥迁移——明文/旧 v2-v4 密文统一
    // 重加密为当前设备主密钥密文；失败不阻断启动（含密文损坏 rethrow 场景），
    // 仅记日志，等用户在设置页重填。
    unawaited(
      _instance!.migrateSecretsToDeviceKey().catchError((Object e) {
        try {
          AppLogger.instance.warn('settings', '密钥迁移失败（不阻断启动）：$e');
        } catch (_) {}
      }),
    );
    // R17-01（A4-1）：启动即异步入解密缓存——providersRaw 同步 getter
    // 缓存就绪后直接返回解密真值，ide_shell/code_editor 等同步调用方无需
    // 改动即可拿到 v5 token；缓存就绪前保持旧同步兜底行为。
    unawaited(
      _instance!.providersResolved().catchError(
        (Object _) => <Map<String, dynamic>>[],
      ),
    );
    return _instance!;
  }

  final SharedPreferences _prefs;
  late ThemeMode _themeMode;
  late String _highlightStyleId;
  late String _localeCode;
  late String _markdownSkinName;
  late String _providersJson;

  /// 本次启动是否用留底 `aiProviders.last` 回滚了供应商配置（UI 可提示
  /// 「配置已从上次备份恢复」；一次性标志，不落盘）。
  bool _providersRestoredFromBackup = false;
  bool get providersRestoredFromBackup => _providersRestoredFromBackup;
  String? _activeProviderId;
  String? _activeModelId;
  bool _inlineCompletionEnabled = false;
  // E1：inline 补全独立模型——provider/model 未配置（null/空）时补全
  // 服务回退当前会话主模型；apiStyle 可选（null=跟随所选 provider）。
  String? _inlineCompletionProviderId;
  String? _inlineCompletionModelId;
  String? _inlineCompletionApiStyle;
  // B2：FIM 行内补全配置——开关默认关；端点/模型未配置（null/空）时
  // 编辑器静默不发请求。apiKey 走 SecretVault 加密通道（getSecretString）。
  bool _fimAutocompleteEnabled = false;
  String? _fimAutocompleteEndpoint;
  String? _fimAutocompleteModel;
  // B2：FIM 模板（'codestarp'|'qwen'|'none'，默认 'qwen'——本地 Ollama
  // 最常见的 Qwen2.5-Coder 系）。
  String _fimAutocompleteTemplate = 'qwen';
  bool _voiceDictationLlmCleanup = false;

  /// 写锁排队尾（已吞错的 Future）。providers 表为「读-改-写后整表覆写」
  /// 结构，并发入口（saveProviders/updateModelOption/迁移/最近项目）若无
  /// 互斥，读旧值后在 await 间隙交错落盘会互相丢更新（token/密文丢失）。
  Future<void>? _pendingWrite;

  /// R17-01（A4-1）：providersResolved 解密结果内存缓存——key 为解密时的
  /// `_providersJson` 快照；任何写盘路径落盘后置空（见 _saveProvidersLocked），
  /// 键比对兜底防外部改 prefs 后读到陈旧解密值。仅存解密明文，进程级缓存。
  List<Map<String, dynamic>>? _providersResolvedCache;
  String? _providersResolvedCacheKey;

  /// 单飞串行化：后到写排队等前序写完成再执行；同一时刻仅一个写体运行。
  /// 锁内不得再调本方法（死锁），复合写用 _saveProvidersLocked 等无锁内部态。
  Future<T> _serializedWrite<T>(Future<T> Function() action) {
    final prev = _pendingWrite;
    final Future<void> waited = prev == null
        ? Future<void>.value()
        // 前序写失败不阻断后续写。
        : prev.then<void>((_) {}, onError: (Object _) {});
    final next = waited.then((_) => action());
    _pendingWrite = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// D4：设置小字段写盘失败统一收口——调用方多为 unawaited，rethrow
  /// 只会变成 unhandled async error 静默；这里记 warn 日志（有 store 级
  /// 内存字段的由调用方先回滚再走本方法），notifyListeners 由调用方照常
  /// 执行，保持现有调用方行为不变。
  void _logSettingWriteFailure(String what, Object e) {
    try {
      AppLogger.instance.warn('settings', '$what 落盘失败：$e');
    } catch (_) {}
  }

  ThemeMode get themeMode => _themeMode;
  String get highlightStyleId => _highlightStyleId;
  String get localeCode => _localeCode;
  String? get activeProviderId => _activeProviderId;
  String? get activeModelId => _activeModelId;

  /// T38：inline ghost-text 补全开关（默认关；编辑器据此决定是否请求）。
  bool get inlineCompletionEnabled => _inlineCompletionEnabled;
  Future<void> setInlineCompletionEnabled(bool value) async {
    if (_inlineCompletionEnabled == value) return;
    _inlineCompletionEnabled = value;
    // D6-L13：改走 setBool 串行队列——此前直写 _prefs，与 providers 大表
    // 写并发交错即版本错位（崩在中间即撕裂）。
    await setBool('editorInlineCompletion', value);
  }

  /// H14：语音听写 LLM 转写清洗开关（默认关；开启后 whisper 转写结果
  /// 先经当前会话模型清洗成可直接粘贴的规范文本再交调用方）。
  bool get voiceDictationLlmCleanup => _voiceDictationLlmCleanup;
  Future<void> setVoiceDictationLlmCleanup(bool value) async {
    if (_voiceDictationLlmCleanup == value) return;
    _voiceDictationLlmCleanup = value;
    // 同 D6-L13：经 setBool 串行队列落盘，避免与 providers 写并发交错。
    await setBool('voiceDictationLlmCleanup', value);
  }

  // ---------------------------------------------------------------------------
  // E1：inline 补全独立小模型（对标 Continue Autocomplete 的独立模型）。
  // provider/model 置空（null/空白）即"跟随主模型"——补全服务回退当前
  // 会话主模型，行为与未引入该配置前完全一致。写侧统一 D4 口径：走
  // _serializedWrite 串行写，落盘失败回滚内存字段 + warn，notify 照常。
  // ---------------------------------------------------------------------------

  String? get inlineCompletionProviderId => _inlineCompletionProviderId;
  Future<void> setInlineCompletionProviderId(String? value) async {
    final v = _blankToNull(value);
    if (_inlineCompletionProviderId == v) return;
    final prev = _inlineCompletionProviderId;
    _inlineCompletionProviderId = v;
    try {
      await _serializedWrite(() async {
        if (v == null) {
          await _prefs.remove('inlineCompletionProviderId');
        } else {
          await _prefs.setString('inlineCompletionProviderId', v);
        }
      });
    } catch (e) {
      _inlineCompletionProviderId = prev;
      _logSettingWriteFailure('setInlineCompletionProviderId', e);
    }
    notifyListeners();
  }

  String? get inlineCompletionModelId => _inlineCompletionModelId;
  Future<void> setInlineCompletionModelId(String? value) async {
    final v = _blankToNull(value);
    if (_inlineCompletionModelId == v) return;
    final prev = _inlineCompletionModelId;
    _inlineCompletionModelId = v;
    try {
      await _serializedWrite(() async {
        if (v == null) {
          await _prefs.remove('inlineCompletionModelId');
        } else {
          await _prefs.setString('inlineCompletionModelId', v);
        }
      });
    } catch (e) {
      _inlineCompletionModelId = prev;
      _logSettingWriteFailure('setInlineCompletionModelId', e);
    }
    notifyListeners();
  }

  /// 可选 API 协议覆盖（'openaiCompatible'/'openaiResponses'/'anthropic'），
  /// null=跟随所选 provider 自身配置；非白名单值按 null 落盘（防止脏值经
  /// 宽松解析把 anthropic 供应商强行拧成 openaiCompatible）。
  String? get inlineCompletionApiStyle => _inlineCompletionApiStyle;
  Future<void> setInlineCompletionApiStyle(String? value) async {
    final raw = _blankToNull(value);
    const known = {'openaiCompatible', 'openaiResponses', 'anthropic'};
    final v = raw != null && known.contains(raw) ? raw : null;
    if (_inlineCompletionApiStyle == v) return;
    final prev = _inlineCompletionApiStyle;
    _inlineCompletionApiStyle = v;
    try {
      await _serializedWrite(() async {
        if (v == null) {
          await _prefs.remove('inlineCompletionApiStyle');
        } else {
          await _prefs.setString('inlineCompletionApiStyle', v);
        }
      });
    } catch (e) {
      _inlineCompletionApiStyle = prev;
      _logSettingWriteFailure('setInlineCompletionApiStyle', e);
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // B2：FIM 行内补全（本地 FIM 端点）。开关+端点+模型+模板四键
  // （ai.autocomplete.* 命名空间，Continue Autocomplete 口径）挂既有
  // 串行写口径（同 E1）；apiKey 可选，经 setSecretString/getSecretString
  // 加密通道读写（Ollama 本地端点留空即可）。
  // ---------------------------------------------------------------------------

  /// B2：FIM 补全开关（默认关；编辑器据此决定是否请求）。
  bool get fimAutocompleteEnabled => _fimAutocompleteEnabled;
  Future<void> setFimAutocompleteEnabled(bool value) async {
    if (_fimAutocompleteEnabled == value) return;
    _fimAutocompleteEnabled = value;
    await setBool('ai.autocomplete.enabled', value);
  }

  String? get fimAutocompleteEndpoint => _fimAutocompleteEndpoint;
  Future<void> setFimAutocompleteEndpoint(String? value) async {
    final v = _blankToNull(value);
    if (_fimAutocompleteEndpoint == v) return;
    final prev = _fimAutocompleteEndpoint;
    _fimAutocompleteEndpoint = v;
    try {
      await _serializedWrite(() async {
        if (v == null) {
          await _prefs.remove('ai.autocomplete.endpoint');
        } else {
          await _prefs.setString('ai.autocomplete.endpoint', v);
        }
      });
    } catch (e) {
      _fimAutocompleteEndpoint = prev;
      _logSettingWriteFailure('setFimAutocompleteEndpoint', e);
    }
    notifyListeners();
  }

  String? get fimAutocompleteModel => _fimAutocompleteModel;
  Future<void> setFimAutocompleteModel(String? value) async {
    final v = _blankToNull(value);
    if (_fimAutocompleteModel == v) return;
    final prev = _fimAutocompleteModel;
    _fimAutocompleteModel = v;
    try {
      await _serializedWrite(() async {
        if (v == null) {
          await _prefs.remove('ai.autocomplete.model');
        } else {
          await _prefs.setString('ai.autocomplete.model', v);
        }
      });
    } catch (e) {
      _fimAutocompleteModel = prev;
      _logSettingWriteFailure('setFimAutocompleteModel', e);
    }
    notifyListeners();
  }

  /// B2：FIM 模板（'codestarp'|'qwen'|'none'，默认 'qwen'）。
  String get fimAutocompleteTemplate => _fimAutocompleteTemplate;
  Future<void> setFimAutocompleteTemplate(String value) async {
    final v = _normalizeFimTemplate(value);
    if (_fimAutocompleteTemplate == v) return;
    _fimAutocompleteTemplate = v;
    await setString('ai.autocomplete.fimTemplate', v);
  }

  /// B2：FIM 模板合法值归一——非法/空值一律回落 'qwen'（本地 Ollama
  /// 最常见模型族），读侧无需再校验。
  static String _normalizeFimTemplate(String? v) {
    switch (v?.trim()) {
      case 'codestarp':
        return 'codestarp';
      case 'none':
        return 'none';
      default:
        return 'qwen';
    }
  }

  /// B2 测试可见：FIM 模板归一口径（非法值回落 qwen）。
  @visibleForTesting
  static String normalizeFimTemplateForTest(String? v) =>
      _normalizeFimTemplate(v);

  /// B2：FIM 端点可选 apiKey（加密通道；空值显式清除）。
  Future<String?> fimAutocompleteApiKey() async {
    try {
      return await getSecretString('ai.autocomplete.apiKey');
    } catch (_) {
      return null;
    }
  }

  Future<void> setFimAutocompleteApiKey(String value) async {
    final v = value.trim();
    if (v.isEmpty) {
      await removeSecret('ai.autocomplete.apiKey');
      return;
    }
    await setSecretString('ai.autocomplete.apiKey', v);
  }

  /// trim 后为空即 null——"未配置"与"空白串"统一口径，读侧无需双判。
  static String? _blankToNull(String? v) {
    final t = v?.trim() ?? '';
    return t.isEmpty ? null : t;
  }

  List<Map<String, dynamic>> get providersRaw {
    // R17-01（A4-1）：解密缓存就绪时优先返回异步解密真值——同步
    // decryptSync 对 v5 密文必抛错，此前降级空串，发送链路（authHeaders 无
    // Authorization）、设置页 Token 框、inline 补全等同步调用方此前恒拿
    // 空值。缓存键与当前 _providersJson 比对：缓存未就绪/已失效时走下方
    // 同步兜底——E12：命中 v4/v5（异步可解）密文保留原密文+待就绪标记
    // 并预热缓存，不再把可解 token 抹成空串。
    final cached = _providersResolvedCache;
    if (cached != null && _providersResolvedCacheKey == _providersJson) {
      // 返回深拷贝：同步调用方 mutate 不污染缓存（同 providersResolved 口径）。
      return _copyProviderMaps(cached);
    }
    try {
      final list = jsonDecode(_providersJson) as List;
      final out = <Map<String, dynamic>>[];
      // E12：本轮是否命中过"需异步解密"的密文（v4/v5）——命中即触发一次
      // 异步解密缓存预热，缓存就绪后同步调用方即可拿到解密真值。
      var pendingAsync = false;
      for (final e in list.whereType<Map>()) {
        final m = Map<String, dynamic>.from(e);
        // R5-P1：坏key保留条目不丢配置——此前单条decryptSync抛错即continue跳条，
        // 设置页改他条后saveProviders全量覆写致原加密token永久丢失。
        // 现逐字段降级为空并标记，落盘时按id回填原密文。
        var unreadable = false;
        if (m['token'] is String && (m['token'] as String).isNotEmpty) {
          final stored = m['token'] as String;
          try {
            m['token'] = SecretVault.decryptSync(stored);
          } on SecretVaultException {
            if (SecretVault.needsAsyncDecrypt(stored)) {
              // E12：v4/v5 密文（异步可解）不再降级空串——保留原密文
              //（落盘时 enc: 前缀跳过重加密，数据无损）并标记待就绪；
              // 此前空串降级会让启动早期首轮请求丢 Authorization。
              m['token'] = stored;
              m['_secretPendingDecrypt'] = true;
              pendingAsync = true;
            } else {
              m['token'] = '';
              unreadable = true;
            }
          }
        }
        for (final hKey in ['extraHeaders', 'mcpHeaders']) {
          final headers = m[hKey];
          if (headers is Map) {
            final decoded = <String, String>{};
            headers.forEach((k, v) {
              try {
                decoded['$k'] = SecretVault.decryptSync('$v');
              } on SecretVaultException {
                final stored = '$v';
                if (SecretVault.needsAsyncDecrypt(stored)) {
                  // E12：头部同 token 口径——异步可解密文保留原值+待就绪标记。
                  decoded['$k'] = stored;
                  m['_secretPendingDecrypt'] = true;
                  pendingAsync = true;
                } else {
                  decoded['$k'] = '';
                  unreadable = true;
                }
              }
            });
            m[hKey] = decoded;
          }
        }
        if (unreadable) m['_secretUnreadable'] = true;
        out.add(m);
      }
      if (pendingAsync) _warmProvidersResolvedCache();
      return out;
    } catch (e) {
      if (e is SecretVaultException) rethrow;
      return [];
    }
  }

  /// E12：fire-and-forget 预热异步解密缓存——providersRaw 命中 v4/v5 密文
  /// 且缓存未就绪时触发一次 providersResolved()，完成后缓存命中、后续
  /// 同步调用直接返回解密真值（`_secretPendingDecrypt` 标记随之消失）。
  void _warmProvidersResolvedCache() {
    unawaited(
      providersResolved().catchError((Object _) => <Map<String, dynamic>>[]),
    );
  }

  static ThemeMode _parseTheme(String? v) {
    if (v == 'dark') return ThemeMode.dark;
    return ThemeMode.light;
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    if (_themeMode == mode) return;
    final prev = _themeMode;
    _themeMode = mode;
    // R11-9-A 小字段同样进串行队列：此前直写_prefs，与providers大表写无序，
    // 进程崩在中间即主题与provider版本错位。下同。
    // D4：落盘失败回滚内存字段再记 warn——此前 _serializedWrite 抛错时
    // notifyListeners 不执行、字段不回滚，UI 状态与盘上值永久分叉。
    try {
      await _serializedWrite(
        () => _prefs.setString(
          'themeMode',
          mode == ThemeMode.dark ? 'dark' : 'light',
        ),
      );
    } catch (e) {
      _themeMode = prev;
      _logSettingWriteFailure('setThemeMode', e);
    }
    notifyListeners();
  }

  Future<void> setHighlightStyleId(String id) async {
    if (_highlightStyleId == id) return;
    final prev = _highlightStyleId;
    _highlightStyleId = id;
    // D4：落盘失败回滚内存字段（同 setThemeMode 口径）。
    try {
      await _serializedWrite(() => _prefs.setString('highlightStyleId', id));
    } catch (e) {
      _highlightStyleId = prev;
      _logSettingWriteFailure('setHighlightStyleId', e);
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Markdown 视觉皮肤（chat_code_block.dart appMarkdownStyleSheet 的 skin 维度）
  // ---------------------------------------------------------------------------
  // 存裸字符串而不是枚举，避免 settings 层反向依赖 ui 层（枚举在
  // lib/ui/markdown_skin.dart，fromName 找不到未知值回落 trae）。
  String get markdownSkinName => _markdownSkinName;

  Future<void> setMarkdownSkinName(String name) async {
    if (_markdownSkinName == name) return;
    final prev = _markdownSkinName;
    _markdownSkinName = name;
    try {
      await _serializedWrite(() => _prefs.setString('markdownSkin', name));
    } catch (e) {
      _markdownSkinName = prev;
      _logSettingWriteFailure('setMarkdownSkinName', e);
    }
    notifyListeners();
  }

  Future<void> setLocaleCode(String code) async {
    // R6：仅收 supported 白名单（AppStrings.supported 同值，此处用字面量
    // 避免 settings→i18n 导入环）——毒 locale 此前直接落盘静默切换。
    const supported = ['zh', 'en'];
    final safe = supported.contains(code) ? code : 'en';
    if (_localeCode == safe) return;
    final prev = _localeCode;
    _localeCode = safe;
    // D4：落盘失败回滚内存字段（同 setThemeMode 口径）。
    try {
      await _serializedWrite(() => _prefs.setString('localeCode', safe));
    } catch (e) {
      _localeCode = prev;
      _logSettingWriteFailure('setLocaleCode', e);
    }
    notifyListeners();
  }

  /// [notify] 默认 false：编辑 Token/URL 时不要刷整棵设置树，
  /// 否则输入框状态会被冲掉，拉模型时变成「无 Authorization」。
  /// [confirmReplace] 默认 false：D6-M8 显式确认整表替换——跨设备恢复
  /// （B 机恢复 A 备份）场景允许新表不含盘上全部 id；默认 fail-closed
  /// 抛 [SettingsStoreException]（防 prefs 损坏→误判全删→覆写丢钥）。
  /// [removedIds] 本次**主动删除**的供应商 id（设置页删条目时传入）：
  /// 守卫只拦「没解释的丢失」，不能把用户点删除当成配置损坏——
  /// 否则删一个供应商就会撞「疑似损坏，拒绝覆写」，永远删不掉。
  Future<void> saveProviders(
    List<Map<String, dynamic>> providers, {
    bool notify = false,
    bool confirmReplace = false,
    Set<String> removedIds = const <String>{},
  }) {
    // R5-P1落盘回填 + 写锁：全表读-改-写必须串行，与 updateModelOption 等
    // 并发时经 _serializedWrite 排队，不再整表覆写互相丢更新。
    return _serializedWrite(
      () => _saveProvidersLocked(providers, notify, confirmReplace, removedIds),
    );
  }

  /// saveProviders 无锁执行体：仅限已持有写锁的复合写内部调用，
  /// 对外入口一律走 [saveProviders]。
  Future<void> _saveProvidersLocked(
    List<Map<String, dynamic>> providers,
    bool notify,
    bool confirmReplace,
    Set<String> removedIds,
  ) async {
    // R-PROVIDERS-CORRUPT-GUARD：prefs 值损坏时 providersRaw 吞错返回 []，
    // UI 据此渲染空列表后保存任何改动 = 全表覆写为 '[]'，全部密文
    // token/headers 永久丢失。仅当新表非空、且新集合未能覆盖盘上全部
    // id 时拒绝覆写（防"损坏→误判全删→覆写丢钥"）。
    // 正常新增/删除/编辑场景新表覆盖盘上 id 集合，不受影响。
    List<String> diskIds = const [];
    try {
      final diskList = jsonDecode(_providersJson);
      if (diskList is List) {
        diskIds = [
          for (final e in diskList.whereType<Map>()) '${e['id'] ?? ''}',
        ];
      }
    } catch (_) {
      // 盘上值本身不可解析：非空新表视为有意替换允许，空表一律拒绝。
      if (providers.isEmpty) {
        throw const SettingsStoreException('供应商配置已损坏，拒绝空表覆写；请先修复配置或手动重新添加');
      }
    }
    if (providers.isNotEmpty || diskIds.isNotEmpty) {
      final newIds = {for (final e in providers) '${e['id'] ?? ''}'};
      final missing = diskIds.where(
        (id) =>
            id.isNotEmpty &&
            !newIds.contains(id) &&
            // 主动删除过的 id 不算"疑似损坏丢失"。
            !removedIds.contains(id),
      );
      // D6-M8：confirmReplace=true 时守卫放行（调用方已显式确认整表
      // 替换，如 WebDAV 跨设备恢复合并本地新增后调）；默认仍抛错防误删。
      if (missing.isNotEmpty && !confirmReplace) {
        throw SettingsStoreException('供应商配置疑似损坏，拒绝覆写（$missing 将丢失）；请重新加载后重试');
      }
    }
    // R5-P1落盘回填：内存条带_secretUnreadable且token/头为空即沿用盘上原密文，
    // 设置页改他条不再把坏key的加密token覆写丢失。
    Map<String, Map<String, dynamic>> diskById = const {};
    try {
      final diskList = jsonDecode(_providersJson) as List;
      diskById = {
        for (final e in diskList.whereType<Map>())
          '${(e)['id'] ?? ''}': Map<String, dynamic>.from(e),
      };
    } catch (_) {}
    final encoded = <Map<String, dynamic>>[];
    for (final e in providers) {
      final m = Map<String, dynamic>.from(e);
      final wasUnreadable = m.remove('_secretUnreadable') == true;
      final disk = diskById['${m['id'] ?? ''}'];
      if (m['token'] is String && (m['token'] as String).isNotEmpty) {
        final token = m['token'] as String;
        // R17-01（A4-1）：已带 enc: 前缀的密文不再重加密——WebDAV 恢复
        // redacted 分支回填盘上原密文/坏 key 条目 resolved 保留原密文回传时，
        // 二次加密会让 token 永久不可解。用户明文 token 不会以 enc: 开头。
        m['token'] = token.startsWith(SecretVault.prefix)
            ? token
            : await SecretVault.encrypt(token);
      } else if (wasUnreadable && disk?['token'] is String) {
        m['token'] = disk!['token'];
      }
      for (final hKey in ['extraHeaders', 'mcpHeaders']) {
        final headers = m[hKey];
        if (headers is! Map) continue;
        final diskMap = disk?[hKey] is Map
            ? Map.from(disk![hKey] as Map)
            : const {};
        final encodedHeaders = <String, String>{};
        for (final entry in headers.entries) {
          final v = '${entry.value}';
          if (v.isEmpty && wasUnreadable && diskMap['${entry.key}'] != null) {
            // 坏key条空值回填原密文（已是enc:串不再重加密）。
            encodedHeaders['${entry.key}'] = '${diskMap['${entry.key}']}';
          } else if (v.isEmpty) {
            encodedHeaders['${entry.key}'] = '';
          } else if (v.startsWith(SecretVault.prefix)) {
            // R17-01（A4-1）：已是 enc: 密文不回传重加密——同 token 口径，
            // restore redacted 分支回填本地原密文/坏 key 条目原值防双加密。
            encodedHeaders['${entry.key}'] = v;
          } else {
            encodedHeaders['${entry.key}'] = await SecretVault.encrypt(v);
          }
        }
        m[hKey] = encodedHeaders;
      }
      encoded.add(m);
    }
    _providersJson = jsonEncode(encoded);
    // 写空之前先留底上一版非空配置：清空/迁移/坏写把列表写成 `[]` 是
    // "配置丢失"的唯一直接原因，留底后下次启动可自动回滚。
    if (encoded.isEmpty) {
      final prev = _prefs.getString('aiProviders') ?? '[]';
      if (prev.trim().isNotEmpty && prev.trim() != '[]') {
        try {
          await _prefs.setString('aiProviders.last', prev);
        } catch (_) {}
      }
    } else {
      try {
        await _prefs.setString('aiProviders.last', _providersJson);
      } catch (_) {}
    }
    await _prefs.setString('aiProviders', _providersJson);
    // 写后在同一写锁内收敛 active 引用：本次整表覆写可能删除了当前选中的
    // 供应商/模型（设置页删除、WebDAV 跨设备恢复、迁移），不清会留下悬空
    // active，导致发送/续跑/远控解析全部静默失败。仅删 id 才清，停用不清。
    await _reconcileActiveSelectionAfterProvidersWrite(encoded);
    // R17-01（A4-1）：落盘后解密缓存即失效——后续 providersResolved 必须
    // 按新盘上数据重算，不能把旧明文token再喂给发送/备份链路。
    _invalidateProvidersResolvedCache();
    // R17-01（A4-1）：保存后立即异步入缓存——保存链路（设置页 _persist、
    // 迁移、updateModelOption）写完后同步调用方（providersRaw）就能拿到
    // 新密文的解密真值，无需等下一次异步解析调用。
    unawaited(
      providersResolved().catchError((Object _) => <Map<String, dynamic>>[]),
    );
    if (notify) notifyListeners();
  }

  String? getString(String key) {
    final v = _prefs.getString(key);
    if (key == 'webdav.password' && v != null && v.isNotEmpty) {
      // 同步路径仅供 UI 同步上下文（如 webdav 面板回填输入框）做迁移读取：
      // 明文/v2/v3 旧密文可同步解；v5 密文需异步，抛错降级。
      // 备份/自动备份链路必须走异步 getSecretString（见 WebDavConfig.fromStore）。
      // N6：降级返回 null——此前返回 '' 伪装"用户设为空"，'' 既是
      // "用户显式空"又是"未知"，新调用方判"未配置"即误跳过。现 v5 同步读
      // 不出返回 null（未知），UI 回填空串效果不变；写侧 setString 空密码
      // 跳过落盘，真密文不被覆盖。
      try {
        return SecretVault.decryptSync(v);
      } on SecretVaultException {
        return null;
      }
    }
    return v;
  }

  int? getInt(String key) => _prefs.getInt(key);
  bool? getBool(String key) => _prefs.getBool(key);

  /// R2-05：double/字符串双读——UI若调setDouble写限额，getString读不到致熔断分叉。
  /// SharedPreferences的typed getter类型不符抛异常，此处经containsKey+双分支取。
  double dayCostLimitSync() {
    try {
      const key = 'agentDayCostLimit';
      if (!_prefs.containsKey(key)) return 0;
      try {
        final d = _prefs.getDouble(key);
        if (d != null) return d;
      } catch (_) {}
      final s = _prefs.getString(key);
      if (s == null || s.trim().isEmpty) return 0;
      return double.tryParse(s.trim()) ?? 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> setBool(String key, bool value) async {
    // R2串行收敛：单键写同样进队列——SharedPreferences写先同步改内存再异步落盘
    // （https://docs.flutter.dev/cookbook/persistence/key-value），与providers
    // 大表写并发交错即崩在中间版本错位。现小字段同进_serializedWrite。
    // D4：落盘失败记 warn 不再静默（无 store 级内存字段可回滚，
    // shared_preferences 内存缓存已先行更新；吞错保持调用方行为）。
    try {
      await _serializedWrite(() => _prefs.setBool(key, value));
    } catch (e) {
      _logSettingWriteFailure('setBool($key)', e);
    }
    notifyListeners();
  }

  /// 无 jsconfig/tsconfig 时，是否对 JS 开启 checkJs（VS Code implicitProjectConfig）。
  bool get jsImplicitCheckJs =>
      _prefs.getBool('lsp.js.implicitCheckJs') ?? true;

  Future<void> setJsImplicitCheckJs(bool value) =>
      setBool('lsp.js.implicitCheckJs', value);

  /// 是否允许「打开文件时」自动探测本机语言服务器（which / 登录 shell /
  /// flutter 兜底，都会起子进程）。
  ///
  /// 默认 false：不进设置页就不去扫本机——用户此前只是打开一个 .dart，
  /// 后台就连跑 `which dart`、`zsh -ilc`（会执行 ~/.zshrc，顺带吐一串
  /// rc 报错）和 `flutter --version`，最后在问题面板压一条启动失败诊断。
  /// 关掉后：只有设置里显式填了命令、或应用目录已下载了语言包才启动；
  /// 想用本机已装的服务器，去设置页点「检测」并在此开关打开。
  bool get lspAutoDetectLocal => _prefs.getBool('lsp.autoDetectLocal') ?? false;

  Future<void> setLspAutoDetectLocal(bool value) =>
      setBool('lsp.autoDetectLocal', value);

  /// 语言包下载同意：null=未询问，true=允许，false=拒绝。
  bool? languagePackConsent(String serverId) {
    final key = 'lsp.pack.consent.$serverId';
    if (!_prefs.containsKey(key)) return null;
    return _prefs.getBool(key);
  }

  Future<void> setLanguagePackConsent(String serverId, bool? value) async {
    final key = 'lsp.pack.consent.$serverId';
    // R2串行收敛：与setBool同口径进队列。
    await _serializedWrite(() async {
      if (value == null) {
        await _prefs.remove(key);
      } else {
        await _prefs.setBool(key, value);
      }
    });
    notifyListeners();
  }

  /// 最近打开的项目目录（最多 12 条，新的在前）。
  List<String> get recentProjects {
    try {
      final raw = _prefs.getString('recentProjects') ?? '[]';
      final list = jsonDecode(raw) as List;
      return list.map((e) => '$e').where((e) => e.isNotEmpty).toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> addRecentProject(String path) async {
    final normalized = path.trim();
    if (normalized.isEmpty) return;
    // 读-改-写纳入写锁：并发添加不互相丢条目。
    await _serializedWrite(() async {
      final list = recentProjects.where((e) => e != normalized).toList();
      list.insert(0, normalized);
      while (list.length > 12) {
        list.removeLast();
      }
      await _prefs.setString('recentProjects', jsonEncode(list));
    });
    notifyListeners();
  }

  Future<void> removeRecentProject(String path) async {
    // 读-改-写纳入写锁：与 addRecentProject 并发不互相丢条目。
    await _serializedWrite(() async {
      final list = recentProjects.where((e) => e != path).toList();
      await _prefs.setString('recentProjects', jsonEncode(list));
    });
    notifyListeners();
  }

  Future<String?> getSecretString(String key) async {
    final v = _prefs.getString(key);
    if (v == null || v.isEmpty) return v;
    // C1：读侧一次性迁移——读到非加密前缀明文（历史 setString 直写残留）
    // 时重加密回写后返回明文；fire-and-forget 不阻塞读路径。回写后盘上已
    // 是 enc: 密文，后续读走解密分支，天然不循环；写前复检最新值仍是同一段
    // 明文且未带前缀，防与并发写交错覆写。
    if (!v.startsWith(SecretVault.prefix)) {
      unawaited(
        _serializedWrite(() async {
          final latest = _prefs.getString(key);
          if (latest == null || latest.isEmpty) return;
          if (latest.startsWith(SecretVault.prefix)) return;
          if (latest != v) return;
          await _prefs.setString(key, await SecretVault.encrypt(v));
        }).catchError((Object _) {}),
      );
      return v;
    }
    return SecretVault.decrypt(v);
  }

  Future<List<Map<String, dynamic>>> providersDecrypted() async {
    // R7-P1：单坏不崩整列——此前单条await抛SecretVaultException即rethrow，
    // 迁移中断且webdav段不同步。现单条保留原密文+标记后继续。
    final decoded = <Map<String, dynamic>>[];
    try {
      final list = jsonDecode(_providersJson) as List;
      for (final e in list.whereType<Map>()) {
        final m = Map<String, dynamic>.from(e);
        var unreadable = false;
        if (m['token'] is String && (m['token'] as String).isNotEmpty) {
          try {
            m['token'] = await SecretVault.decrypt(m['token'] as String);
          } catch (_) {
            unreadable = true;
          }
        }
        for (final hKey in ['extraHeaders', 'mcpHeaders']) {
          final headers = m[hKey];
          if (headers is Map) {
            final out = <String, String>{};
            for (final entry in headers.entries) {
              try {
                out['${entry.key}'] = await SecretVault.decrypt(
                  '${entry.value}',
                );
              } catch (_) {
                out['${entry.key}'] = '${entry.value}';
                unreadable = true;
              }
            }
            m[hKey] = out;
          }
        }
        if (unreadable) m['_secretUnreadable'] = true;
        decoded.add(m);
      }
    } catch (e) {
      if (e is SecretVaultException) rethrow;
    }
    return decoded;
  }

  /// R17-01（A4-1）：providersDecrypted 的带缓存版本——语义与
  /// [providersDecrypted] 完全一致（逐条目异步解密、坏 key 保留原密文+
  /// `_secretUnreadable` 标记不跳条），额外加进程级内存缓存：
  /// - 命中条件：缓存非空且缓存键 == 当前 `_providersJson`（盘上数据未变）。
  /// - 失效时机：`_saveProvidersLocked` 落盘后立即置空（保存/写盘路径）；
  ///   键比对兜底覆盖 prefs 被外部写入的场景。
  /// - 返回深拷贝：调用方改写 entries/嵌套 models/headers 不污染缓存。
  /// 契约详见文件头注释；发送链路/设置页/WebDAV 备份都应优先走本方法，
  /// 同步 providersRaw 对 v5 必降级空串（authHeaders 丢 Authorization、
  /// 备份脱敏失效、本地密文被空串覆写）。
  Future<List<Map<String, dynamic>>> providersResolved() async {
    final cached = _providersResolvedCache;
    if (cached != null && _providersResolvedCacheKey == _providersJson) {
      return _copyProviderMaps(cached);
    }
    // E3：以发起时的 _providersJson 快照为回填键——await providersDecrypted()
    // 期间并发 _saveProvidersLocked 可换新 _providersJson 并清缓存；若 await
    // 后才读键回填，慢调用会以「新键」回填「旧解密结果」（A 供应商 token
    // 被当 B 供应商配置发出）。键不一致即丢弃本次结果有限次重算。
    for (var attempt = 0; attempt < 3; attempt++) {
      final snapshotKey = _providersJson;
      final resolved = await providersDecrypted();
      if (_providersJson != snapshotKey) continue;
      _providersResolvedCache = _copyProviderMaps(resolved);
      _providersResolvedCacheKey = snapshotKey;
      return _copyProviderMaps(resolved);
    }
    // 有限次都被并发写入踏空：返回最新一次解密结果（数据始终来自当前
    // providersDecrypted，正确性不受影响），只是不再回填缓存。
    return providersDecrypted();
  }

  /// R17-01（A4-1）：provider map 列表深拷贝——外层 list/map 及嵌套
  /// models/extraHeaders/mcpHeaders 均拷贝，防调用方 mutate 缓存。
  static List<Map<String, dynamic>> _copyProviderMaps(
    List<Map<String, dynamic>> src,
  ) {
    Map<String, dynamic> copyEntry(Map<String, dynamic> m) {
      final out = Map<String, dynamic>.from(m);
      final models = out['models'];
      if (models is List) {
        out['models'] = [
          for (final e in models.whereType<Map>()) Map<String, dynamic>.from(e),
        ];
      }
      for (final hKey in ['extraHeaders', 'mcpHeaders']) {
        final headers = out[hKey];
        if (headers is Map) {
          out[hKey] = {
            for (final e in headers.entries) '${e.key}': '${e.value}',
          };
        }
      }
      return out;
    }

    return [for (final m in src) copyEntry(m)];
  }

  /// R17-01（A4-1）：写盘后立即使解密缓存失效——保存/迁移/updateModelOption
  /// 等所有经 _saveProvidersLocked 的路径统一在此置空（键比对兜底双保险）。
  void _invalidateProvidersResolvedCache() {
    _providersResolvedCache = null;
    _providersResolvedCacheKey = null;
  }

  /// R17-01（A4-1）测试钩子：清空解密缓存，复位到"缓存未就绪"状态，
  /// 供回归测试确定性地验证 providersRaw 的同步兜底路径（v5 降级空串），
  /// 不依赖后台预热时序。
  @visibleForTesting
  void clearProvidersResolvedCacheForTest() {
    _invalidateProvidersResolvedCache();
  }

  Future<void> migrateSecretsToDeviceKey() async {
    // 先读后写：providersDecrypted 兼容明文/旧密文，saveProviders 统一
    // 用当前钥匙串主密钥重加密；钥匙串可用时顺手删遗留 device.key。
    // E7：幂等改为真语义——providers 全部条目与 webdav.password 均已为
    // 当前 v5（设备主密钥）密文时跳过解密+重加密+整表写盘（nonce 随机
    // 重加密只会让密文漂移，徒增写放大与prefs写风险）；v2-v4/明文仍迁移。
    await _serializedWrite(() async {
      if (await _providersNeedSecretMigration()) {
        final providers = await providersDecrypted();
        if (providers.isNotEmpty) {
          // 迁移属读-改-写复合操作：confirmReplace=false（新表覆盖盘上
          // 全部 id，非有意全量替换场景不走损坏守卫确认）。
          await _saveProvidersLocked(providers, false, false, const <String>{});
        }
      }
      final webdav = _prefs.getString('webdav.password');
      if (webdav != null &&
          webdav.isNotEmpty &&
          !SecretVault.isCurrentVersionCiphertext(webdav)) {
        try {
          final plain = await SecretVault.decrypt(webdav);
          await _prefs.setString(
            'webdav.password',
            await SecretVault.encrypt(plain),
          );
        } on SecretVaultException {
          // 损坏密文不静默覆盖，交由调用方提示用户重填。
          rethrow;
        }
      }
    });
  }

  /// E7：providers 表是否仍含未升级到 v5 的密钥材料（明文/v2-v4 密文）——
  /// false 表示全部条目已是当前设备主密钥密文，迁移整体跳过不再重写。
  Future<bool> _providersNeedSecretMigration() async {
    try {
      final list = jsonDecode(_providersJson) as List;
      for (final e in list.whereType<Map>()) {
        final m = Map<String, dynamic>.from(e);
        final token = m['token'];
        if (token is String &&
            token.isNotEmpty &&
            !SecretVault.isCurrentVersionCiphertext(token)) {
          return true;
        }
        for (final hKey in ['extraHeaders', 'mcpHeaders']) {
          final headers = m[hKey];
          if (headers is! Map) continue;
          for (final v in headers.values) {
            final s = '$v';
            if (s.isNotEmpty && !SecretVault.isCurrentVersionCiphertext(s)) {
              return true;
            }
          }
        }
      }
      return false;
    } catch (_) {
      // 盘上值不可解析：保守走原迁移流程（providersDecrypted 的
      // 异常通道承接，不在本判定里吞掉真实损坏）。
      return true;
    }
  }

  /// C1：通用密钥写入通道——非空 value 经 SecretVault 加密后走串行写队列
  /// 落盘（与 webdav.password 加密特判同通道；setString 的 webdav.password
  /// 特判已迁移为委托本方法）。空值不落盘，防空串覆盖真密文（同 R3-A1
  /// 口径），显式清除走 [removeSecret]。
  Future<void> setSecretString(String key, String value) async {
    if (value.isEmpty) return;
    // R8-2：加密是 await 异步，间隙与 removeSecret 并发交错即删除
    // 复活（get/remove/set 窗口）——加密写同进串行队列。
    await _serializedWrite(() async {
      final v = await SecretVault.encrypt(value);
      await _prefs.setString(key, v);
    });
    // R4-GAP02：设置变更审计行——密钥值只记已变更不记原文。
    try {
      AppLogger.instance.audit('settings.set', {
        'key': key,
        'value': '<redacted>',
      });
    } catch (_) {}
    notifyListeners();
  }

  Future<void> setString(String key, String value) async {
    // C1：webdav.password 加密特判迁移为委托 setSecretString 统一通道
    //（空密码不落盘的 R3-A1 语义在 setSecretString 内保持，行为不变）。
    // 第6轮-F9：特判升级为命名空间模式路由——凡键名命中
    // password/secret/token/apikey 的设置一律走加密通道。此前仅
    // webdav.password 一个硬编码键：新增密钥类设置若直接用 setString
    // 即明文落盘（契约脆弱面）。既有密钥键（ai.autocomplete.apiKey /
    // remote.*.appSecret/clientSecret 等）的读取侧均已走 getSecretString，
    // 路由后读口径不变。
    if (key == 'webdav.password' ||
        RegExp(
          r'password|secret|token|apikey',
          caseSensitive: false,
        ).hasMatch(key)) {
      await setSecretString(key, value);
      return;
    }
    // R2串行收敛：非密码setString同样进队列，防大小表版本错位。
    // D4：落盘失败不得冒泡——setInt/setBool/setThemeMode 等均已 try/catch
    // + warn，唯 setString 裸 await：磁盘故障时异常直达全部 UI 调用点且
    // 中断后续（audit/notifyListeners 不执行）。同口径兜底：记 warn 后
    // 照常审计与通知，UI 内存态继续生效。
    try {
      await _serializedWrite(() => _prefs.setString(key, value));
    } catch (e) {
      _logSettingWriteFailure('setString($key)', e);
    }
    // R4-GAP02：设置变更审计行——值先脱敏（secret/密码/token 只记已变更），
    // 改设置即记一行 jq 可解析审计，与 hooks 审批同追溯通道。
    try {
      final lower = key.toLowerCase();
      final sensitive =
          lower.contains('password') ||
          lower.contains('secret') ||
          lower.contains('token') ||
          lower.contains('key');
      // R-AUDIT-BYTEONLY：结构化/超长值只记体积——此前按 key 名判敏感，
      // mcpServers 等 JSON 键不含敏感词即整份原文进审计行（服务器
      // command/args/url、enc: 密文 env/headers），泄露内网结构与
      // 命令结构且持续膨胀日志。
      final isStructured =
          lower.contains('servers') ||
          lower.contains('config') ||
          lower.contains('json') ||
          value.trimLeft().startsWith('[') ||
          value.trimLeft().startsWith('{');
      AppLogger.instance.audit('settings.set', {
        'key': key,
        'value': (sensitive || isStructured)
            ? '<${value.length} bytes>'
            : value,
      });
    } catch (_) {}
    notifyListeners();
  }

  Future<void> setInt(String key, int value) async {
    // R2串行收敛：与setBool同口径进队列。
    // D4：落盘失败记 warn 不再静默（同 setBool 口径）。
    try {
      await _serializedWrite(() => _prefs.setInt(key, value));
    } catch (e) {
      _logSettingWriteFailure('setInt($key)', e);
    }
    notifyListeners();
  }

  /// D10：多键合并单写体——setString 每键独立排队，复合状态（如 skills
  /// disabledIds+explicitEnabledIds 两键同变）两次写之间崩溃/失败即半状态。
  /// 批量版一个写体内连续落盘，同生共死。
  Future<void> setStrings(Map<String, String> entries) async {
    await _serializedWrite(() async {
      for (final e in entries.entries) {
        await _prefs.setString(e.key, e.value);
      }
    });
    notifyListeners();
  }

  /// 轮次1：显式清除密钥——setString 空串跳过落盘（防 v5 密文同步读回 ''
  /// 时面板用空串覆盖真密码），导致已存密码永远无法清除。显式删除走本方法
  ///（webdav 面板清除入口），审计行同通道。
  Future<void> removeSecret(String key) async {
    // R8-2续：删除同样进串行——与密码加密写同一队列，不再复活。
    await _serializedWrite(() async {
      await _prefs.remove(key);
    });
    try {
      AppLogger.instance.audit('settings.remove', {'key': key});
    } catch (_) {}
    notifyListeners();
  }

  /// 轮次1：密钥是否存在原始密文——v5 密文同步解密失败时 getString 返回
  /// null，面板据此区分"未设置"与"密文损坏"并提示重填。
  bool hasEncryptedRaw(String key) {
    final raw = _prefs.getString(key);
    // E19：密文前缀统一引用 SecretVault.prefix——原硬编码字面量与
    // SecretVault 双份定义，改前缀即静默分叉。
    return raw != null && raw.startsWith(SecretVault.prefix);
  }

  /// 编辑器缩放百分比（默认 100，钳 80~200，步进 10）。
  ///
  /// ⌘+ / ⌘- 步进、⌘0 复位都写这里；渲染侧按 percent/100 对编辑器面板做
  /// 整体缩放（VS Code/Trae 的 zoomLevel 口径——整块等比放大，度量口径不变，
  /// 光标/波浪线/ghost 不会错位）。
  int get editorZoomPercent {
    try {
      return (_prefs.getInt('editorZoomPercent') ?? 100).clamp(80, 200);
    } catch (_) {
      return 100;
    }
  }

  Future<void> setEditorZoomPercent(int percent) =>
      setInt('editorZoomPercent', percent.clamp(80, 200));

  /// B3-8：SKILL.md 解析严格模式开关（默认关=宽松）——严格模式下不符合
  /// agentskills 规范的 skill（name 含非法字符/连目录名不一致、description
  /// 超 1024、compatibility 超 500）直接拒载而非告警放行。
  bool get skillsStrictParse => _prefs.getBool('skills.strictParse') ?? false;

  Future<void> setSkillsStrictParse(bool value) async {
    await _serializedWrite(() => _prefs.setBool('skills.strictParse', value));
    notifyListeners();
  }

  /// B1-1：编辑后自动 lint 开关（默认关）——Agent write/edit/apply_patch
  /// 成功后，写后自检提醒点名 [agentLintCommand]，指示模型用 run_command
  /// 执行并自愈（命令仍走现行命令审批/自动批准链，不旁路执行）。
  /// 读取侧钳制：prefs 存了非布尔坏值（getBool 抛类型错）按默认关处理。
  bool get agentAutoLint {
    try {
      return _prefs.getBool('agentAutoLint') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// G-R2-13：只读类工具审批超时策略开关（默认 false=超时拒绝）。
  /// true 时仅只读类审批（approval_gate 只读 kind 白名单）超时后放行；
  /// 写类/命令类不受本开关影响，恒超时拒绝。
  bool get approvalTimeoutContinue {
    try {
      return _prefs.getBool('approvalTimeoutContinue') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setApprovalTimeoutContinue(bool value) =>
      setBool('approvalTimeoutContinue', value);

  /// F6：MCP sampling/createMessage 开关（默认关）。关=server 请求模型采样时
  /// 结构化拒绝（-32603"未启用"）；开=经当前模型通道一次有界补全转发。
  bool get mcpSamplingEnabled {
    try {
      return _prefs.getBool('mcpSamplingEnabled') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setMcpSamplingEnabled(bool value) =>
      setBool('mcpSamplingEnabled', value);

  /// B18：审批/提问超时时长（秒，默认 300）——命令类审批用户可能要先查
  /// 资料再放行，恒 5 分钟即拒太短。钳 60~3600。
  int get approvalTimeoutSeconds {
    try {
      return (_prefs.getInt('approvalTimeoutSeconds') ?? 300).clamp(60, 3600);
    } catch (_) {
      return 300;
    }
  }

  Future<void> setApprovalTimeoutSeconds(int value) async {
    final clamped = value.clamp(60, 3600);
    await _serializedWrite(
      () => _prefs.setInt('approvalTimeoutSeconds', clamped),
    );
    notifyListeners();
  }

  Future<void> setAgentAutoLint(bool value) async {
    // R2串行收敛：与setBool同口径进队列。
    await _serializedWrite(() => _prefs.setBool('agentAutoLint', value));
    notifyListeners();
  }

  /// B1-1：lint 命令（默认按项目类型给建议值；可为空=关闭自动 lint）。
  /// 未配置（键不存在）返回建议命令；显式存入空串则停用（trim 后为空即停用）；
  /// 坏值（非字符串类型使 getString 抛类型错）回落建议值。
  String get agentLintCommand {
    try {
      final v = _prefs.getString('agentLintCommand');
      if (v == null) return 'flutter analyze --no-fatal-infos';
      return v.trim();
    } catch (_) {
      return 'flutter analyze --no-fatal-infos';
    }
  }

  /// 命令字符串钳制：trim + 长度上限 400——纯空白按空（停用）处理，
  /// 超长截断防臃肿命令进系统提示。
  Future<void> setAgentLintCommand(String value) async {
    final cmd = value.trim();
    // D17：截断改按 rune——substring 按 UTF-16 码元切，emoji/扩展区字符
    // 落边界即被拦腰切成代理对乱码（clipRunes 与全库统一口径）。
    final clamped = cmd.runes.length > 400 ? clipRunes(cmd, 400) : cmd;
    await _serializedWrite(() => _prefs.setString('agentLintCommand', clamped));
    notifyListeners();
  }

  /// B1-1：编辑后自动 test 开关（默认关）——与 lint 同口径，点名
  /// [agentTestCommand] 由模型经 run_command 执行并自愈。
  bool get agentAutoTest {
    try {
      return _prefs.getBool('agentAutoTest') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setAgentAutoTest(bool value) async {
    await _serializedWrite(() => _prefs.setBool('agentAutoTest', value));
    notifyListeners();
  }

  /// B1-1：测试命令（默认 'flutter test'，可为空=关闭自动 test）。
  /// 钳制口径同 [agentLintCommand]。
  String get agentTestCommand {
    try {
      final v = _prefs.getString('agentTestCommand');
      if (v == null) return 'flutter test';
      return v.trim();
    } catch (_) {
      return 'flutter test';
    }
  }

  Future<void> setAgentTestCommand(String value) async {
    final cmd = value.trim();
    // D17：同 setAgentLintCommand——按 rune 截断防代理对劈裂。
    final clamped = cmd.runes.length > 400 ? clipRunes(cmd, 400) : cmd;
    await _serializedWrite(() => _prefs.setString('agentTestCommand', clamped));
    notifyListeners();
  }

  /// B1：写后自动校验闭环的自动重试上限（次，1-5，默认 2）——连续
  /// 失败达上限即转人工（停止自动重试），防模型与校验命令互相空转。
  int get agentLintMaxRetries {
    try {
      final v = _prefs.getInt('agentLintMaxRetries') ?? 2;
      return v.clamp(1, 5);
    } catch (_) {
      return 2;
    }
  }

  Future<void> setAgentLintMaxRetries(int value) async {
    final clamped = value.clamp(1, 5);
    await _serializedWrite(() => _prefs.setInt('agentLintMaxRetries', clamped));
    notifyListeners();
  }

  /// B1：Watch 模式开关（键 `agent.watchMode`，默认关）——监视工作区
  /// 文件内的 AI!/AI? 注释触发入会话（Aider watch-files 口径）。用户
  /// 显式开启（防误触发）。
  bool get agentWatchMode {
    try {
      return _prefs.getBool('agent.watchMode') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setAgentWatchMode(bool value) async {
    await _serializedWrite(() => _prefs.setBool('agent.watchMode', value));
    notifyListeners();
  }

  /// 子 Agent 总开关（默认开）：关掉后主循环 schema 不再供给 spawn_subagent，
  /// 执行侧同时早拒。Runner 每轮从 prefs 读，无需重启。
  Future<void> setSubagentEnabled(bool value) async {
    await _serializedWrite(() => _prefs.setBool('agentSubagentEnabled', value));
    notifyListeners();
  }

  /// 子 Agent 写权限（默认开 = 跟随父级）：关掉即强制只读（mode 降 research）。
  Future<void> setSubagentWriteAllowed(bool value) async {
    await _serializedWrite(
      () => _prefs.setBool('agentSubagentWriteAllowed', value),
    );
    notifyListeners();
  }

  /// B3：LLM 风险评分动态确认开关（默认关，成本控制）——auto 直放前
  /// 轻量 LLM 风险分析（OpenHands security analyzer 口径），低风险放行/
  /// 高风险强制人工；评分器不可用（无 Key/超时/失败）fail-closed 转人工。
  bool get agentLlmRiskScoring {
    try {
      return _prefs.getBool('agentLlmRiskScoring') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setAgentLlmRiskScoring(bool value) async {
    await _serializedWrite(() => _prefs.setBool('agentLlmRiskScoring', value));
    notifyListeners();
  }

  /// 仅对"静态模糊"命令做 LLM 后台分类（默认关，成本控制）：规则层兜底
  /// 放行、既非只读白名单也非明确高危的命令，auto 直放前交 LLM 判一次类型；
  /// 判为高危/不可用 fail-closed 转人工，判为只读放行。与全量评分开关
  /// agentLlmRiskScoring 相互独立。
  bool get agentLlmScoringUncertain {
    try {
      return _prefs.getBool('agentLlmScoringUncertain') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setAgentLlmScoringUncertain(bool value) async {
    await _serializedWrite(
      () => _prefs.setBool('agentLlmScoringUncertain', value),
    );
    notifyListeners();
  }

  /// D4：auto-approve 总开关（composer 旁，Cmd/Ctrl+Alt+A）。默认开——
  /// 保持本仓“除删除文件外写操作/命令默认 auto”的既有口径；用户显式关闭
  /// 后，审批门禁把所有 auto 档写/副作用操作降回人工确认
  /// （ApprovalGate.shouldProceed）。直接读 prefs（与 agentLlmRiskScoring
  /// 同范式）：setBool 先同步更新内存缓存再落盘并 notifyListeners，gate
  /// 同步读与 UI 监听均拿到新值。
  bool get autoApproveEnabled {
    try {
      return _prefs.getBool('autoApproveEnabled') ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<void> setAutoApproveEnabled(bool value) async {
    if (autoApproveEnabled == value) return;
    await setBool('autoApproveEnabled', value);
  }

  /// 全部允许（绕过审批）总闸：开启后 ApprovalGate.shouldProceed 一律
  /// 直放，不再弹窗、不再走档位/复核策略。默认关（高危旁路，读取异常
  /// fail-closed 到 false）。与 autoApproveEnabled 相互独立：旁路开启时
  /// 档位设置在面板变灰禁用，底层读取仍保留以便关闭后恢复。
  bool get approvalBypassAll {
    // 默认关。"全部允许"是用户显式开启的高危档：开后审批一概不参与、
    // 命令与写/删不再判断地直接执行（等价完全访问），所以默认必须是关，
    // 开启入口在设置里带风险提示二次确认。
    try {
      return _prefs.getBool('approvalBypassAll') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setApprovalBypassAll(bool value) async {
    if (approvalBypassAll == value) return;
    await setBool('approvalBypassAll', value);
  }

  /// AI 编辑自动快照（细粒度 checkpoint）总开关。默认开——与
  /// [CheckpointStore.autoCheckpointEnabled] 同键同默认（键不存在/读取异常
  /// 均按开），关闭后写盘仍正常，只是不再为每次 AI 写追加
  /// `ai-edit-step`/轮末 `ai-edit` 节点（manual/user-edit/回退前安全备份等
  /// 显式或安全内部节点不受影响）。直接读 prefs（与 autoApproveEnabled
  /// 同范式）：setBool 先同步更新内存缓存再落盘并 notifyListeners。
  bool get checkpointAutoEnabled {
    try {
      return _prefs.getBool('checkpointAutoEnabled') ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<void> setCheckpointAutoEnabled(bool value) async {
    if (checkpointAutoEnabled == value) return;
    await setBool('checkpointAutoEnabled', value);
  }

  /// 外部改动自动记录（拖入/删除/新建/重命名/外部编辑器/命令行）。默认开
  /// ——与 `CheckpointStore.autoRecordExternalEnabled()` 同键同默认。关闭后
  /// 这类改动只停在版本面板的「未记录变更」清单里，等手动记录或 AI 轮末
  /// 节点收录。
  bool get checkpointAutoRecordExternal {
    try {
      return _prefs.getBool('checkpointAutoRecordExternal') ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<void> setCheckpointAutoRecordExternal(bool value) async {
    if (checkpointAutoRecordExternal == value) return;
    await setBool('checkpointAutoRecordExternal', value);
  }

  /// B9：自定义压缩摘要指令（可空，空=默认要求块）——Roo Code custom
  /// condensing prompt 口径。限 2000 rune 防超大 prompt 进每次压缩。
  String? get agentCompactPrompt {
    try {
      final v = _prefs.getString('agentCompactPrompt') ?? '';
      final t = v.trim();
      return t.isEmpty ? null : t;
    } catch (_) {
      return null;
    }
  }

  Future<void> setAgentCompactPrompt(String value) async {
    final t = value.trim();
    final clamped = t.runes.length > 2000 ? clipRunes(t, 2000) : t;
    await _serializedWrite(
      () => _prefs.setString('agentCompactPrompt', clamped),
    );
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // I4：本地桌面通知开关（默认关）——cron 定时任务完成 / 审批挂起超 30s
  // 时经 flutter_local_notifications（纯本地，无远程服务）弹 OS 通知。
  // 读取侧钳制：prefs 存了非布尔坏值按默认关处理（同 agentAutoLint 口径）。
  // ---------------------------------------------------------------------------

  bool get notifyDesktopEnabled {
    try {
      return _prefs.getBool('notifyDesktopEnabled') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 「默认全屏打开」：冷启动把窗口撑满当前屏幕可视区域（标题栏与
  /// 红绿灯保留，不是 macOS 全屏 Space）。默认开——IDE 打开就该占满
  /// 工作区，小窗口是这里用户反复抱怨的点；关掉后沿用上次退出尺寸
  ///（撑满出来的尺寸不写回记忆，见 MainFlutterWindow.rememberWindowSize）。
  /// 读取异常 fail-open 到 true（与默认值一致）。
  bool get windowStartMaximized {
    try {
      return _prefs.getBool('windowStartMaximized') ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<void> setWindowStartMaximized(bool value) async {
    if (windowStartMaximized == value) return;
    await setBool('windowStartMaximized', value);
  }

  // ---------------------------------------------------------------------------
  // AI 请求网络口径：默认直连（不吃系统代理）。
  //
  // 为什么默认直连：dart:io 的 HttpClient 默认继承 macOS/Windows 系统代理。
  // 用户开了 Clash/Surge 之类按域名分流的代理后，模型 API 的 SSE 长连接常被
  // 代理中途切断或 TLS 中间人改写，表现成"对话转圈、半路断流、偶发 400"，
  // 而浏览器里（豆包/Trae 客户端自带网络栈、默认不走系统代理）一切正常。
  // 这里对齐豆包/Trae：默认 findProxy = DIRECT，只有用户显式打开才走系统代理。
  // ---------------------------------------------------------------------------

  /// AI 请求是否走系统代理（默认 false = 直连）。
  bool get aiUseSystemProxy {
    try {
      return _prefs.getBool('aiUseSystemProxy') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setAiUseSystemProxy(bool value) async {
    if (aiUseSystemProxy == value) return;
    await setBool('aiUseSystemProxy', value);
  }

  Future<void> setNotifyDesktopEnabled(bool value) async {
    await _serializedWrite(() => _prefs.setBool('notifyDesktopEnabled', value));
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // I6：可选本地 web_search（SearXNG，https://docs.searxng.org/dev/search_api
  // ）。不内置远程搜索密钥：用户本地跑 SearXNG（开源 docker）并在设置填
  // 地址（空 = 未配置，不注册 web_search 工具）才生效。
  // ---------------------------------------------------------------------------

  /// I6：SearXNG 地址（空 = 未配置）。trim 后为空即 null，读侧无需双判。
  String? get searxngUrl {
    try {
      final v = _prefs.getString('searxngUrl');
      final t = v?.trim() ?? '';
      return t.isEmpty ? null : t;
    } catch (_) {
      return null;
    }
  }

  Future<void> setSearxngUrl(String value) async {
    final t = value.trim();
    await _serializedWrite(() async {
      if (t.isEmpty) {
        await _prefs.remove('searxngUrl');
      } else {
        await _prefs.setString('searxngUrl', t);
      }
    });
    notifyListeners();
  }

  /// 规则1 #16：Docker 沙箱镜像（命令三档沙箱 docker 档）。
  /// 设置优先，DOCKER_IMAGE 环境变量兜底（workspace_fs.dockerWrap 读侧）。
  /// trim 后为空即 null，读侧回落 env/默认值。
  String? get dockerImage {
    try {
      final v = _prefs.getString('dockerImage');
      final t = v?.trim() ?? '';
      return t.isEmpty ? null : t;
    } catch (_) {
      return null;
    }
  }

  Future<void> setDockerImage(String value) async {
    final t = value.trim();
    await _serializedWrite(() async {
      if (t.isEmpty) {
        await _prefs.remove('dockerImage');
      } else {
        await _prefs.setString('dockerImage', t);
      }
    });
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // I1：语义检索本地 embedding（对标 Continue embeddings
  // https://docs.continue.dev/customize/model-roles/embeddings ，本地端点
  // 走 Ollama /api/embed）。开关+端点+模型三键（semantic.embedding.*
  // 命名空间），默认关；未启用/失败/超时一律回退既有 TF-IDF 路径，
  // 行为与未引入该配置前完全一致。本地回环端点由进程内 http 直连
  // （与 FIM ai.autocomplete.* 同口径，不经命令级 egress 策略）。
  // ---------------------------------------------------------------------------

  /// I1：语义检索 embedding 开关（默认关；开启后 semantic_search 优先
  /// 走本地 /api/embed，失败回退 TF-IDF）。
  bool get semanticEmbeddingEnabled =>
      _prefs.getBool('semantic.embedding.enabled') ?? false;

  Future<void> setSemanticEmbeddingEnabled(bool value) =>
      setBool('semantic.embedding.enabled', value);

  /// I1：embedding 端点（默认本地 Ollama http://127.0.0.1:11434）。
  String get semanticEmbeddingBaseUrl =>
      _prefs.getString('semantic.embedding.baseUrl') ??
      'http://127.0.0.1:11434';

  Future<void> setSemanticEmbeddingBaseUrl(String value) async {
    await setString('semantic.embedding.baseUrl', value.trim());
  }

  /// I1：embedding 模型（默认 nomic-embed-text；空白回落默认值）。
  String get semanticEmbeddingModel =>
      _blankToNull(_prefs.getString('semantic.embedding.model')) ??
      'nomic-embed-text';

  Future<void> setSemanticEmbeddingModel(String value) async {
    await setString('semantic.embedding.model', value.trim());
  }

  // ---------------------------------------------------------------------------
  // H3：命令级网络出口策略（Codex network access / Goose v1.25 对照）。
  // allow/deny 域名列表原文（逗号/分号/空白分隔；deny 优先；两表均空 =
  // 不限制保持现状）。解析/匹配在 CommandPolicy（workspace_fs_egress.dart），
  // 预检经 CommandPolicy.egressPolicyCached 直读同 key prefs（60s 缓存，
  // 写侧立即失效）。条目形态：`example.com` / `*.example.com` /
  // `example.com:8443`（容忍整段 URL 粘贴）。
  // ---------------------------------------------------------------------------

  String get agentEgressAllow => _prefs.getString('agentEgressAllow') ?? '';

  Future<void> setAgentEgressAllow(String value) async {
    await setString('agentEgressAllow', value.trim());
    CommandPolicy.invalidateEgressPolicyCache();
  }

  String get agentEgressDeny => _prefs.getString('agentEgressDeny') ?? '';

  Future<void> setAgentEgressDeny(String value) async {
    await setString('agentEgressDeny', value.trim());
    CommandPolicy.invalidateEgressPolicyCache();
  }

  /// 大仓上限：文件树 / 符号索引共用，默认 8000。
  int get workspaceMaxFiles => _prefs.getInt('workspaceMaxFiles') ?? 8000;

  Future<void> setWorkspaceMaxFiles(int value) =>
      setInt('workspaceMaxFiles', value.clamp(500, 50000));

  /// 语言服务器可执行文件覆盖路径（空 = 用内置默认 command）。
  String? languageServerCommand(String serverId) {
    final v = _prefs.getString('lsp.cmd.$serverId')?.trim();
    if (v == null || v.isEmpty) return null;
    return v;
  }

  Future<void> setLanguageServerCommand(
    String serverId,
    String? command,
  ) async {
    final key = 'lsp.cmd.$serverId';
    final value = command?.trim() ?? '';
    // R2串行收敛：与setBool同口径进队列。
    await _serializedWrite(() async {
      if (value.isEmpty) {
        await _prefs.remove(key);
      } else {
        await _prefs.setString(key, value);
      }
    });
    notifyListeners();
  }

  /// R10：用户自定义 LSP 服务器列表（JSON 数组）。
  /// 每项：{id, label, extensions:[.xx], command, args:[...]}。
  List<Map<String, dynamic>> get customLanguageServers {
    try {
      final raw = _prefs.getString('lsp.custom') ?? '[]';
      final list = jsonDecode(raw) as List;
      return list
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .where(
            (e) =>
                '${e['id'] ?? ''}'.isNotEmpty &&
                '${e['command'] ?? ''}'.isNotEmpty,
          )
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> setCustomLanguageServers(
    List<Map<String, dynamic>> servers,
  ) async {
    // R2串行收敛：与setBool同口径进队列。
    await _serializedWrite(
      () => _prefs.setString('lsp.custom', jsonEncode(servers)),
    );
    notifyListeners();
  }

  Future<void> setActiveModel(String? providerId, String? modelId) async {
    // R3-A2 复合写进锁：两 key 分两次落盘，与 providers 锁外交错可致
    // 活跃模型指向已删 provider。此处整体串行，读-改-写不再撕裂。
    // A5-4：落盘失败回滚内存字段（同 setThemeMode 的 D4 口径）——此前
    // 写体内先改 _activeProviderId/_activeModelId，_serializedWrite 抛错
    // 后字段不回滚，内存与盘上值永久分叉（UI 显示新模型、重启还原）。
    final prevProviderId = _activeProviderId;
    final prevModelId = _activeModelId;
    try {
      await _serializedWrite(() async {
        _activeProviderId = providerId;
        _activeModelId = modelId;
        if (providerId == null) {
          await _prefs.remove('activeProviderId');
        } else {
          await _prefs.setString('activeProviderId', providerId);
        }
        if (modelId == null) {
          await _prefs.remove('activeModelId');
        } else {
          await _prefs.setString('activeModelId', modelId);
        }
      });
    } catch (e) {
      _activeProviderId = prevProviderId;
      _activeModelId = prevModelId;
      _logSettingWriteFailure('setActiveModel', e);
    }
    notifyListeners();
  }

  /// 清空当前 active 选择并同步删除两个 prefs 键（调用方须已在写锁内或
  /// 处于启动单线程初始化阶段；本方法自身不再申请 [_serializedWrite]，
  /// 避免锁内重入死锁）。
  Future<void> _clearActiveSelectionAndPersist() async {
    _activeProviderId = null;
    _activeModelId = null;
    try {
      await _prefs.remove('activeProviderId');
      await _prefs.remove('activeModelId');
    } catch (e) {
      _logSettingWriteFailure('clearActiveSelection', e);
    }
  }

  /// 供应商表整表写盘后收敛 active 引用：当前选中的供应商/模型若已不在新表
  /// （被删 / 跨设备恢复 / 迁移），在同一写锁临界区内清空，避免悬空外键。
  /// 模型仅被停用（enabled=false）不清，保留用户选择意图。
  Future<void> _reconcileActiveSelectionAfterProvidersWrite(
    List<Map<String, dynamic>> providers,
  ) async {
    if (!activeSelectionShouldClear(
      providers,
      _activeProviderId,
      _activeModelId,
    )) {
      return;
    }
    await _clearActiveSelectionAndPersist();
  }

  /// 启动存量自愈：旧版本 / WebDAV 跨设备恢复 / 外部改 prefs 可能已留下悬空
  /// active（供应商或模型 id 在本表不存在）。构造函数已完成 aiProviders
  /// 留底回滚，这里解析最终 [_providersJson] 做一次引用收敛；失败不阻断启动。
  Future<void> reconcilePersistedActiveSelectionForStartup() async {
    List<Map<String, dynamic>> providers = const [];
    try {
      final decoded = jsonDecode(_providersJson);
      if (decoded is List) {
        providers = decoded
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (_) {
      // 供应商表本身损坏：无有效引用可校验，按空表处理（active 必悬空）。
      providers = const [];
    }
    if (!activeSelectionShouldClear(
      providers,
      _activeProviderId,
      _activeModelId,
    )) {
      return;
    }
    await _clearActiveSelectionAndPersist();
  }

  /// 更新某个模型的思考档位 / 上下文长度，并落盘。
  /// 读-改-写整体纳入写锁：读 providersRaw 与落盘在同一临界区内，
  /// 与并发 saveProviders 不再互相丢更新（token/密文丢失）。
  Future<void> updateModelOption({
    required String providerId,
    required String modelId,
    String? thinkingLevel,
    int? contextLength,
    bool updateThinkingLevel = false,
    bool updateContextLength = false,
  }) {
    return _serializedWrite(() async {
      // R17-01（A4-1）：改思考档位/上下文的读-改-写同样走异步解密真值——
      // 同步 providersRaw 对 v5 token 降级空串，即便有 _secretUnreadable
      // 回挂兜底，可解条目也会白白重加密一轮。resolved 后 token 恒为
      // 明文（坏 key 条目保留原密文，落盘时 enc: 前缀不重加密）。
      final rawList = await providersResolved();
      final providers = rawList
          .map((e) => AiProviderConfig.fromJson(e))
          .toList();
      var changed = false;
      for (final p in providers) {
        if (p.id != providerId) continue;
        for (final m in p.models) {
          if (m.id != modelId) continue;
          if (updateThinkingLevel) {
            m.thinkingLevel = thinkingLevel;
            changed = true;
          }
          if (updateContextLength) {
            m.contextLength = contextLength;
            changed = true;
          }
        }
      }
      if (!changed) return;
      final next = providers.map((e) => e.toJson()).toList();
      // _secretUnreadable 标记经 AiProviderConfig.toJson 会丢——落盘前按位
      // 回挂，_saveProvidersLocked 才能对 v5 密文降级条沿用盘上原密文，
      // 改思考档位不再抹掉同表其他条目的 token/密文请求头。
      for (var i = 0; i < next.length; i++) {
        if (rawList[i]['_secretUnreadable'] == true) {
          next[i]['_secretUnreadable'] = true;
        }
      }
      // confirmReplace=false：微调思考档位/上下文长度是局部更新，
      // 新表仍覆盖盘上全部 id，不应触发"损坏→全删"守卫确认。
      await _saveProvidersLocked(next, true, false, const <String>{});
    });
  }
}

class SettingsScope extends InheritedNotifier<SettingsStore> {
  const SettingsScope({
    super.key,
    required SettingsStore store,
    required super.child,
  }) : super(notifier: store);

  static SettingsStore of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<SettingsScope>();
    assert(scope != null, 'SettingsScope not found');
    return scope!.notifier!;
  }
}
