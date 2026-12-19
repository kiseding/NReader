import 'dart:convert';

import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/models/book/book_chapter.dart';
import 'package:night_reader/core/utils/string_utils.dart';

import 'public_pages.dart';

part 'public_serial_page.dart';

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

const _floors =
    '.l_post,.j_l_post,[data-floor],[data-post-no],.forum-post,.post-floor,.message--post,[data-post-number]';
const _noise =
    'script,style,svg,form,iframe,noscript,footer,aside,blockquote,q,.quote,.quoted,.reply,.replies,.comment,.comments,.lzl_panel,.j_lzl_container,.lzl_single_post,.avatar,.author_avatar,.signature,.emoji,.smiley,.ad,.advertisement,[data-quote],.BDE_Smiley,.BDE_Emotion,.bbCodeBlock--quote,.post-quote,.post-signature,.reply-list,.comment-list';

/// Parse only a static document. Forum pages never fall through to generic
/// selectors, even if the markup changed and the first post is missing.
class PublicChapterPage {
  PublicChapterPage(this.uri, String source) : doc = html.parse(source) {
    for (final node in doc.querySelectorAll(_noise)) {
      node.remove();
    }
    if (doc.querySelector(
              '.captcha,.paywall,.login-wall,[data-paywall],input[type=password]',
            ) !=
            null ||
        publicRestricted.hasMatch(heading)) {
      throw const FormatException();
    }
  }
  final Uri uri;
  final Document doc;
  static final _part = RegExp(
    r'(?:[（(【\[]\s*|分段\s*|\s+)(\d{1,2})\s*[/／]\s*(\d{1,2})(?!\d)',
  );
  late final bool split = RegExp(r'\d+\s*[/／]\s*\d+|[（(【\[][上中下][)）】\]]|分段')
      .hasMatch(heading);
  ({int index, int total, String owner})? get part {
    if (!split || !forum) return null;
    final match = _part.allMatches(heading).singleOrNull;
    if (match == null) return null;
    final index = int.parse(match[1]!);
    final total = int.parse(match[2]!);
    if (index < 1 || index > total || total < 2 || total > 10) return null;
    return (index: index, total: total, owner: _thread.owner);
  }

  bool get _wiki =>
      uri.host == 'zh.wikisource.org' && uri.path.startsWith('/wiki/');
  bool get _xkcd =>
      uri.host == 'xkcd.com' &&
      (doc.querySelector('title')?.text.startsWith('xkcd') ?? false);
  static final _issue = RegExp(r'^/([1-9]\d{0,5})/$');
  bool get _classic =>
      const {'www.gushiwen.cn', 'www.guwendao.net'}.contains(uri.host) &&
      uri.path.startsWith('/guwen/book');

  late final heading =
      ((_classic ? doc.querySelector('h1 b')?.text : null) ??
              doc.querySelector('.core_title_txt,.thread-title,h1')?.text ??
              doc.querySelector('title')?.text ??
              '')
          .trim();
  late final forum =
      uri.host == 'tieba.baidu.com' ||
      uri.host.endsWith('.tieba.baidu.com') ||
      RegExp(r'^(forum|bbs)\.').hasMatch(uri.host) ||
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
    if (_xkcd) {
      return work == 'xkcd' &&
          (author.isEmpty || publicKey(author) == 'randallmunroe');
    }
    final key = publicKey(heading);
    final meta = doc
        .querySelector('meta[property="og:novel:book_name"]')
        ?.attributes['content'];
    if (meta != null && publicKey(meta) != work) return false;
    if (meta == null &&
        key != work &&
        !(_wiki && key.startsWith('$work/第')) &&
        !heading.contains('《$title》') &&
        !RegExp('^${RegExp.escape(work)}(?:第|[-_：:（(]|目[录錄]|漫[画畫]|小[说說]|最新)')
            .hasMatch(key)) {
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
    if (_hongxiu) return _novelChapter(title, author, n);
    if (_kk) return _comicChapter(title, n);
    if (_xkcd) {
      final image = doc.querySelector('#comic img')?.attributes['src'];
      return matches(title, author) &&
          uri.path == '/$n/' &&
          doc.querySelector('a[href="https://xkcd.com/$n"]') != null &&
          image != null &&
          link(image).host == 'imgs.xkcd.com' &&
          doc.querySelector('#ctitle') != null;
    }
    if (publicNumber(heading) != n || _number.allMatches(heading).length != 1) {
      return false;
    }
    if (forum ||
        doc.querySelector('meta[property="og:novel:book_name"]') != null ||
        !heading.startsWith('第')) {
      return matches(title, author);
    }
    return true;
  }

  bool get hasExplicitPageCount => _kk;

  bool get _paginated =>
      doc.querySelector('a[rel=next],.pagination .next,.next-page') != null;

  bool _locked(Element a) =>
      publicRestricted.hasMatch(a.text) ||
      a.querySelector('.lock,.vip,.pay,.ui-icon-pay,[data-paid="1"]') != null ||
      RegExp(r'vip|lock|pay', caseSensitive: false).hasMatch(a.className) ||
      a.attributes['data-paid'] == '1';

  List<BookChapter> directory({required bool comic}) {
    if (_hongxiu || _kk) return _paginated ? [] : _serialDirectory(comic);
    final chapters = <int, BookChapter>{};
    if (_xkcd) {
      if (!comic || uri.path != '/archive/') return [];
      for (final a in doc.querySelectorAll('#middleContainer a[href]')) {
        final path = a.attributes['href']!;
        final match = _issue.firstMatch(path);
        if (match == null || a.text.trim().isEmpty) continue;
        final n = int.parse(match[1]!);
        if (chapters.containsKey(n) || chapters.length >= 10000) {
          throw const FormatException();
        }
        chapters[n] = BookChapter(
          title: '第$n話 ${a.text.trim()}',
          url: link(path).toString(),
          baseUrl: uri.toString(),
        );
      }
      return [for (final n in chapters.keys.toList()..sort()) chapters[n]!];
    }
    final single = publicNumber(heading);
    if (single != null) {
      if (_number.allMatches(heading).length != 1 ||
          split ||
          (comic
              ? _number.firstMatch(heading)![2] == '章'
              : ['话', '話'].contains(_number.firstMatch(heading)![2]))) {
        return [];
      }
      return [
        BookChapter(
          title: _number.firstMatch(heading)![0]!,
          url: uri.toString(),
          baseUrl: uri.toString(),
        ),
      ];
    }
    if (forum || _paginated) {
      return [];
    }
    final root =
        (_classic ? doc.querySelector('.bookcont') : null) ??
        (_wiki
            ? doc.querySelector('#mw-content-text .mw-parser-output')
            : null) ??
        doc.querySelector(
          '#list,.chapter-list,.chapters,#chapters,.chapterlist,.catalog,.volume-list,.novel-chapter-grid,[data-chapters]',
        ) ??
        doc.querySelector('main');
    if (root == null) return [];
    final seen = <Uri, int>{};
    for (final a in root.querySelectorAll('a[href]')) {
      final label = a.text.trim();
      final match = _number.firstMatch(label);
      if (match == null ||
          match.start != 0 ||
          label.length > 160 ||
          (comic ? match[2] == '章' : ['话', '話'].contains(match[2]))) {
        continue;
      }
      final n = publicNumber(label);
      if (n == null) continue;
      final url = link(a.attributes['href']!);
      if (url.origin != uri.origin ||
          url == uri ||
          seen.containsKey(url) && seen[url] != n ||
          chapters[n] != null && chapters[n]!.url != url.toString()) {
        throw const FormatException();
      }
      seen[url] = n;
      chapters[n] = BookChapter(
        title: label,
        url: url.toString(),
        baseUrl: uri.toString(),
        isVip: _locked(a) || chapters[n]?.isVip == true,
      );
      if (chapters.length > 10000) throw const FormatException();
    }
    return [for (final n in chapters.keys.toList()..sort()) chapters[n]!];
  }

  late final _thread = _originalBodies();
  ({String owner, List<Element> bodies}) _originalBodies() {
    final rows = <int, ({String author, Element node})>{};
    for (final floor in doc.querySelectorAll(_floors)) {
      final attrs = floor.attributes;
      final data = jsonDecode(attrs['data-field'] ?? '{}');
      if (data is! Map) throw const FormatException();
      final authors = <String>{
        if (data['author'] case {'user_id': final Object id}) '$id',
        ?attrs['data-author-id'],
        ?attrs['data-user-id'],
      };
      final numbers = <String>{
        if (data['content'] case {'post_no': final Object n}) '$n',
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
            '.d_post_content,.j_d_post_content,.post-content,.post-body,.post_message,.message-body,.t_f,[data-post-body]',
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

  List<Element> _bodies() {
    // On xkcd rel=next navigates to a different issue, not another page.
    if (_xkcd) {
      final body = doc.querySelectorAll('#comic').singleOrNull;
      if (body == null ||
          body.querySelectorAll('img').length != 1 ||
          publicRestricted.hasMatch(body.text)) {
        throw const FormatException();
      }
      return [body];
    }
    if (_wiki) {
      final root = doc.querySelector('#mw-content-text .mw-parser-output');
      if (root == null || root.querySelectorAll('p').length < 2) {
        throw const FormatException();
      }
      for (final nav in root.querySelectorAll(
        '#headerContainer,.noprint,.mw-editsection,.navigation-not-searchable,table',
      )) {
        nav.remove();
      }
      if (publicRestricted.hasMatch(root.text)) throw const FormatException();
      return [root];
    }
    if (doc.querySelector('a[rel=next],.next-page,.pagination .next') != null) {
      throw const FormatException();
    }
    final bodies = forum
        ? _thread.bodies
        : [
            for (final selector in [
              if (_classic) '.contson',
              '#chaptercontent',
              '#comicContent',
              '.comic-pages',
              '.reading-content',
              '.chapter-content',
              '#content',
              '.RichText',
              '.entry-content',
              'article',
            ])
              ?doc.querySelectorAll(selector).singleOrNull,
          ].take(1).toList();
    if (bodies.isEmpty ||
        bodies.any((b) => publicRestricted.hasMatch(b.text))) {
      throw const FormatException();
    }
    return bodies;
  }

  String text() {
    if (_hongxiu) return _novelText();
    final text = _bodies()
        .map((b) {
          for (final tag in b.querySelectorAll('br,p,div')) {
            tag.append(Text('\n'));
          }
          return b.text.trim();
        })
        .join('\n');
    if (text.length < 100 ||
        text.contains(RegExp(r'<\s*img', caseSensitive: false))) {
      throw const FormatException();
    }
    return text;
  }

  List<Uri> images() {
    if (_kk) return _comicImages();
    final links = <Uri, int?>{};
    for (final body in _bodies()) {
      for (final node in body.querySelectorAll('img')) {
        final attrs = node.attributes;
        final src =
            [
                  'data-original',
                  'data-original-src',
                  'data-actualsrc',
                  'data-pid-src',
                  'data-lazy-src',
                  'data-src',
                  'src',
                ]
                .map((k) => attrs[k])
                .whereType<String>()
                .where((s) => s.isNotEmpty)
                .firstOrNull;
        if (src == null) throw const FormatException();
        final url = link(src);
        final number = attrs['data-page'] ?? attrs['data-page-number'];
        if (!forum &&
            number != null &&
            !RegExp(r'^\d{1,4}$').hasMatch(number)) {
          throw const FormatException();
        }
        final page = forum || number == null ? null : int.parse(number);
        if (links.containsKey(url) && links[url] != page) {
          throw const FormatException();
        }
        links[url] = page;
      }
    }
    if (links.isEmpty || links.length > 180) throw const FormatException();
    final urls = links.keys.toList();
    if (links.values.any((v) => v != null)) {
      if (links.containsValue(null)) throw const FormatException();
      urls.sort((a, b) => links[a]!.compareTo(links[b]!));
      final start = links[urls.first]!;
      if (start > 1 || urls.indexed.any((e) => links[e.$2] != start + e.$1)) {
        throw const FormatException();
      }
    }
    return urls;
  }
}
