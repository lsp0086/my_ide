import 'dart:async';
import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 单日用量聚合。
class UsageDayEntry {
  UsageDayEntry({
    required this.day,
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.cost = 0.0,
    Map<String, UsageModelEntry>? models,
  }) : models = models ?? {};

  final String day;
  int promptTokens;
  int completionTokens;
  double cost;
  final Map<String, UsageModelEntry> models;

  Map<String, dynamic> toJson() => {
        'day': day,
        'promptTokens': promptTokens,
        'completionTokens': completionTokens,
        'cost': cost,
        if (models.isNotEmpty)
          'models': models.map((k, v) => MapEntry(k, v.toJson())),
      };

  static UsageDayEntry fromJson(Map<String, dynamic> j) {
    final models = <String, UsageModelEntry>{};
    final rawModels = j['models'];
    if (rawModels is Map) {
      rawModels.forEach((key, value) {
        if (value is Map) {
          models['$key'] = UsageModelEntry.fromJson(
            Map<String, dynamic>.from(value),
          );
        }
      });
    }
    // 毒账本钳制：prefs 被篡改写负值/NaN/Infinity（如 1e400→double.infinity）
    // 时读入即钳制。A5：token 非有限值直接 toInt 抛 UnsupportedError 会被
    // load() 吞掉返回空账本，recordAndSave 整本清空历史——先判 isFinite 再钳 0。
    int safeTokenInt(Object? v) {
      final n = v is num ? v : null;
      if (n == null || !n.isFinite) return 0;
      final i = n.toInt();
      return i < 0 ? 0 : i;
    }

    final prompt = safeTokenInt(j['promptTokens']);
    final completion = safeTokenInt(j['completionTokens']);
    var cost = (j['cost'] as num?)?.toDouble() ?? 0.0;
    if (!cost.isFinite) cost = 0.0;
    return UsageDayEntry(
      day: '${j['day'] ?? ''}',
      promptTokens: prompt,
      completionTokens: completion,
      cost: cost < 0 ? 0.0 : cost,
      models: models,
    );
  }
}

class UsageModelEntry {
  UsageModelEntry({
    required this.provider,
    required this.model,
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.cost = 0.0,
  });

  final String provider;
  final String model;
  int promptTokens;
  int completionTokens;
  double cost;

  Map<String, dynamic> toJson() => {
        'provider': provider,
        'model': model,
        'promptTokens': promptTokens,
        'completionTokens': completionTokens,
        'cost': cost,
      };

  static UsageModelEntry fromJson(Map<String, dynamic> j) {
    // A5：同 UsageDayEntry 口径——非有限值 toInt 会抛错清空账本，先钳 0。
    int safeTokenInt(Object? v) {
      final n = v is num ? v : null;
      if (n == null || !n.isFinite) return 0;
      final i = n.toInt();
      return i < 0 ? 0 : i;
    }

    final prompt = safeTokenInt(j['promptTokens']);
    final completion = safeTokenInt(j['completionTokens']);
    var cost = (j['cost'] as num?)?.toDouble() ?? 0;
    if (!cost.isFinite) cost = 0;
    return UsageModelEntry(
      provider: '${j['provider'] ?? ''}',
      model: '${j['model'] ?? ''}',
      promptTokens: prompt < 0 ? 0 : prompt,
      completionTokens: completion < 0 ? 0 : completion,
      cost: cost < 0 ? 0 : cost,
    );
  }
}

/// H5 模型定价条目：每 1K token 单价（与 usagePricePer1K 同单位）。
/// prefs `usageModelPrices` JSON 数组：
/// `[{"provider":"openai","model":"gpt-4o","promptPricePer1K":2.5,
///   "completionPricePer1K":10}]`；provider 为空或 `*` 表示
/// 任意供应商的 model-only 兜底档。
class UsageModelPrice {
  UsageModelPrice({
    required this.provider,
    required this.model,
    required this.promptPricePer1K,
    required this.completionPricePer1K,
  });

  final String provider;
  final String model;
  final double promptPricePer1K;
  final double completionPricePer1K;
}

/// 费用/用量账本：按日聚合 prompt/completion/token/费用估算。
/// 落盘 prefs usageLedger JSON；单价 prefs usagePricePer1K（每 1K token 单价，默认 0）。
/// H5：另支持模型定价表 usageModelPrices（按 provider+model 分档单价，
/// 记账时命中即用分档价，未命中回落全局单价）。
class UsageLedger {
  UsageLedger({Map<String, UsageDayEntry>? days}) : _days = days ?? {};

  final Map<String, UsageDayEntry> _days;

  static const prefsKey = 'usageLedger';
  static const priceKey = 'usagePricePer1K';
  static const modelPricesKey = 'usageModelPrices';
  static const sessionCostLimitKey = 'agentSessionCostLimit';

  /// A16-R2：账本按日保留上限——此前 _days 无界增长且每轮记账全量
  /// load+serialize，200+ 天历史后每轮全量重写越来越重（内存+prefs 体积
  /// 双膨胀）。record 内按 dayKey 保留最近 90 天再落盘（dayKey 为
  /// YYYY-MM-DD，字典序即时间序；当日条目必在）。
  static const int retainDays = 90;
  static Future<void> _saveQueue = Future<void>.value();
  // 写串行化：recordAndSave 并发调用时串行落盘，避免 prefs 读写竞态丢账。
  // 此前多轮并发记账可交错读-改-写，覆盖丢失其中一轮用量。

  /// 测试钩子：向记账链注入一次失败，验证后续记账不受毒化。
  // ignore: avoid_public_member_api_docs
  @visibleForTesting
  static void poisonQueueForTest(Object error) {
    _saveQueue = _saveQueue.then((_) => throw error);
  }

  /// A1 测试钩子：write() 体内注入抛错（模拟 prefs setString 落盘失败）。
  /// 置 null 恢复正常路径。
  @visibleForTesting
  static void Function()? debugLedgerWriteHookForTest;

  static String dayKey([DateTime? at]) {
    final d = at ?? DateTime.now();
    final mm = d.month.toString().padLeft(2, '0');
    final dd = d.day.toString().padLeft(2, '0');
    return '${d.year}-$mm-$dd';
  }

  /// 记录一次调用的 token 用量，按日聚合。
  /// 负值钳制为 0：上游记账异常（-1 哨兵/溢出）不得污染日累计致费用为负。
  void record({
    required int promptTokens,
    required int completionTokens,
    double pricePer1K = 0,
    double? promptPricePer1K,
    double? completionPricePer1K,
    String provider = 'unknown',
    String model = 'unknown',
    DateTime? at,
  }) {
    final key = dayKey(at);
    final entry = _days.putIfAbsent(key, () => UsageDayEntry(day: key));
    final prompt = promptTokens < 0 ? 0 : promptTokens;
    final completion = completionTokens < 0 ? 0 : completionTokens;
    entry.promptTokens += prompt;
    entry.completionTokens += completion;
    // 单价同样钳制：prefs/WebDAV 毒化写负单价/NaN 时费用为负可绕过日熔断，
    // 此前仅钳制 token 与累计 cost，单价直通。现负/NaN 单价按 0 计。
    double safePrice(double v) => (!v.isFinite || v < 0) ? 0 : v;
    final promptPrice = safePrice(promptPricePer1K ?? pricePer1K);
    final completionPrice = safePrice(completionPricePer1K ?? pricePer1K);
    final cost = prompt / 1000.0 * promptPrice +
        completion / 1000.0 * completionPrice;
    // S2-2尾巴：单价已钳但极大有限单价×大token仍可溢出为Infinity，
    // 累加前对cost结果钳isFinite，非有限置0，防毒化日累计致永久熔断。
    final safeCost = cost.isFinite ? cost : 0.0;
    entry.cost += safeCost;
    final modelKey = '$provider/$model';
    final modelEntry = entry.models.putIfAbsent(
      modelKey,
      () => UsageModelEntry(provider: provider, model: model),
    );
    modelEntry.promptTokens += prompt;
    modelEntry.completionTokens += completion;
    modelEntry.cost += safeCost;
    // A16-R2：记账后按 dayKey 修剪——保留最近 [retainDays] 天再落盘，
    // 防历史无界增长拖慢每轮 load+serialize。
    _pruneToRecentDays();
  }

  /// A16-R2：按 dayKey 升序摘除最旧的超限天数（保留最近 [retainDays] 天）。
  void _pruneToRecentDays() {
    if (_days.length <= retainDays) return;
    final keys = _days.keys.toList()..sort();
    final drop = keys.take(_days.length - retainDays);
    for (final k in drop) {
      _days.remove(k);
    }
  }

  UsageDayEntry? day(String key) => _days[key];

  int get totalPrompt => _days.values.fold(0, (n, e) => n + e.promptTokens);
  int get totalCompletion =>
      _days.values.fold(0, (n, e) => n + e.completionTokens);
  int get totalTokens => totalPrompt + totalCompletion;
  double get totalCost => _days.values.fold(0.0, (n, e) => n + e.cost);

  /// B10（展示侧）：dayKey 升序全列表，供统计面板逐日取费用。
  List<String> get dayKeysSorted => _days.keys.toList()..sort();

  /// B10（展示侧）：单日费用（无记录为 0）。
  double costOfDay(String key) => _days[key]?.cost ?? 0;

  Map<String, dynamic> toJson() => {
        'days': _days.map((k, v) => MapEntry(k, v.toJson())),
      };

  static UsageLedger fromJson(Map<String, dynamic>? j) {
    if (j == null) return UsageLedger();
    final raw = j['days'];
    if (raw is! Map) return UsageLedger();
    final days = <String, UsageDayEntry>{};
    raw.forEach((k, v) {
      if (v is Map) {
        days['$k'] = UsageDayEntry.fromJson(Map<String, dynamic>.from(v));
      }
    });
    return UsageLedger(days: days);
  }

  static Future<UsageLedger> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefsKey);
      if (raw == null || raw.isEmpty) return UsageLedger();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return UsageLedger.fromJson(decoded);
      if (decoded is Map) {
        return UsageLedger.fromJson(Map<String, dynamic>.from(decoded));
      }
      return UsageLedger();
    } catch (_) {
      return UsageLedger();
    }
  }

  static Future<void> recordAndSave({
    required int promptTokens,
    required int completionTokens,
    required double pricePer1K,
    required String provider,
    required String model,
    DateTime? at,
  }) {
    // R7：与 save() 同口径链错误隔离，见上。
    Future<void> write() async {
      final writeHook = UsageLedger.debugLedgerWriteHookForTest;
      if (writeHook != null) writeHook();
      final ledger = await load();
      // H5 请求级成本核算：定价表命中按模型分档单价计费；未命中回落
      // 全局 usagePricePer1K（行为与旧版一致）。落盘/解析失败同样回落。
      var promptPrice = pricePer1K;
      var completionPrice = pricePer1K;
      try {
        final hit = resolveModelPrice(
          await loadModelPrices(),
          provider,
          model,
        );
        if (hit != null) {
          promptPrice = hit.$1;
          completionPrice = hit.$2;
        }
      } catch (_) {}
      ledger.record(
        promptTokens: promptTokens,
        completionTokens: completionTokens,
        pricePer1K: pricePer1K,
        promptPricePer1K: promptPrice,
        completionPricePer1K: completionPrice,
        provider: provider,
        model: model,
        at: at,
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefsKey, jsonEncode(ledger.toJson()));
    }

    final prev = _saveQueue;
    final next = prev.then((_) => write(), onError: (_) => write());
    _saveQueue = next;
    // A19：返回本次写入的链尾 future 而非链首——调用方 await 得到的是
    // 自己这次写入完成（含其前排队项）的时点，不再被后续并发写入顶掉；
    // 链首 _saveQueue 语义保持不变。void 使用方兼容。
    // A3：链尾复位——此前链尾只增不复位，长会话数百次记账后形成已完成
    // future 链表缓慢常驻增长。链尾即本次 next 完成时 identical 命中即
    // 复位为已完成 future（approval_gate _persistAllowlist 同口径）。
    unawaited(next.whenComplete(() {
      if (identical(_saveQueue, next)) {
        _saveQueue = Future<void>.value();
      }
      // A24：whenComplete 返回的镜像 future 复制了 next 的错误通道，调用方
      // await 的是 next 本身，镜像无人监听——写盘失败即 Zone 级未处理异常
      // （测试直挂、生产刷错）。链尾吞掉镜像错误：业务错误仍由调用方
      // await next 感知，此处只消音无监听者的副本。
    }).catchError((_) {}));
    return next;
  }

  static Future<double> loadPricePer1K() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getDouble(priceKey) ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// H5：解析模型定价表 JSON。容错：非数组/坏条目（缺 model、单价缺失/
  /// 非有限/负数）跳过；同 provider+model 后写覆盖前者；provider 空串
  /// 归一为 `*`（model-only 兜底档）。
  static List<UsageModelPrice> parseModelPrices(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! List) return const [];
      final byKey = <String, UsageModelPrice>{};
      for (final e in decoded) {
        if (e is! Map) continue;
        final model = '${e['model'] ?? ''}'.trim();
        if (model.isEmpty) continue;
        final providerRaw = '${e['provider'] ?? ''}'.trim();
        final provider =
            providerRaw.isEmpty || providerRaw == '*' ? '*' : providerRaw;
        double? price(Object? v) {
          final d =
              v is num ? v.toDouble() : double.tryParse('${v ?? ''}'.trim());
          return (d == null || !d.isFinite || d < 0) ? null : d;
        }

        final prompt = price(e['promptPricePer1K']);
        final completion = price(e['completionPricePer1K']);
        if (prompt == null || completion == null) continue;
        byKey['$provider/$model'] = UsageModelPrice(
          provider: provider,
          model: model,
          promptPricePer1K: prompt,
          completionPricePer1K: completion,
        );
      }
      return byKey.values.toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  /// H5：定价解析——精确 provider+model 优先，其后 provider='*' 的
  /// model-only 兜底档；均未命中返回 null（调用方回落全局单价）。
  static (double prompt, double completion)? resolveModelPrice(
    List<UsageModelPrice> table,
    String provider,
    String model,
  ) {
    final m = model.trim();
    if (m.isEmpty) return null;
    final p = provider.trim();
    for (final t in table) {
      if (t.model == m && p.isNotEmpty && p != '*' && t.provider == p) {
        return (t.promptPricePer1K, t.completionPricePer1K);
      }
    }
    for (final t in table) {
      if (t.model == m && t.provider == '*') {
        return (t.promptPricePer1K, t.completionPricePer1K);
      }
    }
    return null;
  }

  /// H5：读取模型定价表（prefs `usageModelPrices` JSON 字符串）。
  static Future<List<UsageModelPrice>> loadModelPrices() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return parseModelPrices(prefs.getString(modelPricesKey) ?? '');
    } catch (_) {
      return const [];
    }
  }

  /// R8-01 日费用熔断判定（测试可见）：阈值<=0视为关闭不限；
  /// 当日累计>=阈值即停本轮。调用方在run()步循环前检查。
  static bool dayCostExceededForTest(double dayCost, double limit) {
    // R6-2：NaN/Infinity毒化钳制——prefs字符串"NaN"此前直返，
    // NaN比较恒false致熔断永久关闭；账本Infinity致永久熔断+save抛错。
    // 非有限值一律按0（不限）处理，不毒化熔断。
    if (!dayCost.isFinite || !limit.isFinite) return false;
    if (limit <= 0) return false;
    return dayCost >= limit;
  }

  /// H5 会话费用上限判定（测试可见）：口径同 [dayCostExceededForTest]——
  /// 阈值<=0 不限，非有限值按不限（毒化不熔断），累计>=阈值即超。
  static bool sessionCostExceededForTest(double sessionCost, double limit) {
    if (!sessionCost.isFinite || !limit.isFinite) return false;
    if (limit <= 0) return false;
    return sessionCost >= limit;
  }

  /// H5 会话费用上限读取（prefs `agentSessionCostLimit`，<=0 不限）：
  /// double/字符串双读同 [loadDayCostLimit] 口径。
  static Future<double> loadSessionCostLimit() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.get(sessionCostLimitKey);
      if (v is num) {
        final d = v.toDouble();
        return d.isFinite ? d : 0;
      }
      if (v is String) {
        if (v.trim().isEmpty) return 0;
        final d = double.tryParse(v.trim()) ?? 0;
        return d.isFinite ? d : 0;
      }
      return 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<double> loadTodayCost() async {
    try {
      final ledger = await load();
      return ledger.day(dayKey())?.cost ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<double> loadDayCostLimit() async {
    // R8-W1：double/字符串双读——WebDAV 恢复写字符串、Runner 读字符串，
    // 此前只读 getDouble，UI 若调 setDouble 写 double 即读不到限额。
    // 注意不用 getDouble/getString 分两次取：typed getter 在值类型不符时
    // 直接抛转型异常（如 String 值调 getDouble），必须用无类型 get 分支。
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.get('agentDayCostLimit');
      if (v is num) {
        final d = v.toDouble();
        return d.isFinite ? d : 0;
      }
      if (v is String) {
        if (v.trim().isEmpty) return 0;
        final d = double.tryParse(v.trim()) ?? 0;
        return d.isFinite ? d : 0;
      }
      return 0;
    } catch (_) {
      return 0;
    }
  }
}
