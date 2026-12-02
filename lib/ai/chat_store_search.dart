part of 'chat_store.dart';

/// 会话全文检索命中项：命中会话 + 消息定位（messageId 为空=仅标题命中）。
class ChatSessionSearchHit {
  ChatSessionSearchHit({
    required this.sessionId,
    required this.title,
    this.messageId,
    this.snippet,
  });

  final String sessionId;
  final String title;

  /// 命中的消息 id（标题命中为 null）：UI 点击后跳转定位到该消息。
  final String? messageId;

  /// 命中行摘录（截断展示用）。
  final String? snippet;

  bool get isTitleHit => messageId == null;
}

/// 跨会话全文检索域（采纳 Cline session search / cli search 口径）：
/// 内存会话标题索引（零成本）+ 按需解压 gzip 会话文件正文匹配，零新依赖
/// 零网络。会话量为 MB 级，故匹配全程有预算保护：
/// - 逐会话分页匹配：单会话最多收录 [maxHitsPerSession] 条命中，防一个
///   高频词把整个结果页刷满；
/// - 总命中数上限 [maxHits]；
/// - 文件扫描数与总耗时上限（逐文件检查，超预算即停在已得结果上）。
extension ChatStoreSearch on ChatStore {
  /// 单会话收录命中数上限（分页保护）。
  static const int maxHitsPerSession = 5;

  /// 单次检索总命中数上限。
  static const int maxHits = 50;

  /// 单次检索最多解压扫描的会话文件数（MB 级项目防卡顿）。
  static const int maxScannedFiles = 200;

  /// 单次检索总耗时预算（超过即返回已得结果，不阻塞 UI 输入）。
  static const Duration searchBudget = Duration(seconds: 5);

  /// 单行摘录长度（rune 截断，防超长行撑爆列表）。
  static const int snippetMaxRunes = 80;

  /// 跨会话检索：返回命中会话与消息定位。空查询返回空列表。
  /// 内存已加载会话直接匹配（标题 + 消息正文）；未加载的会话文件
  /// （超出 50 会话加载上限的历史会话）按预算解压扫描。
  Future<List<ChatSessionSearchHit>> searchSessions(
    String query, {
    int maxHits = ChatStoreSearch.maxHits,
    int maxHitsPerSession = ChatStoreSearch.maxHitsPerSession,
    int maxScannedFiles = ChatStoreSearch.maxScannedFiles,
    Duration budget = ChatStoreSearch.searchBudget,
  }) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final lower = q.toLowerCase();
    final hits = searchLoadedSessions(
      q,
      maxHits: maxHits,
      maxHitsPerSession: maxHitsPerSession,
    );
    final seenSessions = <String>{for (final s in _sessions) s.id};
    final deadline = DateTime.now().add(budget);

    // 1) 内存命中由 searchLoadedSessions 承担（上方已并入 hits）；
    // 2) 磁盘会话文件（未被内存索引覆盖的历史会话）：按预算逐文件解压匹配。
    final root = _projectRoot;
    if (root == null) return hits;
    final dir = Directory(p.join(root, '.my_ide', 'chats'));
    List<FileSystemEntity> files;
    try {
      if (!await dir.exists()) return hits;
      files = await dir.list().toList();
    } catch (_) {
      return hits;
    }
    final jsonFiles = files
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList()
      // 新的会话文件优先（路径前缀即创建时刻的 radix36，字典序≈时序）。
      ..sort((a, b) => b.path.compareTo(a.path));
    var scanned = 0;
    for (final f in jsonFiles) {
      if (hits.length >= maxHits) break;
      if (scanned >= maxScannedFiles) break;
      if (DateTime.now().isAfter(deadline)) break;
      final sessionId = p.basenameWithoutExtension(f.path);
      if (seenSessions.contains(sessionId)) continue;
      seenSessions.add(sessionId);
      scanned++;
      Map<String, dynamic>? j;
      try {
        j = await _ChatCodec.readJsonFile(f);
      } catch (_) {
        // 损坏/超预算文件跳过（既有隔离语义由 loadForProject 承担）。
        continue;
      }
      if (j == null) continue;
      final title = '${j['title'] ?? '新对话'}';
      var perSession = 0;
      if (title.toLowerCase().contains(lower)) {
        hits.add(ChatSessionSearchHit(
          sessionId: sessionId,
          title: title,
          snippet: title,
        ));
        perSession++;
      }
      if (perSession >= maxHitsPerSession) continue;
      final rawMessages = j['messages'];
      if (rawMessages is! List) continue;
      for (final raw in rawMessages) {
        if (perSession >= maxHitsPerSession || hits.length >= maxHits) break;
        if (raw is! Map) continue;
        final m = Map<String, dynamic>.from(raw);
        final role = '${m['role'] ?? ''}';
        if (role != 'user' && role != 'assistant') continue;
        final text = '${m['text'] ?? ''}';
        if (!text.toLowerCase().contains(lower)) continue;
        hits.add(ChatSessionSearchHit(
          sessionId: sessionId,
          title: title,
          messageId: '${m['id'] ?? ''}'.trim().isEmpty
              ? null
              : '${m['id']}'.trim(),
          snippet: _searchSnippet(text, lower),
        ));
        perSession++;
      }
    }
    return hits;
  }

  /// 同步内存检索（"输入即过滤"的即时通道）：只匹配已加载会话（含归档），
  /// 零 IO。标题命中（messageId=null）+ 正文命中（带 messageId 与摘录），
  /// 与全量 [searchSessions] 同口径的分页/总命中上限。
  List<ChatSessionSearchHit> searchLoadedSessions(
    String query, {
    int maxHits = ChatStoreSearch.maxHits,
    int maxHitsPerSession = ChatStoreSearch.maxHitsPerSession,
  }) {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final lower = q.toLowerCase();
    final hits = <ChatSessionSearchHit>[];
    for (final s in _sessions) {
      if (hits.length >= maxHits) return hits;
      var perSession = 0;
      if (s.title.toLowerCase().contains(lower)) {
        hits.add(ChatSessionSearchHit(
          sessionId: s.id,
          title: s.title,
          snippet: s.title,
        ));
        perSession++;
      }
      if (perSession >= maxHitsPerSession) continue;
      for (final m in s.messages) {
        if (perSession >= maxHitsPerSession || hits.length >= maxHits) break;
        if (m.role != 'user' && m.role != 'assistant') continue;
        final text = m.text;
        if (!text.toLowerCase().contains(lower)) continue;
        hits.add(ChatSessionSearchHit(
          sessionId: s.id,
          title: s.title,
          messageId: m.id,
          snippet: _searchSnippet(text, lower),
        ));
        perSession++;
      }
    }
    return hits;
  }

  /// 命中行摘录：取首个命中行的前后文窗（截断到 snippetMaxRunes runes）。
  String _searchSnippet(String text, String lowerQuery) {
    final lines = text.split('\n');
    for (final line in lines) {
      final idx = line.toLowerCase().indexOf(lowerQuery);
      if (idx < 0) continue;
      final start = idx > 20 ? idx - 20 : 0;
      final raw = line.substring(start);
      return raw.runes.length > snippetMaxRunes
          ? '${clipRunes(raw, snippetMaxRunes)}…'
          : raw;
    }
    return text.runes.length > snippetMaxRunes
        ? '${clipRunes(text, snippetMaxRunes)}…'
        : text;
  }
}