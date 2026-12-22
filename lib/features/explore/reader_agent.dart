import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/reader_agent/night_reader_chat_model.dart';
import 'package:night_reader/core/reader_agent/site_blacklist.dart';

import 'chat_reply.dart';

typedef AgentMessage = ({String role, String content});

/// Search uses Kelivo's search_web(query) contract. Keep actual URLs on the
/// device. Only public, structurally valid results can enter chapter checks.
class ReaderAgent {
  ReaderAgent(this.services);
  final AgentServices services;
  final candidates = <Uri>{};

  static const _book = {
    'type': 'object',
    'properties': {
      'title': {'type': 'string', 'maxLength': 120},
      'author': {'type': 'string', 'maxLength': 100},
      'kind': {
        'type': 'string',
        'enum': ['novel', 'comic', 'audio'],
      },
    },
    'required': ['title', 'kind'],
  };

  static Map<String, dynamic> tool(
    String name,
    String description,
    Map<String, Object> properties,
    List<String> requiredFields,
  ) => {
    'type': 'function',
    'function': {
      'name': name,
      'description': description,
      'parameters': {
        'type': 'object',
        'properties': properties,
        'required': requiredFields,
        'additionalProperties': false,
      },
    },
  };

  static final _catalog = tool(
    'find_chapters',
    '查找章節。book.title 保留讀者指定的書名。若是分冊名、副標題或別名，務必另填 searchTitle 為最通用的系列名或正式書名。只給作品名時從第一章開始。',
    {
      'book': _book,
      'searchTitle': {
        'type': 'string',
        'description': '只填同一作品的通行書名或所屬系列名，不含冊號、作者或搜尋關鍵字。',
        'maxLength': 80,
      },
      'chapter': {'type': 'integer', 'minimum': 1, 'maximum': 999999},
      'count': {'type': 'integer', 'minimum': 1, 'maximum': 20},
    },
    ['book'],
  );
  static final _recommend = tool(
    'recommend_books',
    '推薦一到三部作品。讀者指定小說或漫畫時，推薦文字與所有書卡都只列指定類別。',
    {
      'books': {'type': 'array', 'items': _book, 'minItems': 1, 'maxItems': 3},
      'text': {'type': 'string'},
    },
    ['books', 'text'],
  );
  static final _search = tool(
    'search_web',
    '搜尋作品名、作者、章號的公開網頁。網站過濾器自動傳回不重複的候選網域，尚未核對內容。',
    {
      'query': {'type': 'string', 'maxLength': 200},
    },
    ['query'],
  );

  Future<String> ask(
    List<AgentMessage> history,
    CancelToken token, {
    AgentActivityCallback? onActivity,
  }) async {
    final messages = [
      for (final m in history)
        <String, dynamic>{'role': m.role, 'content': m.content},
    ];
    final searches = <String>{};
    final tools = [
      _catalog,
      _recommend,
      if (services.config.engine != SearchEngine.disabled) _search,
    ];
    final previousActivity = services.onActivity;
    if (onActivity != null) services.onActivity = onActivity;
    try {
      var previousSearches = 0;
      final result = await runNightReaderAgent(
        services: services,
        token: token,
        history: messages,
        tools: tools,
        maxToolCalls: 6,
        maxIterations: 3,
        priority: const {'find_chapters', 'recommend_books'},
        available: (name) => name != 'search_web' || searches.length < 2,
        beforePlan: (round) {
          if (round > 0 && searches.length == previousSearches) {
            throw const AgentFailure('搜尋指令重複或已達上限，請指定作品和章號。');
          }
          previousSearches = searches.length;
          onActivity?.call(
            AgentActivity(
              kind: AgentActivityKind.thinking,
              title: round == 0 ? '正在理解你的需求…' : '正在综合搜索结果…',
            ),
          );
        },
        invoke: (name, args) async {
          switch (name) {
            case 'search_web':
              final query = args['query'];
              if (services.config.engine == SearchEngine.disabled ||
                  query is! String ||
                  query.trim().isEmpty ||
                  query.length > 200 ||
                  discoveryText(query) != query) {
                throw const AgentFailure('搜尋指令無效，請指定作品和章號。');
              }
              final normalized = query.trim();
              final allowed = searches.length < 2 && searches.add(normalized);
              onActivity?.call(
                AgentActivity(
                  kind: AgentActivityKind.searching,
                  title: allowed
                      ? '调用 search_web：$normalized'
                      : '已略過重複或超出上限的搜尋',
                ),
              );
              final batch = await SiteBlacklist.validateResults(
                allowed
                    ? await services.search(normalized, token)
                    : const <Uri>[],
              );
              if (token.isCancelled) throw token.cancelError!;
              candidates.addAll(batch.pages);
              onActivity?.call(
                AgentActivity(
                  kind: AgentActivityKind.searching,
                  title: 'search_web 返回 ${batch.hosts.length} 個候選站點',
                  detail: batch.hosts.take(5).join(' · '),
                  done: true,
                ),
              );
              return {
                'items': [
                  for (final host in batch.hosts) {'host': host},
                ],
                'verified': false,
                if (!allowed) 'skipped': true,
              };
            case 'find_chapters':
              final chapter = args['chapter'];
              final book = args['book'];
              if (chapter != null &&
                      (chapter is! int || chapter < 1 || chapter > 999999) ||
                  book is! Map) {
                throw const FormatException();
              }
              final title = book['title']?.toString() ?? '';
              onActivity?.call(
                AgentActivity(
                  kind: AgentActivityKind.verifying,
                  title: '调用 find_chapters（查找目录）',
                  detail: [
                    if (title.isNotEmpty) '《$title》',
                    if (chapter != null) '第 $chapter 章',
                  ].join(' · '),
                  done: true,
                ),
              );
              return AgentDone(
                _result(
                  'catalog',
                  [book],
                  count: args['count'] ?? 3,
                  searchTitle: args['searchTitle'],
                  chapter: chapter,
                ),
              );
            case 'recommend_books':
              final books = args['books'];
              onActivity?.call(
                AgentActivity(
                  kind: AgentActivityKind.verifying,
                  title: '调用 recommend_books（推荐书单）',
                  detail: books is List ? '返回 ${books.length} 部作品' : null,
                  done: true,
                ),
              );
              return AgentDone(_result('recommend', books, text: args['text']));
            default:
              throw const AgentFailure('模型要求了不支援的工具。');
          }
        },
      );
      if (result is AgentDone<String>) return result.value;
      if (result is! String || result.trim().isEmpty) {
        throw const AgentFailure('模型沒有回覆，請確認支援工具呼叫。');
      }
      // Plain model text never constitutes a command, even if it looks like JSON.
      return jsonEncode({
        'action': 'chat',
        'text': discoveryText(result),
        'books': [],
      });
    } finally {
      services.onActivity = previousActivity;
    }
  }

  String _result(
    String action,
    Object? books, {
    Object? text = '',
    Object? count = 3,
    Object? searchTitle,
    int? chapter,
  }) {
    if (books is! List ||
        books.isEmpty ||
        books.length > 3 ||
        text is! String ||
        count is! int ||
        count < 1 ||
        count > 20) {
      throw const FormatException();
    }
    for (final book in books) {
      if (book is! Map ||
          book['title'] is! String ||
          book['author'] != null && book['author'] is! String ||
          !{'comic', 'novel', 'audio'}.contains(book['kind'])) {
        throw const FormatException();
      }
      final title = book['title'] as String;
      final author = book['author'] as String? ?? '';
      if (title.trim().isEmpty ||
          title.length > 120 ||
          author.length > 100 ||
          discoveryText('$title $author') != '$title $author' ||
          RegExp(r'[\r\n]').hasMatch('$title $author')) {
        throw const FormatException();
      }
    }
    return jsonEncode({
      'action': action,
      if (searchTitle is String && validSearchTitle(searchTitle))
        'searchTitle': searchTitle.trim(),
      'books': [
        for (final b in books)
          {'title': b['title'], 'author': b['author'] ?? '', 'kind': b['kind']},
      ],
      'text': discoveryText(text),
      'count': count,
      'chapter': chapter,
    });
  }
}
