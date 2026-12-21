import 'dart:convert';
import 'dart:io';

import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'chat_catalog.dart';
import 'chat_reply.dart';

/// 持久化在会话中的书籍卡片摘要（封面、来源、章节数、是否曾加入书架）。
class AiBookSnapshot {
  const AiBookSnapshot({
    required this.title,
    this.author = '',
    this.kind = 'novel',
    this.coverUrl,
    this.sourceName,
    this.bookUrl,
    this.chapterCount = 0,
    this.intro,
  });

  final String title;
  final String author;
  final String kind;
  final String? coverUrl;
  final String? sourceName;
  final String? bookUrl;
  final int chapterCount;
  final String? intro;

  Map<String, dynamic> toJson() => {
    'title': title,
    'author': author,
    'kind': kind,
    if (coverUrl != null) 'coverUrl': coverUrl,
    if (sourceName != null) 'sourceName': sourceName,
    if (bookUrl != null) 'bookUrl': bookUrl,
    'chapterCount': chapterCount,
    if (intro != null) 'intro': intro,
  };

  factory AiBookSnapshot.fromJson(Map json) => AiBookSnapshot(
    title: json['title']?.toString() ?? '',
    author: json['author']?.toString() ?? '',
    kind: switch (json['kind']?.toString()) {
      'comic' => 'comic',
      'audio' => 'audio',
      _ => 'novel',
    },
    coverUrl: json['coverUrl']?.toString(),
    sourceName: json['sourceName']?.toString(),
    bookUrl: json['bookUrl']?.toString(),
    chapterCount: (json['chapterCount'] as num?)?.toInt() ?? 0,
    intro: json['intro']?.toString(),
  );
}

/// 一轮 AI 对话记录（支持持久化 + 内存中附带实时可入架的 [catalog]）。
class AiChatTurn {
  AiChatTurn({
    required this.id,
    required this.question,
    required this.raw,
    required this.reply,
    this.catalog,
    this.notice,
    this.activities = const [],
    this.durationMs = 0,
    this.bookSnapshot,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  final String id;
  final String question;
  final String raw;
  final ChatReply reply;

  /// 运行期核对完成的完整目录与正文缓存（供用户点击「加入书架」立即落库）。
  final ChatCatalog? catalog;
  final String? notice;
  final List<AgentActivity> activities;
  final int durationMs;
  final AiBookSnapshot? bookSnapshot;
  final DateTime createdAt;

  AiChatTurn copyWith({
    ChatCatalog? catalog,
    String? notice,
    List<AgentActivity>? activities,
    AiBookSnapshot? bookSnapshot,
  }) => AiChatTurn(
    id: id,
    question: question,
    raw: raw,
    reply: reply,
    catalog: catalog ?? this.catalog,
    notice: notice ?? this.notice,
    activities: activities ?? this.activities,
    durationMs: durationMs,
    bookSnapshot: bookSnapshot ?? this.bookSnapshot,
    createdAt: createdAt,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'question': question,
    'raw': raw,
    if (notice != null) 'notice': notice,
    'activities': [for (final a in activities) a.toJson()],
    'durationMs': durationMs,
    if (bookSnapshot != null) 'bookSnapshot': bookSnapshot!.toJson(),
    'createdAt': createdAt.millisecondsSinceEpoch,
  };

  factory AiChatTurn.fromJson(Map json) {
    final raw = json['raw']?.toString() ?? '';
    ChatReply reply;
    try {
      reply = ChatReply.parse(raw);
    } catch (_) {
      reply = ChatReply(raw, const []);
    }
    final rawActivities = json['activities'];
    final activities = rawActivities is List
        ? [
            for (final item in rawActivities)
              if (item is Map) AgentActivity.fromJson(item),
          ]
        : const <AgentActivity>[];
    final snap = json['bookSnapshot'];
    return AiChatTurn(
      id: json['id']?.toString() ?? const Uuid().v4(),
      question: json['question']?.toString() ?? '',
      raw: raw,
      reply: reply,
      notice: json['notice']?.toString(),
      activities: activities,
      durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
      bookSnapshot: snap is Map ? AiBookSnapshot.fromJson(snap) : null,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        (json['createdAt'] as num?)?.toInt() ?? 0,
      ),
    );
  }
}

/// 单个 AI 会话（参考 Kelivo Conversation：支持置顶、重命名、更新时间排序）。
class AiChatSession {
  AiChatSession({
    required this.id,
    required this.title,
    this.isPinned = false,
    this.modelChoice,
    this.turns = const [],
    this.contextSummary = '',
    this.summarizedTurnCount = 0,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) : createdAt = createdAt ?? DateTime.now(),
       updatedAt = updatedAt ?? DateTime.now();

  final String id;
  final String title;
  final bool isPinned;

  /// Null follows the global default. This stores only a secure-profile ID
  /// and optional model name; API URLs and credentials never enter a session.
  final SessionModel? modelChoice;
  String? get apiId => modelChoice?.serviceId;
  String? get apiModel => modelChoice?.model;
  final List<AiChatTurn> turns;

  /// 超出上下文上限时自动压缩生成的早期对话滚动摘要（仅发给模型，不删除界面展示的历史轮次）。
  final String contextSummary;

  /// 已被压缩进 [contextSummary] 的前序轮次数量。
  final int summarizedTurnCount;
  final DateTime createdAt;
  final DateTime updatedAt;

  AiChatSession copyWith({
    String? title,
    bool? isPinned,
    SessionModel? modelChoice,
    bool useDefaultModel = false,
    List<AiChatTurn>? turns,
    String? contextSummary,
    int? summarizedTurnCount,
    DateTime? updatedAt,
  }) => AiChatSession(
    id: id,
    title: title ?? this.title,
    isPinned: isPinned ?? this.isPinned,
    modelChoice: useDefaultModel ? null : modelChoice ?? this.modelChoice,
    turns: turns ?? this.turns,
    contextSummary: contextSummary ?? this.contextSummary,
    summarizedTurnCount: summarizedTurnCount ?? this.summarizedTurnCount,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'isPinned': isPinned,
    if (modelChoice case final choice?)
      'modelChoice': {'serviceId': choice.serviceId, 'model': ?choice.model},
    'turns': [for (final t in turns) t.toJson()],
    if (contextSummary.isNotEmpty) 'contextSummary': contextSummary,
    if (summarizedTurnCount > 0) 'summarizedTurnCount': summarizedTurnCount,
    'createdAt': createdAt.millisecondsSinceEpoch,
    'updatedAt': updatedAt.millisecondsSinceEpoch,
  };

  factory AiChatSession.fromJson(Map json) {
    final rawTurns = json['turns'];
    final choice = json['modelChoice'];
    return AiChatSession(
      id: json['id']?.toString() ?? const Uuid().v4(),
      title: json['title']?.toString() ?? '新对话',
      isPinned: json['isPinned'] == true,
      modelChoice: switch (choice) {
        {'serviceId': final String id} when id.isNotEmpty => (
          serviceId: id,
          model: choice.containsKey('model')
              ? (choice['model'] is String ? choice['model'] as String : '')
              : null,
        ),
        null => null,
        // A damaged explicit choice must not redirect history to the default.
        _ => (serviceId: '', model: null),
      },
      turns: rawTurns is List
          ? [
              for (final item in rawTurns)
                if (item is Map) AiChatTurn.fromJson(item),
            ]
          : const [],
      contextSummary: json['contextSummary']?.toString() ?? '',
      summarizedTurnCount: (json['summarizedTurnCount'] as num?)?.toInt() ?? 0,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        (json['createdAt'] as num?)?.toInt() ?? 0,
      ),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        (json['updatedAt'] as num?)?.toInt() ?? 0,
      ),
    );
  }
}

/// 本地多会话持久化仓库（按更新时间倒序，置顶会话优先）。
/// 完整目录（[ChatCatalog]）按 turnId 缓存在内存 + 应用数据目录 JSON 文件中，
/// 避免退出重进 AI 页面或重启 App 后丢失已核对结果而被迫「重试查询」。
class ChatSessionStore {
  ChatSessionStore({this._prefs});

  static const _sessionsKey = 'reader_agent.sessions.v1';
  static const _activeKey = 'reader_agent.active_session.v1';
  static const _catalogDirName = 'ai_chat_catalogs';
  static const _maxSessions = 40;
  static const _uuid = Uuid();

  /// 进程内缓存：退出并重新进入 AI 对话页时 0ms 还原完整 [ChatCatalog]（含 verifiedText）。
  static final Map<String, ChatCatalog> _memoryCatalogs = {};

  SharedPreferences? _prefs;
  Directory? _catalogDir;

  Future<SharedPreferences> _ensure() async =>
      _prefs ??= await SharedPreferences.getInstance();

  Future<Directory?> _ensureCatalogDir() async {
    if (_catalogDir != null) return _catalogDir;
    try {
      final base = await getApplicationSupportDirectory();
      final dir = Directory(p.join(base.path, _catalogDirName));
      if (!await dir.exists()) await dir.create(recursive: true);
      return _catalogDir = dir;
    } catch (_) {
      return null;
    }
  }

  static String _safeFileName(String turnId) =>
      '${turnId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_')}.json';

  Future<void> _writeCatalog(String turnId, ChatCatalog catalog) async {
    _memoryCatalogs[turnId] = catalog;
    final dir = await _ensureCatalogDir();
    if (dir == null) return;
    try {
      final file = File(p.join(dir.path, _safeFileName(turnId)));
      await file.writeAsString(jsonEncode(catalog.toJson()), flush: false);
    } catch (_) {}
  }

  Future<ChatCatalog?> _readCatalog(String turnId) async {
    final mem = _memoryCatalogs[turnId];
    if (mem != null) return mem;
    final dir = await _ensureCatalogDir();
    if (dir == null) return null;
    try {
      final file = File(p.join(dir.path, _safeFileName(turnId)));
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final catalog = ChatCatalog.tryFromJson(decoded);
      if (catalog != null) _memoryCatalogs[turnId] = catalog;
      return catalog;
    } catch (_) {
      return null;
    }
  }

  Future<void> _pruneCatalogs(Iterable<AiChatSession> keptSessions) async {
    final keptIds = <String>{
      for (final s in keptSessions)
        for (final t in s.turns) t.id,
    };
    _memoryCatalogs.removeWhere((id, _) => !keptIds.contains(id));
    final dir = await _ensureCatalogDir();
    if (dir == null) return;
    try {
      final keptFiles = {for (final id in keptIds) _safeFileName(id)};
      await for (final entity in dir.list()) {
        if (entity is File && !keptFiles.contains(p.basename(entity.path))) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<List<AiChatSession>> _hydrateCatalogs(
    List<AiChatSession> sessions,
  ) async {
    final hydrated = <AiChatSession>[];
    for (final session in sessions) {
      var changed = false;
      final nextTurns = <AiChatTurn>[];
      for (final turn in session.turns) {
        if (turn.catalog == null &&
            (turn.reply.catalog || turn.bookSnapshot != null)) {
          final restored = await _readCatalog(turn.id);
          if (restored != null) {
            nextTurns.add(turn.copyWith(catalog: restored));
            changed = true;
            continue;
          }
        }
        nextTurns.add(turn);
      }
      hydrated.add(changed ? session.copyWith(turns: nextTurns) : session);
    }
    return hydrated;
  }

  Future<List<AiChatSession>> loadAll() async {
    final prefs = await _ensure();
    final raw = prefs.getString(_sessionsKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      final sessions = [
        for (final item in list)
          if (item is Map) AiChatSession.fromJson(item),
      ];
      _sort(sessions);
      return await _hydrateCatalogs(sessions);
    } catch (_) {
      return [];
    }
  }

  Future<String?> getActiveSessionId() async =>
      (await _ensure()).getString(_activeKey);

  Future<void> setActiveSessionId(String? id) async {
    final prefs = await _ensure();
    if (id == null || id.isEmpty) {
      await prefs.remove(_activeKey);
    } else {
      await prefs.setString(_activeKey, id);
    }
  }

  AiChatSession newSession({String title = '新对话'}) =>
      AiChatSession(id: _uuid.v4(), title: title);

  Future<List<AiChatSession>> saveSession(AiChatSession session) async {
    for (final turn in session.turns) {
      if (turn.catalog != null) {
        await _writeCatalog(turn.id, turn.catalog!);
      }
    }
    final sessions = await loadAll();
    final idx = sessions.indexWhere((s) => s.id == session.id);
    if (idx >= 0) {
      sessions[idx] = session;
    } else {
      sessions.insert(0, session);
    }
    _sort(sessions);
    if (sessions.length > _maxSessions) {
      // 保留所有置顶会话与最近的非置顶会话。
      final pinned = sessions.where((s) => s.isPinned).toList();
      final unpinned = sessions.where((s) => !s.isPinned).toList();
      final keepUnpinned = (_maxSessions - pinned.length).clamp(
        0,
        _maxSessions,
      );
      sessions
        ..clear()
        ..addAll(pinned)
        ..addAll(unpinned.take(keepUnpinned));
    }
    await _persist(sessions);
    await _pruneCatalogs(sessions);
    return sessions;
  }

  Future<List<AiChatSession>> deleteSession(String id) async {
    final sessions = await loadAll();
    sessions.removeWhere((s) => s.id == id);
    await _persist(sessions);
    await _pruneCatalogs(sessions);
    return sessions;
  }

  Future<List<AiChatSession>> clearUnpinned() async {
    final sessions = await loadAll();
    sessions.removeWhere((s) => !s.isPinned);
    await _persist(sessions);
    await _pruneCatalogs(sessions);
    return sessions;
  }

  Future<void> _persist(List<AiChatSession> sessions) async {
    final prefs = await _ensure();
    await prefs.setString(
      _sessionsKey,
      jsonEncode([for (final s in sessions) s.toJson()]),
    );
  }

  static void _sort(List<AiChatSession> sessions) {
    sessions.sort((a, b) {
      if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
      return b.updatedAt.compareTo(a.updatedAt);
    });
  }

  static String deriveTitle(String firstQuestion) {
    final clean = firstQuestion.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.isEmpty) return '新对话';
    final runes = clean.runes.toList();
    if (runes.length <= 22) return clean;
    return '${String.fromCharCodes(runes.take(22))}…';
  }
}
