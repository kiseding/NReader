import 'dart:async';

import 'package:dio/dio.dart';
import 'package:night_reader/core/source/catalog_access.dart';
import 'package:night_reader/core/database/dao/book_source_dao.dart';
import 'package:night_reader/core/di/injection.dart';
import 'package:night_reader/core/exception/app_exception.dart';
import 'package:night_reader/core/models/book/book.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/core/models/book/book_chapter.dart';
import 'package:night_reader/core/models/search/search_book.dart';
import 'package:night_reader/core/source/book_source_service.dart';
import 'package:night_reader/core/source/source_interaction.dart';
import 'package:night_reader/features/search/models/search_scope.dart';
import 'package:night_reader/features/search/search_model.dart';

/// 章節驗證：搜尋照搜尋頁（同一個
/// [SearchModel]、同一份範圍、同一套合併），詳情、目錄、正文照書籍詳情與
/// 閱讀器（[BookSourceService]）。讀到的正文不存進快取、
/// 不動進度與閱讀時間：這本書還不在書架上。
///
/// 書源要使用者操作（網頁驗證、驗證碼）時照 ADR 0038 立刻失敗，訊息照實回。
class CatalogLibrary {
  CatalogLibrary({
    required this._scope,
    BookSourceService? service,
    this._searchLoader,
    this.searchLimit = catalogSearchLimit,
    this.requireCompleteCatalog = false,
  }) : _service = service ?? BookSourceService();

  /// 一次搜尋最多等多久：時間到就用已經回來的結果（同搜尋頁按「停止」）。
  final Duration searchLimit;
  final bool requireCompleteCatalog;

  /// 開始找書時搜尋頁的範圍；找書中途改範圍不影響這次。
  final SearchScope _scope;
  final BookSourceService _service;
  final SearchBookLoader? _searchLoader;

  final Map<String, Future<BookSource?>> _sources = {};

  /// 詳情抓過的書（照書的網址）：讀章節要它的目錄網址。
  final Map<String, Book> _infos = {};

  /// 抓過的目錄（照書的網址），不含分卷標題。
  final Map<String, List<BookChapter>> _tocs = {};
  final Map<String, List<BookChapter>> _fullTocs = {};

  ({Book info, List<BookChapter> toc})? shelfCopy(SearchBook book) {
    final info = _infos[book.bookUrl];
    final toc = _fullTocs[book.bookUrl];
    if (info == null || toc == null || info.origin != book.origin) return null;
    return (info: info.copyWith(bookUrl: book.bookUrl), toc: toc);
  }

  Future<CatalogSearchResult> search(
    String keyword,
    BookSourceKind kind,
    CancelToken cancelToken,
  ) async {
    final collector = _SearchCollector();
    final model = SearchModel(
      callback: collector,
      loader: _searchLoader,
      persist: false,
    );
    cancelToken.whenCancel.then((_) => model.cancelSearch()).ignore();
    final searching = model.search(
      key: keyword,
      scope: _scope,
      precisionSearch: false,
      kind: kind,
    );
    var finished = false;
    final ended = searching.whenComplete(() => finished = true);
    // 時限到就照搜尋頁的「停止」拿已經回來的結果回去，不等還在跑的書源：
    // 停止只發出取消，規則 JS 這類收不到取消的工作會拖到書源自己的逾時
    // （Codex 審查）。搜尋真的結束才放掉 model。
    final limit = Completer<void>();
    final timer = Timer(searchLimit, limit.complete);
    try {
      await Future.any<Object?>([ended, limit.future, cancelToken.whenCancel]);
    } finally {
      timer.cancel();
    }
    var pending = 0;
    if (!finished) {
      pending = collector.total - collector.completed;
      model.stopSearch();
    }
    ended
        .then((_) => model.dispose(), onError: (_) => model.dispose())
        .ignore();
    _throwIfCancelled(cancelToken);
    // 聚合源每一類都搜（ADR 0056），它搜到的書照搜尋頁的篩法只留這一類。
    final books = [
      for (final book in collector.books)
        if (book.bookKind == kind) book,
    ];
    return (
      books: books,
      sources: collector.total,
      failed: collector.failed,
      pending: pending,
    );
  }

  /// 只取目錄。發現頁查更新時不需要讀取任何正文。
  Future<List<BookChapter>> catalog(SearchBook book, CancelToken cancelToken) =>
      _describeFailure(cancelToken, () => _catalog(book, cancelToken));

  Future<List<BookChapter>> _catalog(
    SearchBook book,
    CancelToken cancelToken,
  ) async {
    final source = await _source(book.origin);
    final info = await _info(book, cancelToken);
    final full = _fullTocs[book.bookUrl] ??= await _service.getChapterList(
      source,
      info,
      requireComplete: requireCompleteCatalog,
      cancelToken: cancelToken,
    );
    final toc = _tocs[book.bookUrl] ??= [
      for (final chapter in full)
        if (!chapter.isVolume) chapter,
    ];
    if (toc.isEmpty) throw const CatalogUnreadable('目錄是空的');
    return toc;
  }

  Future<CatalogChapter> chapter(
    SearchBook book,
    int number,
    CancelToken cancelToken,
  ) => _describeFailure(cancelToken, () async {
    final toc = await _catalog(book, cancelToken);
    final source = await _source(book.origin);
    final info = await _info(book, cancelToken);
    final index = number == -1 ? toc.length : number;
    if (index < 1 || index > toc.length) {
      throw CatalogUnreadable('沒有第 $index 章，共 ${toc.length} 章');
    }
    final chapter = toc[index - 1];
    // 付費、還沒買的章節不抓（ADR 0057）。
    if (chapter.isLocked) throw const CatalogUnreadable(lockedChapterNotice);
    final raw = await _service.getContent(
      source,
      info,
      chapter,
      nextChapterUrl: index < toc.length ? toc[index].url : null,
      cancelToken: cancelToken,
    );
    final text = catalogPlainText(raw);
    if (text.isEmpty) throw const CatalogUnreadable('正文是空的');
    return (title: chapter.title, text: text, number: index, total: toc.length);
  });

  /// 圖片網址只交給本機閱讀器。驗證時不寫入未入架的書籍目錄。
  Future<bool> readableComic(
    SearchBook book,
    BookChapter chapter,
    CancelToken token,
  ) => _describeFailure(token, () async {
    if (chapter.isVip || chapter.isLocked) return false;
    final source = await _source(book.origin);
    final info = await _info(book, token);
    final pages = await _service.getComicPageUrls(
      source,
      info,
      chapter,
      remember: false,
      cancelToken: token,
    );
    if (pages.isEmpty || pages.length > 180) return false;
    for (final (i, url) in pages.indexed) {
      if (token.isCancelled) return false;
      await _service.getComicPage(
        source,
        info,
        chapter,
        i,
        url,
        keep: false,
        cancelToken: token,
      );
    }
    return true;
  });

  Future<Book> _info(SearchBook book, CancelToken cancelToken) async {
    final cached = _infos[book.bookUrl];
    if (cached != null) return cached;
    final source = await _source(book.origin);
    final info = await _service.getBookInfo(
      source,
      book.toBook(),
      cancelToken: cancelToken,
    );
    return _infos[book.bookUrl] = info;
  }

  Future<BookSource> _source(String url) async {
    final pending = _sources[url] ??= getIt<BookSourceDao>().getByUrl(url);
    final BookSource? source;
    try {
      source = await pending;
    } catch (_) {
      // 讀不到的不記著：下一次重讀。
      if (identical(_sources[url], pending)) _sources.remove(url)?.ignore();
      rethrow;
    }
    if (source == null) throw const CatalogUnreadable('書源已經不在了');
    return source;
  }

  Future<T> _describeFailure<T>(
    CancelToken cancelToken,
    Future<T> Function() body,
  ) async {
    try {
      return await body();
    } on CatalogUnreadable {
      rethrow;
    } on DioException catch (error) {
      if (CancelToken.isCancel(error) || cancelToken.isCancelled) rethrow;
      throw CatalogUnreadable(catalogNetworkFailure(error));
    } on SourceInteractionBlockedException {
      throw const CatalogUnreadable('書源要使用者操作（網頁驗證或驗證碼），找書不開網頁');
    } on AppException catch (error) {
      // 付費章節、要登入、真人驗證、正文或目錄是空的：例外本身的話就是原因。
      throw CatalogUnreadable(error.message);
    }
  }

  static void _throwIfCancelled(CancelToken cancelToken) {
    if (!cancelToken.isCancelled) return;
    throw DioException.requestCancelled(
      requestOptions: RequestOptions(),
      reason: cancelToken.cancelError?.message ?? '已停止',
    );
  }
}

/// 找書的一次搜尋最多等多久（使用者 2026-11-15：一次搜尋盡量在 60 秒內）。
/// 全部書源要等 80 到 150 秒，多出來的是少數拖到逾時的書源。
const Duration catalogSearchLimit = Duration(seconds: 50);

/// 網路錯誤回給 AI 的話：網站回了幾號，或連線怎麼斷的。
String catalogNetworkFailure(DioException error) {
  final code = error.response?.statusCode;
  if (code != null) return '網站回應 $code';
  return switch (error.type) {
    DioExceptionType.connectionTimeout ||
    DioExceptionType.receiveTimeout ||
    DioExceptionType.sendTimeout => '連線逾時',
    DioExceptionType.connectionError => '連不上網站',
    DioExceptionType.badCertificate => '網站的憑證有問題',
    _ => '網路錯誤：${error.message ?? error.type.name}',
  };
}

/// 收一次搜尋的結果：最後一份合併卡、送了幾個書源、幾個失敗。
class _SearchCollector implements SearchModelCallback {
  List<SearchBook> books = const [];
  int total = 0;
  int failed = 0;
  int completed = 0;

  @override
  void onSearchStart() {}

  @override
  void onSearchSuccess(List<SearchBook> searchBooks) => books = searchBooks;

  @override
  void onSearchFailure(SearchFailure failure) {}

  @override
  void onSearchFinish({required bool isEmpty}) {}

  @override
  void onSearchProgress({
    required List<String> waitingSources,
    required int completed,
    required int total,
    required int failed,
  }) {
    this.total = total;
    this.failed = failed;
    this.completed = completed;
  }
}
