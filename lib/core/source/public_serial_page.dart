part of 'public_chapter_page.dart';

/// These two sites label free content at different levels. Do not let a
/// changed layout fall through to generic article or image selectors.
extension _SerialPage on PublicChapterPage {
  bool get _hongxiu => uri.host == 'www.hongxiu.com';
  bool get _kk => uri.host == 'kkwebtoon.com';

  static final _episode = RegExp(r'^(\d{1,6})(?:[.、\s]\s*(.+))?$');
  static final _chapterPath = RegExp(r'^/chapter/(\d+)/(\d+)$');

  static String? _episodeTitle(String label) {
    if (RegExp(r'公告|休刊通知|停更通知|^\d+\.\d').hasMatch(label)) return null;
    if (RegExp(r'^第\s*\d{1,6}\s*[回話话]').hasMatch(label)) return label;
    final match = _episode.firstMatch(label);
    if (match == null) return null;
    return '第${match[1]}話 ${match[2] ?? ''}'.trim();
  }

  List<BookChapter> _serialDirectory(bool comic) {
    if (comic != _kk) return [];
    final id = RegExp(comic ? r'^/comic/(\d+)/?$' : r'^/book/(\d+)/?$')
        .firstMatch(uri.path)?[1];
    if (id == null) return [];
    final rows = <int, BookChapter>{};
    final ambiguous = <int>{};
    final seen = <Uri, int>{};
    final groups = doc.querySelectorAll(
      comic ? '.catalog-list' : '.volume-wrap .volume',
    );
    for (final group in groups) {
      final header = group.querySelector('h3');
      final freeVolume =
          header?.querySelector('.free')?.text.trim() == '免费' &&
          header?.querySelector('.vip') == null &&
          !publicRestricted.hasMatch(header!.text);
      for (final a in group.querySelectorAll(
        comic ? '.chapter-item a[href]' : 'li a[href]',
      )) {
        var label =
            (comic ? a.querySelector('.lz-ep-main strong')?.text ?? '' : a.text)
                .trim();
        if (label.isEmpty || label.length > 160) continue;
        if (comic) label = _episodeTitle(label) ?? '';
        if (_number.firstMatch(label)?.start != 0) continue;
        final n = publicNumber(label);
        if (n == null) continue;
        final url = link(a.attributes['href']!);
        if (url.origin != uri.origin ||
            _chapterPath.firstMatch(url.path)?[1] != id ||
            seen.containsKey(url) && seen[url] != n) {
          throw const FormatException();
        }
        seen[url] = n;
        if (seen.length > 10000) throw const FormatException();
        // Editions and misnumbered chapters cannot be distinguished by number.
        if (rows[n] != null && rows[n]!.url != '$url') ambiguous.add(n);
        final free = comic
            ? a.querySelector('.lz-ep-price')?.text.trim() == '免费'
            : freeVolume;
        rows[n] = BookChapter(
          title: label,
          url: '$url',
          baseUrl: '$uri',
          isVip:
              !free ||
              rows[n]?.isVip == true ||
              _locked(a) ||
              _locked(a.parent!),
        );
      }
    }
    final numbers = rows.keys.toList()..sort();
    if (numbers.isNotEmpty && ambiguous.contains(numbers.last)) return [];
    return [
      for (final n in numbers)
        if (!ambiguous.contains(n)) rows[n]!,
    ];
  }

  bool _novelChapter(String title, String author, int number) {
    final id = _chapterPath.firstMatch(uri.path)?[1];
    if (id == null) return false;
    final block = doc.querySelectorAll('.main-text-wrap').singleOrNull;
    if (block == null) return false;
    final label = block.querySelector('.j_chapterName')?.text.trim() ?? '';
    String field(String selector) {
      final node = block.querySelector(selector);
      return publicKey(
        node?.text.replaceAll(RegExp(r'[\uE000-\uF8FF]'), '') ?? '',
      );
    }

    return publicNumber(label) == number &&
        _number.allMatches(label).length == 1 &&
        !publicRestricted.hasMatch(label) &&
        field('.info a[href="/book/$id"]') == publicKey(title) &&
        (author.isEmpty ||
            field('.info a[href^="/writer/"]') == publicKey(author));
  }

  String _novelText() {
    final body = doc
        .querySelectorAll('.main-text-wrap .read-content.j_readContent')
        .singleOrNull;
    if (body == null ||
        publicRestricted.hasMatch(body.text) ||
        body.querySelector('img,.vip,.pay,.lock') != null) {
      throw const FormatException();
    }
    final paragraphs = body.querySelectorAll('p');
    final text = paragraphs.map((p) => p.text.trim()).join('\n').trim();
    if (paragraphs.length < 2 ||
        text.length < 100 ||
        RegExp(r'[\uE000-\uF8FF]').hasMatch(text)) {
      throw const FormatException();
    }
    return text;
  }

  String get _episodeLabel =>
      doc
          .querySelector('#mainView .comic-page img')
          ?.attributes['alt']
          ?.replaceFirst(RegExp(r'\s+第1页$'), '') ??
      '';

  bool _comicChapter(String title, int number) {
    final label = _episodeLabel;
    return _chapterPath.hasMatch(uri.path) &&
        publicNumber(_episodeTitle(label) ?? '') == number &&
        publicKey(heading.split(' - ').first) == publicKey('$title $label');
  }

  List<Uri> _comicImages() {
    final main = doc.querySelectorAll('#mainView').singleOrNull;
    if (main == null || publicRestricted.hasMatch(main.text)) {
      throw const FormatException();
    }
    final label = _episodeLabel;
    final pages = main.querySelectorAll('.comic-list .comic-page');
    final count = main
        .querySelector('.read-pos')
        ?.text
        .replaceAll(RegExp(r'\s+'), '');
    if (pages.isEmpty || pages.length > 180 || count != '1/${pages.length}') {
      throw const FormatException();
    }
    final urls = <Uri>{};
    for (final (i, page) in pages.indexed) {
      final image = page.querySelectorAll('img').singleOrNull;
      if (page.attributes['data-index'] != '${i + 1}' ||
          image == null ||
          image.attributes['alt'] != '$label 第${i + 1}页' ||
          !urls.add(link(image.attributes['src'] ?? ''))) {
        throw const FormatException();
      }
    }
    return urls.toList();
  }
}
