import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/source/public_chapter_page.dart';
import 'package:night_reader/features/explore/mobile_catalog.dart';

void main() {
  test('Bing 中文查詢只連寫書名與類別', () {
    expect(MobileCatalog.bingBookQuery(' 道诡异仙 ', comic: false), '道诡异仙小说');
    expect(MobileCatalog.bingBookQuery('一人之下', comic: true), '一人之下漫画');
  });
  test('Bing 搜尋把冗長中文查詢縮成作品名與類別', () {
    expect(
      AgentServices.bingQuery(
        '一拳超人 漫画 免费在线阅读 章节目录',
        title: '一拳超人',
        comic: true,
      ),
      '一拳超人漫画',
    );
    expect(
      AgentServices.bingQuery(
        '《一拳超人》 漫畫 章節列表 第1話 第291話',
        title: '一拳超人',
        comic: true,
      ),
      '一拳超人漫画',
    );
    expect(AgentServices.bingQuery('一拳超人 漫画 章节列表', comic: true), '一拳超人');
    expect(
      AgentServices.bingQuery('剑来 烽火戏诸侯', title: '剑来', comic: false),
      '剑来 烽火戏诸侯',
    );
    expect(
      AgentServices.bingQuery('剑来 笔趣阁', title: '剑来', comic: false),
      '剑来 笔趣阁',
    );
    expect(AgentServices.bingQuery('剑来 笔趣阁'), '剑来 笔趣阁');
    expect(AgentServices.bingQuery('剑来笔趣阁'), '剑来笔趣阁');
    expect(
      AgentServices.bingQuery(
        'One Punch Man manga',
        title: 'One Punch Man',
        comic: true,
      ),
      'One Punch Man manga',
    );
  });
  final novel = Uri.https('stories.example', '/book/30');
  final comic = Uri.https('pictures.example', '/comic/30');
  test('忽略已收起的登入遮罩，保留公開漫畫的第一話並排除卷、外傳與續作', () {
    const dialog = '''<div id="login" class="mask none">
      <div class="login-modal register-modal">
        <div class="login-close"><img src="/close.png"></div>
        <input type="password"><a href="/wrong">第1话</a>
      </div></div>''';
    const markup = '''<title>拳愿阿修罗-在线漫画</title>$dialog
      <div class="chapter-wrap">
        <a href="/volume"><p>第1卷</p></a>
        <a href="/chapter636456/"><p>第1话 修罗</p></a>
        <a href="/chapter636457/"><p>第2话 拳愿</p></a>
        <a href="/extra"><p>外传：第1话</p></a>
        <a href="/zero"><p>zero第01话</p></a>
      </div>''';
    final page = PublicChapterPage(comic, markup);
    expect(page.matches('拳愿阿修罗', ''), isTrue);
    expect(page.doc.querySelector('#login'), isNull);
    final rows = page.directory(comic: true);
    expect(rows.map((r) => r.title), ['第1话 修罗', '第2话 拳愿']);
    expect(rows.first.url, '${comic.origin}/chapter636456/');
    expect(rows.first.isVip, isFalse);
    final sequel = PublicChapterPage(
      comic,
      '<h1>拳愿奥米伽</h1><p>接续《拳愿阿修罗》</p><a href="/1">第01話 拳愿比赛</a>',
    );
    expect(sequel.matches('拳愿阿修罗', ''), isFalse);
    for (final blocked in [
      markup.replaceFirst('mask none', 'mask'),
      markup.replaceFirst('mask none', 'none'),
      markup.replaceFirst('login-close', 'other'),
      markup.replaceFirst('id="login"', 'style="display:block"'),
      markup.replaceFirst('id="login"', 'aria-hidden="false"'),
      markup.replaceFirst('login-modal', 'login-wall'),
      '$markup<input type="password">',
      '$markup<div class="paywall"></div>',
    ]) {
      expect(
        () => PublicChapterPage(comic, blocked),
        throwsA(isA<PublicReadingGate>()),
      );
    }
  });
  test('分卷重編從一開始，跨卷核對卷號，斷卷不猜偏移', () {
    const markup =
        '<h2>第一卷</h2><a href="/p">第一章</a><a href="/q">第二章</a><h2>第二卷</h2><a href="/r">第一章</a>';
    final rows = PublicChapterPage(novel, markup).directory(comic: false);
    expect(rows.map((r) => publicNumber(r.title)), [1, 2, 3]);
    final missing = PublicChapterPage(
      novel,
      markup.replaceFirst('/q', 'javascript:void(0)'),
    ).directory(comic: false);
    expect(missing.map((r) => publicNumber(r.title)), [1, 3]);
    for (final v in [1, 2]) {
      final page = PublicChapterPage(
        Uri.parse(rows.last.url),
        '<title>夜航 第$v卷 第一章</title><h1>第一章</h1>',
      );
      expect(page.confirms('夜航', '', rows.last), v == 2);
    }
    expect(
      PublicChapterPage(
        novel,
        markup.replaceFirst('第二卷', '第三卷'),
      ).directory(comic: false),
      hasLength(2),
    );
  });
  test('跳过最新章节预览并衔接无卷标题的第二部重编号目录', () {
    final buf = StringBuffer()
      ..writeln('<h2>《剑来》最新九章</h2>')
      ..writeln('<a href="/c/2002">第2章 鱼龙变</a>')
      ..writeln('<a href="/c/2001">第1章 少年游</a>')
      ..writeln('<h2>《剑来》全部章节</h2>');
    for (var i = 1; i <= 25; i++) {
      buf.writeln('<a href="/c/$i">第$i章 正文$i</a>');
    }
    buf
      ..writeln('<a href="/c/2001">第1章 少年游</a>')
      ..writeln('<a href="/c/2002">第2章 鱼龙变</a>');
    final page = PublicChapterPage(novel, buf.toString());
    final rows = page.directory(comic: false);
    expect(rows, hasLength(27));
    expect(rows.first.title, '第1章 正文1');
    expect(rows.first.url, '${novel.origin}/c/1');
    expect(rows.last.title, '第27章 · 第2章 鱼龙变');
    expect(
      PublicChapterPage(
        Uri.parse(rows.last.url),
        '<title>剑来_第2章 鱼龙变</title><h1>第2章 鱼龙变</h1>',
      ).confirms('剑来', '', rows.last),
      isTrue,
    );
  });
  test('移动端分页目录可提取同站桌面端全部章节入口', () {
    final mobile = Uri.https('m.xbiquge345.com', '/shu/10002/');
    final page = PublicChapterPage(
      mobile,
      '<a href="https://www.xbiquge345.com/book/10002/">全部章节列表</a>'
      '<a href="/shu/10002_2/">下一页</a>',
    );
    expect(page.incomplete, isTrue);
    expect(
      page.fullDirectoryLink(),
      Uri.https('www.xbiquge345.com', '/book/10002/'),
    );
  });
  test('HTTPS 页面中的 http:// 封面自动升级为 https://，并清理简介里的 HTML 标签', () {
    final page = PublicChapterPage(
      Uri.https('www.biquge500.com', '/Book/22/22673/'),
      '''
      <meta property="og:description" content="&nbsp;&nbsp;诡异的天道。<br/>陷入迷惘的李火旺。<br/>"/>
      <meta property="og:image" content="http://www.biquge500.com/files/article/image/22/22673/22673s.jpg"/>
      <h1>道诡异仙</h1>
      <img alt="道诡异仙" src="http://www.biquge500.com/files/article/image/22/22673/22673s.jpg"/>
      ''',
    );
    expect(
      page.coverUrlFor('道诡异仙'),
      Uri.https('www.biquge500.com', '/files/article/image/22/22673/22673s.jpg'),
    );
    expect(page.intro, '诡异的天道。\n陷入迷惘的李火旺。');
  });
  test('普通小说站标题带（上）（下）不是残缺分页章，论坛帖仍视为分段', () {
    final chapter = PublicChapterPage(
      Uri.https('www.xbiquge345.com', '/chapter/5331/160767.html'),
      '<h1>第一章：醒来（上）</h1><div id="txt">${'正文内容。' * 40}</div>',
    );
    expect(chapter.split, isFalse);
    expect(chapter.text().length, greaterThanOrEqualTo(100));

    final forumPost = PublicChapterPage(
      Uri.https('forum.example', '/threads/100'),
      '<h1>星河 第1话（上）</h1><div data-floor="1" data-user-id="1"><div class="post-body">${'正文内容。' * 40}</div></div>',
    );
    expect(forumPost.split, isTrue);
  });
  test('识别 Bing RSS 单字退化污染结果，避免把无关词典/百科送进子代理', () {
    final poisoned = [
      {'title': '地球（太阳系八大行星之一）_百度百科', 'url': 'https://baike.baidu.com/1'},
      {'title': 'Facts About Earth - Science@NASA', 'url': 'https://science.nasa.gov/'},
      {'title': 'Google 地球', 'url': 'https://earth.google.com/'},
      {'title': '星图地球', 'url': 'https://online.geovisearth.com/'},
      {'title': '地球介绍', 'url': 'https://example.com/earth'},
    ];
    expect(AgentServices.isBingPoisoned('地球往事小说', poisoned), isTrue);

    final valid = [
      {'title': '三体 1：地球往事 - 百度百科', 'url': 'https://baike.baidu.com/2'},
      ...poisoned.skip(1),
    ];
    expect(AgentServices.isBingPoisoned('地球往事小说', valid), isFalse);
    expect(AgentServices.isBingPoisoned('星河', [{'title': 'Bing'}]), isFalse);
  });
  test('只用公開卷，排除重號，拒絕跨作品連結', () {
    const html = '''<div class="volume-wrap"><div class="volume">
      <h3><span class="free">免费</span></h3><ul>
      <li><a href="/chapter/30/91">第一章 開端</a></li>
      <li><a href="/chapter/30/92">第二章 甲</a></li>
      <li><a href="/chapter/30/93">第二章 乙</a></li></ul></div>
      <div class="volume"><h3><span class="vip">VIP</span></h3><ul>
      <li><a href="/chapter/30/94">第三章</a></li></ul></div></div>''';
    final page = PublicChapterPage(novel, html);
    expect(page.directory(comic: true), isEmpty);
    final rows = page.directory(comic: false);
    expect(rows.map((e) => e.title), ['第一章 開端', '第三章']);
    expect(rows.map((e) => e.isVip), [false, true]);
    for (final locked in [
      html.replaceFirst('<a ', '<a class="is-vip" '),
      html.replaceFirst('</a>', '<i class="ui-icon-pay"></i></a>'),
    ]) {
      expect(
        PublicChapterPage(novel, locked).directory(comic: false).first.isVip,
        isTrue,
      );
    }
    expect(
      PublicChapterPage(
        novel,
        '$html<a rel="next" href="/page/2">下一頁</a>',
      ).directory(comic: false),
      isEmpty,
    );
    for (final marker in ['class="vip"', 'data-paid="1"']) {
      final marked = PublicChapterPage(
        novel,
        html.replaceFirst('<li>', '<li $marker>'),
      );
      expect(marked.directory(comic: false).first.isVip, isTrue);
    }
    expect(
      PublicChapterPage(
        novel,
        html.replaceFirst('/chapter/30/91', 'https://other.example/31/91'),
      ).directory(comic: false).map((r) => r.title),
      ['第三章'],
    );
    expect(
      PublicChapterPage(
        novel,
        html.replaceFirst('免费', '未知'),
      ).directory(comic: false).first.isVip,
      isTrue,
    );
  });
  test('核對章名、書名與作者，拒絕試讀提示與缺字', () {
    final uri = novel.resolve('/chapter/30/91');
    final html =
        '''<h1>夜航</h1><div class="main-text-wrap"><h1 class="j_chapterName">第一章 開端</h1>
    <div class="info"><a href="/book/30">夜航</a><a rel="author" href="/writer/5">甲</a></div>
    <div class="read-content j_readContent"><p>開頭</p><p>${'正文' * 60}</p></div></div>''';
    final page = PublicChapterPage(uri, html);
    expect(page.isChapter('夜航', '甲', 1), isTrue);
    expect(page.isChapter('夜航', '乙', 1), isFalse);
    expect(page.isChapter('白日', '甲', 1), isFalse);
    expect(page.isChapter('夜航', '甲', 2), isFalse);
    expect(page.text(), startsWith('開頭\n正文'));
    for (final text in ['试读', '\ue007']) {
      expect(
        () => PublicChapterPage(uri, html.replaceFirst('開頭', text)).text(),
        throwsFormatException,
      );
    }
  });
  test('漫畫採用標題的話號，序號、日期與公告不算話號', () {
    String entry(int id, String title, String price) =>
        '''<li class="chapter-item"><a href="/chapter/30/$id"><span class="lz-ep-main"><small>$id</small><strong>$title</strong><small>2026-01-01</small></span><em class="lz-ep-price">$price</em></a></li>''';
    final html =
        '''<ul class="catalog-list">
        ${entry(10, '1.啟程', '免费')}${entry(11, '公告', '免费')}
        ${entry(12, '2.5 番外', '免费')}${entry(13, '3 結束', '未知')}
        ${entry(14, '392', '免费')}${entry(15, '第656回', '免费')}
        ${entry(16, '2026年停更公告', '免费')}${entry(17, '2026-01-01 休刊通知', '免费')}
        ${entry(18, '2026 新年公告', '免费')}</ul>''';
    final rows = PublicChapterPage(comic, html).directory(comic: true);
    expect(rows.map((e) => e.title), ['第1話 啟程', '第3話 結束', '第392話', '第656回']);
    expect(rows.map((e) => e.isVip), [false, true, false, false]);
  });
  test('漫畫驗證作品名、話號、每頁標籤、次序與總頁數，只讀正文區', () {
    final uri = comic.resolve('/chapter/30/10');
    const html = '''<title>夜航 1.啟程 - 漫畫</title><main id="mainView"><ul class="comic-list">
      <li class="comic-page" data-index="1"><img alt="1.啟程 第1页" src="/p1"></li>
      <li class="comic-page" data-index="2"><img alt="1.啟程 第2页" src="/p2"></li>
      </ul><p class="read-pos">1/2</p></main><img src="/other">''';
    final page = PublicChapterPage(uri, html);
    expect(page.isChapter('夜航', '', 1), isTrue);
    expect(page.isChapter('夜航', '', 2), isFalse);
    expect(page.isChapter('其他', '', 1), isFalse);
    for (final label in ['392', '第656回']) {
      final chapter = PublicChapterPage(uri, html.replaceAll('1.啟程', label));
      expect(chapter.isChapter('夜航', '', label == '392' ? 392 : 656), isTrue);
      expect(chapter.images(), hasLength(2));
    }
    expect(page.images().map((e) => e.path), ['/p1', '/p2']);
    for (final bad in [
      html.replaceFirst('1/2', '1/3'),
      html.replaceFirst('第2页', '第1页'),
      html.replaceFirst('/p2', '/p1'),
      html.replaceFirst('index="2"', 'index="3"'),
    ]) {
      expect(() => PublicChapterPage(uri, bad).images(), throwsFormatException);
    }
  });
}
