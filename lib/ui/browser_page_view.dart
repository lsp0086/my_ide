import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Uint8List;

import 'package:flutter/material.dart';

import '../browser/browser_service.dart';
import '../theme/app_colors.dart';

/// Agent 唤起的页面标签页（Trae 式"打开即看"）。
///
/// 最小体积渲染选型（零依赖口径）：不引 webview/CEF（数百 MB 二进制或需
/// 三端原生胶水），复用 Agent 已有的 headless Chrome CDP 会话，经
/// `Page.startScreencast` 把渲染帧以 JPEG 流进本视图。页面只能由 Agent
/// 经 browser_open 唤起；本视图是只读观看窗，交互（点击/输入/eval/刷新）
/// 一律走 Agent 的 browser_* 工具。
///
/// 来源：CDP Page 域 screencast 协议
/// https://chromedevtools.github.io/devtools-protocol/tot/Page/ ；
/// agent-browser 录制/串流同协议 https://agent-browser.dev/changelog 。
class BrowserPageView extends StatefulWidget {
  const BrowserPageView({super.key, required this.initialUrl, this.onClose});

  /// 页面标签页创建时的 URL；后续以 Agent 打开事件的 URL 为准。
  final String initialUrl;

  /// F11：空态动作出口之一——"关闭该页签"。由宿主（FilePreviewPane ←
  /// 编辑器面板）接线 WorkspaceController.closeTab；未接线时不出关闭入口。
  final VoidCallback? onClose;

  @override
  State<BrowserPageView> createState() => _BrowserPageViewState();
}

class _BrowserPageViewState extends State<BrowserPageView> {
  StreamSubscription<BrowserPageEvent>? _openSub;
  StreamSubscription<String>? _frameSub;
  BrowserService? _service;
  // R1-BR3：绑定世代——同service二次open时旧帧订阅cancel未await，
  // 旧帧在途仍进_frame闪一下。回调凭世代丢弃旧绑定帧。
  int _bindGen = 0;
  // S3-3：帧流消费配对——本视图已对哪些 service 调过 startScreencast 且
  // 未 stop。service 侧按消费计数启停，本视图保证对其 start/stop 严格
  // 一对一：dispose/换绑退票，重试（renderingState=='off'）先退旧票再
  // 重新出票，双标签共享 service 时互不代停流。
  final Set<BrowserService> _screencastHeld = <BrowserService>{};
  String _url = '';
  // R-FRAME-CACHE：收帧时一次性解码缓存 Uint8List——build 内重复
  // base64Decode 此前在父级任意 rebuild（窗口 resize/主题切换/手势触发）
  // 时对同一 MB 级帧反复解码跑 UI isolate；build 只引用缓存。
  Uint8List? _frameBytes;
  // R3-B2：帧节流——此前逐帧setState+build内base64Decode跑UI isolate，
  // 30fps即卡顿。现100ms节流+丢旧帧（只保最新），loading占位立即清。
  DateTime _lastFrameAt = DateTime.fromMicrosecondsSinceEpoch(0);
  String? _pendingFrame;
  // 轮次1：末帧冲刷定时器——节流窗到期后渲染滞留的 pending 帧。
  Timer? _pendingFlushTimer;

  // D4：lastOpened 认领登记——lastOpened 是跨窗口静态，Agent 打开事件
  // 只发生一次，此前任何后建视图（如 B 窗口手动开出的视图）都会抢绑
  // A 窗口 Agent 正在消费的页面并重复出票 screencast。同一事件仅允许
  // 首个存活视图认领一次；认领视图 dispose 时释放登记，页签切走再切回
  //（State 重建）仍可重新认领恢复帧流。
  static final Set<BrowserPageEvent> _claimedLastOpened = <BrowserPageEvent>{};
  BrowserPageEvent? _claimedEvent;

  /// R-FRAME-CACHE：base64 解码失败按无帧处理（进 errorBuilder/等待态）。
  void _setFrame(String? data) {
    Uint8List? bytes;
    if (data != null) {
      try {
        bytes = base64Decode(data);
      } catch (_) {
        bytes = null;
      }
    }
    _frameBytes = bytes;
  }

  @override
  void initState() {
    super.initState();
    _url = widget.initialUrl;
    // 关键时序：页面标签页由 BrowserService.pageOpened 事件唤起，而本视图在事件之后才
    // 创建（broadcast 不回放）——必须先吃 BrowserService.lastOpened 立即绑定当前 service，
    // 否则首开的帧流永远等不到（典型流程里只有一次 browser_open）。
    // D4：仅当本视图自身尚无任何已选页面时才认领，且同一事件只被首个
    // 存活视图认领一次——后建视图不再互抢（dispose 释放登记，切回可重认领）。
    final last = BrowserService.lastOpened;
    if (last != null && _service == null && _claimedLastOpened.add(last)) {
      _claimedEvent = last;
      _onPageOpened(last);
    }
    _openSub = BrowserService.pageOpened.stream.listen(_onPageOpened);
  }

  void _onPageOpened(BrowserPageEvent e) {
    if (!mounted) return;
    final rebind = !identical(e.service, _service);
    // R10R1：同 service 二次 open 同样清空旧帧，否则新页 load 期间仍显示
    // 旧页截图误导。复现：browser_open A 后再 open B，B load 期间仍见 A。
    // R5-3：清帧并入 setState 且无条件——rebind 分支此前在 setState 外
    // 清帧，换绑后 setState 已带旧帧重绘，字段清空不触发重绘，旧页截图
    // 滞留显示到新页首帧到达。
    setState(() {
      _url = e.url;
      _setFrame(null);
    });
    if (rebind) {
      final old = _service;
      _service = e.service;
      // R1-BR3：换绑先占新世代再取消旧订阅——旧帧在途回调凭旧世代丢弃，
      // 不再闪一下旧页。
      final gen = ++_bindGen;
      final oldSub = _frameSub;
      _frameSub = null;
      try {
        oldSub?.cancel();
      } catch (_) {}
      _frameSub = e.service.screencastFrames.listen((data) {
        if (!mounted || gen != _bindGen) return;
        // B3-03：loading:占位非 base64，直接解码即进 errorBuilder闪烁；
        // 此处收占位即清帧回等待态，与真帧可区分。
        if (data.startsWith('loading:')) {
          _pendingFlushTimer?.cancel();
          _pendingFlushTimer = null;
          _pendingFrame = null;
          setState(() => _setFrame(null));
          return;
        }
        // R3-B2：100ms节流+丢旧帧——高频帧只保最新pending，不逐帧setState。
        _pendingFrame = data;
        final now = DateTime.now();
        final elapsed = now.difference(_lastFrameAt);
        if (elapsed < const Duration(milliseconds: 100)) {
          // 轮次1：末帧滞留防线——突发帧的最后一帧此前滞留 _pendingFrame
          // 无定时冲刷，页面停止变化后 UI 永远停在倒数第二帧。现补
          // 冲刷定时器，节流窗到期后渲染 pending 帧。
          _pendingFlushTimer?.cancel();
          _pendingFlushTimer = Timer(
            const Duration(milliseconds: 100) - elapsed,
            () {
              _pendingFlushTimer = null;
              if (!mounted || gen != _bindGen) return;
              final latest = _pendingFrame;
              if (latest == null) return;
              _pendingFrame = null;
              _lastFrameAt = DateTime.now();
              setState(() => _setFrame(latest));
            },
          );
          return;
        }
        _pendingFlushTimer?.cancel();
        _lastFrameAt = now;
        final latest = _pendingFrame;
        _pendingFrame = null;
        if (latest != null) setState(() => _setFrame(latest));
      });
      // S3-3：换绑到其他 service 先退本视图在旧 service 的消费——旧页
      // 帧流随归零停推，不悬空空转。
      if (old != null &&
          !identical(old, e.service) &&
          _screencastHeld.remove(old)) {
        unawaited(old.stopScreencast());
      }
    }
    // S3-3：幂等+重试——首次绑定为该 service 出一个消费（start）；已持有
    // 且 renderingState=='off'（上次 start 未生效：建连失败/超 30s/连续
    // 失败清 off）时先退旧票再重新出票，保证 start/stop 配对、计数不膨胀。
    if (_screencastHeld.add(e.service)) {
      unawaited(e.service.startScreencast());
    } else if (e.service.renderingState == 'off') {
      unawaited(() async {
        try {
          await e.service.stopScreencast();
        } catch (_) {}
        await e.service.startScreencast();
      }());
    }
  }

  @override
  void dispose() {
    _openSub?.cancel();
    _frameSub?.cancel();
    _pendingFlushTimer?.cancel();
    _pendingFlushTimer = null;
    // D4：释放本视图的 lastOpened 认领登记，后建视图可重新认领
    //（页签切走再切回的 State 重建场景）。
    if (_claimedEvent != null) {
      _claimedLastOpened.remove(_claimedEvent);
      _claimedEvent = null;
    }
    // S3-3：只退本视图的消费——同 service 其他标签页仍在消费时帧流不停。
    final svc = _service;
    if (svc != null && _screencastHeld.remove(svc)) {
      unawaited(svc.stopScreencast());
    }
    _service = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = IdeColors.of(context);
    return Container(
      color: colors.panelElevated,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: colors.panel,
              border: Border(bottom: BorderSide(color: colors.border)),
            ),
            child: Row(
              children: [
                Icon(Icons.public_rounded, size: 15, color: colors.accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _url.isEmpty ? '等待 Agent 打开页面' : _url,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: colors.textSecondary, fontSize: 12),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: colors.panelHover,
                    borderRadius: BorderRadius.circular(99),
                    border: Border.all(color: colors.border),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.smart_toy_rounded,
                        size: 12,
                        color: colors.textMuted,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'Agent 控制',
                        style: TextStyle(color: colors.textMuted, fontSize: 11),
                      ),
                    ],
                  ),
                ),
                // F11：标题栏角部关闭出口，接线宿主页签的 closeTab。
                if (widget.onClose != null)
                  IconButton(
                    tooltip: '关闭该页签',
                    visualDensity: VisualDensity.compact,
                    onPressed: widget.onClose,
                    icon: Icon(
                      Icons.close_rounded,
                      size: 15,
                      semanticLabel: '关闭该页签',
                      color: colors.textMuted,
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: _frameBytes != null
                ? InteractiveViewer(
                    minScale: 0.4,
                    maxScale: 6,
                    child: Image.memory(
                      _frameBytes!,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      errorBuilder: (context, error, stackTrace) {
                        return _WaitHint(
                          colors: colors,
                          url: _url,
                          onClose: widget.onClose,
                        );
                      },
                    ),
                  )
                : _WaitHint(colors: colors, url: _url, onClose: widget.onClose),
          ),
        ],
      ),
    );
  }
}

class _WaitHint extends StatefulWidget {
  const _WaitHint({required this.colors, required this.url, this.onClose});

  final IdeColors colors;
  final String url;

  /// F11：空态动作出口——接线宿主页签关闭（未接线则不显示该按钮）。
  /// "让 Agent 打开页面"暂无聊天输入预填接线（composer 控制器私有），
  /// 按文案引导（见下方空态提示句）。
  final VoidCallback? onClose;

  @override
  State<_WaitHint> createState() => _WaitHintState();
}

class _WaitHintState extends State<_WaitHint> {
  Timer? _ticker;
  int _elapsedSec = 0;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _elapsedSec++);
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = widget.colors;
    final stuck = _elapsedSec >= 15;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(
                color: colors.panelHover,
                shape: BoxShape.circle,
              ),
              child: const Center(
                child: SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '正在通过 Agent 的浏览器渲染页面',
              style: TextStyle(
                color: colors.textPrimary,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              widget.url.isEmpty
                  ? '让 Agent 调用 browser_open 打开一个页面'
                  : '让 Agent 对 ${widget.url} 执行操作，帧流将自动刷新',
              textAlign: TextAlign.center,
              style: TextStyle(color: colors.textMuted, fontSize: 12.5),
            ),
            // E17：15s 无帧加显式提示——此前转圈转多久都没说法，用户
            // 分不清是"在加载"还是"帧流断了"，给排查指引。
            if (stuck) ...[
              const SizedBox(height: 10),
              Text(
                '已等待 $_elapsedSec 秒仍未收到帧流：确认 Agent 正在运行，'
                '或关闭该页签返回编辑器',
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.statusWarn, fontSize: 12),
              ),
            ],
            // F11：空态可操作出口——直接关闭该页签返回编辑器。
            if (widget.onClose != null) ...[
              const SizedBox(height: 14),
              OutlinedButton.icon(
                onPressed: widget.onClose,
                icon: const Icon(Icons.close_rounded, size: 15),
                label: const Text('关闭该页签'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
