part of 'approval_gate.dart';

/// 持久白名单域：加载（含世代/工作区守卫）、串行落盘（原 private 实例方法）。
extension _ApprovalGateAllowlistExt on ApprovalGate {
  /// D4：auto-approve 总开关是否放行 auto 档（composer 旁开关，
  /// Cmd/Ctrl+Alt+A，持久化于 SettingsStore.autoApproveEnabled）。
  ///
  /// 默认开（?? true）：保持本仓“除删除文件外写操作/命令默认 auto”的既有
  /// 口径，无 SettingsStore 的纯单测环境也按开放行；用户显式关闭后由
  /// ApprovalGate.shouldProceed 把所有 auto 档写/副作用操作降回 ask。
  /// 读异常 fail-open 到历史默认（开），不因设置读取故障改变审批现状。
  bool get autoApproveMasterEnabled {
    try {
      return SettingsStore.maybeInstance?.autoApproveEnabled ?? true;
    } catch (_) {
      return true;
    }
  }

  /// 全部允许（绕过审批）总闸：开启后 shouldProceed 一律直放，不再弹窗、
  /// 不走档位/复核策略。默认关（高危档，等价完全访问）：默认必须是关，
  /// 由用户显式开启并以风险提示二次确认；读取异常 fail-closed 到关。
  bool get bypassAllApproval {
    try {
      return SettingsStore.maybeInstance?.approvalBypassAll ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _ensureAllowlist() async {
    if (_allowlistLoaded) return;
    // A8：失败冷却窗——最近一次加载失败在冷却期内直接按空集返回，
    // 不再反复触发底层读取；冷却过后允许重试加载。
    final failedAt = _allowlistLoadFailedAt;
    if (failedAt != null &&
        DateTime.now().isBefore(
          failedAt.add(ApprovalGate.allowlistLoadFailureCooldownForTest),
        )) {
      return;
    }
    final ongoing = _allowlistLoading;
    if (ongoing != null) {
      try {
        await ongoing;
      } catch (_) {}
      // A3：等待者复查——等待期间 setWorkspace 切区会孤立旧 future
      //（_allowlistLoading 置空 + _allowlistLoaded 复位 false），被等
      // future 的世代守卫（loadGen/scope 不一致即丢弃）不置位就返回，
      // 此前无条件 return 即带着未就绪白名单放行判定（按空集，用户重复
      // 弹窗）。现复查：仍未就绪且无新区在途加载（scope 未被并发加载
      // 接管，重入才安全）时重入触发当前区加载。
      if (!_allowlistLoaded && _allowlistLoading == null) {
        return _ensureAllowlist();
      }
      return;
    }
    final future = _loadAllowlist();
    _allowlistLoading = future;
    try {
      await future;
    } finally {
      // R6-清flag守卫：切区已孤立旧 future，旧 finally 无条件清即误清
      // 新区在途 future，致并发重复加载。仅自身仍是当前 future 才清。
      if (identical(_allowlistLoading, future)) _allowlistLoading = null;
    }
  }

  Future<void> _loadAllowlist() async {
    final loadScope = _workspaceScope;
    final loadGen = _allowlistLoadGen;
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();
      final entries = <Map<String, dynamic>>[];
      String? rawJson;
      try {
        rawJson = prefs.getString(ApprovalGate.allowlistKey);
      } catch (_) {}
      if (rawJson != null) {
        final decoded = jsonDecode(rawJson);
        if (decoded is List) {
          entries.addAll(
            decoded.whereType<Map>().map(Map<String, dynamic>.from),
          );
        }
      } else {
        // 兼容旧 StringList：仅归入当前工作区，不再作为全局白名单使用。
        List<String> legacy = const [];
        try {
          legacy = prefs.getStringList(ApprovalGate.allowlistKey) ?? const [];
        } catch (_) {}
        for (final key in legacy) {
          entries.add({
            'key': key,
            'workspace': _workspaceScope,
            'expiresAt': now.add(ApprovalGate._allowlistTtl).toIso8601String(),
          });
        }
      }
      var changed = rawJson == null && entries.isNotEmpty;
      final staged = <String>{};
      for (final entry in entries) {
        final key = '${entry['key'] ?? ''}';
        final workspace = '${entry['workspace'] ?? ApprovalGate._legacyWorkspace}';
        final expires = DateTime.tryParse('${entry['expiresAt'] ?? ''}');
        if (key.isEmpty ||
            workspace != loadScope ||
            expires == null ||
            !expires.isAfter(now)) {
          changed = true;
          continue;
        }
        staged.add(key);
      }
      // 切区后旧区回填直接丢：SharedPreferences 读回期间用户已切新区，
      // 无条件 add 即把旧区白名单写进新区内存。
      if (loadGen != _allowlistLoadGen || loadScope != _workspaceScope) return;
      _persistentAllowlist.addAll(staged);
      // R2-3：加载完成才置位——此前 await 前即置 true，并发第二调用
      // 直接返回空集；现由 _allowlistLoading 合并等待，此处置位。
      _allowlistLoaded = true;
      // B7：加载结果入按作用域缓存，交替切区不再反复读盘。
      _cacheAllowlistScope();
      if (changed) await _persistAllowlist();
    } catch (e) {
      // R-ALLOWLOG：白名单加载失败不再全静默——prefs JSON 损坏时
      // 白名单永久空且无观测，用户重复弹窗无从排查。
      // A8：失败按短 TTL 记忆——此前 _allowlistLoaded 永不置位，prefs
      // 持续损坏时每次信任查询都重走 SharedPreferences 读取+解析（工具
      // 执行频度下反复 IO）。窗口内按空集放行判定，窗口过后允许重试。
      _allowlistLoadFailedAt = DateTime.now();
      try {
        AppLogger.instance.warn('approval', '信任白名单加载失败：$e');
      } catch (_) {}
    }
  }

  Future<void> _persistAllowlist() async {
    final previous = _persistChain.catchError((_) {});
    late final Future<void> current;
    current = previous.then((_) => _persistAllowlistInner());
    _persistChain = current.whenComplete(() {
      if (identical(_persistChain, current)) {
        _persistChain = Future<void>.value();
      }
    }).catchError((_) {});
    await current;
  }

  Future<void> _persistAllowlistInner() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now();
      final entries = <Map<String, dynamic>>[];
      String? rawJson;
      try {
        rawJson = prefs.getString(ApprovalGate.allowlistKey);
      } catch (_) {}
      if (rawJson != null) {
        final decoded = jsonDecode(rawJson);
        if (decoded is List) {
          for (final item in decoded.whereType<Map>()) {
            final entry = Map<String, dynamic>.from(item);
            final workspace = '${entry['workspace'] ?? ApprovalGate._legacyWorkspace}';
            final expires = DateTime.tryParse('${entry['expiresAt'] ?? ''}');
            if (workspace != _workspaceScope &&
                expires != null &&
                expires.isAfter(now) &&
                '${entry['key'] ?? ''}'.isNotEmpty) {
              entries.add(entry);
            }
          }
        }
      }
      entries.addAll(
        _persistentAllowlist.map(
          (key) => {
            'key': key,
            'workspace': _workspaceScope,
            'expiresAt': now.add(ApprovalGate._allowlistTtl).toIso8601String(),
          },
        ),
      );
      await prefs.setString(ApprovalGate.allowlistKey, jsonEncode(entries));
    } catch (e) {
      // R-ALLOWLOG：持久化失败可观测——磁盘满/prefs 写失败时永久信任
      // 静默丢失，用户下次同命令重新弹窗无从知晓原因。
      try {
        AppLogger.instance.warn('approval', '信任白名单持久化失败：$e');
      } catch (_) {}
    }
  }
}
