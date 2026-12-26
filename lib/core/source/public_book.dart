import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:night_reader/core/database/dao/chapter_dao.dart';
import 'package:night_reader/core/di/injection.dart';
import 'package:night_reader/core/models/book/book.dart';
import 'package:night_reader/core/models/book/book_chapter.dart';
import 'package:night_reader/core/models/source/book_source.dart';

import 'public_chapter_page.dart';
import 'public_pages.dart';

/// A built-in, non-executable reader for public static pages. The book keeps
/// its identity across sites, each chapter keeps its actual source URL.
class PublicBook {
  PublicBook(this.pages);
  final PublicPages pages;
  static const _prefix = 'https://nreader.invalid/public/v1/';
  static bool isPublicOrigin(Object? origin) =>
      origin == '${_prefix}novel' || origin == '${_prefix}comic';
  static const _indexes = 'public.indexes';
  static const _images = 'public.images';
  static const _parts = 'public.parts';
  static const _hashes = 'public.hashes';
  static bool sameVerifiedImages(BookChapter saved, BookChapter verified) {
    final hashes = saved.getVariable(_hashes);
    return hashes.isNotEmpty && hashes == verified.getVariable(_hashes);
  }

  /// While the model was reading the directory, the reader may have filled
  /// the image cache or refreshed expiring links. Carry only those two fields
  /// forward, never another lookup's reordering, source or content selection.
  static BookChapter mergePreload(
    BookChapter before,
    BookChapter current,
    BookChapter incoming,
  ) {
    Map<String, String> metadata(BookChapter row) => row.variableMap
      ..remove(_images)
      ..remove(_hashes);
    if (!mapEquals(metadata(before), metadata(current)) ||
        current.isVip ||
        incoming.isVip ||
        !_sameImageSelection(current, incoming) ||
        current.getVariable(_hashes).isEmpty ||
        images(current).isEmpty ||
        [before, incoming].any(
          (r) =>
              r.getVariable(_hashes).isNotEmpty &&
              !sameVerifiedImages(r, current),
        )) {
      throw const FormatException('目錄或圖片已更新');
    }
    return incoming.copyWith()
      ..putVariable(_images, current.getVariable(_images))
      ..putVariable(_hashes, current.getVariable(_hashes));
  }

  static List<Uri> parts(BookChapter row) => _links(row.getVariable(_parts));
  static bool matchesImage(BookChapter row, int index, Uint8List bytes) {
    final encoded = row.getVariable(_hashes);
    if (encoded.isEmpty) return true;
    final hashes = jsonDecode(encoded);
    return hashes is List &&
        index >= 0 &&
        index < hashes.length &&
        hashes[index] == sha256.convert(bytes).toString();
  }

  static const _alternates = 'public.alternates';
  static const _primary = 'public.primary';
  static Uri? tryPrimary(BookChapter row) {
    final selected = row.getVariable(_primary);
    return Uri.tryParse(selected.isEmpty ? row.url : selected);
  }

  static Uri primary(BookChapter row) =>
      tryPrimary(row) ?? (throw const FormatException('無效的章節網址'));
  final verified = <int, BookChapter>{};
  final verifiedText = <String, String>{};
  final inspected = <Uri, PublicChapterPage>{};
  final chosenDirectories = <Uri, List<BookChapter>>{};
  final selections = <Uri, int>{};
  static const _selection = 'public.block';
  static const _pageOrder = 'public.pageOrder';
  static bool _sameImageSelection(BookChapter a, BookChapter b) =>
      primary(a) == primary(b) &&
      a.getVariable(_selection) == b.getVariable(_selection) &&
      a.getVariable(_pageOrder) == b.getVariable(_pageOrder);

  static void setPageOrder(BookChapter row, List<int> order) =>
      row.putVariable(_pageOrder, jsonEncode(order));
  static const _order = 'public.order';
  // Previously saved links omitted from a corrected directory remain readable
  // in place, but may no longer answer an integer chapter request.
  static const _unassigned = 'unassigned';
  static const _next = 'public.next';
  static const _heading = 'public.heading';
  static const _mappedKey = 'public.mapped';
  static bool mapped(Book book) =>
      owns(book) && book.getVariable(_mappedKey) == '1';
  static int? number(BookChapter row) {
    final value = row.getVariable(_order);
    return value.isEmpty ? publicNumber(row.title) : int.tryParse(value);
  }

  static void mapChapter(BookChapter row, int order, Uri? next) {
    row.putVariable(_order, '$order');
    row.putVariable(_next, next?.toString());
  }

  static void bindPage(PublicChapterPage doc, BookChapter row) {
    final next = row.getVariable(_next);
    doc.bindNext(next.isEmpty ? null : Uri.parse(next));
  }

  static String _signature(PublicChapterPage doc) =>
      sha256.convert(utf8.encode(jsonEncode(doc.headings))).toString();

  static bool _acceptPage(
    Book book,
    BookChapter row,
    PublicChapterPage doc, {
    bool selected = false,
  }) {
    if (row.getVariable(_order).isEmpty) {
      return doc.confirms(book.name, book.author, row);
    }
    if (doc.uri != primary(row) || doc.split) {
      return false;
    }
    bindPage(doc, row);
    final saved = row.getVariable(_heading);
    if (selected) {
      row.putVariable(_heading, _signature(doc));
    } else if (saved.isNotEmpty && saved != _signature(doc)) {
      return false;
    }
    // The model selected this exact link from the inspected page. Generic
    // completeness checks happen below in text/images; names and numbering
    // remain model data and are never reconstructed by a regex here.
    return true;
  }

  int? newestSeen;
  bool hasCurrentDirectory = false;

  static Future<void> rememberImages(BookChapter chapter) async {
    if (!getIt.isRegistered<ChapterDao>()) return;
    final dao = getIt<ChapterDao>();
    await dao.transaction(() async {
      final current = await dao.getByUrl(chapter.bookUrl, chapter.url);
      if (current == null ||
          current.isVip ||
          current.getVariable(_hashes).isNotEmpty &&
              !sameVerifiedImages(current, chapter) ||
          !_sameImageSelection(current, chapter)) {
        return;
      }
      current.putVariable(_images, chapter.getVariable(_images));
      current.putVariable(_hashes, chapter.getVariable(_hashes));
      await dao.updateFetchedChapter(current);
    });
  }

  static bool owns(Book book) =>
      book.origin == '$_prefix${book.bookKind.name}' &&
      book.bookUrl.startsWith('${book.origin}/');

  /// Static sources keep normal book URLs and participate in native updates.
  /// Only their image transport and verification are shared with AI shelf books.
  static bool usesPublicImages(Book book) =>
      owns(book) || isStaticOrigin(book.origin);
  static bool isStaticOrigin(String origin) => isStaticSourceUrl(origin);

  Future<String> verifiedImages(
    BookChapter row,
    PublicChapterPage page,
    int group, {
    required bool captions,
    required bool persist,
    bool force = false,
  }) async {
    var urls = page.images(group: group);
    if (urls.length < 2) throw const FormatException('漫畫圖片不足');
    if (captions || page.requiresPageOrder(group)) {
      final hint = page.imageHints[group].singleOrNull;
      if (!captions || hint == null) throw const FormatException('無法核對頁序');
      final order = [
        for (var i = 1; i <= urls.length; i++) hint.indexOf(i) + 1,
      ];
      if (!page.confirmsOrder(group, order)) throw const FormatException();
      urls = [for (final i in order) urls[i - 1]];
    }
    final checked = row.copyWith();
    await _verifyImages(checked, urls, explicitPageCount: true, previous: row);
    row.variable = checked.variable;
    if (persist && !force) await rememberImages(row);
    return images(row).join('\n');
  }

  static Book create(String title, String author, bool comic) {
    final kind = comic ? BookSourceKind.comic : BookSourceKind.novel;
    final origin = '$_prefix${kind.name}';
    final key = sha256.convert(
      utf8.encode(jsonEncode([publicKey(title), publicKey(author)])),
    );
    return Book(
      bookUrl: '$origin/$key',
      origin: origin,
      name: title,
      author: author,
      type: kind.bookType,
      canUpdate: false,
    );
  }

  static BookSource source(Book book) => BookSource(
    bookSourceUrl: book.origin,
    bookSourceName: book.bookKind == BookSourceKind.comic
        ? 'AI 書架公開漫畫'
        : 'AI 書架公開小說',
    bookSourceType: book.bookKind.bookType,
    enabled: false,
    enabledExplore: false,
    enabledCookieJar: false,
  );

  static List<Uri> _links(String encoded) {
    if (encoded.isEmpty) return [];
    final data = jsonDecode(encoded);
    if (data is! List || data.length > 600) throw const FormatException();
    final urls = data.whereType<String>().map(Uri.parse).toList();
    if (urls.length != data.length || !urls.every(PublicPages.valid)) {
      throw const FormatException();
    }
    return urls;
  }

  static String _encode(Iterable<Uri> links) =>
      jsonEncode(links.map((u) => u.toString()).toList());
  static List<Uri> indexes(Book book) => _links(book.getVariable(_indexes));
  static void preferIndex(Book book, Uri index) {
    final urls = {index, ...indexes(book)};
    book.putVariable(_indexes, _encode(urls.take(10)));
    book.tocUrl = index.toString();
    book.originName = index.host;
  }

  static List<Uri> images(BookChapter chapter) =>
      _links(chapter.getVariable(_images));

  Future<PublicChapterPage> page(Uri url) async {
    final cached = inspected[url];
    if (cached != null) return cached;
    final doc = PublicChapterPage(url, await pages.read(url));
    return inspected[url] = doc;
  }

  Future<PublicChapterPage?> pageRendered(Uri url) async {
    final html = await pages.render(url);
    if (html == null || html.isEmpty) return null;
    final doc = PublicChapterPage(url, html);
    return inspected[url] = doc;
  }

  Future<List<Uri>> _orderedImages(
    Book book,
    BookChapter row,
    PublicChapterPage first,
    Map<String, PublicChapterPage> cache,
  ) async {
    if (!first.split) {
      final group = int.tryParse(row.getVariable(_selection)) ?? 0;
      final urls = first.images(group: group);
      final encoded = row.getVariable(_pageOrder);
      if (encoded.isEmpty) {
        if (first.requiresPageOrder(group)) {
          throw const FormatException('請用 AI 書架核對這一話的頁序');
        }
        return urls;
      }
      final order = jsonDecode(encoded);
      if (order is! List || !first.confirmsOrder(group, order)) {
        throw const FormatException('無法核對圖片順序');
      }
      return [for (final i in order.cast<int>()) urls[i - 1]];
    }
    final group = parts(row);
    final start = first.part;
    if (start == null ||
        group.length != start.total ||
        group.first != first.uri) {
      throw const FormatException();
    }
    final urls = <Uri>{};
    for (final (i, url) in group.indexed) {
      final doc = i == 0 ? first : cache['$url'] ?? await page(url);
      if (url.origin != first.uri.origin ||
          doc.part != (index: i + 1, total: start.total, owner: start.owner) ||
          !doc.isChapter(book.name, book.author, publicNumber(row.title)!)) {
        throw const FormatException();
      }
      urls.addAll(doc.images());
      if (urls.length > 600) throw const FormatException();
    }
    return urls.toList();
  }

  Future<void> _verifyImages(
    BookChapter row,
    List<Uri> urls, {
    required bool explicitPageCount,
    BookChapter? previous,
  }) async {
    final hashes = <String>{};
    final unique = <Uri>[];
    final document = primary(row);
    Future<String> fingerprint(Uri url) async {
      final bytes = await pages.image(url, document: document);
      return sha256.convert(bytes).toString();
    }

    final before = previous?.getVariable(_hashes) ?? '';
    // 大章节（>12 页，例如 33~209 页的整话/单行本）若无历史指纹约束，只抽样核验首 2 张 + 尾 1 张，
    // 确认图床可达且非重复占位图后立即交由阅读器按需加载，避免开章前整话下载几十 MB 卡住界面。
    if (urls.length > 12 && before.isEmpty) {
      final sampleIndices = <int>{0, 1, urls.length - 1}.toList();
      final sampleHashes = await Future.wait(
        sampleIndices.map((i) => fingerprint(urls[i])),
        eagerError: true,
      );
      if (sampleHashes.toSet().length < 2) {
        throw const FormatException('漫畫頁面重複');
      }
      row.putVariable(_hashes, '');
      row.putVariable(_images, _encode(urls));
      return;
    }

    // Bound in-flight images and commit only fingerprints, in page order.
    for (var start = 0; start < urls.length; start += 6) {
      if (pages.token?.isCancelled == true) throw const FormatException();
      final batch = await Future.wait(
        urls.skip(start).take(6).map(fingerprint),
        eagerError: true,
      );
      for (final (offset, hash) in batch.indexed) {
        if (hashes.add(hash)) {
          unique.add(urls[start + offset]);
        } else if (explicitPageCount) {
          // A repeated placeholder cannot stand in for a numbered page.
          throw const FormatException('漫畫頁面重複');
        }
      }
    }
    final encoded = jsonEncode(hashes.toList());
    if (before.isNotEmpty && before != encoded) {
      throw const FormatException('頁序或內容已改變');
    }
    row.putVariable(_hashes, encoded);
    row.putVariable(_images, _encode(unique));
  }

  /// Reconcile a fresh model selection by URL before using numbers as keys.
  /// Require both ends and the relative order of the saved directory: a
  /// partial result must never renumber the book or displace a cached chapter.
  static void _alignDirectory(
    Book book,
    List<BookChapter> previous,
    Uri index,
    List<BookChapter> selected,
  ) {
    // A switched chapter keeps its original cache key in row.url. Match
    // against the link actually supplied by this directory instead.
    final byUrl = {for (final row in selected) primary(row): row};
    final saved = previous
        .where((r) => r.baseUrl == '$index' && r.getVariable(_order).isNotEmpty)
        .toList();
    if (!saved.any(
      (r) =>
          byUrl.containsKey(primary(r)) &&
          number(byUrl[primary(r)]!) != number(r),
    )) {
      return;
    }
    final numbered = saved.where((r) => number(r) != null);
    if (numbered.length < 2 ||
        !byUrl.containsKey(primary(numbered.first)) ||
        !byUrl.containsKey(primary(numbered.last))) {
      throw const FormatException('重新編號需要完整目錄');
    }
    var last = -1;
    for (final row
        in book.readConfig?.reverseToc == true ? saved.reversed : saved) {
      final fresh = byUrl[primary(row)];
      if (fresh == null) {
        row.putVariable(_order, _unassigned);
        continue;
      }
      final n = number(fresh)!;
      if (n <= last) {
        throw const FormatException('目錄順序已變更');
      }
      last = n;
      row.putVariable(_order, '$n');
      row.putVariable(_next, fresh.variableMap[_next]);
    }
  }

  /// Each site supplies a directory or a numbered, self-contained post.
  /// Try the previous successful sites first. A failed refresh never removes
  /// an old chapter or points an existing cache at a new chapter number.
  Future<List<BookChapter>> collect(
    Book book,
    Iterable<Uri> candidates, {
    List<BookChapter> previous = const [],
    int? chapter,
    int count = 1,
    int? minimum,
    bool updating = false,
    bool allowPartial = false,
    void Function(String)? onVerifiedText,
  }) async {
    final comic = book.bookKind == BookSourceKind.comic;
    final byNumber = <int, List<BookChapter>>{};
    final indexesFound = <Uri>{};
    verified.clear();
    verifiedText.clear();
    final urls = candidates.toSet().take(40).toList();
    final saved = previous.map((r) => r.copyWith()).toList();
    if (mapped(book) && urls.length == 1) {
      final chosen = chosenDirectories[urls.single];
      if (chosen != null) _alignDirectory(book, saved, urls.single, chosen);
    }
    final old = <int, BookChapter>{};
    final retained = <String?, List<BookChapter>>{};
    String? anchor;
    for (final row
        in book.readConfig?.reverseToc == true ? saved.reversed : saved) {
      if (row.getVariable(_order) == _unassigned) {
        (retained[anchor] ??= []).add(row);
        continue;
      }
      final n = number(row);
      if (n == null || old.containsKey(n)) throw const FormatException();
      old[n] = row;
      anchor = row.url;
    }
    final existing = <String, int?>{};
    for (final row in saved) {
      final n = number(row);
      for (final key in {row.url, primary(row).toString()}) {
        if (existing.containsKey(key) && existing[key] != n) {
          throw const FormatException('已存的章節網址重複');
        }
        existing[key] = n;
      }
    }
    final cache = <String, PublicChapterPage>{};
    final persistedDirectories = <Uri, List<BookChapter>>{};
    for (final row in old.values) {
      final base = Uri.tryParse(row.baseUrl);
      if (base != null &&
          PublicPages.valid(base) &&
          row.getVariable(_order).isNotEmpty) {
        (persistedDirectories[base] ??= []).add(row.copyWith());
      }
    }
    final groups = <(String, String, int, int), List<PublicChapterPage>>{};
    hasCurrentDirectory = false;
    // Up to ten saved indexes, two tool searches and one fallback search.
    // Start a bounded number of checks together. Still merge in preference
    // order, regardless of which site responded first.
    final budget = Stopwatch()..start();
    Future<PublicChapterPage?> readIndex(Uri url) async {
      try {
        if (!updating) {
          return await page(url).timeout(const Duration(seconds: 6));
        }
        final left = const Duration(milliseconds: 2800) - budget.elapsed;
        if (left <= Duration.zero) return null;
        return await page(url).timeout(left);
      } on Exception {
        return null;
      }
    }

    final pending = <Future<PublicChapterPage?>>[];
    final coversByUrl = <Uri, Uri>{};
    final introsByUrl = <Uri, String>{};
    for (final (i, url) in urls.indexed) {
      if (pages.token?.isCancelled == true) throw const FormatException();
      try {
        while (pending.length < i + 6 && pending.length < urls.length) {
          pending.add(readIndex(urls[pending.length]));
        }
        final doc = await pending[i];
        if (doc == null) continue;
        final chosen = chosenDirectories[url] ?? persistedDirectories[url];
        if (chosen == null &&
            (mapped(book) || !doc.matches(book.name, book.author))) {
          continue;
        }
        final pageCover = doc.coverUrlFor(book.name);
        if (pageCover != null) coversByUrl[url] = pageCover;
        final pageIntro = doc.intro;
        if (pageIntro != null) introsByUrl[url] = pageIntro;
        if (chosen == null && doc.split) {
          final part = doc.part;
          final number = publicNumber(doc.heading);
          if (comic &&
              part != null &&
              number != null &&
              doc.isChapter(book.name, book.author, number) &&
              !doc.heading.contains('第$number章')) {
            groups
                .putIfAbsent((
                  url.origin,
                  part.owner,
                  number,
                  part.total,
                ), () => [])
                .add(doc);
          }
          continue;
        }
        var effectiveUrl = url;
        var rows = chosen ?? doc.directory(comic: comic);
        if (chosen == null && rows.isEmpty && doc.incomplete) {
          final fullLink = doc.fullDirectoryLink();
          if (fullLink != null && !urls.contains(fullLink)) {
            final fullDoc = await readIndex(fullLink);
            if (fullDoc != null && fullDoc.matches(book.name, book.author)) {
              final fullRows = fullDoc.directory(comic: comic);
              if (fullRows.isNotEmpty) {
                effectiveUrl = fullLink;
                rows = fullRows;
                final fullCover = fullDoc.coverUrlFor(book.name);
                if (fullCover != null) coversByUrl[fullLink] = fullCover;
                final fullIntro = fullDoc.intro;
                if (fullIntro != null) introsByUrl[fullLink] = fullIntro;
              }
            }
          }
        }
        if (rows.isEmpty) continue;
        if (chosen != null &&
            rows.any(
              (row) =>
                  existing.containsKey(row.url) &&
                  existing[row.url] != number(row),
            )) {
          throw const FormatException('目錄順序已變更');
        }
        if (rows.length == 1 && rows.single.url == effectiveUrl.toString()) {
          cache[effectiveUrl.toString()] = doc;
        }
        // A self-contained post has one chapter whose URL is the page itself;
        // it cannot tell us whether a later chapter exists. A page linking to
        // a separate chapter URL is a directory, even when it has one row.
        if (rows.any((row) => row.url != effectiveUrl.toString())) {
          hasCurrentDirectory = true;
        }
        indexesFound.add(effectiveUrl);
        for (final row in rows) {
          final n = number(row)!;
          if (existing.containsKey(row.url) && existing[row.url] != n) continue;
          final bucket = byNumber.putIfAbsent(n, () => []);
          if (!bucket.any((r) => r.url == row.url)) bucket.add(row);
        }
      } on Exception {
        continue;
      }
    }
    for (final entry in groups.entries) {
      final (_, _, n, total) = entry.key;
      final posts = entry.value
        ..sort((a, b) => a.part!.index.compareTo(b.part!.index));
      if (posts.length != total ||
          posts.indexed.any((e) => e.$2.part!.index != e.$1 + 1)) {
        continue;
      }
      final url = posts.first.uri.toString();
      if (existing.containsKey(url) && existing[url] != n) continue;
      final row = BookChapter(title: '第$n話', url: url, baseUrl: url)
        ..putVariable(_parts, _encode(posts.map((p) => p.uri)));
      byNumber.putIfAbsent(n, () => []).add(row);
      for (final p in posts) {
        cache['${p.uri}'] = p;
        indexesFound.add(p.uri);
      }
    }
    if (byNumber.isEmpty) throw const FormatException('沒有可核對的公開目錄');
    final newest = byNumber.keys.reduce((a, b) => a > b ? a : b);
    if (newest > (newestSeen ?? -1)) newestSeen = newest;
    // The old last URL may have been assigned a different number by this
    // complete directory. Compare in the corrected numbering, while keeping
    // the independently observed minimum from this lookup intact.
    if ((updating || chapter == null) && old.keys.any((n) => n > newest)) {
      throw const FormatException('網站目錄已過期');
    }
    if (chapter == null && (newest < newestSeen! || newest < (minimum ?? 0))) {
      throw const FormatException();
    }
    final wanted = chapter != null
        ? [chapter]
        : (byNumber.keys.toList()..sort((a, b) => b.compareTo(a))).take(count);
    final good = <Uri>{};
    for (final n in wanted) {
      for (final row in byNumber[n] ?? const <BookChapter>[]) {
        if (row.isVip) continue;
        if (pages.token?.isCancelled == true) throw const FormatException();
        try {
          var doc = cache[row.url] ?? await page(Uri.parse(row.url));
          if (!doc.split &&
              (comic
                  ? (doc.imageGroups.isEmpty ||
                        doc.imageGroups.every((g) => g.length < 2))
                  : doc.textBlocks.isEmpty)) {
            final rendered = await pageRendered(doc.uri);
            if (rendered != null &&
                (comic
                    ? rendered.imageGroups.any((g) => g.length >= 2)
                    : rendered.textBlocks.isNotEmpty)) {
              doc = rendered;
            }
          }
          if (!_acceptPage(
            book,
            row,
            doc,
            selected: selections.containsKey(doc.uri),
          )) {
            continue;
          }
          final choice = selections[doc.uri] ?? 0;
          if (choice != 0) row.putVariable(_selection, '$choice');
          if (comic) {
            final urls = await _orderedImages(book, row, doc, cache);
            if (updating &&
                old[n] != null &&
                primary(old[n]!) == doc.uri &&
                images(old[n]!).isNotEmpty &&
                _encode(urls) == old[n]!.getVariable(_images)) {
              row.putVariable(_images, _encode(urls));
              row.putVariable(_hashes, old[n]!.getVariable(_hashes));
            } else {
              await _verifyImages(
                row,
                urls,
                explicitPageCount: doc.hasExplicitPageCount,
                previous: old[n],
              );
            }
          } else {
            if (doc.split) continue;
            final text = doc.text(block: choice);
            verifiedText[old[n]?.url ?? row.url] = text;
            if (chapter != null) onVerifiedText?.call(text);
          }
          good.add(Uri.parse(row.baseUrl));
          good.addAll(parts(row));
          verified[n] = row;
          break;
        } on Exception {
          continue;
        }
      }
      // A missing older chapter must not hide an already verified latest
      // chapter. Never present an older chapter in place of a requested one.
      if (!verified.containsKey(n)) {
        if (!allowPartial || verified.isEmpty) {
          throw const FormatException('目標章節無法免費閱讀');
        }
        break;
      }
    }
    final merged = {...old};
    for (final MapEntry(key: n, value: rows) in byNumber.entries) {
      final open = rows.where((r) => !r.isVip).toList();
      final blocked = rows.where((r) => r.isVip).map(primary).toSet();
      final prior = old[n];
      final keep =
          prior != null && !prior.isVip && !blocked.contains(primary(prior));
      var row = verified[n] ?? (keep ? prior : open.firstOrNull ?? rows.first);
      final chosen = primary(row);
      final alternates =
          {
              ...open.map(primary),
              if (prior != null && !prior.isVip) ...[
                primary(prior),
                ..._links(prior.getVariable(_alternates)),
              ],
            }
            ..remove(chosen)
            ..removeAll(blocked);
      // Cache and progress keys must survive a domain or chapter URL change.
      if (prior != null && row.url != prior.url) {
        row = row.copyWith(url: prior.url);
        row.putVariable(_primary, chosen.toString());
      }
      row.putVariable(_alternates, _encode(alternates.take(8)));
      merged[n] = row;
    }
    final ordered = [
      ...?retained[null],
      for (final n in merged.keys.toList()..sort()) ...[
        merged[n]!,
        ...?retained[merged[n]!.url],
      ],
    ];
    if (ordered.map((r) => r.url).toSet().length != ordered.length) {
      throw const FormatException();
    }
    final all = {...good, ...indexesFound, ...indexes(book)};
    if (chosenDirectories.isNotEmpty) book.putVariable(_mappedKey, '1');
    book.putVariable(_indexes, _encode(all.take(10)));
    book.tocUrl = all.first.toString();
    book.originName = all.first.host;
    // 優先使用實際勝出站點（all.first / good）的封面，避免混用其他候選站的封面。
    Uri? winningCover = coversByUrl[all.first];
    if (winningCover == null) {
      for (final u in good) {
        if (coversByUrl[u] case final c?) {
          winningCover = c;
          break;
        }
      }
    }
    if (winningCover == null && coversByUrl.isNotEmpty) {
      winningCover = coversByUrl.values.first;
    }
    if (winningCover == null && comic) {
      for (final row in verified.values) {
        final imgs = images(row);
        if (imgs.isNotEmpty) {
          winningCover = imgs.first;
          break;
        }
      }
    }
    if (winningCover != null) {
      book.coverUrl = winningCover.toString();
    }
    final winningIntro =
        introsByUrl[all.first] ??
        good.map((u) => introsByUrl[u]).whereType<String>().firstOrNull ??
        introsByUrl.values.firstOrNull;
    if ((book.intro == null || book.intro!.trim().isEmpty) &&
        winningIntro != null) {
      book.intro = winningIntro;
    }
    return [
      for (final (i, row) in ordered.indexed)
        row.copyWith(bookUrl: book.bookUrl, index: i),
    ];
  }

  static Future<List<BookChapter>> refresh(
    Book book,
    CancelToken? token,
  ) async {
    final web = PublicPages(token);
    try {
      final old = await getIt<ChapterDao>().getByBook(book.bookUrl);
      final rows = await PublicBook(web)
          .collect(book, indexes(book), previous: old, updating: true);
      if (book.readConfig?.reverseToc != true) return rows;
      return [
        for (final (i, row) in rows.reversed.indexed) row.copyWith(index: i),
      ];
    } finally {
      web.close();
    }
  }

  static Future<String> content(
    Book book,
    BookChapter row,
    CancelToken? token, {
    bool force = false,
    PublicPages? client,
  }) async {
    if (row.isVip) throw const FormatException();
    final comic = book.bookKind == BookSourceKind.comic;
    final saved = images(row);
    if (!force && comic && saved.isNotEmpty) return saved.join('\n');
    final web = client ?? PublicPages(token);
    final reader = PublicBook(web);
    try {
      for (final url in [
        primary(row),
        ..._links(row.getVariable(_alternates)),
      ]) {
        if (token?.isCancelled == true) break;
        try {
          var doc = await reader.page(url);
          if (!doc.split &&
              (comic
                  ? (doc.imageGroups.isEmpty ||
                        doc.imageGroups.every((g) => g.length < 2))
                  : doc.textBlocks.isEmpty)) {
            final rendered = await reader.pageRendered(url);
            if (rendered != null &&
                (comic
                    ? rendered.imageGroups.any((g) => g.length >= 2)
                    : rendered.textBlocks.isNotEmpty)) {
              doc = rendered;
            }
          }
          if ((number(row) == null && row.getVariable(_order) != _unassigned) ||
              !_acceptPage(book, row, doc)) {
            continue;
          }
          if (!comic) {
            if (doc.split) continue;
            return doc.text(
              block: int.tryParse(row.getVariable(_selection)) ?? 0,
            );
          }
          final urls = await reader._orderedImages(book, row, doc, {});
          if (force && _encode(urls) == _encode(saved)) continue;
          final checked = row.copyWith();
          await reader._verifyImages(
            checked,
            urls,
            explicitPageCount: doc.hasExplicitPageCount,
            previous: row,
          );
          if (saved.isNotEmpty && saved.length != images(checked).length) {
            continue;
          }
          row.variable = checked.variable;
          if (!force) await rememberImages(row);
          return images(row).join('\n');
        } on Exception {
          continue;
        }
      }
      throw const FormatException('無法讀取公開章節');
    } finally {
      if (client == null) web.close();
    }
  }

  static Future<Uint8List> image(
    String url,
    CancelToken? token, {
    Uri? document,
  }) async {
    final web = PublicPages(token);
    try {
      return await web.image(Uri.parse(url), document: document);
    } finally {
      web.close();
    }
  }
}
