import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:html/dom.dart';
import 'package:night_reader/core/models/book/book.dart';
import 'package:night_reader/core/models/book/book_chapter.dart';
import 'package:night_reader/core/models/search/search_book.dart';
import 'package:night_reader/core/models/source/book_source.dart';

import 'public_book.dart';
import 'public_chapter_page.dart';
import 'public_pages.dart';

typedef StaticLink = ({Uri url, String name, bool locked});

/// Only the device constructs selectors. Even after import/sync this dialect
/// accepts one anchor and at most one ancestor. No rule engine or scripting.
class StaticSource {
  StaticSource(this.source, this.web, {this.pageCache});
  final BookSource source;
  final PublicPages web;
  final Map<Uri, PublicChapterPage>? pageCache;
  final _renderedUrls = <Uri>{};
  static const group = 'AI 自动生成';
  static const placeholder = 'NREADERKEY';
  static String id(Uri page, BookSourceKind kind) =>
      '${page.origin}$staticSourceSuffix${kind.name}';
  static bool handles(BookSource source) =>
      PublicBook.isStaticOrigin(source.bookSourceUrl);
  static final _selector = RegExp(
    r'^(?:[a-z][a-z0-9]{0,15}(?:[.#][a-zA-Z_][\w-]{0,63})?[ >])?a(?:\.[a-zA-Z_][\w-]{0,63})?$',
  );
  static bool allowedSelector(String selector) => _selector.hasMatch(selector);
  static Future<T> run<T>(
    BookSource source,
    CancelToken? token,
    Future<T> Function(StaticSource) work,
  ) async {
    final pages = PublicPages(token);
    try {
      return await work(StaticSource(source, pages));
    } finally {
      pages.close();
    }
  }

  Uri checked(Uri url) {
    if (!PublicPages.valid(url) ||
        id(url, source.sourceKind) != source.bookSourceUrl) {
      throw const FormatException('書源網址不符');
    }
    return url;
  }

  Uri query(String key) {
    final template = checked(Uri.parse(source.searchUrl ?? ''));
    final field = template.queryParameters.entries
        .where((e) => e.value == placeholder)
        .singleOrNull;
    if (field == null || key.trim().isEmpty || key.length > 180) {
      throw const FormatException();
    }
    return checked(
      template.replace(
        queryParameters: {...template.queryParameters, field.key: key.trim()},
      ),
    );
  }

  Future<PublicChapterPage> open(Uri url) async {
    final target = checked(url);
    final cached = pageCache?[target];
    if (cached != null) return cached;
    final doc = PublicChapterPage(target, await web.read(target));
    pageCache?[target] = doc;
    return doc;
  }

  /// 按需用后台 WebView 渲染章节页并缓存渲染后的 DOM。
  Future<PublicChapterPage?> openRendered(Uri url) async {
    final target = checked(url);
    if (_renderedUrls.contains(target)) {
      final cached = pageCache?[target];
      if (cached != null) return cached;
    }
    final html = await web.render(target);
    if (html == null || html.isEmpty) return null;
    final doc = PublicChapterPage(target, html);
    pageCache?[target] = doc;
    _renderedUrls.add(target);
    return doc;
  }

  static bool _inChrome(Element el) {
    for (var p = el.parent; p != null; p = p.parent) {
      if (p.localName == 'header' || p.localName == 'nav') return true;
    }
    return false;
  }

  /// 判断详情页标题是否与目标书名匹配（支持精确匹配，或正文主标题带括号/副标题后缀）。
  static bool headingMatches(String heading, String expected) {
    final h = publicKey(heading);
    final e = publicKey(expected);
    if (h.isEmpty || e.isEmpty) return false;
    if (h == e) return true;
    return h.length >= 2 &&
        e.length >= 2 &&
        (h.startsWith(e) || e.startsWith(h));
  }

  /// 提取详情页作品标题。许多现代站点会把顶部导航栏 Logo 放在第一个 `<h1>` 中，
  /// 真正的作品标题在后面的 `<h1>` 里，因此这里会遍历所有 `<h1>` 进行匹配。
  static String? extractHeading(
    PublicChapterPage page,
    String? rule, {
    String? expected,
  }) {
    if (rule == 'h1') {
      final h1s = page.doc.querySelectorAll('h1');
      if (expected != null && expected.isNotEmpty) {
        final target = publicKey(expected);
        for (final el in h1s) {
          final text = el.text.trim();
          if (text.isNotEmpty && publicKey(text) == target) return text;
        }
        // 次选：正文区域内以前缀包含书名的主标题（例如带括号副标题或「漫画」后缀）
        for (final el in h1s) {
          final text = el.text.trim();
          if (text.isNotEmpty &&
              !_inChrome(el) &&
              headingMatches(text, expected)) {
            return text;
          }
        }
      }
      String? fallback;
      for (final el in h1s) {
        final text = el.text.trim();
        if (text.isEmpty) continue;
        fallback ??= text;
        if (!_inChrome(el)) return text;
      }
      return fallback;
    }
    if (rule == 'meta') {
      return page.doc
          .querySelector('meta[property="og:novel:book_name"]')
          ?.attributes['content']
          ?.trim();
    }
    return null;
  }

  static String label(Element a) {
    // 卡片式链接（如 <a class="comic-card"><img><strong>书名</strong><span>连载</span><small>...</small></a>）
    // 优先提取标题节点，避免把状态/分类/评分/时间等元数据拼进书名或章名。
    final heading = a.querySelectorAll('h1,h2,h3,h4,h5,h6').singleOrNull;
    if (heading != null) {
      final h = heading.text.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (h.isNotEmpty) return h;
    }
    final strong = a.querySelectorAll('strong').singleOrNull;
    if (strong != null && a.querySelector('small,time,span,p,b,img') != null) {
      final s = strong.text.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (s.isNotEmpty) return s;
    }
    final text = a.text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (text.isNotEmpty) return text;
    final attr = (a.attributes['title'] ?? '').trim();
    if (attr.isNotEmpty) return attr;
    return (a.querySelector('img')?.attributes['alt'] ?? '').trim();
  }

  static const _imgAttrs = [
    'data-original',
    'data-src',
    'data-lazy-src',
    'data-echo',
    'data-url',
    'data-cover',
    'data-img',
    'src',
  ];

  static String? _imgUrl(PublicChapterPage page, Element img) {
    for (final attr in _imgAttrs) {
      final raw = img.attributes[attr]?.trim();
      if (raw == null || raw.isEmpty || raw.startsWith('data:')) continue;
      try {
        final resolved = page.uri.resolve(raw).removeFragment();
        if (PublicPages.valid(resolved)) return '$resolved';
      } on FormatException {
        continue;
      }
    }
    return null;
  }

  static String? _cardCover(
    PublicChapterPage page,
    Element a, {
    required Set<Uri> resultUrls,
  }) {
    // 1. 链接自身内部直接包含 <img>（整卡式 <a>）
    for (final img in a.querySelectorAll('img')) {
      final url = _imgUrl(page, img);
      if (url != null) return url;
    }
    // 2. 向上查找仅包含当前这一本书的卡片容器，提取同卡内的封面 <img>
    final selfUrl = link(page, a);
    Element? parent = a.parent;
    for (var depth = 0;
        depth < 4 && parent != null && parent != page.doc.body;
        depth++, parent = parent.parent) {
      final cardUrls = <Uri>{};
      for (final other in parent.querySelectorAll('a[href]')) {
        final u = link(page, other);
        if (u != null && resultUrls.contains(u)) {
          cardUrls.add(u);
          if (cardUrls.length > 1) break;
        }
      }
      if (cardUrls.length > 1) break;
      if (selfUrl != null && !cardUrls.contains(selfUrl)) continue;
      for (final img in parent.querySelectorAll('img')) {
        final url = _imgUrl(page, img);
        if (url != null) return url;
      }
    }
    return null;
  }

  static Uri? link(PublicChapterPage page, Element anchor) {
    try {
      final url = page.link(anchor.attributes['href'] ?? '');
      if (url.origin == page.uri.origin && url != page.uri) return url;
    } on FormatException {
      return null;
    }
    return null;
  }

  static Iterable<StaticLink> links(
    PublicChapterPage page,
    String? selector,
  ) sync* {
    if (selector == null || !allowedSelector(selector)) {
      throw const FormatException('書源規則無效');
    }
    final seen = <Uri>{};
    for (final a in page.doc.querySelectorAll(selector)) {
      final url = link(page, a);
      final name = label(a);
      if (url == null || name.isEmpty || name.length > 180 || !seen.add(url)) {
        continue;
      }
      yield (url: url, name: name, locked: page.lockedLink(a));
    }
  }

  Future<List<SearchBook>> search(
    String key, {
    bool Function(String, String)? filter,
    bool Function(int)? shouldBreak,
  }) async {
    final page = await open(query(key));
    final results = <SearchBook>[];
    // A missing known work is evidence of a stale selector. A random query
    // with no matches, or a caller filtering out the author, is not.
    final sample = source.ruleSearch?.checkKeyWord;
    var expectSample = key.trim() == sample;
    final selector = source.ruleSearch?.bookList;
    if (selector == null || !allowedSelector(selector)) {
      throw const FormatException('書源規則無效');
    }
    final matchedAnchors = page.doc.querySelectorAll(selector);
    final resultUrls = <Uri>{
      for (final a in matchedAnchors) ?link(page, a),
    };
    final coverByUrl = <Uri, String>{};
    // 优先检查搜索页中指向同一作品链接的任意 <a><img>（如封面图链接与标题链接分离）
    for (final a in page.doc.querySelectorAll('a[href]')) {
      final url = link(page, a);
      if (url == null ||
          !resultUrls.contains(url) ||
          coverByUrl.containsKey(url)) {
        continue;
      }
      for (final img in a.querySelectorAll('img')) {
        final cover = _imgUrl(page, img);
        if (cover != null) {
          coverByUrl[url] = cover;
          break;
        }
      }
    }
    // 再从标题链接自身或其所属单书卡片容器提取封面
    for (final a in matchedAnchors) {
      final url = link(page, a);
      if (url == null || coverByUrl.containsKey(url)) continue;
      final cover = _cardCover(page, a, resultUrls: resultUrls);
      if (cover != null) coverByUrl[url] = cover;
    }
    for (final item in links(page, selector).take(100)) {
      if (item.locked) continue;
      final hit = SearchBook(
        bookUrl: '${item.url}',
        tocUrl: '${item.url}',
        name: item.name,
        coverUrl: coverByUrl[item.url],
        origin: source.bookSourceUrl,
        originName: source.bookSourceName,
        originOrder: source.customOrder,
        type: source.sourceKind.bookType,
      );
      if (headingMatches(item.name, key)) {
        expectSample = false;
        final book = hit.toBook();
        await detail(book);
        hit.author = book.author;
        hit.tocUrl = book.tocUrl;
        if ((hit.coverUrl == null || hit.coverUrl!.isEmpty) &&
            book.coverUrl != null &&
            book.coverUrl!.isNotEmpty) {
          hit.coverUrl = book.coverUrl;
        }
        if ((hit.intro == null || hit.intro!.isEmpty) &&
            book.intro != null &&
            book.intro!.isNotEmpty) {
          hit.intro = book.intro;
        }
      }
      if (filter?.call(item.name, hit.author ?? '') == false) continue;
      results.add(hit);
      if (shouldBreak?.call(results.length) == true) return results;
    }
    if (expectSample) throw const FormatException('搜尋結果缺少已驗證的作品');
    return results;
  }

  Future<PublicChapterPage> detail(Book book) async {
    if (book.origin != source.bookSourceUrl ||
        book.bookKind != source.sourceKind) {
      throw const FormatException();
    }
    final page = await open(Uri.parse(book.bookUrl));
    final name = extractHeading(
      page,
      source.ruleBookInfo?.name,
      expected: book.name,
    );
    if (name == null ||
        name.isEmpty ||
        publicKey(name) != publicKey(book.name) ||
        page.forum ||
        page.incomplete ||
        !page.matches(name, book.author)) {
      throw const FormatException('無法確認作品與完整目錄');
    }
    final tocRule = source.ruleBookInfo?.tocUrl?.trim();
    if (tocRule != null && tocRule.isNotEmpty && tocRule != 'self') {
      final tocLink = links(page, tocRule).where((r) => !r.locked).singleOrNull;
      if (tocLink == null) {
        throw const FormatException('找不到目錄連結');
      }
      book.tocUrl = '${tocLink.url}';
    } else {
      book.tocUrl = book.bookUrl;
    }
    final author = page.doc.querySelector(
      'meta[property="og:novel:author"],[rel=author],[itemprop=author]',
    );
    final by = (author?.attributes['content'] ?? author?.text ?? _byline(page))
        .trim();
    if (book.author.isEmpty && by.isNotEmpty && by.length <= 100) {
      book.author = by;
    }
    if ((book.coverUrl == null || book.coverUrl!.trim().isEmpty) &&
        page.coverUrl != null) {
      book.coverUrl = '${page.coverUrl}';
    }
    if ((book.intro == null || book.intro!.trim().isEmpty) &&
        page.intro != null) {
      book.intro = page.intro;
    }
    return page;
  }

  static String _byline(PublicChapterPage page) {
    final label = RegExp(r'^(?:作者|author)\s*[:：]\s*', caseSensitive: false);
    for (final el in page.doc.querySelectorAll('p,li,span,dd').take(100)) {
      final text = el.text.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (text.length <= 100 && label.hasMatch(text)) {
        final names = el
            .querySelectorAll('a')
            .map((a) => a.text.trim())
            .where((s) => s.isNotEmpty);
        if (names.length > 1) return names.join('、');
        final by = text.replaceFirst(label, '');
        if (by.isNotEmpty) return by;
      }
    }
    return '';
  }

  // Only expose repeated label shapes. It is the model that chooses which
  // shapes represent the series and which edition wins when numbers overlap.
  static final _digits = RegExp(
    r'^([^\d\s]{0,16})(\d{1,6}(?:[.-]\d{1,6})?)([^\d\s:：()（）-]?)',
  );
  static ({String shape, String? number}) pattern(String name) {
    final m = _digits.firstMatch(name);
    if (m == null) return (shape: '…', number: null);
    return (shape: '${m[1]}#${m[3]}', number: m[2]);
  }

  static String tieKey(List<StaticLink> rows) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            for (final row in rows) [row.name, '${row.url}'],
          ]),
        ),
      )
      .toString();

  static Map<(String, String), List<StaticLink>> repeated(
    List<StaticLink> rows,
  ) {
    final sets = <(String, String), List<StaticLink>>{};
    for (final row in rows) {
      final tag = pattern(row.name);
      if (tag.number == null) continue;
      (sets[(tag.shape, tag.number!)] ??= []).add(row);
    }
    sets.removeWhere(
      (_, v) => v.length < 2 || v.map((r) => r.name).toSet().length == 1,
    );
    return sets;
  }

  List<StaticLink> _series(List<StaticLink> rows) {
    final encoded = source.ruleToc?.chapterName;
    if (encoded == 'text') return rows;
    final rule = jsonDecode(encoded ?? '');
    final order = rule is Map ? rule['priority'] : rule;
    if (order is! List ||
        order.isEmpty ||
        order.length > 40 ||
        !order.every((s) => s is String && s.length <= 20)) {
      throw const FormatException('目錄分組無效');
    }
    final best = <String, int>{};
    final selected = <StaticLink>[];
    final seen = <String>{};
    final discarded = <Uri>{};
    if (rule is Map && rule['ties'] is Map) {
      final ties = rule['ties'] as Map;
      for (final group in repeated(rows).values) {
        final keep = ties[tieKey(group)];
        if (keep is! List ||
            keep.isEmpty ||
            !keep.every((i) => i is int && i >= 0 && i < group.length)) {
          continue;
        }
        for (final (i, r) in group.indexed) {
          if (!keep.contains(i)) discarded.add(r.url);
        }
      }
    }
    for (final row in rows) {
      if (discarded.contains(row.url)) continue;
      final tag = pattern(row.name);
      final rank = order.indexOf(tag.shape);
      if (rank < 0) continue;
      final n = tag.number;
      if (n != null && !seen.add(row.name)) continue;
      if (n != null && rank < (best[n] ?? order.length)) best[n] = rank;
      selected.add(row);
    }
    selected.removeWhere((row) {
      final tag = pattern(row.name);
      return tag.number != null && best[tag.number] != order.indexOf(tag.shape);
    });
    if (selected.isEmpty) {
      // 同站不同作品可能使用不同章节命名格式（如「第1话」与「1 标题」），
      // 样本规则无命中时回退保留原目录，不误判为无目录。
      return rows.where((r) => !discarded.contains(r.url)).toList();
    }
    // Only order groups the model selected as a single numbered series.
    // Keep parts of a chapter in their original relative order.
    final positions = <Uri, int>{};
    final numbers = <Uri, double>{};
    for (final (i, row) in selected.indexed) {
      final number = pattern(row.name).number;
      if (number == null) return selected;
      numbers[row.url] = double.parse(number.split('-').first);
      positions[row.url] = i;
    }
    selected.sort((a, b) {
      final byNumber = numbers[a.url]!.compareTo(numbers[b.url]!);
      return byNumber != 0
          ? byNumber
          : positions[a.url]!.compareTo(positions[b.url]!);
    });
    return selected;
  }

  Future<List<BookChapter>> chapters(Book book, {int? limit}) async {
    final detailPage = await detail(book);
    final page = book.tocUrl.isNotEmpty && book.tocUrl != book.bookUrl
        ? await open(Uri.parse(book.tocUrl))
        : detailPage;
    if (page != detailPage &&
        (page.forum ||
            page.incomplete ||
            !page.matches(book.name, book.author))) {
      throw const FormatException('無法確認完整目錄');
    }
    final rule = source.ruleToc?.chapterList ?? '';
    final reverse = rule.startsWith('-');
    final items = links(
      page,
      reverse ? rule.substring(1) : rule,
    ).take(10001).toList();
    if (items.isEmpty || items.length > 10000) {
      throw const FormatException('無有效目錄');
    }
    final ordered = _series(reverse ? items.reversed.toList() : items);
    final rows = <BookChapter>[];
    for (final (i, item) in ordered.indexed) {
      final row = BookChapter(
        bookUrl: book.bookUrl,
        baseUrl: book.bookUrl,
        url: '${item.url}',
        title: item.name,
        isVip: item.locked,
      );
      if (i + 1 < ordered.length) {
        row.putVariable('public.next', '${ordered[i + 1].url}');
      }
      row.putVariable(
        'public.block',
        jsonEncode([source.ruleContent?.title, source.ruleContent?.content]),
      );
      rows.add(row);
    }
    final display = book.readConfig?.reverseToc == true ? rows.reversed : rows;
    return [
      for (final (i, row) in display.take(limit ?? rows.length).indexed)
        row..index = i,
    ];
  }

  Future<String> content(
    Book book,
    BookChapter row, {
    bool persist = true,
    bool force = false,
  }) async {
    if (row.isVip ||
        book.origin != source.bookSourceUrl ||
        book.bookKind != source.sourceKind ||
        row.bookUrl != book.bookUrl ||
        row.baseUrl != book.bookUrl ||
        PublicBook.primary(row).toString() != row.url) {
      throw const FormatException();
    }
    checked(Uri.parse(book.bookUrl));
    final url = checked(Uri.parse(row.url));
    final comic = source.sourceKind == BookSourceKind.comic;
    final rule = RegExp(
      r'^(text|images):([0-5]):(document|captions)(:webview)?$',
    ).firstMatch(source.ruleContent?.content ?? '');
    if (rule == null || comic != (rule[1] == 'images')) {
      throw const FormatException();
    }
    if (comic && !force && PublicBook.images(row).isNotEmpty) {
      return PublicBook.images(row).join('\n');
    }
    final useWebView = rule[4] == ':webview';
    var page = useWebView
        ? (await openRendered(url) ?? await open(url))
        : await open(url);
    if (!useWebView &&
        (comic
            ? (page.imageGroups.isEmpty ||
                  page.imageGroups.every((g) => g.length < 2))
            : page.textBlocks.isEmpty)) {
      final rendered = await openRendered(url);
      if (rendered != null &&
          (comic
              ? rendered.imageGroups.any((g) => g.length >= 2)
              : rendered.textBlocks.isNotEmpty)) {
        page = rendered;
      }
    }
    PublicBook.bindPage(page, row);
    final count = RegExp(
      r'\s*[(（](\d{1,4})\s*(?:p|頁|页)[)）]$',
      caseSensitive: false,
    ).firstMatch(row.title);
    String key(String s) => publicKey(s).replaceAll(RegExp(r'[-_：:｜|—·]'), '');
    final title = key(book.name);
    final chapter = key(
      count == null ? row.title : row.title.substring(0, count.start),
    );
    final meta = page.doc
        .querySelector('meta[property="og:novel:book_name"]')
        ?.attributes['content'];
    final headings = page.doc
        .querySelectorAll('title,h1,[itemprop=headline]')
        .map((e) => key(e.text))
        .where((s) => s.length <= 220);
    if (page.split ||
        page.forum ||
        title.isEmpty ||
        chapter.isEmpty ||
        meta != null && key(meta) != title ||
        !headings.any(
          (h) =>
              [
                if (h.startsWith(title)) h.substring(title.length),
                if (meta != null) h,
              ].any(
                (tail) =>
                    tail.startsWith(chapter) &&
                    !RegExp(r'^[\d.]').hasMatch(tail.substring(chapter.length)),
              ) ||
              h.startsWith('$chapter$title'),
        )) {
      throw const FormatException('無法核對章節');
    }
    final size = comic ? page.imageGroups.length : page.textBlocks.length;
    final containers = comic ? page.imageContainers : page.textContainers;
    final container = source.ruleContent?.title;
    final block = containers.indexOf(container ?? '');
    if (block < 0 ||
        block >= size ||
        containers.lastIndexOf(container ?? '') != block ||
        comic &&
            count != null &&
            int.parse(count[1]!) != page.images(group: block).length) {
      throw const FormatException('正文區域或頁數已變更');
    }
    if (!comic) return page.text(block: block);
    return PublicBook(web).verifiedImages(
      row,
      page,
      block,
      captions: rule[3] == 'captions',
      persist: persist,
      force: force,
    );
  }
}
