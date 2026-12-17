import 'package:dio/dio.dart';
import 'package:night_reader/core/ai_repair/ai_chat_client.dart';
import 'package:night_reader/core/ai_repair/ai_repair_settings.dart';
import 'package:night_reader/core/models/book/book.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/core/source/public_book.dart';
import 'package:night_reader/core/source/public_chapter_page.dart';
import 'package:night_reader/core/source/public_pages.dart';
import 'package:night_reader/features/bookshelf/ai_shelf.dart';
import 'package:night_reader/features/bookshelf/bookshelf_provider.dart';

import 'chat_catalog.dart';
import 'chat_reply.dart';

/// The chat model supplies a work and a chapter range. Only search citations
/// become candidates. The phone verifies every chapter displayed in chat.
class MobileCatalog {
  MobileCatalog(this.shelf, {this.endpoint, this.search, this.openPages});
  final AiShelf shelf;
  final String? endpoint;
  final Future<List<Uri>> Function(String, CancelToken)? search;
  final PublicPages Function(CancelToken)? openPages;

  Future<List<Uri>> _search(String query, CancelToken token) async {
    if (token.isCancelled) return [];
    if (search != null) return search!(query, token);
    final service = await AiRepairSettings().findService();
    if (service == null ||
        token.isCancelled ||
        endpoint != null && endpoint != service.baseUrl) {
      return [];
    }
    return AiChatClient(service).searchPages(query, token);
  }

  Future<ChatCatalog?> lookup(CatalogQuery query, CancelToken token) async {
    final work = query.book;
    final book = PublicBook.create(
      work.title,
      work.author,
      work.kind == 'comic',
    );
    final saved = await shelf.provider.bookDao.getByUrl(book.bookUrl);
    return _find(saved ?? book, query, token);
  }

  Future<ChatCatalog?> _find(
    Book original,
    CatalogQuery query,
    CancelToken token, {
    bool updating = false,
  }) async {
    if (!PublicBook.owns(original)) return null;
    final book = original.copyWith();
    final old = await shelf.provider.chapterDao.getByBook(book.bookUrl);
    final web = (openPages ?? PublicPages.new)(token);
    final reader = PublicBook(web);
    final reply = query.reply;
    final known = PublicBook.indexes(book);
    final comic = book.bookKind == BookSourceKind.comic;
    final latest = old
        .map((c) => publicNumber(c.title))
        .whereType<int>()
        .fold(0, (a, b) => a > b ? a : b);
    Future<ChatCatalog> read(Iterable<Uri> urls) async {
      final toc = await reader.collect(
        book,
        urls,
        previous: old,
        chapter: reply.chapter,
        count: reply.count,
        minimum: (query.minimumLatest ?? 0) > latest
            ? query.minimumLatest
            : latest,
        updating: updating,
      );
      final entries = <CatalogEntry>[];
      for (final row in toc.reversed) {
        final verified = reader.verified[publicNumber(row.title)];
        if (verified == null) continue;
        entries.add(
          CatalogEntry(
            row.title,
            chapterUrl: row.url,
            url: PublicBook.primary(row),
            pages: PublicBook.images(row),
          ),
        );
      }
      return ChatCatalog(
        book.originName,
        entries,
        shelfCopy: (info: book, toc: toc),
      );
    }

    try {
      if (known.isNotEmpty) {
        try {
          final cached = await read(known);
          // A standalone post cannot report whether a later issue exists.
          if (!updating ||
              cached.entries.first.number! > latest ||
              reader.hasCurrentDirectory) {
            return cached;
          }
        } on Exception {
          if (token.isCancelled) rethrow;
        }
      }
      final subject = discoveryText(
        '《${book.name}》 ${book.author} ${comic ? '漫畫' : '小說'}',
      );
      final range = reply.chapter == null
          ? '最新章節 目錄'
          : '第${reply.chapter}${comic ? '話' : '章'}';
      final candidates = await _search(
        '$subject $range 免費公開連載，尋找不同網站的目錄或完整章節，包含作者發表的論壇貼文、貼吧、微博、知乎。',
        token,
      );
      if (candidates.isEmpty || token.isCancelled) return null;
      return await read({...candidates, ...known});
    } finally {
      web.close();
    }
  }

  Future<BookUpdateCheckResult> check(Book book, CancelToken token) async {
    final reply = ChatReply(
      '',
      [
        (
          title: book.name,
          author: book.author,
          kind: book.bookKind == BookSourceKind.comic ? 'comic' : 'novel',
        ),
      ],
      catalog: true,
      count: 1,
    );
    final found = await _find(book, CatalogQuery(reply), token, updating: true);
    final copy = found?.shelfCopy;
    if (copy == null || token.isCancelled) throw const FormatException();
    final saved = await shelf.save(
      copy.info,
      copy.toc,
      updating: true,
      token: token,
    );
    final count = saved.totalChapterNum - book.totalChapterNum;
    return BookUpdateCheckResult(
      bookUrl: book.bookUrl,
      newChapterCount: count > 0 ? count : 0,
    );
  }
}
