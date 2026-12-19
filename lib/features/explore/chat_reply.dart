import 'dart:convert';

import 'package:night_reader/core/source/public_chapter_page.dart';

String discoveryText(String text) => text.replaceAll(
  RegExp(
    r'''data:image/[^\s"'<>]+|https?://[^\s"'<>]+|[A-Za-z0-9+/]{256,}={0,2}''',
    caseSensitive: false,
  ),
  '[已省略]',
);

typedef Suggestion = ({String title, String author, String kind});

bool validSearchTitle(String title) =>
    title.trim().isNotEmpty &&
    title.length <= 80 &&
    discoveryText(title) == title &&
    !RegExp(r'[\x00-\x1f/?&=#@]|www\.', caseSensitive: false).hasMatch(title);

class ChatReply {
  const ChatReply(
    this.text,
    this.books, {
    this.catalog = false,
    this.count = 3,
    this.chapter,
    this.searchTitle,
  });
  final String text;
  final List<Suggestion> books;
  final bool catalog;
  final int count;
  final int? chapter;
  // A search hint only. The reader still verifies the requested title.
  final String? searchTitle;

  ChatReply _recommendations(String question) {
    if (books.isEmpty) return this;
    final request = question.replaceAll(RegExp(r'《[^《》]*》'), '');
    final novel = RegExp(
      r'小[說说]|\bnovels?\b',
      caseSensitive: false,
    ).hasMatch(request);
    final comic = RegExp(
      r'漫[畫画]|\b(?:comics?|manga)\b',
      caseSensitive: false,
    ).hasMatch(request);
    if (novel == comic ||
        RegExp(
          r'不要|不想|排除|除了|別推|别推|\b(?:no|not|except)\b',
          caseSensitive: false,
        ).hasMatch(request)) {
      return this;
    }
    final kind = novel ? 'novel' : 'comic';
    final matching = books.where((b) => b.kind == kind).toList();
    if (matching.length == books.length) return this;
    // The model's summary can still recommend the removed cards. Keep the
    // visible titles in the next turn so a follow-up refers to the same list.
    if (matching.isEmpty) {
      return ChatReply('這次沒有符合類別的${novel ? '小說' : '漫畫'}推薦，請換個題材再試。', const []);
    }
    return ChatReply(
      '可以試試${matching.map((b) => '《${b.title}》').join('、')}。',
      matching,
    );
  }

  // Some OpenAI-compatible services ignore the JSON instructions. A direct
  // request for updates must never fall back to an invented answer or URL.
  ChatReply resolve(
    String question,
    List<Suggestion> previous, {
    ChatReply? lastQuery,
  }) {
    final retryFree = RegExp(
      r'免[費费]|白嫖|不要[錢钱]|[換换].{0,4}[源站]|不[要想].{0,3}付[費费]|微博|知乎|[貼贴]吧|[圖图]片|[圖图]床|直[鏈链連连]',
    ).hasMatch(question);
    final number = publicNumber(question.replaceAll(RegExp(r'《[^《》]*》'), ''));
    final recent = RegExp(
      r'(?:最近|最新|最後|最后|近)\s*(?:的\s*)?([0-9]{1,3}|二十|十[一二三四五六七八九]?|[一二兩两三四五六七八九])\s*[話话章回]',
    ).firstMatch(question);
    final direct = RegExp(
      r'最新|更新到|更到|更了|目[錄录]|哪[裡里]看|在哪看|[鏈链連连]接|[連链]結|最近\s*的?\s*[幾几]?[話话章回]|第[幾几][話话章]|多少[話话章回]|直接給我|直接给我|幫我整理|帮我整理|latest chapter|(?:想看|要看|找).{0,8}《',
      caseSensitive: false,
    );
    final link = RegExp(
      r'https?://|www\.',
      caseSensitive: false,
    ).hasMatch(text);
    final recommendation = RegExp(r'推[薦荐]|[換换]一本|[類类]似作品').hasMatch(question);
    if (!catalog &&
        !link &&
        recommendation &&
        number == null &&
        recent == null) {
      return _recommendations(question);
    }
    final named = RegExp(r'^(.+?)\s*(漫[畫画]|小[說说])$')
        .firstMatch(question.trim());
    final namedWork =
        named != null &&
        books.length == 1 &&
        (named[1] == books.single.title ||
            named[1] == '《${books.single.title}》') &&
        books.single.kind == (named[2]!.startsWith('漫') ? 'comic' : 'novel');
    if (!catalog &&
        !link &&
        !namedWork &&
        !retryFree &&
        number == null &&
        recent == null &&
        !direct.hasMatch(question)) {
      return _recommendations(question);
    }
    final titles = RegExp(r'《([^《》\n]{1,120})》').allMatches(question);
    if (titles.length > 1) return const ChatReply('想先查哪一部作品的目錄？', []);
    final quoted = titles.firstOrNull?.group(1)?.trim();
    final request = quoted == null
        ? question
        : question.replaceFirst('《$quoted》', '');
    final kind = RegExp('小[說说]').hasMatch(request)
        ? 'novel'
        : RegExp('漫[画畫]').hasMatch(request)
        ? 'comic'
        : RegExp('有[聲声][書书]|[聽听][書书]|廣播劇|广播剧').hasMatch(request)
        ? 'audio'
        : null;
    final choices = (books.isNotEmpty ? books : previous)
        .where((b) => kind == null || b.kind == kind)
        .toList();
    final focus = choices
        .where(
          (b) => quoted != null
              ? publicKey(b.title) == publicKey(quoted)
              : question.contains(b.title),
        )
        .toList();
    Suggestion? selected;
    if (focus.length == 1) {
      selected = focus.single;
    } else if (quoted != null &&
        quoted.isNotEmpty &&
        !RegExp(r'https?://|www\.', caseSensitive: false).hasMatch(quoted) &&
        (kind != null || RegExp('[話话章回]').hasMatch(request))) {
      selected = (
        title: quoted,
        author: '',
        kind: kind ?? (RegExp('[章回]').hasMatch(request) ? 'novel' : 'comic'),
      );
    } else if (choices.length == 1 && quoted == null) {
      selected = choices.single;
    }
    if (selected == null) return const ChatReply('想查哪一部作品的目錄？請告訴我書名和類別。', []);
    final retry =
        retryFree &&
        lastQuery != null &&
        lastQuery.books.single.title == selected.title &&
        lastQuery.books.single.kind == selected.kind;
    final n = recent?.group(1)?.replaceAll(RegExp('[兩两]'), '二');
    const digits = '零一二三四五六七八九十';
    final limit = n == null
        ? (retry ? lastQuery.count : count)
        : int.tryParse(n) ??
              (n == '二十'
                  ? 20
                  : n.length == 2
                  ? 10 + digits.indexOf(n[1])
                  : digits.indexOf(n));
    final latest = recent != null || RegExp('最近|最新|更新到|更到').hasMatch(question);
    return ChatReply(
      '',
      [selected],
      catalog: true,
      searchTitle: books.singleOrNull == selected ? searchTitle : null,
      count: limit.clamp(1, 20),
      chapter:
          number ??
          (latest
              ? null
              : retry
              ? lastQuery.chapter
              : chapter),
    );
  }

  String catalogHistory({String? status}) => jsonEncode({
    'action': 'catalog',
    'text': '',
    'count': count,
    if (chapter != null) 'chapter': chapter,
    if (searchTitle != null) 'searchTitle': searchTitle,
    if (status != null) 'result': {'status': status},
    'books': [
      for (final b in books)
        {'title': b.title, 'author': b.author, 'kind': b.kind},
    ],
  });

  factory ChatReply.parse(String raw) {
    final content = raw
        .trim()
        .replaceFirst(RegExp(r'^```(?:json)?\s*'), '')
        .replaceFirst(RegExp(r'\s*```$'), '');
    if (content.isEmpty) throw const FormatException();
    Object? data;
    try {
      data = jsonDecode(content);
    } on FormatException {
      if (content.startsWith('{')) rethrow;
      return ChatReply(content, const []);
    }
    if (data case {'books': final List books}) {
      final action = data['action'];
      if (action != null &&
          !{'chat', 'recommend', 'catalog'}.contains(action)) {
        throw const FormatException();
      }
      final text = data['text'] ?? (action == 'catalog' ? '' : null);
      if (text is! String) throw const FormatException();
      final result = <Suggestion>[];
      for (final item in books) {
        if (item case {
          'title': final String title,
          'kind': final String kind,
        }) {
          if (!{'novel', 'comic', 'audio'}.contains(kind) ||
              title.trim().isEmpty ||
              title.length > 120 ||
              RegExp(
                r'https?://|[\r\n]',
                caseSensitive: false,
              ).hasMatch(title)) {
            continue;
          }
          final author = item['author'];
          final book = (
            title: title.trim(),
            author: author is String && author.length <= 100
                ? author.trim()
                : '',
            kind: kind,
          );
          if (!result.contains(book)) result.add(book);
          if (result.length == 3) break;
        }
      }
      if (text.trim().isNotEmpty || result.isNotEmpty || action == 'catalog') {
        // 有的模型把推薦理由的換行多跳脫了一次。只還原換行，保留書名原文。
        final message = action == 'recommend'
            ? text.replaceAllMapped(
                RegExp(r'《[^《》\r\n]*》|\\r\\n|\\n'),
                (match) => match[0]!.startsWith('《') ? match[0]! : '\n',
              )
            : text;
        final hint = data['searchTitle'];
        return ChatReply(
          message.trim(),
          result,
          searchTitle:
              action == 'catalog' && hint is String && validSearchTitle(hint)
              ? hint.trim()
              : null,
          catalog: data['action'] == 'catalog',
          count: data['count'] is int ? (data['count'] as int).clamp(1, 20) : 3,
          chapter: data['chapter'] is int && (data['chapter'] as int) > 0
              ? data['chapter'] as int
              : null,
        );
      }
    }
    throw const FormatException();
  }
}
