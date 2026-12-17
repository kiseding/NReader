import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:html/parser.dart' as html;
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/models/search/search_book.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/features/search/ai_find/app_ai_find_library.dart';
import 'package:night_reader/features/search/models/search_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'chat_reply.dart';

typedef CatalogLookup = Future<ChatCatalog?> Function(Suggestion, CancelToken);

class CatalogEntry {
  const CatalogEntry(
    this.title, {
    this.url,
    this.date = '',
    this.locked = false,
  });
  final String title;
  final Uri? url;
  final String date;
  final bool locked;
}

class ChatCatalog {
  const ChatCatalog(this.source, this.entries, {this.index, this.local});
  final String source;
  final Uri? index;
  final SearchBook? local;
  // Newest first. Never infer chapter numbers from a position or URL id.
  final List<CatalogEntry> entries;

  List<CatalogEntry> select(ChatReply reply) {
    final number = reply.chapter;
    if (number == null) return entries.take(reply.count).toList();
    final pattern = RegExp('^(?:第\\s*)?0*$number(?![0-9]|[.]\\d)');
    return entries
        .where((e) => pattern.hasMatch(e.title.trim()))
        .take(1)
        .toList();
  }

  factory ChatCatalog.fromLibrary(Map<String, dynamic> data) {
    if (data['url'] is! String || data['chapters'] is! List) {
      throw const FormatException();
    }
    final index = Uri.parse(data['url'] as String);
    if (!_web(index)) throw const FormatException();
    final entries = <CatalogEntry>[];
    for (final row in (data['chapters'] as List).take(5000)) {
      if (row is! Map || row['url'] is! String || row['title'] is! String) {
        continue;
      }
      final url = Uri.tryParse(row['url'] as String);
      if (url == null) continue;
      final title = (row['title'] as String).trim();
      if (_web(url) &&
          url.origin == index.origin &&
          url != index &&
          title.isNotEmpty) {
        entries.add(CatalogEntry(title, url: url));
      }
    }
    if (entries.isEmpty) throw const FormatException();
    return ChatCatalog(index.host, entries, index: index);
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
      locked: item.querySelector('.ui-icon-pay') != null,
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

Future<ChatCatalog?> publicComic(Suggestion book, CancelToken token) async {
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

Uri? _parseSearch((String, String) input) => comicIndex(input.$1, input.$2);
ChatCatalog? _parseDirectory((String, String, Uri, String) input) =>
    comicDirectory(input.$1, input.$2, input.$3, author: input.$4);

Future<ChatCatalog?> sourceCatalog(Suggestion book, CancelToken token) async {
  final scope = SearchScope.fromPrefs(await SharedPreferences.getInstance());
  if (token.isCancelled ||
      (await scope.getBookSources()).isEmpty ||
      token.isCancelled) {
    return null;
  }
  final library = AppAiFindLibrary(
    scope: scope,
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
  for (final b in exact.take(3)) {
    if (token.isCancelled) break;
    try {
      final toc = await library.catalog(b, token);
      return ChatCatalog(b.originName ?? '已有書源', [
        for (final c in toc.reversed) CatalogEntry(c.title, locked: c.isLocked),
      ], local: b);
    } on Exception {
      if (token.isCancelled) rethrow;
      failed = true;
    }
  }
  if (failed) throw const FormatException();
  return null;
}

Future<ChatCatalog?> lookupCatalog(
  Suggestion book,
  CancelToken token,
  List<CatalogLookup> providers,
) async {
  var failed = false;
  for (final lookup in providers) {
    if (token.isCancelled) return null;
    try {
      final current = CancelToken();
      final result =
          await Future.any<ChatCatalog?>([
            lookup(book, current),
            token.whenCancel.then((_) {
              current.cancel();
              return null;
            }),
          ]).timeout(
            const Duration(seconds: 100),
            onTimeout: () {
              current.cancel();
              throw TimeoutException('目錄查詢逾時');
            },
          );
      if (token.isCancelled || current.isCancelled) return null;
      if (result != null && result.entries.isNotEmpty) return result;
    } on Exception {
      failed = true;
    }
  }
  if (failed) throw const FormatException();
  return null;
}
