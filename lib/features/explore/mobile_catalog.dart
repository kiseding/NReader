import 'dart:async';
import 'dart:collection';

import 'package:dio/dio.dart';
import 'package:night_reader/core/reader_agent/generated_sources.dart';
import 'package:night_reader/core/reader_agent/source_inference.dart';
import 'package:night_reader/core/chinese/chinese_utils.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/reader_agent/site_blacklist.dart';
import 'package:night_reader/core/models/book/book.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/core/network/cloudflare.dart';
import 'package:night_reader/core/source/public_book.dart';
import 'package:night_reader/core/source/public_chapter_page.dart';
import 'package:night_reader/core/source/public_pages.dart';
import 'package:night_reader/features/bookshelf/ai_shelf.dart';
import 'package:night_reader/features/bookshelf/bookshelf_provider.dart';

import 'chat_catalog.dart';
import 'chat_reply.dart';
import 'reading_tools.dart';

/// Only independent search results and previously checked sources enter the reader.
class MobileCatalog {
  MobileCatalog(
    this.shelf, {
    this.endpoint,
    this.modelChoice,
    this.search,
    this.openPages,
    this.services,
    this.candidates = const [],
    this.onActivity,
    this.fastPath = false,
  });
  final List<Uri> candidates;
  final AgentServices? services;
  final AiShelf shelf;
  final String? endpoint;
  final SessionModel? modelChoice;
  final Future<List<Uri>> Function(String, CancelToken)? search;
  final PublicPages Function(CancelToken)? openPages;
  final AgentActivityCallback? onActivity;
  final bool fastPath;

  void generateSource(ChatCatalog found) {
    final sample = sourceSample(found);
    if (sample == null) return;
    unawaited(
      GeneratedSources(shelf.provider.sourceDao)
          .schedule(sample, endpoint: endpoint, modelChoice: modelChoice),
    );
  }

  static SourceSample? sourceSample(ChatCatalog found) {
    final copy = found.shelfCopy;
    final entry = found.entries.firstOrNull;
    if (copy == null ||
        !PublicBook.owns(copy.info) ||
        entry == null ||
        entry.locked ||
        entry.url == null) {
      return null;
    }
    final row = copy.toc.where((r) => r.url == entry.chapterUrl).singleOrNull;
    if (row == null ||
        row.isVip ||
        !PublicPages.valid(entry.url!) ||
        PublicBook.tryPrimary(row) != entry.url) {
      return null;
    }
    final detail = Uri.tryParse(row.baseUrl);
    if (detail == null ||
        !PublicPages.valid(detail) ||
        detail == entry.url ||
        detail.origin != entry.url!.origin) {
      return null;
    }
    return (
      title: copy.info.name,
      kind: copy.info.bookKind,
      detail: detail,
      chapter: entry.url!,
    );
  }

  Future<List<Uri>> _search(
    String query,
    CancelToken token, {
    required String title,
    required bool comic,
  }) async {
    if (token.isCancelled) return [];
    if (search != null) return search!(query, token);
    final config = await AgentConfig.load(choice: modelChoice);
    if (token.isCancelled) return [];
    if (endpoint != null && endpoint != config.identity) {
      throw const CatalogFailure('服務已變更，請開新對話。');
    }
    final client = AgentServices(config);
    try {
      if (config.engine == SearchEngine.bing) {
        await ChineseUtils.initialize();
        return await client.search(bingBookQuery(title, comic: comic), token);
      }
      return await client.search(query, token);
    } finally {
      client.close();
    }
  }

  // Bing RSS can reduce multi-part Chinese queries to the first character.
  // Find the work first. The requested number is checked against the directory.
  static String bingBookQuery(String title, {required bool comic}) {
    final name = ChineseUtils.t2s(discoveryText(title.trim()));
    if (RegExp(r'[\u3400-\u9fff]').hasMatch(name)) {
      return '$name${comic ? '漫画' : '小说'}';
    }
    return '$name ${comic ? 'comic' : 'novel'}';
  }

  Future<ChatCatalog?> lookup(CatalogQuery query, CancelToken token) async {
    final work = query.book;
    if (work.kind == 'audio') return null;
    final book = PublicBook.create(
      work.title,
      work.author,
      work.kind == 'comic',
    );
    final saved = await shelf.provider.bookDao.getByUrl(book.bookUrl);
    return _find(saved ?? book, query, token);
  }

  /// 模型有時省略作者。只把已核對過、書架也有的同一章指回原書，
  /// 不把新目錄寫到舊書，也不以書名猜測兩本書相同。
  Future<ChatCatalog?> existingCopy(ChatCatalog found) async {
    final copy = found.shelfCopy;
    if (copy == null || !PublicBook.owns(copy.info) || found.entries.isEmpty) {
      return null;
    }
    final info = copy.info;
    final title = publicKey(info.name);
    final books = await shelf.books();
    if (title.isEmpty || books.any((b) => b.bookUrl == info.bookUrl)) {
      return null;
    }
    final saved = books
        .where(
          (b) =>
              PublicBook.owns(b) &&
              b.bookKind == info.bookKind &&
              publicKey(b.name) == title &&
              b.author.isEmpty != info.author.isEmpty,
        )
        .singleOrNull;
    if (saved == null) return null;
    final toc = await shelf.provider.chapterDao.getByBook(saved.bookUrl);
    final entries = <CatalogEntry>[];
    for (final entry in found.entries) {
      final number = entry.number;
      if (number == null || entry.locked || entry.url == null) return null;
      final row = toc.where((r) => PublicBook.number(r) == number).singleOrNull;
      if (row == null || row.isVip || PublicBook.primary(row) != entry.url) {
        return null;
      }
      final verified = copy.toc
          .where((r) => r.url == entry.chapterUrl)
          .singleOrNull;
      if (verified == null ||
          verified.baseUrl != row.baseUrl ||
          verified.isVip ||
          PublicBook.primary(verified) != entry.url ||
          PublicBook.number(verified) != number) {
        return null;
      }
      if (info.bookKind == BookSourceKind.comic &&
          !PublicBook.sameVerifiedImages(row, verified)) {
        return null;
      }
      entries.add(
        CatalogEntry(
          entry.title,
          order: number,
          url: entry.url,
          chapterUrl: row.url,
          pages: entry.pages,
        ),
      );
    }
    return ChatCatalog(
      found.source,
      entries,
      shelfCopy: (info: saved, toc: toc),
      alternatives: found.alternatives,
      inspectedPages: found.inspectedPages,
    );
  }

  Future<ChatCatalog?> _find(
    Book original,
    CatalogQuery query,
    CancelToken token, {
    bool updating = false,
    String? excludedHost,
    void Function(String)? onVerifiedText,
  }) async {
    if (!PublicBook.owns(original)) return null;
    await SiteBlacklist.load();
    final book = original.copyWith();
    final old = await shelf.provider.chapterDao.getByBook(book.bookUrl);
    final web = (openPages ?? PublicPages.new)(token);
    final reader = PublicBook(web);
    final reply = query.reply;
    final known = SiteBlacklist.filter(
      PublicBook.indexes(book).where((u) => u.host != excludedHost),
    );
    final comic = book.bookKind == BookSourceKind.comic;
    final latest = old
        .map(PublicBook.number)
        .whereType<int>()
        .fold(0, (a, b) => a > b ? a : b);
    Future<ChatCatalog> collect(
      PublicBook reader,
      Book book,
      CatalogQuery query,
      Iterable<Uri> urls, {
      bool allowPartial = false,
      void Function(String)? onVerifiedText,
    }) async {
      try {
        final toc = await reader.collect(
          book,
          SiteBlacklist.filter(urls).where((u) => u.host != excludedHost),
          previous: old,
          chapter: reply.chapter,
          count: reply.count,
          minimum: query.minimumLatest,
          updating: updating,
          allowPartial: allowPartial,
          onVerifiedText: onVerifiedText,
        );
        final entries = <CatalogEntry>[];
        for (final row in toc.reversed) {
          final verified = reader.verified[PublicBook.number(row)];
          if (verified == null) continue;
          entries.add(
            CatalogEntry(
              row.title,
              order: PublicBook.number(row),
              chapterUrl: row.url,
              url: PublicBook.primary(row),
              pages: PublicBook.images(row),
            ),
          );
        }
        return ChatCatalog(
          book.originName,
          entries,
          checkedAgainst: old,
          verifiedText: Map.unmodifiable(reader.verifiedText),
          inspectedPages: Map.unmodifiable(reader.inspected),
          shelfCopy: (info: book, toc: toc),
        );
      } finally {
        // A newer but unreadable directory also invalidates older partial results.
        final seen = reader.newestSeen;
        if (reply.chapter == null &&
            seen != null &&
            seen > (query.minimumLatest ?? 0)) {
          query.minimumLatest = seen;
        }
      }
    }

    Future<ChatCatalog> read(Iterable<Uri> urls, {bool allowPartial = false}) =>
        collect(
          reader,
          book,
          query,
          urls,
          allowPartial: allowPartial,
          onVerifiedText: onVerifiedText,
        );

    Future<ChatCatalog> verifySites(
      Map<String, List<Uri>> groups,
      AgentServices? agent,
    ) async {
      final sites = groups.entries.toList();
      final verified = List<ChatCatalog?>.filled(sites.length, null);
      final baseline = query.minimumLatest;
      final active = <CancelToken>{};
      final budget = Stopwatch()..start();
      final limit = Duration(seconds: comic ? 480 : 135);
      // A title-only search asks for chapter one. Give every queued site a
      // local attempt before spending a worker on another site's model calls.
      // Latest-chapter queries must still compare all observed chapter numbers.
      final targeted = fastPath && agent != null && reply.chapter != null;
      // A non-null cache marks a model retry, even if no page was readable.
      final queue = Queue<(int, Map<Uri, PublicChapterPage>?)>();
      for (var i = 0; i < sites.length; i++) {
        queue.add((i, null));
      }
      Timer? alternativesTimer;
      var stopped = false;
      AgentFailure? failure;
      final autoBlocked = <Uri, String>{};
      onActivity?.call(
        AgentActivity(
          kind: AgentActivityKind.verifying,
          title: '子代理并行核对 ${sites.length} 个站点',
          detail: groups.keys.join(' · '),
        ),
      );
      void stop() {
        stopped = true;
        for (final child in active) {
          child.cancel();
        }
      }

      unawaited(token.whenCancel.then((_) => stop()));

      Future<void> worker() async {
        while (!stopped &&
            !token.isCancelled &&
            queue.isNotEmpty &&
            budget.elapsed < limit) {
          final (i, cached) = queue.removeFirst();
          if (cached != null && alternativesTimer != null) return;
          final site = sites[i];
          final urls = SiteBlacklist.filter(site.value).toList();
          if (urls.isEmpty) continue;
          final child = CancelToken();
          active.add(child);
          final pages = (openPages ?? PublicPages.new)(child);
          final local = CatalogQuery(reply)..minimumLatest = baseline;
          final copy = original.copyWith();
          final session = PublicBook(pages);
          if (cached != null) session.inspected.addAll(cached);
          Future<ChatCatalog> deliver(Iterable<Uri> batch) =>
              collect(session, copy, local, batch, allowPartial: true);
          Future<ChatCatalog?> verify() async {
            if (cached == null && (fastPath || agent == null)) {
              try {
                final hit = await deliver(agent == null ? urls : urls.take(6));
                if (local.accepts(hit)) return hit;
              } on PublicReadingGate catch (e) {
                if (urls.isNotEmpty) {
                  autoBlocked.putIfAbsent(urls.first, () => e.message);
                }
                if (child.isCancelled || agent == null) rethrow;
              } on PublicPageHttpException catch (e) {
                if (e.blocked == BlockedPage.blocked) {
                  autoBlocked.putIfAbsent(
                    e.uri,
                    () => '访问受限（HTTP ${e.statusCode}）',
                  );
                }
                if (child.isCancelled || agent == null) rethrow;
              } on Exception {
                if (child.isCancelled || agent == null) rethrow;
              }
              if (targeted) {
                if (!child.isCancelled && alternativesTimer == null) {
                  queue.add((i, session.inspected));
                }
                return null;
              }
            }
            if (agent == null || child.isCancelled) {
              throw const FormatException();
            }
            final tools = ReadingTools(
              agent,
              session,
              local,
              child,
              rejectedSites: autoBlocked,
              onActivity: (event) {
                if (!child.isCancelled && !token.isCancelled) {
                  onActivity?.call(event);
                }
              },
            );
            return tools.run(
              site.key,
              urls,
              (u) => deliver([u]),
              skipInitialSearch: true,
              siteAgent: true,
              prewarmTop: fastPath,
            );
          }

          try {
            final result = await Future.any<ChatCatalog?>([
              verify(),
              child.whenCancel.then<ChatCatalog>((e) => throw e),
            ]).timeout(limit - budget.elapsed);
            if (result != null &&
                !child.isCancelled &&
                !token.isCancelled &&
                local.accepts(result) &&
                result.entries.every(
                  (e) =>
                      e.url != null &&
                      SiteBlacklist.allows(e.url!) &&
                      SiteBlacklist.normalize(e.url!.host) == site.key,
                )) {
              verified[i] = result;
              if (targeted) {
                // Keep nearby alternatives without waiting for a stalled site,
                // while giving slightly slower complete sites enough time to land.
                final verifiedCount = verified.whereType<ChatCatalog>().length;
                if (verifiedCount >= 2) {
                  alternativesTimer?.cancel();
                  alternativesTimer = Timer(
                    const Duration(milliseconds: 600),
                    stop,
                  );
                } else {
                  alternativesTimer ??= Timer(
                    const Duration(milliseconds: 2500),
                    stop,
                  );
                }
              }
            }
          } on AgentFailure catch (error) {
            failure ??= error;
          } on Exception {
            // A failed or slow site cannot discard other verified directories.
          } finally {
            if (agent == null) reader.inspected.addAll(session.inspected);
            child.cancel();
            active.remove(child);
            pages.close();
            final seen = local.minimumLatest;
            if (!token.isCancelled &&
                seen != null &&
                seen > (query.minimumLatest ?? 0)) {
              query.minimumLatest = seen;
            }
          }
        }
      }

      try {
        await Future.wait([
          for (var i = 0; i < 4 && i < sites.length; i++) worker(),
        ]);
      } finally {
        alternativesTimer?.cancel();
      }
      if (token.isCancelled) throw token.cancelError!;
      // Resolve the latest chapter across *all* agents, including locked ends,
      // before selecting by coverage and then original search order.
      final usable = verified
          .whereType<ChatCatalog>()
          .where(
            (result) =>
                result.entries.every((e) => SiteBlacklist.allows(e.url!)) &&
                query.accepts(result),
          )
          .toList();
      if (autoBlocked.isNotEmpty) {
        final usableHosts = <String>{
          for (final catalog in usable)
            for (final entry in catalog.entries)
              if (entry.url != null) ?SiteBlacklist.normalize(entry.url!.host),
        };
        final toBlock = <Uri, String>{
          for (final entry in autoBlocked.entries)
            if (!usableHosts.contains(SiteBlacklist.normalize(entry.key.host)))
              entry.key: entry.value,
        };
        if (toBlock.isNotEmpty) {
          try {
            final added = await SiteBlacklist.addFromAi(toBlock, token);
            if (added > 0 && !token.isCancelled) {
              onActivity?.call(
                AgentActivity(
                  kind: AgentActivityKind.verifying,
                  title: '已自动将 $added 个不可用站点加入网站过滤',
                  done: true,
                ),
              );
            }
          } on Exception {
            if (token.isCancelled) rethrow;
          }
        }
      }
      onActivity?.call(
        AgentActivity(
          kind: AgentActivityKind.verifying,
          title: '子代理核对完成，${usable.length} 个站点可用',
          done: true,
        ),
      );
      if (usable.isEmpty) {
        if (failure != null) throw failure!;
        throw const CatalogFailure('未找到能核对目标章节的免费站点。');
      }
      final rank = {for (final (i, item) in usable.indexed) item: i};
      usable.sort((a, b) {
        final coverage = b.entries.length.compareTo(a.entries.length);
        return coverage != 0 ? coverage : rank[a]!.compareTo(rank[b]!);
      });
      final best = usable.first;
      if (best.verifiedText.values.firstOrNull case final text?) {
        onVerifiedText?.call(text);
      }
      return best.withAlternatives(usable.skip(1));
    }

    Future<ChatCatalog> readCandidates(
      Iterable<Uri> urls, {
      bool allowPartial = false,
    }) async {
      final groups = ReadingTools.groupSites(urls, excludedHost);
      if (groups.length > 1 && !updating && excludedHost == null) {
        try {
          final hit = await verifySites(groups, null);
          if (reply.chapter != null ||
              hit.entries.length >= reply.count ||
              hit.alternatives.isNotEmpty) {
            return hit;
          }
          // Keep the existing mixed-directory fallback when no individual site
          // supplies all requested chapters. Reuse the pages just inspected.
        } on CatalogFailure {
          if (token.isCancelled) rethrow;
        }
      }
      return read(urls, allowPartial: allowPartial);
    }

    AgentServices? owned;
    final previousActivity = services?.onActivity;
    try {
      if (services == null && PublicBook.mapped(book)) {
        final config = await AgentConfig.load(choice: modelChoice);
        if (!config.configured ||
            config.engine == SearchEngine.disabled ||
            endpoint != null && endpoint != config.identity) {
          throw const CatalogFailure('請確認 AI 服務和跨站搜尋設定。');
        }
        owned = AgentServices(config);
      }
      final agent = services ?? owned;
      if (agent != null) {
        if (onActivity != null) agent.onActivity = onActivity;
        await ChineseUtils.initialize();
        final initial = bingBookQuery(book.name, comic: comic);
        final hint = query.reply.searchTitle;
        final alternate = hint == null
            ? null
            : bingBookQuery(hint, comic: comic);
        List<Uri>? preloadedResults;
        if (fastPath && !token.isCancelled) {
          onActivity?.call(
            AgentActivity(
              kind: AgentActivityKind.searching,
              title: '快速通道：搜索并本地直连核对…',
              detail: initial,
            ),
          );
          AgentFailure? searchFailure;
          Future<List<Uri>> searchFor(String text) async {
            try {
              return await agent.search(text, token);
            } on AgentFailure catch (error) {
              searchFailure ??= error;
              return const [];
            }
          }

          final compactName = ChineseUtils.t2s(discoveryText(book.name.trim()));
          final freeIntent = agent.config.engine == SearchEngine.bing
              ? (RegExp(r'[\u3400-\u9fff]').hasMatch(compactName)
                    ? '$compactName${comic ? '免费漫画' : '全文免费'}'
                    : '$compactName ${comic ? 'free manga' : 'free novel'}')
              : '${book.name} ${comic ? '漫画 免费 在线' : '小说 免费 在线阅读'}';
          final searches = <Future<List<Uri>>>[
            searchFor(initial),
            if (alternate != null && alternate != initial) searchFor(alternate),
            if (freeIntent != initial && freeIntent != alternate)
              searchFor(freeIntent),
          ];
          final batches = await Future.wait(searches);
          final merged = SiteBlacklist.filter(<Uri>{
            ...known,
            ...candidates,
            for (final batch in batches) ...batch,
          }).where((u) => u.host != excludedHost).toList();
          if (merged.isEmpty && searchFailure != null) throw searchFailure!;
          preloadedResults = merged;
          final groups = ReadingTools.groupSites(merged, excludedHost);
          if (groups.length == 1 && !token.isCancelled) {
            try {
              final fastCatalog = await read(
                groups.values.single.take(6),
                allowPartial: true,
              ).timeout(const Duration(seconds: 12));
              if (!token.isCancelled && query.accepts(fastCatalog)) {
                onActivity?.call(
                  AgentActivity(
                    kind: AgentActivityKind.verifying,
                    title: '快速通道核对完成（免大模型编排）',
                    detail:
                        '${fastCatalog.source} · 共 ${fastCatalog.shelfCopy?.toc.length ?? 0} 章',
                    done: true,
                  ),
                );
                return fastCatalog;
              }
            } on Exception {
              if (token.isCancelled) rethrow;
              onActivity?.call(
                AgentActivity(
                  kind: AgentActivityKind.inspecting,
                  title: '快速通道未直接命中，切换 AI 深度解析…',
                  done: true,
                ),
              );
            }
          }
        }
        final tools = ReadingTools(
          agent,
          reader,
          query,
          token,
          excludedHost: excludedHost,
          onActivity: onActivity,
        );
        return await tools.run(
          initial,
          [...known, ...candidates, ...?preloadedResults],
          (index) => read([index], allowPartial: true),
          alternate: alternate,
          skipInitialSearch: preloadedResults != null,
          prewarmTop: fastPath,
          verifySites: (groups) => verifySites(groups, agent),
        );
      }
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
      if (candidates.isNotEmpty) {
        try {
          return await readCandidates({
            ...SiteBlacklist.filter(candidates),
            ...SiteBlacklist.filter(known),
          });
        } on FormatException {
          if (token.isCancelled) rethrow;
        }
      }
      final List<Uri> results;
      try {
        results = await _search(
          '$subject $range 免費公開連載',
          token,
          title: book.name,
          comic: comic,
        );
      } on AgentFailure catch (e) {
        throw CatalogFailure(e.message);
      }
      if (token.isCancelled) return null;
      if (results.isEmpty && candidates.isEmpty) {
        throw const CatalogFailure('搜尋服務沒有回傳可用的網頁來源。請檢查搜尋服務或已啟用的書源。');
      }
      try {
        return await readCandidates({
          ...results,
          ...SiteBlacklist.filter(candidates),
          ...SiteBlacklist.filter(known),
        }, allowPartial: !updating);
      } on FormatException {
        if (excludedHost != null) {
          throw const CatalogFailure('暫時找不到可核對的其他來源，保留原書源和進度。');
        }
        throw CatalogFailure(
          '搜尋傳回 ${{...results, ...candidates}.length} 個網頁來源，手機未能核對目標章節可免費閱讀。可指定其他章號再試。',
        );
      }
    } on AgentFailure catch (e) {
      throw CatalogFailure(e.message);
    } finally {
      services?.onActivity = previousActivity;
      owned?.close();
      web.close();
    }
  }

  /// Explicitly replace just the requested chapter. Keep its stable cache key
  /// and the reading position even when the replacement has a different URL.
  Future<Book> switchSource(
    Book book,
    CancelToken token, {
    int? chapter,
  }) async {
    if (!PublicBook.owns(book)) {
      throw const CatalogFailure('請在這本書的詳情頁選擇書源。');
    }
    final rows = await shelf.provider.chapterDao.getByBook(book.bookUrl);
    final current = rows
        .where(
          (r) => chapter == null
              ? r.index == book.chapterIndex
              : PublicBook.number(r) == chapter,
        )
        .singleOrNull;
    final number = current == null ? null : PublicBook.number(current);
    if (current == null || number == null) {
      throw const CatalogFailure('在目錄中找不到這一章，請指定章號。');
    }
    final previous = PublicBook.primary(current);
    String? text;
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
      chapter: number,
      count: 1,
    );
    final result = await _find(
      book,
      CatalogQuery(reply),
      token,
      excludedHost: previous.host,
      onVerifiedText: (value) => text = value,
    );
    final copy = result?.shelfCopy;
    if (copy == null || token.isCancelled) throw const FormatException();
    final saved = await shelf.save(
      copy.info,
      copy.toc,
      updating: true,
      token: token,
      switchChapter: (url: current.url, previous: previous, text: text),
    );
    if (!token.isCancelled) generateSource(result!);
    return saved;
  }

  Future<BookUpdateCheckResult> check(Book book, CancelToken token) async {
    final previous = await shelf.provider.chapterDao.getByBook(book.bookUrl);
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
      checkedAgainst: previous,
    );
    if (!token.isCancelled) generateSource(found!);
    // A corrected number on an existing URL is not a new chapter.
    final known = previous.map((r) => r.url).toSet();
    final count = copy.toc.reversed
        .takeWhile((r) => !known.contains(r.url))
        .where((r) => PublicBook.number(r) != null)
        .length;
    return BookUpdateCheckResult(
      bookUrl: saved.bookUrl,
      newChapterCount: count,
    );
  }
}
