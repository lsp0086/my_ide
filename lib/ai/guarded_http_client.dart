import 'dart:async';
import 'dart:io';

/// 网络门禁版连接工厂，fetch_url 与 @url 共用。
///
/// 职责：解析一次 → 全量判私网 → 钉住已校验 IP 建连，之后再按需做 TLS 升级。
///
/// 为什么必须自己补 TLS：Dart SDK 的 `_ConnectionTarget.connect`
/// （dart-sdk/lib/_http/http_impl.dart）里，只要 `connectionFactory != null`
/// 就直接跳过 `SecureSocket.startConnect` 分支，把工厂返回的裸 `Socket`
/// 当成传输层使用——不再有任何 TLS 握手。此前工厂返回的是
/// `Socket.startConnect()` 的裸连接，于是 https 请求以明文 HTTP 打到 443，
/// 对端读到非 TLS 首字节即断开，表现为
/// `HttpException: Connection closed before full header was received`；
/// 所有 https 抓取（fetch_url 与 @url）因此一直不可用，只有 http:// 偶有成功。
///
/// 修复口径：https 时对已连通的裸 socket 做 `SecureSocket.secure` 升级，
/// SNI 与证书校验按域名（`url.host`）进行，TCP 连接仍钉在已校验 IP 上，
/// SSRF / DNS 轮转防护不降级；握手失败先 destroy 再抛，不留半开连接。
typedef HostResolver = Future<List<InternetAddress>?> Function(String host);
typedef ResolvedRejecter = Future<String?> Function(Uri url);

/// 与 HttpClient.connectionFactory 同签名（SDK 未导出该 typedef）。
Future<ConnectionTask<Socket>> Function(Uri url, String? proxyHost, int? proxyPort)
guardedConnectionFactory({
  required HostResolver resolveHost,
  required ResolvedRejecter rejectResolved,
  Duration connectTimeout = const Duration(seconds: 8),
  Duration handshakeTimeout = const Duration(seconds: 5),
}) {
  // 请求级解析缓存：同一 host 首次连接解析一次，本请求后续连接
  // （keep-alive/重连）直用该地址集，消除重复 DNS 的轮转窗口。
  final cache = <String, List<InternetAddress>?>{};
  return (Uri url, String? proxyHost, int? proxyPort) {
    if (proxyHost != null) {
      throw StateError('拒绝代理抓取');
    }
    Socket? live;
    Future<Socket> connect() async {
      final host = url.host;
      if (!cache.containsKey(host)) {
        cache[host] = await resolveHost(host);
      }
      final checked = cache[host] ?? const <InternetAddress>[];
      if (checked.isEmpty) {
        final why = await rejectResolved(url);
        throw StateError(why ?? '无允许的解析地址：$host');
      }
      final port = url.hasPort ? url.port : (url.scheme == 'https' ? 443 : 80);
      final raw = await Socket.connect(
        checked.first,
        port,
        timeout: connectTimeout,
      );
      live = raw;
      if (url.scheme != 'https') return raw;
      try {
        final secured = await SecureSocket.secure(
          raw,
          host: host,
        ).timeout(handshakeTimeout);
        live = secured;
        return secured;
      } catch (e) {
        // 升级失败：裸连接已交给 secure()，销毁后重抛，避免连接泄漏。
        try {
          raw.destroy();
        } catch (_) {}
        live = null;
        rethrow;
      }
    }

    // 工厂签名要求同步返回 ConnectionTask，连接动作在 connect() 里异步推进。
    return Future<ConnectionTask<Socket>>.sync(
      () => ConnectionTask.fromSocket(connect(), () {
        try {
          live?.destroy();
        } catch (_) {}
      }),
    );
  };
}
