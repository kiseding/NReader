import 'dart:async';

import 'package:dio/dio.dart';
import 'package:night_reader/core/chinese/chinese_utils.dart';
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/models/book/book.dart';
import 'package:night_reader/core/models/book/book_chapter.dart';
import 'package:night_reader/core/models/book/book_group.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/core/source/public_book.dart';
import 'package:night_reader/core/source/public_chapter_page.dart';
import 'package:night_reader/core/storage/book_toc_replacer.dart';
import 'package:night_reader/core/storage/reader_chapter_content_store.dart';

import 'bookshelf_provider.dart';

/// A stable group identity survives renaming, source changes and bit remapping.
/// A user-created group with the same display name is unrelated.
class AiShelf {
  AiShelf(this.provider);
  final BookshelfProvider provider;
  static const identity = 'da70c33f-aa4a-43ad-8192-0271531a400d';

  static BookGroup? groupOf(List<BookGroup> groups) => groups
      .where((g) => g.syncId == identity && BookGroup.isUserGroupId(g.groupId))
      .singleOrNull;

  Future<BookGroup> _ensureGroup() async {
    final dao = provider.groupDao;
    if (dao == null) throw StateError('無法讀取分組');
    final groups = await provider.readGroups();
    final existing = groupOf(groups);
    if (existing != null) return existing;
    final id = await dao.nextGroupId();
    if (id == null || groups.any((g) => g.syncId == identity)) {
      throw StateError('無法建立分組');
    }
    final group = BookGroup(
      groupId: id,
      groupName: 'AI 書架',
      order: groups.isEmpty ? 0 : groups.last.order + 1,
      syncId: identity,
    );
    await dao.upsert(group);
    return group;
  }

  Future<List<Book>> books() => provider.bookDao.transaction(() async {
    final group = groupOf(await provider.readGroups());
    if (group == null) return <Book>[];
    final rows = (await provider.bookDao.getInBookshelf())
        .where(
          (b) =>
              b.hasGroup(group.groupId) && b.bookKind != BookSourceKind.audio,
        )
        .toList();
    rows.sort((a, b) {
      final recent = b.durChapterTime.compareTo(a.durChapterTime);
      return recent != 0 ? recent : a.name.compareTo(b.name);
    });
    return rows;
  });

  Future<void> setMember(String url, bool join) async {
    final dao = provider.bookDao;
    await dao.transaction(() async {
      final book = await dao.getByUrl(url);
      if (book == null ||
          !book.isInBookshelf ||
          book.bookKind == BookSourceKind.audio) {
        throw StateError('這本書不在書架上');
      }
      if (join) {
        await dao.addGroupToBooks([url], (await _ensureGroup()).groupId);
      } else {
        final group = groupOf(await provider.readGroups());
        if (group != null) {
          await dao.setBookGroups([url], book.group & ~group.groupId);
        }
      }
    });
    await provider.loadBooks();
  }

  /// Only called for a source whose requested chapters have been verified.
  /// Keep the complete original TOC, including volume headers and lock flags.
  Future<Book> save(
    Book info,
    List<BookChapter> toc, {
    bool updating = false,
    CancelToken? token,
    List<BookChapter>? checkedAgainst,
    Map<String, String> verifiedText = const {},
    ({String url, Uri previous, String? text})? switchChapter,
  }) async {
    if (toc.isEmpty ||
        info.isLocal ||
        info.bookUrl.isEmpty ||
        info.origin.isEmpty ||
        info.bookKind == BookSourceKind.audio) {
      throw const FormatException();
    }
    final dao = provider.bookDao;
    final result = await dao.transaction(() async {
      final current = await dao.getByUrl(info.bookUrl);
      if (current != null &&
          (current.origin != info.origin ||
              current.bookKind != info.bookKind)) {
        throw const FormatException();
      }
      if (token?.isCancelled == true) throw const FormatException();
      final group = await _ensureGroup();
      if (updating &&
          (current == null ||
              !current.isInBookshelf ||
              !current.hasGroup(group.groupId))) {
        throw const FormatException();
      }
      final book =
          current ??
          info.copyWith(canUpdate: false, isInBookshelf: false, group: 0);
      final web = PublicBook.owns(book);
      if (switchChapter != null) {
        // Apply only the verified chapter to the latest database version.
        // Another refresh or switch may have completed during the search.
        final chapters = provider.chapterDao;
        final before = await chapters.getByUrl(book.bookUrl, switchChapter.url);
        final target = toc
            .where((r) => r.url == switchChapter.url)
            .singleOrNull;
        if (!web ||
            !updating ||
            before == null ||
            target == null ||
            target.bookUrl != book.bookUrl ||
            target.isVip ||
            PublicBook.number(before) != PublicBook.number(target) ||
            PublicBook.primary(before) != switchChapter.previous ||
            PublicBook.primary(target).host == switchChapter.previous.host) {
          throw const FormatException();
        }
        final replacement = target.copyWith(index: before.index);
        await chapters.insertChapters([replacement]);
        if (book.bookKind == BookSourceKind.novel) {
          final store = ReaderChapterContentStore(
            chapterDao: chapters,
            contentDao: dao.attachedDatabase.readerChapterContentDao,
          );
          if (!await store.saveRawContent(
            book: book,
            chapter: replacement,
            content: switchChapter.text ?? '',
            replaceStored: true,
            saveChapterMetadata: false,
          )) {
            throw const FormatException();
          }
        }
        PublicBook.preferIndex(book, Uri.parse(replacement.baseUrl));
        if (before.index == book.chapterIndex) {
          book.durChapterTitle = replacement.title;
        }
        if (book.latestChapterTitle == before.title) {
          book.latestChapterTitle = replacement.title;
        }
        await dao.upsert(book);
        if (token?.isCancelled == true) throw const FormatException();
        return book;
      }
      if (web) {
        if (await provider.sourceDao.getByUrl(book.origin) == null) {
          await provider.sourceDao.upsert(PublicBook.source(book));
        }
        book.variable = info.variable;
        book.tocUrl = info.tocUrl;
        book.originName = info.originName;
        if (info.coverUrl != null &&
            info.coverUrl!.trim().isNotEmpty &&
            (book.coverUrl == null || book.coverUrl!.trim().isEmpty)) {
          book.coverUrl = info.coverUrl;
        }
        if (info.intro != null &&
            info.intro!.trim().isNotEmpty &&
            (book.intro == null || book.intro!.trim().isEmpty)) {
          book.intro = info.intro;
        }
      }
      if (!book.isInBookshelf) {
        book.isInBookshelf = true;
        book.syncTime = DateTime.now().millisecondsSinceEpoch;
        if (current == null) {
          book.totalChapterNum = toc.length;
          book.fillChapterTitle(toc);
          book.latestChapterTitle = toc.last.title;
        }
        await dao.saveJoinedShelf(book);
      }
      final previous = await provider.chapterDao.getByBook(book.bookUrl);
      if (web && checkedAgainst != null) {
        final snapshot = {for (final r in checkedAgainst) r.url: r};
        if (previous.length != snapshot.length) {
          throw const FormatException();
        }
        final merged = toc.toList();
        final positions = {for (final (i, r) in merged.indexed) r.url: i};
        for (final row in previous) {
          final before = snapshot[row.url];
          final index = positions[row.url];
          if (before == null ||
              index == null ||
              before.baseUrl != row.baseUrl ||
              before.title != row.title ||
              before.isVip != row.isVip ||
              before.isPay != row.isPay) {
            throw const FormatException();
          }
          if (before.variable == row.variable) continue;
          if (book.bookKind != BookSourceKind.comic) {
            throw const FormatException();
          }
          merged[index] = PublicBook.mergePreload(before, row, merged[index]);
        }
        toc = merged;
      }
      final urls = toc.map((c) => c.url).toSet();
      if (web && previous.any((c) => !urls.contains(c.url))) {
        throw const FormatException();
      }
      if (previous.isEmpty || previous.every((c) => urls.contains(c.url))) {
        final ordered =
            book.readConfig?.reverseToc == true &&
                (web || info.readConfig?.reverseToc != true)
            ? toc.reversed.toList()
            : toc;
        final result = await BookTocReplacer(chapterDao: provider.chapterDao)
            .replace(book, ordered);
        book.totalChapterNum = result.chapters.length;
        book.latestChapterTitle = toc.last.title;
        book.fillChapterTitle(result.chapters);
        if (web &&
            book.bookKind == BookSourceKind.novel &&
            verifiedText.isNotEmpty) {
          final store = ReaderChapterContentStore(
            chapterDao: provider.chapterDao,
            contentDao: dao.attachedDatabase.readerChapterContentDao,
          );
          for (final row in result.chapters) {
            final body = verifiedText[row.url];
            if (body == null || row.isVip) continue;
            await store.saveRawContent(
              book: book,
              chapter: row,
              content: body,
              saveChapterMetadata: false,
            );
          }
        }
        if (web) book.lastCheckTime = DateTime.now().millisecondsSinceEpoch;
        await dao.upsert(book);
      }
      if (token?.isCancelled == true) throw const FormatException();
      await dao.addGroupToBooks([book.bookUrl], group.groupId);
      return (await dao.getByUrl(book.bookUrl))!;
    });
    await provider.loadBooks();
    return result;
  }

  Future<int?> chapterIndex(Book book, String url) async {
    final row = await provider.chapterDao.getByUrl(book.bookUrl, url);
    if (row == null || row.isSkippedWhenReading) return null;
    return row.index;
  }

  /// Never promote the most recently *added* book above the last one read.
  static Future<List<Book>> matches(List<Book> sorted, String title) async {
    if (title.isEmpty) {
      if (sorted.length <= 1 || sorted.first.durChapterTime == 0) return sorted;
      return sorted
          .takeWhile((b) => b.durChapterTime == sorted.first.durChapterTime)
          .toList();
    }
    if (sorted.isEmpty) return sorted;
    try {
      await ChineseUtils.initialize();
    } catch (_) {
      // Exact title matching is still available if the dictionary failed.
    }
    String key(String value) =>
        UiLanguageText.toSimplified(value)
            .replaceAll(RegExp(r'\s+'), '')
            .toLowerCase();
    return sorted.where((b) => key(b.name) == key(title)).toList();
  }

  /// Null means a normal chat turn. Empty means the most recently read book.
  static String? resumeTitle(String input) {
    final text = input.trim().replaceFirst(RegExp(r'[。！!？?]+$'), '');
    final match = RegExp(
      r'^(?:請|请)?(?:幫我|帮我|我要|我想|想)?(?:[繼继][續续](?:[閱阅][讀读]|看|[讀读])?|接[著着](?:看|[讀读])|[續续][讀读])\s*(.*)$',
    ).firstMatch(text);
    if (match == null) return null;
    final title = match[1]!.trim();
    if (RegExp(r'^(?:吧|上次(?:看|[讀读])的(?:那本)?(?:[書书])?|上次那本|最近[閱阅][讀读])?$')
        .hasMatch(title)) {
      return '';
    }
    if (title.startsWith('《') && title.endsWith('》')) {
      return title.substring(1, title.length - 1).trim();
    }
    if (RegExp(r'^(?:[找查搜推]|[幫帮]我)').hasMatch(title)) return null;
    return title;
  }

  /// Resolve short maintenance requests locally so shelf data stays on device.
  static ({String title, bool switchSource, int? chapter})? maintenance(
    String input,
  ) {
    final text = input.trim().replaceFirst(RegExp(r'[。！!？?]+$'), '');
    final match = RegExp(
      r'^[請请]?(?:[幫帮]我|我要|我想)?\s*(?:[給给為为替]\s*)?(?:《([^《》]+)》\s*)?([換换](?:一?[個个]|其他|另一[個个])?(?:[書书]?源|[網网]站)|[檢检]查更新|查更新|看看有[沒没]有更新|有更新[嗎吗]|switch source\b|check (?:for )?updates\b)\s*(?:for\s+)?(.*)$',
      caseSensitive: false,
    ).firstMatch(text);
    if (match == null) return null;
    final switching = RegExp(
      r'^[換换s]',
      caseSensitive: false,
    ).hasMatch(match[2]!);
    var rest = match[3]!.trim();
    int? chapter;
    if (switching) {
      final suffix = RegExp(r'第\s*[0-9零〇一二兩两三四五六七八九十百千萬万]+\s*[話话章回集]$')
          .firstMatch(rest);
      if (suffix != null) {
        chapter = publicNumber(suffix[0]!);
        if (chapter == null) return null;
        rest = rest.substring(0, suffix.start).trim();
      }
    }
    if (match[1] != null && rest.isNotEmpty) return null;
    if (rest.startsWith('《') && rest.endsWith('》')) {
      rest = rest.substring(1, rest.length - 1).trim();
    }
    return (title: match[1] ?? rest, switchSource: switching, chapter: chapter);
  }

  Future<({Book book, String notice})?> resume(
    String url,
    CancelToken token, {
    bool explicitSelection = false,
    Future<BookUpdateCheckResult> Function(Book)? check,
  }) async {
    Future<Book?> current() async {
      if (explicitSelection) {
        final book = await provider.bookDao.getByUrl(url);
        return book != null && book.isInBookshelf ? book : null;
      }
      return (await books()).where((b) => b.bookUrl == url).firstOrNull;
    }

    final book = await current();
    if (book == null || token.isCancelled) return null;
    var notice = '繼續閱讀《${book.name}》';
    if (!book.isLocal && !PublicBook.mapped(book)) {
      BookUpdateCheckResult? result;
      try {
        result = await Future.any<BookUpdateCheckResult?>([
          (check ?? provider.checkBookUpdate)(book),
          token.whenCancel.then((_) => null),
        ]).timeout(const Duration(seconds: 8));
      } catch (_) {
        // The shared refresh may still finish. Do not block cached reading.
      }
      if (token.isCancelled) return null;
      notice = result == null || result.failed
          ? '暫時無法確認更新，先從上次的位置開啟《${book.name}》'
          : result.hasUpdate
          ? '《${book.name}》新增 ${result.newChapterCount} 章，從上次的位置繼續'
          : '原書源沒有新增章節，繼續閱讀《${book.name}》';
    }
    final latest = await current();
    if (latest == null || latest.origin != book.origin || token.isCancelled) {
      return null;
    }
    return (book: latest, notice: notice);
  }
}
