import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/models/book/book_chapter.dart';
import 'package:night_reader/core/utils/string_utils.dart';

import 'public_pages.dart';

final publicRestricted = RegExp(
  r'付[费費]|[试試][读讀看]|VIP|[请請]先?登[录錄入]|登[錄录入][后後]|[购購][买買]本|[会會][员員][专專]享|解[锁鎖]本|[驗验][證证][碼码]|captcha|preview only|sign in to read|subscribe to (read|continue)',
  caseSensitive: false,
);

String publicKey(String text) =>
    UiLanguageText.toSimplified(text)
        .toLowerCase()
        .replaceAll(RegExp(r'[\s《》]'), '');

final _number = RegExp(r'第\s*(\d{1,6}|[零〇一二兩两三四五六七八九十百千萬万]{1,12})\s*([章話话回集])');
int? publicNumber(String text) {
  final match = _number.firstMatch(text);
  if (match == null) return null;
  final n = int.tryParse(match[1]!) ?? StringUtils.chineseNumToInt(match[1]!);
  return n >= 0 && n <= 999999 ? n : null;
}

const _floors = '[data-floor],[data-post-no],[data-post-number]';
const _noise =
    'script,style,svg,iframe,noscript,footer,aside,blockquote,q,.quote,.quoted,.reply,.replies,.comment,.comments,.avatar,.signature,.emoji,.smiley,.ad,.advertisement,[data-quote],.post-quote,.post-signature,.reply-list,.comment-list,[hidden]';

/// Distinguish confirmed reading gates from malformed pages and challenges.
class PublicReadingGate extends FormatException {
  const PublicReadingGate(super.message);
}

/// Parse only a static document. Forum pages never fall through to generic
/// selectors, even if the markup changed and the first post is missing.
class PublicChapterPage {
  PublicChapterPage(this.uri, String source) : doc = html.parse(source) {
    // Check gates before stripping sidebars or footers. Discard a hidden
    // login dialog as a whole so its links and images cannot become content.
    if (doc.querySelector('.captcha') != null) throw const FormatException();
    if (doc.querySelector('.paywall,[data-paywall]') != null) {
      throw const PublicReadingGate('付费阅读');
    }
    final hiddenGates = <Element>{};
    for (final gate in doc.querySelectorAll(
      'input[type=password],.login-wall',
    )) {
      final hidden = _hiddenContainer(gate);
      if (hidden == null) throw const PublicReadingGate('需要登录');
      hiddenGates.add(hidden);
    }
    for (final hidden in hiddenGates) {
      hidden.remove();
    }
    for (final node in doc.querySelectorAll(_noise)) {
      node.remove();
    }
    if (publicRestricted.hasMatch(heading)) {
      if (RegExp(
        r'[驗验][證证][碼码]|captcha',
        caseSensitive: false,
      ).hasMatch(heading)) {
        throw const FormatException();
      }
      throw const PublicReadingGate('付费、试读或登录限制');
    }
  }
  final Uri uri;
  final Document doc;
  static final _hiddenStyle = RegExp(
    r'(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden)\s*(?:!\s*important\s*)?(?:;|$)',
    caseSensitive: false,
  );

  static Element? _hiddenContainer(Element element) {
    for (
      Element? e = element;
      e != null && e.localName != 'body';
      e = e.parent
    ) {
      if (e.attributes.containsKey('hidden') ||
          e.attributes['aria-hidden'] == 'true' ||
          _hiddenStyle.hasMatch(e.attributes['style'] ?? '')) {
        return e;
      }
      // Some mobile layouts hide a dismissible login dialog with a CSS
      // utility class. A bare `none` on a form or a login wall is ambiguous.
      final mask = e.parent;
      if (element.localName == 'input' &&
          e.classes.contains('login-modal') &&
          mask != null &&
          mask.classes.contains('mask') &&
          mask.classes.contains('none') &&
          !mask.attributes.containsKey('style') &&
          !mask.attributes.containsKey('aria-hidden') &&
          e.querySelector('.login-close') != null) {
        return mask;
      }
    }
    return null;
  }

  static final _part = RegExp(
    r'(?:[（(【\[]\s*|分段\s*|\s+)(\d{1,2})\s*[/／]\s*(\d{1,2})(?!\d)',
  );
  late final bool split =
      RegExp(r'\d+\s*[/／]\s*\d+|分段').hasMatch(heading) ||
      (forum && RegExp(r'[（(【\[][上中下][)）】\]]').hasMatch(heading));
  ({int index, int total, String owner})? get part {
    if (!split || !forum) return null;
    final match = _part.allMatches(heading).singleOrNull;
    if (match == null) return null;
    final index = int.parse(match[1]!);
    final total = int.parse(match[2]!);
    if (index < 1 || index > total || total < 2 || total > 10) return null;
    return (index: index, total: total, owner: _thread.owner);
  }

  late final headings = doc
      .querySelectorAll('h1,h2,title,[itemprop=headline]')
      .map((e) => e.text.trim())
      .where((v) => v.isNotEmpty && v.length <= 200)
      .toList();
  late final heading =
      doc.querySelector('h1')?.text.trim() ?? headings.firstOrNull ?? '';

  /// 從詳情頁或目錄頁提取封面圖網址（Open Graph / 書名匹配 / 標題區塊 / 常見書封元素）。
  late final Uri? coverUrl = coverUrlFor(null);

  static final _noiseContainerPattern = RegExp(
    r'(recommend|related|guess|like|hot|rank|history|recent|sidebar|footer|navbar|nav-|menu|banner|slider|swiper|carousel|ad-|advert|comment|reply)',
    caseSensitive: false,
  );

  static bool _inNoiseContainer(Element el) {
    Element? cur = el.parent;
    while (cur != null) {
      final tag = cur.localName?.toLowerCase();
      if (tag == 'nav' ||
          tag == 'header' ||
          tag == 'footer' ||
          tag == 'aside') {
        return true;
      }
      final cls = cur.attributes['class'] ?? '';
      final id = cur.attributes['id'] ?? '';
      if ((cls.isNotEmpty && _noiseContainerPattern.hasMatch(cls)) ||
          (id.isNotEmpty && _noiseContainerPattern.hasMatch(id))) {
        return true;
      }
      cur = cur.parent;
    }
    return false;
  }

  /// 結合目標書名提取當前詳情頁的主封面，避免抓到側欄「猜你喜歡/熱門推薦」的其他書封。
  Uri? coverUrlFor(String? bookName) {
    Uri? tryResolve(String? raw) {
      if (raw == null) return null;
      final trimmed = raw.trim();
      if (trimmed.isEmpty ||
          trimmed.startsWith('data:') ||
          trimmed.startsWith('javascript:')) {
        return null;
      }
      final lower = trimmed.toLowerCase();
      if (lower.contains('avatar') ||
          lower.contains('logo') ||
          lower.contains('favicon') ||
          lower.contains('icon.') ||
          lower.contains('icon-') ||
          lower.contains('icon_') ||
          lower.contains('placeholder') ||
          lower.contains('loading') ||
          lower.endsWith('.svg')) {
        return null;
      }
      try {
        var resolved = uri.resolve(trimmed).removeFragment();
        // 許多 HTTPS 小說站模板仍在 og:image / <img src> 寫 http://，升級為 https://。
        if (resolved.scheme == 'http' && !resolved.hasPort) {
          resolved = resolved.replace(scheme: 'https');
        }
        return PublicPages.valid(resolved) ? resolved : null;
      } on FormatException {
        return null;
      }
    }

    const srcAttrs = [
      'data-original',
      'data-original-src',
      'data-actualsrc',
      'data-lazy-src',
      'data-src',
      'src',
    ];

    Uri? imgSrc(Element img) {
      for (final attr in srcAttrs) {
        final candidate = tryResolve(img.attributes[attr]);
        if (candidate != null) return candidate;
      }
      return null;
    }

    // 1. 小说专用 Open Graph 封面宣告（书籍专属，不会被全站默认 og:image 污染）。
    final novelOg = tryResolve(
      doc
          .querySelector('meta[property="og:novel:image"]')
          ?.attributes['content'],
    );
    if (novelOg != null) return novelOg;

    // 2. 優先尋找 alt/title 與目標書名或本頁 <h1> 匹配的圖片（排除推薦區），
    // 優先於通用 og:image，避免站點把全站預設橫幅圖寫死在 og:image 導致全部書共用同一張封面。
    final targetKeys = <String>[
      if (bookName != null && bookName.trim().isNotEmpty) publicKey(bookName),
      if (heading.isNotEmpty) publicKey(heading),
    ].where((k) => k.length >= 2).toList();
    if (targetKeys.isNotEmpty) {
      for (final img in doc.querySelectorAll('img')) {
        if (_inNoiseContainer(img)) continue;
        final label = publicKey(
          '${img.attributes['alt'] ?? ''} ${img.attributes['title'] ?? ''}',
        );
        if (label.length < 2) continue;
        final matched = targetKeys.any(
          (k) => label.contains(k) || k.contains(label),
        );
        if (!matched) continue;
        final candidate = imgSrc(img);
        if (candidate != null) return candidate;
      }
    }

    // 3. 在 <h1> 所在的詳情頁頭部區塊（最多向上 4 層且僅含少量圖片）尋找主封面。
    final h1 = doc.querySelector('h1');
    if (h1 != null) {
      Element? ancestor = h1.parent;
      for (var depth = 0; depth < 4 && ancestor != null; depth++) {
        final tag = ancestor.localName?.toLowerCase();
        if (tag == 'body' || tag == 'html') break;
        final imgs = ancestor.querySelectorAll('img');
        if (imgs.isNotEmpty && imgs.length <= 3) {
          for (final img in imgs) {
            if (_inNoiseContainer(img)) continue;
            final candidate = imgSrc(img);
            if (candidate != null) return candidate;
          }
          break;
        }
        ancestor = ancestor.parent;
      }
    }

    // 4. 通用 Open Graph / Twitter Card / Schema.org 頁面級封面宣告（作為次選）。
    const metaSelectors = [
      'meta[property="og:image"]',
      'meta[name="og:image"]',
      'meta[name="twitter:image"]',
      'meta[property="twitter:image"]',
      'meta[itemprop="image"]',
    ];
    for (final selector in metaSelectors) {
      final candidate = tryResolve(
        doc.querySelector(selector)?.attributes['content'],
      );
      if (candidate != null) return candidate;
    }
    final linkImg = tryResolve(
      doc.querySelector('link[rel="image_src"]')?.attributes['href'],
    );
    if (linkImg != null) return linkImg;

    // 5. 最後退回常見書封選擇器，但嚴格跳過導覽列/側欄/推薦區塊。
    const imgSelectors = [
      '#fmimg img',
      '.book-img img',
      '.book-cover img',
      '.comic-cover img',
      '.detail-cover img',
      '.cover img',
      'img.cover',
      'img[itemprop="image"]',
      '[class*="cover"] img',
      '[id*="cover"] img',
      '[class*="poster"] img',
    ];
    for (final selector in imgSelectors) {
      for (final img in doc.querySelectorAll(selector)) {
        if (_inNoiseContainer(img)) continue;
        final candidate = imgSrc(img);
        if (candidate != null) return candidate;
      }
    }
    return null;
  }

  /// 從頁面 meta 提取作品簡介。
  late final String? intro = _extractIntro();

  String? _extractIntro() {
    for (final selector in const [
      'meta[property="og:description"]',
      'meta[name="description"]',
      'meta[property="og:novel:description"]',
    ]) {
      final raw = doc.querySelector(selector)?.attributes['content'];
      if (raw == null) continue;
      final text = raw
          .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
          .replaceAll(RegExp(r'<[^>]+>'), '')
          .replaceAll('\u00A0', ' ')
          .replaceAll(RegExp(r'[ \t]+'), ' ')
          .replaceAll(RegExp(r' *\n *'), '\n')
          .replaceAll(RegExp(r'\n{2,}'), '\n')
          .trim();
      if (text.length >= 8) {
        return text.length > 600 ? text.substring(0, 600) : text;
      }
    }
    return null;
  }

  late final forum =
      RegExp(
        r'/(threads?|forums?|bbs|viewtopic)([./-]|$)',
        caseSensitive: false,
      ).hasMatch(uri.path) ||
      doc.querySelector(
            '$_floors,#postlist,.thread-posts,[data-thread-author-id],.post_message,[itemtype\$="DiscussionForumPosting"]',
          ) !=
          null ||
      doc.querySelectorAll('[data-author-id],[data-user-id]').length > 1;

  bool matches(String title, String author) {
    final work = publicKey(title);
    if (work.isEmpty) return false;
    final key = publicKey(heading);
    final meta = doc
        .querySelector('meta[property="og:novel:book_name"]')
        ?.attributes['content'];
    if (meta != null && publicKey(meta) != work) return false;
    final boundary = RegExp(
      '(?:^|[-_：:（(/|])${RegExp.escape(work)}(?:\$|第|[0-9]|[-_：:（(/|]|目[录錄]|漫[画畫]|小[说說]|最新)',
    );
    if (meta == null &&
        !headings.any(
          (v) => boundary.hasMatch(publicKey(v)) || v.contains('《$title》'),
        )) {
      return false;
    }
    if (!work.contains('番外') && key.contains('番外')) return false;
    final by = doc
        .querySelector('meta[property="og:novel:author"],meta[name="author"]')
        ?.attributes['content'];
    return by == null || author.isEmpty || publicKey(by) == publicKey(author);
  }

  Uri link(String value) {
    final url = uri.resolve(value.trim()).removeFragment();
    if (value.trim().isEmpty || !PublicPages.valid(url)) {
      throw const FormatException();
    }
    return url;
  }

  bool isChapter(String title, String author, int n) {
    final by = doc.querySelector(
      'meta[name=author],[rel=author],[itemprop=author],meta[property="og:novel:author"]',
    );
    if (by != null &&
        author.isNotEmpty &&
        publicKey(by.attributes['content'] ?? by.text) != publicKey(author)) {
      return false;
    }
    final identified = matches(title, author);
    if (!identified &&
        (forum ||
            !heading.startsWith('第') ||
            headings.any(
              (h) => publicNumber(h) != null && !h.startsWith('第'),
            ) ||
            doc.querySelector('meta[property="og:novel:book_name"]') != null)) {
      return false;
    }
    for (final label in [heading, ...headings]) {
      final number = publicNumber(label);
      if (number != null) {
        return number == n &&
            _number.allMatches(label).length == 1 &&
            !publicRestricted.hasMatch(label);
      }
    }
    if (identified &&
        _permalinkNumber(uri) == n &&
        doc.querySelectorAll('link[rel=canonical][href],a[href]').any((e) {
          final path = Uri.tryParse(e.attributes['href']!);
          if (path == null) return false;
          final target = uri.resolveUri(path);
          return target.scheme == uri.scheme &&
              target.host == uri.host &&
              _permalinkNumber(target) == n;
        })) {
      return true;
    }
    return identified &&
        headings.any(
          (label) => RegExp(
            '^${RegExp.escape(publicKey(title))}0*$n(?![0-9.][0-9])(?:[.、:： -]|\$)',
          ).hasMatch(publicKey(label)),
        );
  }

  static int? _permalinkNumber(Uri url) =>
      int.tryParse(RegExp(r'^/(\d{1,6})/?$').firstMatch(url.path)?[1] ?? '');

  static final _lock = RegExp(
    r'(?:^|[-_\s])(vip|lock(?:ed)?|pay|paid|paywall)(?:$|[-_\s])',
    caseSensitive: false,
  );
  bool lockedLink(Element anchor) => _locked(anchor);
  bool _locked(Element node) {
    for (Element? e = node; e != null && e != doc.body; e = e.parent) {
      if (_lock.hasMatch(e.className) ||
          e.attributes['data-paid'] == '1' ||
          e.attributes['data-locked'] == 'true') {
        return true;
      }
      if (e == node || e.localName == 'li') {
        if (publicRestricted.hasMatch(e.text) ||
            e
                .querySelectorAll('[class*=price]')
                .any(
                  (p) => !RegExp(
                    r'^(?:免[費费]|free|0)$',
                    caseSensitive: false,
                  ).hasMatch(p.text.trim()),
                ) ||
            e
                .querySelectorAll('[class]')
                .any((c) => _lock.hasMatch(c.className))) {
          return true;
        }
      }
      if (e != node && e.children.isNotEmpty) {
        final h = e.children.first;
        if (const {'h2', 'h3', 'h4', 'legend'}.contains(h.localName) &&
            (publicRestricted.hasMatch(h.text) || h.text.trim() == '未知')) {
          return true;
        }
      }
    }
    return false;
  }

  /// Looks for a same-site "all chapters / full catalog" entry link on a
  /// mobile or paginated book page (e.g. `m.example.com` -> `www.example.com`).
  Uri? fullDirectoryLink() {
    String? siteKey(String host) {
      final h = host.toLowerCase();
      final stripped = h.replaceFirst(RegExp(r'^(?:www|m|wap)\.'), '');
      return stripped.contains('.') ? stripped : h;
    }

    final baseKey = siteKey(uri.host);
    for (final a in doc.querySelectorAll('a[href]')) {
      final label = a.text.trim();
      if (!RegExp(
        r'^(?:查看)?(?:全部章[节節](?:列表)?|完整目[录錄]|章[节節]目[录錄]|全部目[录錄]|所有章[节節])$',
      ).hasMatch(label)) {
        continue;
      }
      final href = a.attributes['href']?.trim() ?? '';
      if (href.isEmpty || href.startsWith('#')) continue;
      final path = Uri.tryParse(href);
      if (path == null) continue;
      final target = uri.resolveUri(path).removeFragment();
      if (!PublicPages.valid(target) || target == uri) continue;
      if (target.scheme != uri.scheme || target.port != uri.port) continue;
      if (target.origin == uri.origin || siteKey(target.host) == baseKey) {
        return target;
      }
    }
    return null;
  }

  /// Link labels and targets stay paired, including when a page lists chapters
  /// newest first. An ambiguous chapter number never picks an arbitrary URL.
  List<BookChapter> directory({required bool comic}) {
    final single = publicNumber(heading);
    if (single != null) {
      final unit = _number.firstMatch(heading)![2];
      if (split ||
          _number.allMatches(heading).length != 1 ||
          (comic ? unit == '章' : ['話', '话'].contains(unit))) {
        return [];
      }
      return [
        BookChapter(
          title: _number.firstMatch(heading)![0]!,
          url: '$uri',
          baseUrl: '$uri',
        ),
      ];
    }
    if (forum || _incomplete) {
      return [];
    }
    final rows = <int, BookChapter>{};
    final volumes = <int, Map<int, BookChapter>>{};
    final listedNumbers = <int, Set<int>>{};
    final volumeNames = <int, String>{};
    var volume = 0;
    var volumeLocked = false;
    var inLatestPreview = false;
    var flatOffset = 0;
    var maxFlat = 0;
    var flatPartCount = 0;
    final seen = <Uri, int>{};
    final ambiguous = <int>{};
    for (final a in doc.querySelectorAll('h2,h3,h4,dt,a[href]')) {
      if (a.localName != 'a') {
        final label = a.text.trim();
        final v = _volume.firstMatch(label);
        if (v != null && label.length <= 80) {
          volume = _volumeNumber(v);
          volumeNames[volume] = label;
          volumeLocked = _locked(a);
          inLatestPreview = false;
        } else if (volume > 0 && RegExp(r'^(番外|外傳|外传|相關|相关)').hasMatch(label)) {
          volume = -1;
        } else if (label.length <= 80 &&
            RegExp(r'最新').hasMatch(label) &&
            !RegExp(r'全部章[节節]|完整目[录錄]').hasMatch(label)) {
          inLatestPreview = true;
        } else if (label.length <= 80 &&
            RegExp(
              r'全部章[节節]|正文|章[节節]目[录錄]|目[录錄]列表|章[节節]列表',
            ).hasMatch(label)) {
          if (inLatestPreview && volumes.isEmpty && rows.length <= 30) {
            rows.clear();
            seen.clear();
            ambiguous.clear();
            flatOffset = 0;
            maxFlat = 0;
            flatPartCount = 0;
          }
          inLatestPreview = false;
        }
        continue;
      }
      if (volume < 0) continue;
      var label = (a.querySelector('strong')?.text ?? a.text).trim();
      if (label.isEmpty) label = a.attributes['title'] ?? '';
      if (label.length > 160 || RegExp(r'公告|休刊|停更|^\d+\.\d').hasMatch(label)) {
        continue;
      }
      if (comic && !label.startsWith('第')) {
        final m = RegExp(r'^(\d{1,6})(?:[.、\s]+(.+))?$').firstMatch(label);
        if (a.parent?.localName == 'nav') continue;
        if (m == null) {
          final ref = Uri.tryParse(a.attributes['href']!);
          final number = ref == null ? null : _permalinkNumber(ref);
          if (number == null || label.isEmpty) continue;
          label = '第$number話 $label';
        } else {
          label = '第${m[1]}話 ${m[2] ?? ''}'.trim();
        }
      }
      final m = _number.firstMatch(label);
      if (m == null ||
          m.start != 0 ||
          (comic ? m[2] == '章' : ['話', '话'].contains(m[2]))) {
        continue;
      }
      final n = publicNumber(label);
      if (n == null) continue;
      // A labelled chapter with no usable href still occupies its position.
      // Never synthesize a URL for it or renumber the following volume.
      if (volume > 0) (listedNumbers[volume] ??= {}).add(n);
      final href = a.attributes['href']!.trim();
      if (href.isEmpty || href.startsWith('#')) continue;
      final path = Uri.tryParse(href);
      if (path == null) continue;
      final url = uri.resolveUri(path).removeFragment();
      if (!PublicPages.valid(url) || url.origin != uri.origin || url == uri) {
        continue;
      }
      var effectiveN = n;
      var effectiveTitle = label;
      var localRestarts = false;
      if (volume == 0 && !inLatestPreview) {
        // Multi-part serials (e.g. a second arc restarting at 第1章 after
        // 1,000+ chapters without an explicit <h2>第2卷</h2> heading) should
        // continue sequentially rather than marking chapters 1..N ambiguous.
        if (n == 1 &&
            flatPartCount >= 20 &&
            maxFlat >= 20 &&
            rows[1 + flatOffset] != null &&
            rows[1 + flatOffset]!.url != '$url') {
          flatOffset = maxFlat;
          flatPartCount = 0;
        }
        if (flatOffset > 0) {
          effectiveN = n + flatOffset;
          effectiveTitle = '第$effectiveN${comic ? '話' : '章'} · $label';
          localRestarts = true;
        }
      }
      if (seen.containsKey(url) && seen[url] != effectiveN) {
        throw const FormatException();
      }
      seen[url] = effectiveN;
      if (seen.length > 10000) throw const FormatException();
      final bucket = volume > 0 ? volumes.putIfAbsent(volume, () => {}) : rows;
      if (bucket[effectiveN] != null && bucket[effectiveN]!.url != '$url') {
        ambiguous.add(effectiveN);
      }
      final chapterRow = BookChapter(
        title: effectiveTitle,
        url: '$url',
        baseUrl: '$uri',
        isVip:
            volumeLocked || _locked(a) || bucket[effectiveN]?.isVip == true,
      );
      if (localRestarts) {
        chapterRow.putVariable(_localKey, '$n');
      }
      bucket[effectiveN] = chapterRow;
      if (volume == 0 && !inLatestPreview) {
        if (effectiveN > maxFlat) maxFlat = effectiveN;
        flatPartCount++;
      }
    }
    // Numbered volumes sometimes restart at 1. Keep the local number for
    // verification, and only compute offsets for an unbroken run of volumes.
    final restart = listedNumbers.values.where((v) => v.contains(1)).length > 1;
    var offset = 0;
    var expected = 1;
    if (restart) rows.clear();
    for (final v in volumes.keys.toList()..sort()) {
      final part = volumes[v]!;
      final listed = listedNumbers[v]!;
      if (restart &&
          (v != expected++ || !listed.contains(1) || ambiguous.isNotEmpty)) {
        break;
      }
      for (final entry in part.entries) {
        final number = entry.key + offset;
        var row = entry.value;
        if (restart) {
          row = row.copyWith(
            title:
                '第$number${comic ? '話' : '章'} · ${volumeNames[v]} ${row.title}',
          );
          row.putVariable(_volumeKey, '$v');
          row.putVariable(_localKey, '${entry.key}');
        }
        if (rows[number] != null && rows[number]!.url != row.url) {
          ambiguous.add(number);
        }
        rows[number] = row;
      }
      if (restart) {
        if (listed.any((n) => n < 1 || n > listed.length)) {
          break;
        }
        offset += listed.length;
      }
    }
    return [
      for (final n in rows.keys.toList()..sort())
        if (!ambiguous.contains(n)) rows[n]!,
    ];
  }

  static final _volume = RegExp(
    r'第\s*(\d{1,5}|[零〇一二兩两三四五六七八九十百千萬万]{1,12})\s*卷',
  );
  static int _volumeNumber(RegExpMatch m) =>
      int.tryParse(m[1]!) ?? StringUtils.chineseNumToInt(m[1]!);
  static const _volumeKey = 'public.volume';
  static const _localKey = 'public.localNumber';

  bool confirms(String title, String author, BookChapter row) {
    final volume = int.tryParse(row.getVariable(_volumeKey));
    final local =
        int.tryParse(row.getVariable(_localKey)) ?? publicNumber(row.title);
    if (local == null || !isChapter(title, author, local)) return false;
    if (volume == null) return true;
    final numbers = headings
        .expand(_volume.allMatches)
        .map(_volumeNumber)
        .toSet();
    return numbers.singleOrNull == volume;
  }

  bool get incomplete => _incomplete;

  bool get _incomplete =>
      doc.querySelector(
            '.next-page,.prev-page,.pagination .next,.pagination .prev',
          ) !=
          null ||
      doc
          .querySelectorAll('a')
          .any(
            (a) =>
                (a.attributes['rel'] == 'next' &&
                    !_isMappedNext(a) &&
                    !RegExp(
                      r'下[一個个]?[話话章回集]|next (chapter|episode)',
                      caseSensitive: false,
                    ).hasMatch(a.text) &&
                    _permalinkNumber(uri) == null) ||
                RegExp(
                  r'^([上下]一[页頁]|next page|previous page)$',
                  caseSensitive: false,
                ).hasMatch(a.text.trim()),
          );

  // A rel=next can be pagination or navigation to another chapter. Only
  // resolve this ambiguity against the adjacent URL in the chosen directory.
  Uri? _nextChapter;
  void bindNext(Uri? url) {
    if (_nextChapter == url) return;
    _nextChapter = url;
    // A probe and the full plan can bind different adjacent links.
    _cachedText = null;
    _cachedImages = null;
    textContainers.clear();
    imageContainers.clear();
    imageOrder.clear();
    imageHints.clear();
  }

  bool _isMappedNext(Element anchor) {
    final ref = Uri.tryParse(anchor.attributes['href'] ?? '');
    return ref != null && uri.resolveUri(ref).removeFragment() == _nextChapter;
  }

  /// Group content by its actual DOM parent, independent of domain, CSS names
  /// or URL paths. Keep the opaque group IDs local to this document.
  List<String>? _cachedText;
  final textContainers = <String>[];
  final imageContainers = <String>[];
  static String _container(Element element) {
    final cls = element.classes
        .where(RegExp(r'^[a-zA-Z_][\w-]{0,39}$').hasMatch)
        .firstOrNull;
    return '${element.localName}${cls == null ? '' : '.$cls'}';
  }

  List<String> get textBlocks => _cachedText ??= _textBlocks();
  List<String> _textBlocks() {
    if (_incomplete) return [];
    final groups = <Element, List<String>>{};
    final roots = forum ? _thread.bodies : [doc.body!];
    for (final root in roots) {
      final skipped = <Element>{};
      for (final el in [root, ...root.querySelectorAll('*')]) {
        if (skipped.contains(el.parent) ||
            el.localName == 'a' ||
            el.localName == 'nav' ||
            el.localName == 'table' ||
            el.localName == 'header' ||
            el.localName == 'form') {
          skipped.add(el);
          continue;
        }
        if (el.localName == 'p') {
          skipped.add(el);
          if (el.querySelector('a') == null && el.text.trim().isNotEmpty) {
            (groups[el.parent ?? el] ??= []).add(el.text.trim());
          }
          continue;
        }
        final direct = el.nodes
            .whereType<Text>()
            .map((t) => t.text)
            .join('\n')
            .trim();
        if (direct.isEmpty) continue;
        if (el.children.any((c) => c.localName == 'a') && direct.length < 100) {
          continue;
        }
        final parent =
            el == root ||
                el.localName == 'article' ||
                el.querySelector('br') != null
            ? el
            : el.parent ?? el;
        if (el.children.isEmpty || direct.length >= 100) {
          if (RegExp(r'^h[1-6]$').hasMatch(el.localName ?? '')) continue;
          (groups[parent] ??= []).add(direct);
        }
      }
    }
    final blocks = <(String, String)>[];
    for (final group in groups.entries) {
      final text = group.value.join('\n').trim();
      if (text.length < 100 ||
          text.length > 300000 ||
          _locked(group.key) ||
          publicRestricted.hasMatch(text) ||
          RegExp(r'[\uE000-\uF8FF]|<\s*img|\uFFFD').hasMatch(text)) {
        continue;
      }
      blocks.add((text, _container(group.key)));
    }
    blocks.sort((a, b) => b.$1.length.compareTo(a.$1.length));
    textContainers.addAll(blocks.map((b) => b.$2));
    return blocks.map((b) => b.$1).toList();
  }

  String text({int block = 0}) {
    if (block < 0 || block >= textBlocks.length) {
      throw const FormatException('沒有完整正文');
    }
    return textBlocks[block];
  }

  bool get hasExplicitPageCount => !forum;
  final imageOrder = <String>[];
  // Only expose sequences that could be page numbers, never URLs or captions.
  final imageHints = <List<List<int>>>[];
  List<List<Uri>>? _cachedImages;
  List<List<Uri>> get imageGroups => _cachedImages ??= _imageGroups();
  List<List<Uri>> _imageGroups() {
    if (_incomplete) return [];
    final groups = <Element, List<Element>>{};
    for (final root in forum ? _thread.bodies : [doc.body!]) {
      final images = root.querySelectorAll('img');
      if (images.length > 1000) throw const FormatException();
      final single = <Element, bool>{};
      for (final img in images) {
        var parent = img.parent!;
        while (parent != root &&
            parent.parent != root &&
            parent.parent != null &&
            (single[parent] ??=
                parent.children.length == 1 ||
                parent.querySelectorAll('img').length == 1)) {
          parent = parent.parent!;
        }
        if (parent == doc.body || _locked(img)) continue;
        (groups[forum ? _thread.bodies.first : parent] ??= []).add(img);
      }
    }
    final valid = <(List<Uri>, String, List<List<int>>, String)>[];
    final counters = doc
        .querySelectorAll('p,span')
        .map(
          (e) => RegExp(r'^1\s*/\s*(\d{1,5})$').firstMatch(e.text.trim())?[1],
        )
        .whereType<String>()
        .toSet();
    for (final entry in groups.entries) {
      final group = entry.value;
      if (group.length > 600) continue;
      try {
        final links = <(int?, Uri)>[];
        for (final img in group) {
          final attrs = img.attributes;
          final src =
              [
                    'data-original',
                    'data-original-src',
                    'data-actualsrc',
                    'data-lazy-src',
                    'data-src',
                    'src',
                  ]
                  .map((k) => attrs[k])
                  .whereType<String>()
                  .where((s) => s.isNotEmpty)
                  .firstOrNull;
          if (src == null) throw const FormatException();
          final page =
              attrs['data-page'] ??
              attrs['data-page-number'] ??
              img.parent?.attributes['data-index'];
          final alt = RegExp(r'第\s*(\d+)\s*[页頁]')
              .firstMatch(attrs['alt'] ?? '')?[1];
          if (!forum && page != null && alt != null && page != alt) {
            throw const FormatException();
          }
          links.add((
            forum || page == null && alt == null
                ? null
                : int.parse(page ?? alt!),
            link(src),
          ));
        }
        if (links.any((e) => e.$1 != null)) {
          if (links.any((e) => e.$1 == null)) continue;
          links.sort((a, b) => a.$1!.compareTo(b.$1!));
          final start = links.first.$1!;
          if (start < 0 ||
              start > 1 ||
              links.indexed.any((e) => e.$2.$1 != start + e.$1)) {
            continue;
          }
        }
        final urls = links.map((e) => e.$2).toList();
        if (urls.toSet().length != urls.length) continue;
        if (!forum &&
            counters.length == 1 &&
            int.parse(counters.single) != urls.length) {
          continue;
        }
        final numbered = links.first.$1 != null;
        final hints = <List<int>>[];
        if (!numbered && !forum && urls.length > 1) {
          final digits = RegExp(r'\d+');
          final numbers = [
            for (final image in group)
              digits
                  .allMatches(
                    image.attributes['alt'] ?? image.attributes['title'] ?? '',
                  )
                  .take(4)
                  .map((m) => m[0]!.length <= 3 ? int.parse(m[0]!) : -1)
                  .toList(),
          ];
          var incompleteNumbers = false;
          for (var i = 0; i < 4; i++) {
            final values = {
              for (final n in numbers)
                if (n.length > i) n[i],
            };
            if (values.isEmpty) break;
            if (numbers.any((n) => n.length <= i)) {
              incompleteNumbers = true;
              continue;
            }
            final column = [for (final n in numbers) n[i]];
            if (values.length == urls.length &&
                column.every((n) => n >= 1 && n <= urls.length)) {
              hints.add(column);
            } else if (values.length > 1) {
              incompleteNumbers = true;
            }
          }
          // A partial sequence must not silently fall back to document order.
          if (incompleteNumbers && hints.isEmpty) continue;
        }
        valid.add((
          urls,
          numbered ? 'page_number' : 'document',
          hints,
          _container(entry.key),
        ));
      } on FormatException {
        continue;
      }
    }
    valid.sort((a, b) => b.$1.length.compareTo(a.$1.length));
    imageOrder.addAll(valid.map((g) => g.$2));
    imageContainers.addAll(valid.map((g) => g.$4));
    imageHints.addAll(valid.map((g) => g.$3));
    return valid.map((g) => g.$1).toList();
  }

  List<Uri> images({int group = 0}) {
    if (group < 0 || group >= imageGroups.length) {
      throw const FormatException('沒有完整圖片');
    }
    return imageGroups[group];
  }

  // The reader and preloader must apply the same check as send_to_reader.
  // A choice for one chapter does not settle another chapter's caption order.
  bool requiresPageOrder(int group) {
    if (group < 0 || group >= imageGroups.length) throw const FormatException();
    return imageHints[group].any(
      (hint) => hint.indexed.any((e) => e.$1 + 1 != e.$2),
    );
  }

  bool confirmsOrder(int group, List order) {
    if (group < 0 ||
        group >= imageGroups.length ||
        order.length != imageGroups[group].length ||
        order.any((i) => i is! int || i < 1 || i > order.length)) {
      return false;
    }
    return imageHints[group].any(
      (hint) => order.indexed.every((e) => hint[(e.$2 as int) - 1] == e.$1 + 1),
    );
  }

  late final _thread = _originalBodies();
  ({String owner, List<Element> bodies}) _originalBodies() {
    final rows = <int, ({String author, Element node})>{};
    for (final floor in doc.querySelectorAll(_floors)) {
      final attrs = floor.attributes;
      final authors = <String>{
        ?attrs['data-author-id'],
        ?attrs['data-user-id'],
      };
      final numbers = <String>{
        ?attrs['data-floor'],
        ?attrs['data-post-no'],
        ?attrs['data-post-number'],
      };
      if (authors.length > 1 || numbers.length > 1) {
        throw const FormatException();
      }
      if (numbers.isEmpty ||
          !RegExp(r'^[1-9]\d{0,8}$').hasMatch(numbers.single)) {
        continue;
      }
      final n = int.parse(numbers.single);
      if (rows.containsKey(n)) throw const FormatException();
      rows[n] = (author: authors.singleOrNull ?? '', node: floor);
    }
    final owner = rows[1]?.author ?? '';
    if (!RegExp(r'^[\w.-]{1,100}$').hasMatch(owner) ||
        const {
          '0',
          '-1',
          'anonymous',
          'guest',
          'null',
          'none',
          'unknown',
          'deleted',
          'false',
          'true',
        }.contains(owner.toLowerCase()) ||
        doc
            .querySelectorAll('[data-thread-author-id]')
            .any((e) => e.attributes['data-thread-author-id'] != owner)) {
      throw const FormatException();
    }
    final bodies = <Element>[];
    for (final n in rows.keys.toList()..sort()) {
      final row = rows[n]!;
      if (row.author != owner) continue;
      final body = row.node
          .querySelectorAll(
            '.post-content,.post-body,.message-body,[data-post-body]',
          )
          .singleOrNull;
      if (body == null ||
          body.querySelector('$_floors,[data-author-id],[data-user-id]') !=
              null) {
        throw const FormatException();
      }
      bodies.add(body);
    }
    return (owner: owner, bodies: bodies);
  }
}
