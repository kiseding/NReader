import 'dart:async';

import 'package:dio/dio.dart';
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/models/book/book.dart';
import 'package:night_reader/core/models/book/book_chapter.dart';
import 'package:night_reader/core/models/search/search_book.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/core/source/public_chapter_page.dart';
import 'package:night_reader/features/search/catalog_library.dart';
import 'package:night_reader/features/search/models/search_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'chat_reply.dart';

typedef CatalogLookup = Future<ChatCatalog?> Function(
  CatalogQuery,
  CancelToken,
);

/// Only locally authored messages are shown to the reader, never API replies.
class CatalogFailure extends FormatException {
  const CatalogFailure(super.message);
}

final _restricted = RegExp(
  r'付[费費]|[试試][读讀看]|VIP|[请請]先?登[录錄入]|登[錄录入][后後]|[购購][买買]本|[会會][员員][专專]享|解[锁鎖]本|preview only|sign in to read|subscribe to (read|continue)',
  caseSensitive: false,
);

/// Keep the highest observed chapter even if that source cannot be used.
class CatalogQuery {
  CatalogQuery(this.reply);
  final ChatReply reply;
  Suggestion get book => reply.books.single;
  int? minimumLatest;

  bool accepts(ChatCatalog value) {
    final rows = value.select(reply);
    if (rows.isEmpty) return false;
    if (reply.chapter == null) {
      final number = rows.first.number;
      final minimum = minimumLatest;
      if (minimum != null && (number == null || number < minimum)) return false;
      if (number != null && number > 0) minimumLatest = number;
    }
    return rows.every((e) => !e.locked && !_restricted.hasMatch(e.title));
  }
}

class CatalogEntry {
  const CatalogEntry(
    this.title, {
    this.url,
    this.date = '',
    this.locked = false,
    this.pages = const [],
    this.chapterUrl,
    this.order,
  });
  final String title;
  final Uri? url;
  final String date;
  final bool locked;
  final List<Uri> pages;
  final String? chapterUrl;
  final int? order;
  int? get number {
    if (order != null) return order;
    if (title.trim().startsWith('第')) return publicNumber(title);
    final match = RegExp(r'^(?:第\s*)?(\d{1,6})(?!\d|\.\d)')
        .firstMatch(title.trim());
    return match == null ? null : int.parse(match[1]!);
  }

  Map<String, dynamic> toJson() => {
    'title': title,
    if (url != null) 'url': url.toString(),
    if (date.isNotEmpty) 'date': date,
    if (locked) 'locked': true,
    if (pages.isNotEmpty) 'pages': [for (final p in pages) p.toString()],
    if (chapterUrl != null) 'chapterUrl': chapterUrl,
    if (order != null) 'order': order,
  };

  factory CatalogEntry.fromJson(Map json) {
    final rawPages = json['pages'];
    return CatalogEntry(
      json['title']?.toString() ?? '',
      url: json['url'] is String ? Uri.tryParse(json['url'] as String) : null,
      date: json['date']?.toString() ?? '',
      locked: json['locked'] == true,
      pages: rawPages is List
          ? [
              for (final item in rawPages)
                if (item is String) ?Uri.tryParse(item),
            ]
          : const [],
      chapterUrl: json['chapterUrl']?.toString(),
      order: (json['order'] as num?)?.toInt(),
    );
  }
}

class ChatCatalog {
  const ChatCatalog(
    this.source,
    this.entries, {
    this.index,
    this.local,
    this.shelfCopy,
    this.checkedAgainst,
    this.verifiedText = const {},
    this.inspectedPages = const {},
    this.alternatives = const [],
  });
  // One level only: each alternative owns its own directory and page cache.
  final List<ChatCatalog> alternatives;
  ChatCatalog withAlternatives(Iterable<ChatCatalog> sites) => ChatCatalog(
    source,
    entries,
    index: index,
    local: local,
    shelfCopy: shelfCopy,
    checkedAgainst: checkedAgainst,
    verifiedText: verifiedText,
    inspectedPages: inspectedPages,
    alternatives: List.unmodifiable(sites),
  );
  final List<BookChapter>? checkedAgainst;
  final Map<String, String> verifiedText;

  /// 搜索/核对阶段已抓取或已渲染的页面缓存（内存级，供「加入源」直接零耗时复用）。
  final Map<Uri, PublicChapterPage> inspectedPages;
  final ({Book info, List<BookChapter> toc})? shelfCopy;
  final String source;
  final Uri? index;
  final SearchBook? local;
  // Newest first. Never infer chapter numbers from a position or URL id.
  final List<CatalogEntry> entries;

  List<CatalogEntry> select(ChatReply reply) {
    final number = reply.chapter;
    if (number == null) return entries.take(reply.count).toList();
    final matches = entries.where((e) => e.number == number).take(2).toList();
    return matches.length == 1 ? matches : const [];
  }

  Map<String, dynamic> toJson() => {
    'source': source,
    if (index != null) 'index': index.toString(),
    'entries': [for (final e in entries) e.toJson()],
    if (alternatives.isNotEmpty)
      'alternatives': [for (final site in alternatives) site.toJson()],
    if (shelfCopy case final copy?)
      'shelfCopy': {
        'info': copy.info.toJson(),
        'toc': [for (final c in copy.toc) c.toJson()],
      },
  };

  static ChatCatalog? tryFromJson(Map json) {
    try {
      final rawEntries = json['entries'];
      final entries = rawEntries is List
          ? [
              for (final item in rawEntries)
                if (item is Map) CatalogEntry.fromJson(item),
            ]
          : const <CatalogEntry>[];
      ({Book info, List<BookChapter> toc})? shelfCopy;
      final rawCopy = json['shelfCopy'];
      if (rawCopy is Map) {
        final rawInfo = rawCopy['info'];
        final rawToc = rawCopy['toc'];
        if (rawInfo is Map && rawToc is List) {
          final info = Book.fromJson(Map<String, dynamic>.from(rawInfo));
          final toc = [
            for (final item in rawToc)
              if (item is Map)
                BookChapter.fromJson(Map<String, dynamic>.from(item)),
          ];
          if (toc.isNotEmpty) shelfCopy = (info: info, toc: toc);
        }
      }
      final rawIndex = json['index'];
      final other = json['alternatives'];
      return ChatCatalog(
        json['source']?.toString() ?? '',
        entries,
        index: rawIndex is String ? Uri.tryParse(rawIndex) : null,
        shelfCopy: shelfCopy,
        alternatives: [
          if (other is List)
            for (final item in other.whereType<Map>().take(31))
              if (!item.containsKey('alternatives'))
                if (tryFromJson(item) case final site?
                    when site.entries.isNotEmpty && site.shelfCopy != null)
                  site,
        ],
      );
    } catch (_) {
      return null;
    }
  }

  factory ChatCatalog.fromLibrary(Map<String, dynamic> data) {
    final collection = data['collection'] == true;
    if (data['free_checked'] != true ||
        (!collection && data['url'] is! String) ||
        data['chapters'] is! List) {
      throw const FormatException();
    }
    final index = collection ? null : Uri.parse(data['url'] as String);
    if (index != null && !_web(index)) throw const FormatException();
    final entries = <CatalogEntry>[];
    for (final row in (data['chapters'] as List).take(20)) {
      if (row is! Map || row['url'] is! String || row['title'] is! String) {
        throw const FormatException();
      }
      final url = Uri.tryParse(row['url'] as String);
      if (url == null) throw const FormatException();
      final title = (row['title'] as String).trim();
      if (!_web(url) ||
          (index != null && (url.origin != index.origin || url == index)) ||
          title.isEmpty) {
        throw const FormatException();
      }
      final pages = <Uri>[];
      if (collection || row.containsKey('pages')) {
        final values = row['pages'];
        if (values is! List || values.isEmpty || values.length > 180) {
          throw const FormatException();
        }
        for (final item in values) {
          if (item is! Map ||
              item['page'] != pages.length + 1 ||
              item['url'] is! String) {
            throw const FormatException();
          }
          final image = Uri.parse(item['url'] as String);
          if (!_web(image) || pages.contains(image) || image == url) {
            throw const FormatException();
          }
          pages.add(image);
        }
      }
      entries.add(CatalogEntry(title, url: url, pages: pages));
    }
    if (entries.isEmpty) throw const FormatException();
    return ChatCatalog(index?.host ?? '公開貼文', entries, index: index);
  }

  static bool _web(Uri uri) =>
      uri.scheme == 'https' &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      uri.port == 443 &&
      uri.path.length > 1;
}

String _key(String text) =>
    UiLanguageText.toSimplified(text)
        .toLowerCase()
        .replaceAll(RegExp(r'[\s《》]'), '');

Future<ChatCatalog?> sourceCatalog(
  CatalogQuery query,
  CancelToken token,
) async {
  final book = query.book;
  final scope = SearchScope.fromPrefs(await SharedPreferences.getInstance());
  if (token.isCancelled ||
      (await scope.getBookSources()).isEmpty ||
      token.isCancelled) {
    return null;
  }
  final library = CatalogLibrary(
    scope: scope,
    requireCompleteCatalog: true,
    searchLimit: const Duration(seconds: 12),
  );
  final bookKind = switch (book.kind) {
    'comic' => BookSourceKind.comic,
    'audio' => BookSourceKind.audio,
    _ => BookSourceKind.novel,
  };
  final found = await library.search(book.title, bookKind, token);
  final exact = found.books.where(
    (b) =>
        _key(b.name) == _key(book.title) &&
        (book.author.isEmpty || _key(b.author ?? '') == _key(book.author)),
  );
  var failed =
      found.sources > 0 && found.failed + found.pending >= found.sources;
  for (final b in exact.take(5)) {
    if (token.isCancelled) break;
    try {
      final toc = await library.catalog(b, token);
      final result = ChatCatalog(
        b.originName ?? '已有書源',
        [
          for (final c in toc.reversed)
            CatalogEntry(
              c.title,
              chapterUrl: c.url,
              locked: c.isVip || _restricted.hasMatch(c.tag ?? ''),
            ),
        ],
        local: b,
        shelfCopy: library.shelfCopy(b),
      );
      if (!query.accepts(result)) continue;
      var readable = true;
      for (final row in result.select(query.reply)) {
        if (token.isCancelled) return null;
        if (book.kind == 'audio') {
          continue;
        }
        if (book.kind == 'comic') {
          final c = toc[toc.length - 1 - result.entries.indexOf(row)];
          if (!await library.readableComic(b, c, token)) {
            readable = false;
            break;
          }
          continue;
        }
        final chapter = await library.chapter(
          b,
          toc.length - result.entries.indexOf(row),
          token,
        );
        if (_restricted.hasMatch(chapter.text) || chapter.text.length < 60) {
          readable = false;
          break;
        }
      }
      if (readable) return result;
    } on Exception {
      if (token.isCancelled) rethrow;
      failed = true;
    }
  }
  if (failed) throw const FormatException();
  return null;
}

Future<ChatCatalog?> lookupCatalog(
  ChatReply reply,
  CancelToken token,
  List<CatalogLookup> providers,
) async {
  final query = CatalogQuery(reply);
  var failed = false;
  CatalogFailure? reason;
  ChatCatalog? partial;
  for (final lookup in providers) {
    if (token.isCancelled) return null;
    try {
      final current = CancelToken();
      final result =
          await Future.any<ChatCatalog?>([
            lookup(query, current),
            token.whenCancel.then((_) {
              current.cancel();
              return null;
            }),
          ]).timeout(
            Duration(seconds: query.book.kind == 'comic' ? 600 : 180),
            onTimeout: () {
              current.cancel();
              throw TimeoutException('目錄查詢逾時');
            },
          );
      if (token.isCancelled || current.isCancelled) return null;
      if (result == null || !query.accepts(result)) continue;
      final rows = result.select(reply);
      if (reply.chapter != null || rows.length == reply.count) return result;
      if (partial == null ||
          !query.accepts(partial) ||
          partial.entries.length < rows.length) {
        partial = result;
      }
    } on CatalogFailure catch (error) {
      reason = error;
    } on Exception {
      failed = true;
    }
  }
  if (token.isCancelled) return null;
  if (partial != null && query.accepts(partial)) return partial;
  if (reason != null) throw reason;
  if (failed) throw const FormatException();
  return null;
}
