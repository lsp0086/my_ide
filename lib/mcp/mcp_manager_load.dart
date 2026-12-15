part of 'mcp_manager.dart';

/// F2：启动连接信号量域（并发上限 [_McpConnectGateMax]）。
/// N 个 enabled server 同时冷启动（npx/uvx 各起 node/python 进程）会形成
/// 尖峰：CPU/磁盘/网络同时打满，启动期 UI 与首批命令全被拖慢。
/// 收敛点放在 manager 启动循环（_ensureLoadedInner）：手动 connect() 不
/// 经本闸（用户显式单点操作，本就一次一个），与启动批量场景区分。
const int _mcpConnectGateMax = 4;

/// 加载域：ensureLoaded 内部实现与从存储重载
/// 公开 extension：该方法被 lib/ai/面板外部调用。
extension McpManagerLoadExt on McpManager {
  Future<void> _ensureLoadedInner({bool forceDisabled = false}) async {
    final raw = SettingsStore.instance.getString('mcpServers') ?? '[]';
    // 备份恢复（webdav）直写 store，绕过 importRaw 的 enabled=false 门禁，
    // 且其 _safeRestoreMcp 无 command 白名单校验。此处用持久化快照比对识别
    // 外部写入：不一致即判定为恢复注入，本批一律 enabled=false（与 importRaw
    // 口径一致），用户在设置页逐个启用（setEnabled→connect）即明示同意。
    // 快照缺失视为首次启动/旧版本升级，不误禁存量配置。
    // 轮次1：'__writing__' 哨兵 = 上次自身持久化中断（数据已写快照未写）
    // ——按正常加载处理并回写快照，防止窗口期外部恢复绕过门禁。
    final snapshotRaw = SettingsStore.instance.getString('mcpServersSnapshot');
    final selfPersistInterrupted = snapshotRaw == '__writing__';
    // F3：恢复侧显式通道（forceDisabled）优先——webdav 恢复直写 store 后
    // 走 reloadFromStore(forceDisabled: true)，不再依赖"snapshot≠raw"字符
    // 串比对：恢复内容恰为上次备份内容时比对相等，毒配置（enabled=true）
    // 会被当成正常加载自动连接。显式通道与既有快照比对互补（后者兜底
    // 其它外部直写路径，如用户手改 prefs/plist）。
    final restoredExternally = forceDisabled ||
        (!selfPersistInterrupted &&
            snapshotRaw != null &&
            snapshotRaw != raw);
    try {
      final list = jsonDecode(raw) as List;
      // C6：逐条解析跳过坏条目——此前整批同一 try，任一条抛错即
      // _servers.clear() 清空全部（后续 persist 还可把空表落盘）。
      final parsed = <McpServerConfig>[];
      for (final e in list.whereType<Map>()) {
        try {
          parsed.add(
            McpServerConfig.fromJson(
              McpManager._decodeSecrets(Map<String, dynamic>.from(e)),
            ),
          );
        } catch (_) {
          // 坏条目跳过，其余服务器照常加载。
        }
      }
      _servers
        ..clear()
        ..addAll(parsed);
      if (restoredExternally) {
        for (final s in _servers) {
          s.enabled = false;
        }
      }
    } catch (_) {
      _servers.clear();
    }
    final runtime = SettingsStore.instance.getString('mcpRuntimeState');
    if (runtime != null) {
      try {
        final decoded = jsonDecode(runtime);
        final failures = decoded is Map ? decoded['failures'] : null;
        if (failures is Map) {
          _lastFailure.addAll(failures.map((k, v) => MapEntry('$k', '$v')));
          for (final entry in _lastFailure.entries) {
            _status[entry.key] = 'error: ${entry.value}';
          }
        }
      } catch (_) {}
    }
    notifyMcpChanged();
    if (restoredExternally || selfPersistInterrupted) {
      try {
        // 立即回写：落盘禁用态并刷新快照，避免下次启动重复走恢复分支。
        // 轮次1：哨兵场景同样回写消除 '__writing__'，防止窗口期外部
        // 恢复在无快照校验下绕过门禁。
        await _persist();
      } catch (_) {
        // 回写失败不阻断加载：内存禁用已生效，下次启动重走恢复分支。
      }
    }
    // F2：启动连接信号量——enabled server 逐个 acquire 槽位后再 connect，
    // 在途连接数不超过 _McpConnectGateMax（防 N 个 npx/uvx 冷启动尖峰）。
    // 失败/超时同样走 finally 释放槽位，闸门不会把后续 server 永久堵死。
    for (final s in List<McpServerConfig>.from(_servers)) {
      if (!s.enabled) continue;
      // ignore: unawaited_futures
      _McpConnectGate.run(() => connect(s.id));
    }
    // 同步解码遇到 v4 即后台重加密迁移，不阻塞启动连接。
    // ignore: unawaited_futures
    migrateMcpSecretsToDeviceKey();
  }

  /// D4：备份恢复（webdav restore）直写 store 后由恢复侧调用——重置
  /// _loaded 重读盘上数据，并断开已不存在/配置已变的在途 session。此前
  /// 直写不通知 manager，会话内旧内存表在下次 _persist（如 setEnabled）
  /// 时整体回灌，覆盖刚恢复的数据。
  /// 恢复注入的服务器按既有门禁在加载侧强制 enabled=false，用户逐个
  /// 启用（setEnabled→connect）即明示同意，本方法不改变该语义。
  /// F3：本方法唯一生产调用方即 webdav 恢复（restore 直写 store 后通知
  /// manager 重载），语义=外部写入了配置——默认按外部注入强制禁用
  /// （[forceDisabled] 默认 true），不再依赖"snapshot≠raw"字符串比对：
  /// 恢复内容恰为上次备份内容时比对相等，毒配置（enabled=true）会被当成
  /// 正常加载自动连接。正常启动路径走 ensureLoaded()（不强制禁用），
  /// 字符串比对启发式保留兜底其它外部直写（用户手改 prefs 等）。
  Future<void> reloadFromStore({bool forceDisabled = true}) async {
    if (SettingsStore.maybeInstance == null) return;
    _loaded = false;
    _loadFuture = null;
    await ensureLoaded(forceDisabled: forceDisabled);
    // 断开已不存在的 server，以及配置已变的 server——session 持有
    // connect 时的配置快照，继续沿用即以旧命令/旧参数运行。
    final ids = _sessions.keys.toList();
    for (final id in ids) {
      final matches =
          _servers.where((e) => e.id == id).toList(growable: false);
      final stale = matches.isEmpty ||
          jsonEncode(matches.first.toJson()) !=
              jsonEncode(_sessions[id]!.config.toJson());
      if (stale) {
        try {
          await disconnect(id);
        } catch (_) {}
      }
    }
  }

}

/// F2 启动连接信号量：在途数 ≤ [_McpConnectGateMax]，超出排队 FIFO。
/// 纯 Dart 实现（不引三方依赖）：计数 + Completer 等待队列。
class _McpConnectGate {
  _McpConnectGate._();
  static int _running = 0;
  static final List<Completer<void>> _waiters = <Completer<void>>[];

  static Future<void> run(Future<void> Function() body) async {
    if (_running >= _mcpConnectGateMax) {
      final waiter = Completer<void>();
      _waiters.add(waiter);
      await waiter.future;
    }
    _running++;
    try {
      await body();
    } finally {
      _running--;
      final next = _waiters.isNotEmpty ? _waiters.removeAt(0) : null;
      next?.complete();
    }
  }
}
