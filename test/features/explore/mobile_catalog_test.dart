import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:night_reader/core/database/app_database.dart';
import 'package:night_reader/core/database/dao/book_dao.dart';
import 'package:night_reader/core/database/dao/book_source_dao.dart';
import 'package:night_reader/core/database/dao/book_group_dao.dart';
import 'package:night_reader/core/database/dao/chapter_dao.dart';
import 'package:night_reader/core/di/injection.dart';
import 'package:night_reader/core/engine/web_book/complete_content_fetcher.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/source/public_book.dart';
import 'package:night_reader/core/source/public_chapter_page.dart';
import 'package:night_reader/core/source/public_pages.dart';
import 'package:night_reader/core/storage/reader_chapter_content_store.dart';
import 'package:night_reader/features/bookshelf/ai_shelf.dart';
import 'package:night_reader/features/bookshelf/bookshelf_provider.dart';
import 'package:night_reader/features/explore/chat_catalog.dart';
import 'package:night_reader/features/explore/chat_reply.dart';
import 'package:night_reader/features/explore/mobile_catalog.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test_helper.dart';

class _Model extends AgentServices {
  _Model(this.candidates, this.script)
    : super(const AgentConfig(engine: SearchEngine.bing));
  final List<Uri> candidates;
  final List<(String, Map)> script;
  final messagesSeen = <String>[];
  final searches = <String>[];
  @override
  Future<List<Uri>> search(String query, CancelToken token) async {
    searches.add(query);
    return candidates;
  }

  @override
  Future<Map> complete(
    List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>> tools,
    CancelToken token,
  ) async {
    messagesSeen.add(jsonEncode(messages));
    final (name, args) = script.removeAt(0);
    return {
      'tool_calls': [
        {
          'id': 'c${script.length}',
          'function': {'name': name, 'arguments': jsonEncode(args)},
        },
      ],
    };
  }
}

class _FlakyModel extends _Model {
  _FlakyModel(super.candidates, super.script, this.failures);
  int failures;

  @override
  Future<Map> complete(
    List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>> tools,
    CancelToken token,
  ) {
    if (failures > 0) {
      failures--;
      throw const AgentFailure('temporary model failure', transient: true);
    }
    return super.complete(messages, tools, token);
  }
}

class _Pages extends PublicPages {
  _Pages(super.token, this.html, this.calls);
  final Map<String, String> html;
  final List<String> calls;
  @override
  Future<String> read(Uri uri) async {
    calls.add('$uri');
    return html['$uri'] ?? (throw const FormatException());
  }

  @override
  Future<Uint8List> image(Uri uri, {Uri? document}) async {
    calls.add('$uri');
    return Uint8List.fromList(uri.path.replaceAll('copy', '1').codeUnits);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final thread = Uri.parse('https://forum.example/thread/123');
  const post = '''<h1>《星河》第3話</h1>
  <div data-floor="3" data-user-id="73"><div class="post-body"><img data-page="1" src="/3"><img src="/copy"></div></div>
  <div data-floor="2" data-user-id="5"><div class="post-body"><img src="/bad"></div></div>
  <div data-floor="1" data-user-id="73"><div class="post-body"><img data-original="/1?token=a%2Bb&amp;p=1" src="/thumb"><blockquote><img src="/bad"></blockquote><span class="reply"><img src="/bad"></span><img src="/2"></div></div>''';
  test('只取可確認的一樓作者，樓層正序、樓內原序，無法確認時不回退', () {
    expect(PublicChapterPage(thread, post).images().map((u) => u.path), [
      '/1',
      '/2',
      '/3',
      '/copy',
    ]);
    for (final page in [
      post.replaceFirst(
        'data-floor="1" data-user-id="73"',
        'data-floor="1" data-user-id="0"',
      ),
      post.replaceFirst('data-floor="1"', 'data-floor="4"'),
      post.replaceFirst('data-floor="1"', 'data-floor="1" data-author-id="2"'),
      '<article><img src="/bad"></article>',
    ]) {
      expect(
        () => PublicChapterPage(thread, page).images(),
        throwsFormatException,
      );
    }
  });
  test('一般頁只接受連續頁碼，拒絕限制、缺頁、私網和禁止抓取的路徑', () {
    final uri = Uri.parse('https://work.example/chapters/2');
    const html =
        '<article><img data-page="2" src="/2"><img data-page="1" src="/1"></article>';
    expect(PublicChapterPage(uri, html).images().map((u) => u.path), [
      '/1',
      '/2',
    ]);
    for (final page in [
      html.replaceFirst('"2"', '"3"'),
      html.replaceFirst('/2', 'https://127.0.0.1/2'),
      html.replaceFirst('/2', 'https://local.lan/2'),
      '<h1>付费</h1>$html',
      '<div class="paywall"></div>$html',
    ]) {
      expect(
        () => PublicChapterPage(uri, page).images(),
        throwsFormatException,
      );
    }
    expect(
      PublicPages.allowed('User-agent: *\nDisallow: /chapters/*', uri),
      isFalse,
    );
    expect(
      PublicPages.allowed('User-agent: Nreader\nDisallow: /', uri),
      isFalse,
    );
    expect(PublicPages.allowed('User-agent: *\nDisallow: /paid', uri), isTrue);
    const rules = r'''User-agent: *
Disallow: /*.php$
Disallow: /users/*/private''';
    expect(PublicPages.allowed(rules, uri), isTrue);
    expect(PublicPages.allowed(rules, uri.resolve('/show.php')), isFalse);
    expect(
      PublicPages.allowed(rules, uri.resolve('/users/75/private/1')),
      isFalse,
    );
    expect(
      PublicPages.allowed(rules, uri.resolve('/users/75/public/1')),
      isTrue,
    );
  });
  test('圖注和子容器不拆散同一組漫畫，頁碼排序後仍檢查總數', () {
    final uri = Uri.https('gallery.example', '/chapter');
    const figures =
        '<main><section><figure><img alt="第2頁" src="/b"><figcaption>後</figcaption></figure><figure><img alt="第1頁" src="/a"><figcaption>前</figcaption></figure></section><span>1 / 2</span></main>';
    expect(PublicChapterPage(uri, figures).images().map((u) => u.path), [
      '/a',
      '/b',
    ]);
    expect(
      () => PublicChapterPage(
        uri,
        figures.replaceFirst('1 / 2', '1 / 3'),
      ).images(),
      throwsFormatException,
    );
  });
  group('手機書架', () {
    late AiShelf shelf;
    late MobileCatalog mobile;
    late Map<String, String> html;
    late List<String> calls;
    late List<Uri> results;
    late List<String> searches;
    setUp(() async {
      await getIt.reset();
      setupTestDI();
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      getIt
        ..registerSingleton<SharedPreferences>(
          await SharedPreferences.getInstance(),
        )
        ..registerSingleton<BookDao>(BookDao(db))
        ..registerSingleton<BookSourceDao>(BookSourceDao(db))
        ..registerSingleton<ChapterDao>(ChapterDao(db))
        ..registerSingleton<BookGroupDao>(BookGroupDao(db));
      final provider = BookshelfProvider(
        keepBookDownloaded: (url, {hasNewChapters = false}) async {},
      );
      addTearDown(provider.dispose);
      shelf = AiShelf(provider);
      html = {};
      calls = [];
      results = [];
      searches = [];
      mobile = MobileCatalog(
        shelf,
        openPages: (t) => _Pages(t, html, calls),
        search: (q, t) async {
          searches.add(q);
          return results;
        },
      );
    });
    CatalogQuery query(String kind, {String author = ''}) => CatalogQuery(
      ChatReply(
        '',
        [(title: '星河', author: author, kind: kind)],
        catalog: true,
        count: 1,
      ),
    );
    test('工具追蹤目錄、選擇第二個段落組，驗證後存入閱讀器，模型看不到參數和正文', () async {
      const base = 'https://unfamiliar.example';
      final model = _FlakyModel(
        [Uri.parse('$base/start?session=hidden')],
        [
          (
            'inspect_pages',
            {
              'ids': [0],
            },
          ),
          ('browse_links', {'page': 0, 'follow': 1}),
          (
            'arrange_chapters',
            {
              'page': 1,
              'ranges': [
                [2, 1, 2],
              ],
            },
          ),
          (
            'send_to_reader',
            {
              'choices': [1],
            },
          ),
        ],
        2,
      );
      addTearDown(model.close);
      final body = '整段小說內容' * 40;
      html = {
        '$base/start?session=hidden': '<h1>星河</h1><a href="/library">作品目錄</a>',
        '$base/library': '<h1>星河</h1><a href="/story?token=hidden">第三章 遠方</a><a href="/prior">第二章</a>',
        '$base/story?token=hidden':
            '<h1>星河 第三章</h1><section><p>${'摘要' * 200}</p></section><section><p>開始</p><p>$body</p></section>',
      };
      final agent = MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      );
      final found = (await agent.lookup(query('novel'), CancelToken()))!;
      expect(model.messagesSeen.last, contains('paragraphs'));
      expect(model.messagesSeen.join(), isNot(contains('hidden')));
      expect(model.messagesSeen.join(), isNot(contains('整段小說內容')));
      final copy = found.shelfCopy!;
      expect(copy.toc.map((c) => c.title), ['第二章', '第三章 遠方']);
      await shelf.save(copy.info, copy.toc, verifiedText: found.verifiedText);
      final dao = shelf.provider.chapterDao;
      final saved = (await shelf.books()).single;
      final row = (await dao.getByBook(saved.bookUrl)).last;
      final store = ReaderChapterContentStore(
        chapterDao: dao,
        contentDao: dao.attachedDatabase.readerChapterContentDao,
      );
      expect(
        (await store.getContentEntry(book: saved, chapter: row))!.content,
        '開始\n$body',
      );
      expect(calls.where((s) => s.contains('/story')), hasLength(1));
    });
    test('模型拒絕不合適的內容組後改送另一個來源', () async {
      const base = 'https://alternate.example';
      final model = _Model(
        [Uri.parse('$base/a'), Uri.parse('$base/b')],
        [
          (
            'inspect_pages',
            {
              'ids': [0, 1],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'ranges': [
                [0, 0, 1],
              ],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 1,
              'ranges': [
                [0, 0, 1],
              ],
            },
          ),
          (
            'reject_selection',
            {
              'choices': [0],
            },
          ),
          (
            'send_to_reader',
            {
              'choices': [1],
            },
          ),
        ],
      );
      addTearDown(model.close);
      final body = '可讀正文' * 60;
      html = {
        '$base/a': '<h1>星河第一章</h1><article><p>$body</p></article>',
        '$base/b': '<h1>星河第一章</h1><article><p>$body</p></article>',
      };
      final agent = MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      );
      final found = (await agent.lookup(query('novel'), CancelToken()))!;
      expect(model.messagesSeen.join(), contains('selection rejected'));
      expect(found.shelfCopy!.toc.single.url, '$base/b');
    });
    test('漫畫目錄列表行保留實際章名，不把開始閱讀捷徑當成唯一章節', () async {
      const base = 'https://list.example';
      final model = _Model(
        [Uri.parse('$base/comic')],
        [
          (
            'inspect_pages',
            {
              'ids': [0],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'ranges': [
                [1, 2, 1],
              ],
            },
          ),
          (
            'send_to_reader',
            {
              'choices': [0],
            },
          ),
        ],
      );
      addTearDown(model.close);
      html = {
        '$base/comic': '''<h1>星河</h1>
          <a href="/chapter/1"><small>1</small><strong>1.姐姐1</strong><small>日期</small><em>免費</em></a>
          <a href="/chapter/2"><small>2</small><strong>2.姐姐2</strong><small>日期</small><em>免費</em></a>''',
        '$base/chapter/1':
            '<h1>星河 1.姐姐1</h1><main><img src="/p1"><img src="/p2"></main>',
        '$base/chapter/2':
            '<h1>星河 2.姐姐2</h1><main><img src="/q1"><img src="/q2"></main>',
      };
      final found = (await MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      ).lookup(query('comic'), CancelToken()))!;
      expect(found.shelfCopy!.toc.map((row) => row.title), ['1.姐姐1', '2.姐姐2']);
      expect(found.shelfCopy!.toc.map(PublicBook.number), [1, 2]);
      expect(found.entries, hasLength(1));
      expect(found.entries.single.title, '2.姐姐2');
      expect(found.entries.single.pages, hasLength(2));
    });
    test('模型虛構的網址無效，驗證出圖片重複時再查另一來源，閱讀器取出頁序不變', () async {
      const base = 'https://art.example';
      final model = _Model(
        [Uri.parse('$base/a'), Uri.parse('$base/b')],
        [
          (
            'inspect_pages',
            {
              'ids': [0, 999, 'https://fake.example/'],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'ranges': [
                [0, 0, 3],
              ],
            },
          ),
          (
            'send_to_reader',
            {
              'choices': [999, 0],
            },
          ),
          (
            'inspect_pages',
            {
              'ids': [1],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 1,
              'ranges': [
                [0, 0, 3],
              ],
            },
          ),
          (
            'send_to_reader',
            {
              'choices': [1],
            },
          ),
        ],
      );
      addTearDown(model.close);
      html = {
        for (final id in ['a', 'b'])
          '$base/$id':
              '<h1>星河第三話</h1><article><img data-page="2" src="/${id == 'a' ? 'copy' : '2'}"><img data-page="1" data-src="/1"></article>',
      };
      final agent = MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      );
      final found = (await agent.lookup(query('comic'), CancelToken()))!;
      expect(model.messagesSeen.last, contains('unreadable'));
      expect(calls.join(), isNot(contains('fake.example')));
      final copy = found.shelfCopy!;
      final book = await shelf.save(copy.info, copy.toc);
      final row = (await shelf.provider.chapterDao.getByBook(book.bookUrl))
          .single;
      expect(
        await PublicBook.content(book, row, CancelToken()),
        '$base/1\n$base/2',
      );
    });
    test('由模型從合集選分冊和無編號的正文章節，保留原標題、閱讀次序與相鄰直連', () async {
      const base = 'https://collection.example';
      final model = _Model(
        [Uri.parse('$base/library')],
        [
          (
            'inspect_pages',
            {
              'ids': [0],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'ranges': [
                [2, 999, 1],
              ],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'ranges': [
                [3, 3, 1],
                [3, 3, 2],
              ],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'ranges': [
                [3, 2, 1],
                [5, 5, 4],
              ],
            },
          ),
          (
            'send_to_reader',
            {
              'choices': [0],
            },
          ),
        ],
      );
      addTearDown(model.close);
      const reply = ChatReply(
        '',
        [(title: '星河', author: '', kind: 'novel')],
        catalog: true,
        chapter: 1,
        searchTitle: '遠洋記事',
      );
      final parsed = ChatReply.parse(reply.catalogHistory()).resolve('星河', []);
      expect(parsed.searchTitle, '遠洋記事');
      final body = '不外傳的內容' * 60;
      html = {
        '$base/library': '<h1>遠洋記事合集</h1><h3>另一冊</h3><a href="/other">歸去</a><h3>星河篇</h3><a href="/dawn">☼ 天光</a><a href="/moon">☽ | 晚風</a><a class="vip" href="/paid">付費</a><a href="/end">終曲</a>',
        '$base/moon':
            '<title>星河 · 夜</title><article><p>$body</p></article><a rel="next" href="/dawn">☼ 天光</a>',
        '$base/dawn': '<h1>☼ 天光</h1><p>$body</p>',
      };
      final agent = MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      );
      final result = (await agent.lookup(CatalogQuery(parsed), CancelToken()))!;
      expect(model.searches, hasLength(2));
      expect(model.messagesSeen.join(), contains('星河篇'));
      expect(model.messagesSeen.join(), contains('groups'));
      expect(model.messagesSeen.last, isNot(contains(body)));
      final copy = result.shelfCopy!;
      expect(result.select(parsed).single.title, '☽ | 晚風');
      expect(copy.toc.map(PublicBook.number), [1, 2, 4]);
      expect(copy.toc.map((c) => c.title), ['☽ | 晚風', '☼ 天光', '終曲']);
      final book = await shelf.save(
        copy.info,
        copy.toc,
        verifiedText: result.verifiedText,
      );
      final rows = await shelf.provider.chapterDao.getByBook(book.bookUrl);
      expect(PublicBook.mapped(book), isTrue);
      for (final row in rows.take(2)) {
        expect(
          await PublicBook.content(
            book,
            row,
            null,
            client: _Pages(null, html, calls),
          ),
          body,
        );
      }
      expect(calls, isNot(contains('$base/other')));
      expect(calls, isNot(contains('$base/paid')));
      html['$base/moon'] = '<h1>已變更</h1><p>$body</p>';
      await expectLater(
        PublicBook.content(
          book,
          rows.first,
          null,
          client: _Pages(null, html, calls),
        ),
        throwsFormatException,
      );
    });
    for (final first in ['', '小雨']) {
      test('作者從「$first」變成有填或留空，同站同章沿用書架的書與進度', () async {
        const index = 'https://a.example/book';
        results = [Uri.parse(index)];
        html = {
          index: '<h1>星河</h1><main><a href="/3">第三回</a></main>',
          'https://a.example/3': '<h1>第三回</h1><article>${'正文' * 60}</article>',
        };
        Future<ChatCatalog> find(String author) async => (await mobile.lookup(
          query('novel', author: author),
          CancelToken(),
        ))!;
        final copy = (await find(first)).shelfCopy!;
        final saved = await shelf.save(copy.info, copy.toc);
        await shelf.provider.bookDao.upsert(saved..charOffset = 42);
        final other = first.isEmpty ? '小雨' : '';
        final found = await find(other);
        expect(found.shelfCopy!.info.bookUrl, isNot(saved.bookUrl));
        final reused = await mobile.existingCopy(found);
        expect(reused!.shelfCopy!.info.bookUrl, saved.bookUrl);
        expect(reused.entries.single.chapterUrl, copy.toc.single.url);
        expect((await shelf.books()).single.charOffset, 42);
        if (first.isNotEmpty) {
          expect(await mobile.existingCopy(await find('另一位')), isNull);
        }
        html[index] = '<h1>星河</h1><main><a href="/other">第三回</a></main>';
        html['https://a.example/other'] = html['https://a.example/3']!;
        expect(await mobile.existingCopy(await find(other)), isNull);
      });
    }
    test('同名漫畫補上作者時須逐頁吻合，不以同網址取代已存圖片', () async {
      results = [thread];
      html['$thread'] = post;
      final copy = (await mobile.lookup(
        query('comic'),
        CancelToken(),
      ))!.shelfCopy!;
      final saved = await shelf.save(copy.info, copy.toc);
      Future<ChatCatalog?> match() async => mobile.existingCopy(
        (await mobile.lookup(query('comic', author: '小雨'), CancelToken()))!,
      );
      expect((await match())!.shelfCopy!.info.bookUrl, saved.bookUrl);
      html['$thread'] = post.replaceFirst('src="/2"', 'src="/4"');
      expect(await match(), isNull);
      expect((await shelf.books()).single.bookUrl, saved.bookUrl);
    });
    test('逐頁編號的漫畫若兩個網址回傳相同內容，拒絕整話以免頁碼錯位', () async {
      const site = 'https://media.example';
      const index = '$site/comic/30';
      const chapter = '$site/chapter/30/1';
      results = [Uri.parse(index)];
      html = {
        index:
            '''<h1>星河</h1><ul class="catalog-list"><li class="chapter-item">
        <a href="$chapter"><span class="lz-ep-main"><strong>1</strong></span>
        <em class="lz-ep-price">免费</em></a></li></ul>''',
        chapter: '''<title>星河 1 - 漫畫</title><main id="mainView"><ul class="comic-list">
        <li class="comic-page" data-index="1"><img alt="1 第1页" src="/1"></li>
        <li class="comic-page" data-index="2"><img alt="1 第2页" src="/copy"></li>
        </ul><p class="read-pos">1/2</p></main>''',
      };
      await expectLater(
        mobile.lookup(query('comic'), CancelToken()),
        throwsA(isA<CatalogFailure>()),
      );
      expect(calls, contains('$site/copy'));
      html[chapter] = html[chapter]!.replaceFirst('/copy', '/2');
      final found = await mobile.lookup(query('comic'), CancelToken());
      expect(found!.entries.single.pages, hasLength(2));
    });
    test('同一話按段號合併，缺段、換樓主、重號都不採用，換簽名仍須核對舊頁序', () async {
      final second = thread.resolve('/p/124');
      results = [second, thread];
      String part(int n, {int id = 73, String tag = 'old'}) =>
          '<h1>星河第3話（$n/2）</h1><div data-floor="1" data-user-id="$id"><div class="post-body"><img src="/$n?key=$tag"></div></div>';
      html['$thread'] = part(1);
      for (final bad in ['', part(1), part(2, id: 5)]) {
        html['$second'] = bad;
        await expectLater(
          mobile.lookup(query('comic'), CancelToken()),
          throwsFormatException,
        );
      }
      html['$second'] = part(2);
      final copy = (await mobile.lookup(
        query('comic'),
        CancelToken(),
      ))!.shelfCopy!;
      final saved = await shelf.save(copy.info, copy.toc);
      final row = (await shelf.provider.chapterDao.getByBook(saved.bookUrl))
          .single;
      expect(PublicBook.parts(row), [thread, second]);
      expect(PublicBook.images(row).map((u) => u.path), ['/1', '/2']);
      final client = _Pages(CancelToken(), html, calls);
      addTearDown(client.close);
      Future<String> refresh() => PublicBook.content(
        saved,
        row,
        client.token,
        force: true,
        client: client,
      );
      html['$second'] = part(2, tag: 'new').replaceFirst('/2?', '/4?');
      await expectLater(refresh(), throwsFormatException);
      expect(PublicBook.images(row).last.query, 'key=old');
      html['$second'] = part(2, tag: 'new');
      expect(await refresh(), endsWith('/2?key=new'));
      await PublicBook.rememberImages(row);
      final updated = await shelf.provider.chapterDao.getByUrl(
        saved.bookUrl,
        row.url,
      );
      expect(PublicBook.images(updated!).last.query, 'key=new');
    });
    test('不同網站補齊免費章節，收費的同話不拿來當備援，取消不入架', () async {
      results = [
        Uri.parse('https://a.example/list'),
        Uri.parse('https://b.example/list'),
      ];
      html = {
        '${results.first}': '<h1>星河</h1><main><a href="/1">第1章</a><a class="vip" href="/2">第2章</a></main>',
        '${results.last}': '<h1>星河</h1><main><a href="/2">第2章</a></main>',
        'https://a.example/1': '<h1>第1章</h1><article>${'正文' * 60}</article>',
        'https://b.example/2': '<h1>第2章</h1><article>${'正文' * 60}</article>',
      };
      final result = await mobile.lookup(
        CatalogQuery(
          ChatReply('', query('novel').reply.books, catalog: true, count: 2),
        ),
        CancelToken(),
      );
      final copy = result!.shelfCopy!;
      expect(copy.toc.map(PublicBook.primary).map((u) => u.host), [
        'a.example',
        'b.example',
      ]);
      expect(calls, isNot(contains('https://a.example/2')));
      final token = CancelToken()..cancel();
      await expectLater(
        shelf.save(copy.info, copy.toc, token: token),
        throwsFormatException,
      );
      expect(await shelf.books(), isEmpty);
    });
    test('樓主直鏈經本機去重，入架後從資料庫開漫畫仍保留完整網址', () async {
      results = [thread];
      html['$thread'] = post;
      final found = (await mobile.lookup(query('comic'), CancelToken()))!;
      expect(found.entries.single.pages.map((u) => u.path), ['/1', '/2', '/3']);
      expect(calls.join(), isNot(contains('/bad')));
      final copy = found.shelfCopy!;
      await shelf.save(copy.info, copy.toc);
      final saved = (await shelf.books()).single;
      expect(PublicBook.owns(saved), isTrue);
      final row = (await shelf.provider.chapterDao.getByBook(saved.bookUrl))
          .single;
      final source = await shelf.provider.sourceDao.getByUrl(saved.origin);
      expect(source!.enabled, isFalse);
      expect(
        await CompleteContentFetcher.fetch(source, saved, row),
        'https://forum.example/1?token=a%2Bb&p=1\nhttps://forum.example/2\nhttps://forum.example/3',
      );
    });
    test('換源指令不使用舊站，成功時更新快取，沒找到時保留原進度與正文', () async {
      const a = 'https://a.example';
      const b = 'https://b.example';
      const toc = '<h1>星河</h1><main><a href="/3">第三回</a></main>';
      results = [Uri.parse('$a/book')];
      html = {
        '$a/book': toc,
        '$a/3': '<h1>第三回</h1><article>${'舊文' * 60}</article>',
      };
      final copy = (await mobile.lookup(
        query('novel'),
        CancelToken(),
      ))!.shelfCopy!;
      final book = await shelf.save(copy.info, copy.toc);
      await shelf.provider.bookDao.upsert(
        book
          ..charOffset = 32
          ..durChapterTime = 50,
      );
      final chapters = shelf.provider.chapterDao;
      final store = ReaderChapterContentStore(
        chapterDao: chapters,
        contentDao: chapters.attachedDatabase.readerChapterContentDao,
      );
      final row = (await chapters.getByBook(book.bookUrl)).single;
      await store.saveRawContent(book: book, chapter: row, content: '舊文' * 60);
      calls.clear();
      await expectLater(
        mobile.switchSource(book, CancelToken()),
        throwsFormatException,
      );
      expect(calls, isEmpty);
      expect(await store.getRawContent(book: book, chapter: row), '舊文' * 60);
      results.add(Uri.parse('$b/book'));
      html['$b/book'] = toc.replaceFirst(
        '</main>',
        '<a href="/4">第四回</a></main>',
      );
      html['$b/3'] = '<h1>第四回</h1><article>${'新文' * 60}</article>';
      await expectLater(
        mobile.switchSource(book, CancelToken()),
        throwsFormatException,
      );
      expect((await shelf.books()).single.originName, 'a.example');
      html['$b/3'] = html['$b/3']!.replaceAll('第四回', '第三回');
      final changed = await mobile.switchSource(
        book,
        CancelToken(),
        chapter: 3,
      );
      expect(changed.originName, 'b.example');
      expect(changed.totalChapterNum, 1);
      expect(changed.latestChapterTitle, '第三回');
      expect(changed.charOffset, 32);
      expect(changed.bookUrl, book.bookUrl);
      expect((await shelf.books()).length, 1);
      expect(
        PublicBook.primary((await chapters.getByBook(book.bookUrl)).single)
            .host,
        'b.example',
      );
      expect(await store.getRawContent(book: book, chapter: row), '新文' * 60);
      expect(calls.join(), isNot(contains('a.example')));
      await expectLater(
        shelf.save(copy.info, copy.toc, updating: true, checkedAgainst: [row]),
        throwsFormatException,
      );
      expect(
        PublicBook.primary((await chapters.getByBook(book.bookUrl)).single)
            .host,
        'b.example',
      );
    });
    test('漫畫換源拒絕少頁和錯序，核對通過才儲存整話網址', () async {
      const a = 'https://a.example';
      const b = 'https://b.example';
      String page(String order) =>
          '<h1>星河 第3話</h1><article>${order.split('').map((n) => '<img src="/$n">').join()}</article>';
      results = [Uri.parse('$a/issue')];
      html['$a/issue'] = page('123');
      final copy = (await mobile.lookup(
        query('comic'),
        CancelToken(),
      ))!.shelfCopy!;
      final book = await shelf.save(copy.info, copy.toc);
      results = [Uri.parse('$b/issue')];
      Future<List<String>> pages() async => PublicBook.images(
        (await shelf.provider.chapterDao.getByBook(book.bookUrl)).single,
      ).map((u) => '$u').toList();
      for (final order in ['12', '132']) {
        html['$b/issue'] = page(order);
        await expectLater(
          mobile.switchSource(book, CancelToken()),
          throwsFormatException,
        );
        expect(await pages(), ['$a/1', '$a/2', '$a/3']);
      }
      html['$b/issue'] = page('123');
      await mobile.switchSource(book, CancelToken());
      expect(await pages(), ['$b/1', '$b/2', '$b/3']);
    });
    test('第二次工具搜尋的候選能核對，成功後不另送搜尋請求', () async {
      final hit = Uri.parse('https://second.example/book');
      final catalog = MobileCatalog(
        shelf,
        candidates: [
          for (var i = 0; i < 19; i++) Uri.parse('https://$i.example/miss'),
          hit,
        ],
        openPages: (t) => _Pages(t, html, calls),
        search: (_, _) async => fail('已經找到目標章節'),
      );
      html['$hit'] = '<h1>星河</h1><main><a href="/3">第三回</a></main>';
      html['https://second.example/3'] =
          '<h1>第三回</h1><article>${'正文' * 60}</article>';
      final found = await catalog.lookup(query('novel'), CancelToken());
      expect(found!.entries.single.url!.host, 'second.example');
    });
    test('較新的目錄有收費章，第二次搜尋不能用較舊章節冒充最新', () async {
      final fromTool = Uri.parse('https://tool.example/book');
      final fromSearch = Uri.parse('https://search.example/book');
      final catalog = MobileCatalog(
        shelf,
        candidates: [fromTool],
        openPages: (t) => _Pages(t, html, calls),
        search: (q, t) async => [
          for (var i = 0; i < 9; i++) Uri.parse('https://$i.example/miss'),
          fromSearch,
        ],
      );
      html = {
        '$fromTool': '<h1>星河</h1><main><a class="vip" href="/4">第4章</a></main>',
        '$fromSearch': '<h1>星河</h1><main><a href="/3">第3章</a></main>',
        'https://search.example/3':
            '<h1>第3章</h1><article>${'舊文' * 60}</article>',
      };
      await expectLater(
        catalog.lookup(query('novel'), CancelToken()),
        throwsFormatException,
      );
      expect(calls, isNot(contains('https://search.example/3')));
      final reply = ChatReply(
        '',
        query('novel').reply.books,
        catalog: true,
        count: 2,
      );
      await expectLater(
        lookupCatalog(reply, CancelToken(), [
          (_, _) async => const ChatCatalog('舊站', [CatalogEntry('第3章')]),
          catalog.lookup,
        ]),
        throwsFormatException,
      );
    });
    test('續讀先查已記錄目錄，失效才重搜，換域名補章保留快取鍵與字元位置', () async {
      const site = 'https://a.example';
      const next = 'https://b.example';
      String toc(List<int> chapters) =>
          '<h1>星河</h1><main>${chapters.map((n) => '<a href="/$n">第$n章</a>').join()}</main>';
      String chapter(int n) => '<h1>第$n章</h1><article>${'正文' * 60}</article>';
      results = [Uri.parse('$site/book')];
      html = {
        '$site/book': toc([3, 1]),
        '$site/3': chapter(3),
      };
      final copy = (await mobile.lookup(
        query('novel'),
        CancelToken(),
      ))!.shelfCopy!;
      final book = await shelf.save(copy.info, copy.toc);
      await shelf.provider.bookDao.upsert(
        book
          ..chapterIndex = 1
          ..durChapterTime = 90
          ..durChapterTitle = '第3章'
          ..charOffset = 43,
      );
      searches.clear();
      final token = CancelToken();
      final checked = await shelf.resume(
        book.bookUrl,
        token,
        check: (b) => mobile.check(b, token),
      );
      expect(checked!.notice, contains('沒有新增'));
      expect(searches, isEmpty);
      results = [Uri.parse('$next/new')];
      html = {
        '$next/new': toc([1, 2, 3]),
        '$next/3': chapter(3),
      };
      final fixed = await shelf.resume(
        book.bookUrl,
        token,
        check: (b) => mobile.check(b, token),
      );
      expect(searches.single, isNot(contains('第3章')));
      expect(fixed!.book.chapterIndex, 2);
      expect(fixed.notice, contains('沒有新增'));
      expect(fixed.book.charOffset, 43);
      expect(PublicBook.indexes(fixed.book).first.host, 'b.example');
      final rows = await shelf.provider.chapterDao.getByBook(book.bookUrl);
      expect(rows.map((r) => r.title), ['第1章', '第2章', '第3章']);
      expect(rows.last.url, '$site/3');
      expect(PublicBook.primary(rows.last).toString(), '$next/3');
      expect(await shelf.chapterIndex(book, rows.last.url), 2);
      html['$next/new'] = toc([1, 2, 3, 4]);
      html['$next/4'] = chapter(4);
      expect((await mobile.check(fixed.book, token)).newChapterCount, 1);
      html.clear();
      results.clear();
      final offline = await shelf.resume(
        book.bookUrl,
        token,
        check: (b) => mobile.check(b, token),
      );
      expect(offline!.notice, contains('無法確認'));
      expect(offline.book.charOffset, 43);
    });
    test('已記錄的單篇貼文仍會重搜，目錄頁可直接判斷沒有更新', () async {
      const postSite = 'https://post.example';
      const directorySite = 'https://directory.example';
      CatalogQuery authored(String author) => CatalogQuery(
        ChatReply(
          '',
          [(title: '星河', author: author, kind: 'novel')],
          catalog: true,
          count: 1,
        ),
      );
      String chapter(int n) =>
          '<h1>星河 第$n章</h1><article>${'正文' * 60}</article>';
      results = [Uri.parse('$postSite/3')];
      html = {'$postSite/3': chapter(3)};
      final postCopy = (await mobile.lookup(
        authored('作者甲'),
        CancelToken(),
      ))!.shelfCopy!;
      final post = await shelf.save(postCopy.info, postCopy.toc);
      searches.clear();
      results = [Uri.parse('$directorySite/list')];
      html = {
        '$directorySite/list': '<h1>星河</h1><main><a href="/3">第3章</a></main>',
        '$directorySite/3': chapter(3),
      };
      await shelf.resume(
        post.bookUrl,
        CancelToken(),
        check: (book) => mobile.check(book, CancelToken()),
      );
      expect(searches, isNotEmpty);

      final directoryCopy = (await mobile.lookup(
        authored('作者甲'),
        CancelToken(),
      ))!.shelfCopy!;
      final directory = await shelf.save(directoryCopy.info, directoryCopy.toc);
      searches.clear();
      await shelf.resume(
        directory.bookUrl,
        CancelToken(),
        check: (book) => mobile.check(book, CancelToken()),
      );
      expect(searches, isEmpty);
    });
    test('未設定獨立搜尋時不另送聊天請求', () async {
      final go = MobileCatalog(shelf, openPages: (t) => _Pages(t, html, calls));
      await expectLater(
        go.lookup(query('comic'), CancelToken()),
        throwsA(
          isA<CatalogFailure>().having((e) => e.message, '原因', contains('搜尋')),
        ),
      );
      expect(calls, isEmpty);
    });
    test('無搜尋引文與網頁無法核對分開提示，不洩漏來源網址', () async {
      Future<ChatCatalog?> lookup() =>
          lookupCatalog(query('comic').reply, CancelToken(), [mobile.lookup]);
      await expectLater(
        lookup(),
        throwsA(
          isA<CatalogFailure>().having(
            (e) => e.message,
            '原因',
            contains('沒有回傳'),
          ),
        ),
      );
      results = [thread];
      await expectLater(
        lookup(),
        throwsA(
          isA<CatalogFailure>().having(
            (e) => e.message,
            '原因',
            allOf(contains('1 個網頁來源'), isNot(contains(thread.host))),
          ),
        ),
      );
      expect(await shelf.books(), isEmpty);
    });
    test('最新話已驗證，較舊一話收費時保留最新話，指定收費章仍失敗', () async {
      final list = Uri.parse('https://comic.example/list');
      results = [list];
      html['$list'] = '<h1>一人之下</h1><main><a class="vip" href="/2">第2话</a><a href="/3">第3话</a></main>';
      html['https://comic.example/3'] =
          '<h1>一人之下 第3话</h1><article><img src="/a"><img src="/b"></article>';
      const work = (title: '一人之下', author: '米二', kind: 'comic');
      final reply = const ChatReply('漫畫', [work]).resolve('一人之下漫画', []);
      final result = await lookupCatalog(reply, CancelToken(), [mobile.lookup]);
      expect(result!.entries.single.number, 3);
      expect(result.entries.single.pages.map((u) => u.path), ['/a', '/b']);
      expect(result.shelfCopy!.toc.first.isVip, isTrue);
      await expectLater(
        mobile.lookup(
          CatalogQuery(reply.resolve('第2话', [work])),
          CancelToken(),
        ),
        throwsFormatException,
      );
      expect(calls, isNot(contains('https://comic.example/2')));
    });
    test('已知更新下限和收費標記阻止誤報，不抓受限章節', () async {
      results = [Uri.parse('https://a.example/book')];
      html['${results.single}'] =
          '<h1>星河</h1><main><a class="vip" href="/3">第3章</a></main>';
      await expectLater(
        mobile.lookup(query('novel'), CancelToken()),
        throwsFormatException,
      );
      await expectLater(
        mobile.lookup(query('novel')..minimumLatest = 4, CancelToken()),
        throwsFormatException,
      );
      expect(calls, ['${results.single}', '${results.single}']);
      expect(await shelf.books(), isEmpty);
    });
  });
}
