import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:html/parser.dart' as html;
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
  });
  final String title;
  final Uri? url;
  final String date;
  final bool locked;
  final List<Uri> pages;
  final String? chapterUrl;
  int? get number {
    if (title.trim().startsWith('第')) return publicNumber(title);
    final match = RegExp(r'^(?:第\s*)?(\d{1,6})(?!\d|\.\d)')
        .firstMatch(title.trim());
    return match == null ? null : int.parse(match[1]!);
  }
}

class ChatCatalog {
  const ChatCatalog(
    this.source,
    this.entries, {
    this.index,
    this.local,
    this.shelfCopy,
  });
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

/// Public metadata only. No cookies, chapter requests, model URLs or redirects.
const _host = 'ac.qq.com';

Uri? comicIndex(String page, String name) {
  final matches = <Uri>{};
  for (final anchor in html.parse(page).querySelectorAll('a[title][href]')) {
    if (_key(anchor.attributes['title']!) != _key(name)) continue;
    final path = anchor.attributes['href']!;
    if (RegExp(r'^/Comic/comicInfo/id/\d+$').hasMatch(path)) {
      matches.add(Uri.https(_host, path));
    }
  }
  return matches.length == 1 ? matches.single : null;
}

ChatCatalog? comicDirectory(
  String page,
  String name,
  Uri index, {
  String author = '',
}) {
  final doc = html.parse(page);
  if (_key(doc.querySelector('h1')?.text ?? '') != _key(name)) return null;
  if (author.isNotEmpty &&
      !doc
          .querySelectorAll('.works-author-name')
          .any((node) => _key(node.text) == _key(author))) {
    return null;
  }
  final id = index.pathSegments.last;
  final valid = RegExp('^/ComicView/index/id/$id/cid/[0-9]+\$');
  final entries = <String, CatalogEntry>{};
  final date = RegExp(r'\d{4}-\d{2}-\d{2}');
  for (final item in doc.querySelectorAll('.works-chapter-item')) {
    final link = item.querySelector('a[href]');
    final path = link?.attributes['href'] ?? '';
    final title = link?.text.trim() ?? '';
    if (!valid.hasMatch(path) || title.isEmpty) continue;
    entries[path] = CatalogEntry(
      title,
      url: Uri.https(_host, path),
      locked:
          item.querySelector('.ui-icon-pay') != null ||
          item.querySelector('.ui-icon-free') == null,
      date: date.firstMatch(link?.attributes['title'] ?? '')?.group(0) ?? '',
    );
  }
  if (entries.isEmpty) return null;
  final latest = doc.querySelector('.works-ft-new')?.attributes['href'];
  if (latest != entries.keys.first && latest != entries.keys.last) return null;
  final rows = entries.values.toList();
  return ChatCatalog(
    _host,
    latest == entries.keys.first ? rows : rows.reversed.toList(),
    index: index,
  );
}

// This provider only needs two fixed page types. Skip the provider when the
// site's rules change to restrict either path or require a different pace.
bool allowsComicLookup(String rules, Uri url) {
  var applies = false;
  var grouped = false;
  for (final line in const LineSplitter().convert(rules)) {
    final row = line.split('#').first.trim();
    final split = row.indexOf(':');
    if (split < 1) continue;
    final key = row.substring(0, split).trim().toLowerCase();
    final value = row.substring(split + 1).trim();
    if (key == 'user-agent') {
      final agent = value.toLowerCase();
      applies = (grouped && applies) || agent == '*' || agent == 'nreader';
      grouped = true;
      continue;
    }
    grouped = false;
    if (!applies || value.isEmpty) continue;
    if (key == 'crawl-delay' || key == 'request-rate') return false;
    if (key == 'disallow' &&
        url.path.startsWith(
          value.split('*').first.replaceFirst(RegExp(r'\$$'), ''),
        )) {
      return false;
    }
  }
  return true;
}

Future<ChatCatalog?> publicComic(CatalogQuery query, CancelToken token) async {
  final book = query.book;
  if (book.kind != 'comic') return null;
  final name = UiLanguageText.toSimplified(book.title);
  if (name == '.' || name == '..' || name.contains(RegExp(r'[/\\?#]'))) {
    return null;
  }
  final client = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 5),
      receiveTimeout: const Duration(seconds: 8),
      followRedirects: false,
      headers: {'User-Agent': 'Nreader/1.0'},
    ),
  );
  Future<String> read(Uri url) async {
    final response = await client.getUri<ResponseBody>(
      url,
      options: Options(responseType: ResponseType.stream),
      cancelToken: token,
    );
    final bytes = BytesBuilder(copy: false);
    await for (final block in response.data!.stream) {
      if (bytes.length + block.length > 3000000) throw const FormatException();
      bytes.add(block);
    }
    return utf8.decode(bytes.takeBytes());
  }

  try {
    final search = Uri(
      scheme: 'https',
      host: _host,
      pathSegments: ['Comic', 'searchList', 'search', name],
    );
    final rules = await read(Uri.https(_host, '/robots.txt'));
    if (!allowsComicLookup(rules, search)) return null;
    final result = await read(search);
    final index = await compute(_parseSearch, (result, name));
    if (index == null ||
        token.isCancelled ||
        !allowsComicLookup(rules, index)) {
      return null;
    }
    final page = await read(index);
    return await compute(_parseDirectory, (page, name, index, book.author));
  } finally {
    client.close(force: true);
  }
}

/// Preserve a known latest number while letting the server collect page URLs.
Future<ChatCatalog?> comicProgress(
  CatalogQuery query,
  CancelToken token,
) async {
  try {
    final catalog = await publicComic(query, token);
    if (catalog != null) query.accepts(catalog);
  } on Exception {
    if (token.isCancelled) rethrow;
  }
  return null;
}

Uri? _parseSearch((String, String) input) => comicIndex(input.$1, input.$2);
ChatCatalog? _parseDirectory((String, String, Uri, String) input) =>
    comicDirectory(input.$1, input.$2, input.$3, author: input.$4);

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
  final found = await library.search(
    book.title,
    book.kind == 'comic' ? BookSourceKind.comic : BookSourceKind.novel,
    token,
  );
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
            Duration(seconds: query.book.kind == 'comic' ? 600 : 100),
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
