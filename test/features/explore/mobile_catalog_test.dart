import 'dart:async';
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
import 'package:night_reader/core/models/book/book_base.dart';
import 'package:night_reader/core/models/book/book_chapter.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/reader_agent/site_blacklist.dart';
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
  final toolLists = <List<String>>[];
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
    toolLists.add([
      for (final tool in tools) (tool['function'] as Map)['name'] as String,
    ]);
    if (script.isEmpty) return {'content': ''};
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

class _SiteModel extends _Model {
  _SiteModel(List<Uri> urls, this.scripts, {this.barrier}) : super(urls, []);
  final Map<String, _Model> scripts;
  final Completer<void>? barrier;
  final fourStarted = Completer<void>();
  final active = <String, CancelToken>{};
  @override
  Future<Map> complete(
    List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>> tools,
    CancelToken token,
  ) async {
    final rows =
        jsonDecode(messages[1]['content'] as String)['results'] as List;
    if (rows.isEmpty) {
      expect(tools.map((t) => t['function']['name']), ['search_web']);
      return super.complete(messages, tools, token);
    }
    final host = rows.map((r) => r['host'] as String).toSet().single;
    expect(
      tools.map((t) => t['function']['name']),
      isNot(contains('search_web')),
    );
    active[host] = token;
    if (active.length == 4 && !fourStarted.isCompleted) fourStarted.complete();
    if (barrier != null) {
      if (active.length == scripts.length && !barrier!.isCompleted) {
        barrier!.complete();
      }
      await barrier!.future.timeout(const Duration(seconds: 2));
    }
    return scripts[host]!.complete(messages, tools, token);
  }

  @override
  void close() {
    for (final script in scripts.values) {
      script.close();
    }
    super.close();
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

class _OfflineSearch extends _Model {
  _OfflineSearch(super.candidates, super.script);
  @override
  Future<List<Uri>> search(String query, CancelToken token) async {
    throw const AgentFailure('搜尋暫時無法使用');
  }
}

class _StatusNetwork implements HttpClientAdapter {
  _StatusNetwork(this.status);
  final int status;
  final paths = <String>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    paths.add(options.uri.toString());
    final robots = options.uri.path == '/robots.txt';
    return ResponseBody.fromString(
      robots ? '' : '<html>公開頁面</html>',
      robots ? status : 200,
      headers: {
        Headers.contentTypeHeader: ['text/html; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _WaitingModel extends _Model {
  _WaitingModel(List<Uri> candidates) : super(candidates, []);
  final started = Completer<CancelToken>();

  @override
  Future<Map> complete(
    List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>> tools,
    CancelToken token,
  ) async {
    started.complete(token);
    throw await token.whenCancel;
  }
}

class _SlowPages extends _Pages {
  _SlowPages(super.token, super.html, super.calls, this.started);
  final List<CancelToken> started;

  @override
  Future<String> read(Uri uri) async {
    if (!uri.host.startsWith('slow')) return super.read(uri);
    started.add(token!);
    throw await token!.whenCancel;
  }
}

class _Pages extends PublicPages {
  _Pages(super.token, this.html, this.calls, {this.waitForChapter});
  final Future<void>? waitForChapter;
  final Map<String, String> html;
  final List<String> calls;
  @override
  Future<String> read(Uri uri) async {
    calls.add('$uri');
    if (waitForChapter != null && uri.path == '/1') await waitForChapter;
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
  test('隱藏的登入彈窗不視為付費牆，可見的密碼欄仍拒絕整頁', () {
    final uri = Uri.parse('https://work.example/chapter/1');
    const html =
        '<div style="display: none"><form><input type="password"></form><img src="/login.jpg"></div>'
        '<h1>星河 第1话</h1><main>'
        '<img data-original="/1.jpg" src="/blank.gif">'
        '<img data-original="/2.jpg" src="/blank.gif"></main>';
    expect(PublicChapterPage(uri, html).images().map((u) => u.path), [
      '/1.jpg',
      '/2.jpg',
    ]);
    for (final marker in [
      'hidden',
      'aria-hidden="true"',
      'style="visibility: hidden !important;"',
    ]) {
      final page = PublicChapterPage(
        uri,
        html.replaceFirst('style="display: none"', marker),
      );
      expect(page.imageGroups, hasLength(1));
      expect(page.doc.querySelector('input'), isNull);
    }
    for (final visible in [
      html.replaceFirst('style="display: none"', ''),
      html.replaceFirst('display: none', '--display: none'),
      '<aside class="paywall"></aside>$html',
      '<aside hidden data-paywall></aside>$html',
    ]) {
      expect(() => PublicChapterPage(uri, visible), throwsFormatException);
    }
  });
  test('robots.txt 不可用時可讀公開頁面，限流與伺服器錯誤仍停止抓取', () async {
    final uri = Uri.parse('https://images.example/chapter/1');
    final network = _StatusNetwork(403);
    final pages = PublicPages(
      CancelToken(),
      client: Dio()..httpClientAdapter = network,
      respectRobots: true,
    );
    expect(await pages.read(uri), contains('公開頁面'));
    expect(network.paths.first, 'https://images.example/robots.txt');
    for (final status in [429, 500]) {
      final failed = _StatusNetwork(status);
      final denied = PublicPages(
        CancelToken(),
        client: Dio()..httpClientAdapter = failed,
        respectRobots: true,
      );
      await expectLater(denied.read(uri), throwsA(isA<DioException>()));
      expect(failed.paths, ['https://images.example/robots.txt']);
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
      PublicPages.allowed('User-agent: NReader\nDisallow: /', uri),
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
      SiteBlacklist.resetForTesting();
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
    test('綁定已失效時，跨站搜尋和更新都要求重選，不使用預設服務', () async {
      await const AgentConfig(
        baseUrl: 'https://default.example',
        model: 'default',
      ).save();
      final catalog = MobileCatalog(
        shelf,
        modelChoice: (serviceId: 'deleted', model: 'other'),
        openPages: (token) => _Pages(token, html, calls),
      );
      final unavailable = throwsA(
        isA<CatalogFailure>().having(
          (e) => e.message,
          '提示',
          contains('重新选择 API'),
        ),
      );
      await expectLater(
        catalog.lookup(query('novel'), CancelToken()),
        unavailable,
      );
      final book = PublicBook.create('星河', '', false)
        ..putVariable('public.mapped', '1');
      await expectLater(catalog.check(book, CancelToken()), unavailable);
      expect(calls, isEmpty);
    });
    for (final fast in [true, false]) {
      test('网站过滤器在预载和 AI 核对前按预设及手动规则排除旧候选（fastPath: $fast）', () async {
        await SiteBlacklist.edit('blocked.example');
        final model = _Model(
          [
            Uri.parse('https://m.ac.qq.com/book'),
            Uri.parse('https://new.blocked.example/book'),
            Uri.parse('https://read.example/book'),
          ],
          [
            (
              'inspect_pages',
              {
                'ids': [0],
              },
            ),
          ],
        );
        addTearDown(model.close);
        final catalog = MobileCatalog(
          shelf,
          services: model,
          fastPath: fast,
          candidates: [
            Uri.parse('https://old.blocked.example/book'),
            Uri.parse('https://tieba.baidu.com/p/1'),
          ],
          openPages: (t) => _Pages(t, html, calls),
        );
        await expectLater(
          catalog.lookup(query('novel'), CancelToken()),
          throwsA(isA<CatalogFailure>()),
        );
        expect(calls, isNotEmpty);
        expect(calls.toSet(), {'https://read.example/book'});
        expect(model.messagesSeen.first, contains('read.example'));
        expect(model.messagesSeen.first, isNot(contains('blocked.example')));
        expect(model.messagesSeen.first, isNot(contains('tieba.baidu.com')));
      });
      test('沒有其他候選時保留搜尋服務錯誤（fastPath: $fast）', () async {
        final model = _OfflineSearch([], []);
        addTearDown(model.close);
        final catalog = MobileCatalog(
          shelf,
          services: model,
          fastPath: fast,
          openPages: (t) => _Pages(t, html, calls),
        );
        await expectLater(
          catalog.lookup(query('novel'), CancelToken()),
          throwsA(
            isA<CatalogFailure>().having(
              (e) => e.message,
              'message',
              '搜尋暫時無法使用',
            ),
          ),
        );
        expect(model.messagesSeen, isEmpty);
        expect(calls, isEmpty);
      });
    }

    test('不同站点并行核对，单站共享编号空间，结果和缓存独立且可恢复', () async {
      _Model script() => _Model([], [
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
            'target': 1,
            'ranges': [
              [1, 1, 3],
            ],
          },
        ),
        (
          'send_to_reader',
          {
            'choices': [0],
          },
        ),
      ]);
      final model = _SiteModel(
        [
          Uri.https('a.example', '/book'),
          Uri.https('b.example', '/book'),
          Uri.https('a.example', '/other'),
          Uri.https('ac.qq.com', '/book'),
        ],
        {'a.example': script(), 'b.example': script()},
        barrier: Completer<void>(),
      );
      addTearDown(model.close);
      for (final host in model.scripts.keys) {
        html['https://$host/book'] =
            '<h1>星河</h1><main><a href="/3">第三回</a></main>';
        html['https://$host/3'] =
            '<h1>第三回</h1><article>${'正文' * 60}$host</article>';
      }
      final found = (await MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      ).lookup(query('novel'), CancelToken()))!;
      expect(model.active.values.toSet(), hasLength(2));
      expect(model.searches, hasLength(1));
      expect(found.source, 'a.example');
      expect(found.alternatives.single.source, 'b.example');
      for (final item in [found, ...found.alternatives]) {
        expect(item.inspectedPages.keys.map((url) => url.host).toSet(), {
          item.source,
        });
        expect(item.verifiedText.values.single, contains(item.source));
        expect(MobileCatalog.sourceSample(item)!.detail.host, item.source);
      }
      final restored = ChatCatalog.tryFromJson(
        jsonDecode(jsonEncode(found.toJson())) as Map,
      )!;
      expect(
        MobileCatalog.sourceSample(restored.alternatives.single)!.chapter.host,
        'b.example',
      );
      expect(restored.alternatives.single.verifiedText, isEmpty);
      expect(await shelf.books(), isEmpty);
      final selected = found.alternatives.single;
      final copy = selected.shelfCopy!;
      final saved = await shelf.save(
        copy.info,
        copy.toc,
        checkedAgainst: selected.checkedAgainst,
        verifiedText: selected.verifiedText,
      );
      final dao = shelf.provider.chapterDao;
      final row = (await dao.getByBook(saved.bookUrl)).single;
      expect(saved.originName, 'b.example');
      expect(PublicBook.primary(row).host, 'b.example');
      final store = ReaderChapterContentStore(
        chapterDao: dao,
        contentDao: dao.attachedDatabase.readerChapterContentDao,
      );
      expect(
        (await store.getContentEntry(book: saved, chapter: row))!.content,
        contains('b.example'),
      );
    });

    for (final cancel in [true, false]) {
      test(
        '六站最多同时核对四站，${cancel ? '取消同时中止四站且不再派工' : '空出名额后继续核对余下站点'}',
        () async {
          final urls = [
            for (var i = 0; i < 6; i++) Uri.https('s$i.example', '/book'),
          ];
          final release = Completer<void>();
          final model = _SiteModel(urls, {
            for (final url in urls) url.host: _Model([], []),
          }, barrier: release);
          addTearDown(model.close);
          final token = CancelToken();
          final job = MobileCatalog(
            shelf,
            services: model,
            openPages: (t) => _Pages(t, html, calls),
          ).lookup(query('novel'), token);
          final done = expectLater(
            job,
            throwsA(cancel ? isA<DioException>() : isA<CatalogFailure>()),
          );
          await model.fourStarted.future.timeout(const Duration(seconds: 2));
          expect(model.active.keys, urls.take(4).map((u) => u.host));
          if (cancel) {
            token.cancel();
          } else {
            release.complete();
          }
          await done.timeout(const Duration(seconds: 2));
          if (!release.isCompleted) release.complete();
          expect(model.active, hasLength(cancel ? 4 : 6));
          expect(model.active.values.every((t) => t.isCancelled), isTrue);
          expect(await shelf.books(), isEmpty);
        },
      );
    }

    test('多站都未命中后主代理可改用别名，只分派新页面', () async {
      final initial = [
        Uri.https('a.example', '/wrong'),
        Uri.https('b.example', '/wrong'),
      ];
      final model = _SiteModel(initial, {
        for (final host in ['a.example', 'b.example']) host: _Model([], []),
      });
      addTearDown(model.close);
      model.script.add(('search_web', {'query': '星系'}));
      html['https://a.example/book'] =
          '<h1>星河</h1><main><a href="/3">第3章</a></main>';
      html['https://a.example/3'] =
          '<h1>第3章</h1><article>${'正文' * 60}</article>';
      final catalog = MobileCatalog(
        shelf,
        services: model,
        fastPath: true,
        openPages: (t) => _Pages(t, html, calls),
        onActivity: (event) {
          if (event.title.startsWith('子代理核对完成')) {
            initial.add(Uri.https('a.example', '/book'));
          }
        },
      );
      final result = await catalog.lookup(query('novel'), CancelToken());
      expect(result!.source, 'a.example');
      expect(model.searches.toSet(), hasLength(2));
      expect(
        model.scripts.values.every((s) => s.messagesSeen.length == 1),
        isTrue,
      );
    });

    test('多个站点按核对章数排序，同数维持搜索顺序', () async {
      for (final host in ['a.example', 'b.example', 'c.example']) {
        results.add(Uri.https(host, '/book'));
        html['https://$host/book'] =
            '<h1>星河</h1><main><a href="/2">第2章</a><a href="/3">第3章</a></main>';
        for (final n in [if (host != 'a.example') 2, 3]) {
          html['https://$host/$n'] =
              '<h1>第$n章</h1><article>${'正文' * 60}</article>';
        }
      }
      final hit = (await mobile.lookup(
        CatalogQuery(
          const ChatReply(
            '',
            [(title: '星河', author: '', kind: 'novel')],
            catalog: true,
            count: 2,
          ),
        ),
        CancelToken(),
      ))!;
      expect(hit.source, 'b.example');
      expect(hit.alternatives.map((s) => s.source), ['c.example', 'a.example']);
      expect(hit.alternatives.last.entries, hasLength(1));
    });

    CatalogQuery firstChapter() => CatalogQuery(
      const ChatReply(
        '',
        [(title: '星河', author: '', kind: 'novel')],
        catalog: true,
        chapter: 1,
        count: 1,
      ),
    );

    test('隱藏登入彈窗不阻斷漫畫目錄與第一話圖片核對', () async {
      const origin = 'https://tuku.example';
      results.add(Uri.parse('$origin/manga/67615'));
      html['$origin/manga/67615'] = '''
        <title>拳愿阿修罗-在线漫画</title>
        <div id="login" class="mask none"><div class="login-modal">
          <div class="login-close"></div><input type="password">
        </div></div>
        <div class="chapter-wrap">
          <a href="/chapter636456/"><p>第1话 修罗</p></a>
          <a href="/chapter636457/"><p>第2话 拳愿</p></a>
        </div>''';
      html['$origin/chapter636456/'] = '''
        <title>拳愿阿修罗第1话-修罗</title>
        <main class="comic-list">
          <img data-original="/page/1.jpg" src="/blank.gif">
          <img data-original="/page/2.jpg" src="/blank.gif">
          <img data-original="/page/3.jpg" src="/blank.gif">
        </main>''';
      final found = await mobile.lookup(
        CatalogQuery(
          const ChatReply(
            '',
            [(title: '拳愿阿修罗', author: '', kind: 'comic')],
            catalog: true,
            chapter: 1,
            count: 1,
          ),
        ),
        CancelToken(),
      );
      expect(found?.source, 'tuku.example');
      expect(found?.entries.single.title, '第1话 修罗');
      expect(found?.entries.single.url?.path, '/chapter636456/');
      expect(found?.entries.single.pages.map((page) => page.path), [
        '/page/1.jpg',
        '/page/2.jpg',
        '/page/3.jpg',
      ]);
      expect(calls, contains('$origin/chapter636456/'));
    });

    test('指定章先核對排隊站點，保留備選並取消慢站，不必等其他站的模型', () async {
      final model = _Model([
        for (final host in ['bad', 'slow1', 'slow2', 'slow3', 'a', 'b'])
          Uri.https('$host.example', '/book'),
      ], []);
      addTearDown(model.close);
      final pending = <CancelToken>[];
      final token = CancelToken();
      addTearDown(token.cancel);
      for (final host in ['a.example', 'b.example']) {
        html['https://$host/book'] =
            '<h1>星河</h1><main><a href="/1">第1章</a></main>';
        html['https://$host/1'] = '<h1>第1章</h1><article>${'正文' * 60}</article>';
      }
      final hit = await MobileCatalog(
        shelf,
        services: model,
        fastPath: true,
        openPages: (t) => _SlowPages(t, html, calls, pending),
      ).lookup(firstChapter(), token).timeout(const Duration(seconds: 3));
      expect(hit!.source, 'a.example');
      expect(hit.alternatives.single.source, 'b.example');
      expect(hit.entries.single.number, 1);
      expect(pending, hasLength(3));
      expect(pending.every((child) => child.isCancelled), isTrue);
      expect(token.isCancelled, isFalse);
      expect(model.messagesSeen, isEmpty);
    });

    test('指定章本機全未命中仍交給各站模型，沿用已讀頁面', () async {
      final urls = [
        for (final host in ['a', 'b']) Uri.https('$host.example', '/book'),
      ];
      final model = _SiteModel(urls, {
        for (final url in urls)
          url.host: _Model([], [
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
                'target': 1,
                'ranges': [
                  [1, 1, 1],
                ],
              },
            ),
            (
              'send_to_reader',
              {
                'choices': [0],
              },
            ),
          ]),
      });
      addTearDown(model.close);
      for (final url in urls) {
        html['$url'] = '<h1>星河</h1><main><a href="/1">起点</a></main>';
        html['${url.origin}/1'] = '<h1>起点</h1><article>${'正文' * 60}</article>';
      }
      final hit = await MobileCatalog(
        shelf,
        services: model,
        fastPath: true,
        openPages: (t) => _Pages(t, html, calls),
      ).lookup(firstChapter(), CancelToken());
      expect(hit!.source, 'a.example');
      expect(hit.alternatives.single.source, 'b.example');
      expect(model.active.keys, unorderedEquals(urls.map((u) => u.host)));
      for (final url in urls) {
        expect(calls.where((u) => u == '$url'), hasLength(1));
      }
    });

    for (final cancel in [false, true]) {
      test('指定章核對遇到等待中的模型，${cancel ? '取消搜尋不回傳結果' : '其他站命中後中止模型'}', () async {
        final model = _WaitingModel([
          Uri.https('bad.example', '/book'),
          Uri.https('a.example', '/book'),
        ]);
        addTearDown(model.close);
        final token = CancelToken();
        addTearDown(token.cancel);
        html['https://a.example/book'] =
            '<h1>星河</h1><main><a href="/1">第1章</a></main>';
        html['https://a.example/1'] =
            '<h1>第1章</h1><article>${'正文' * 60}</article>';
        final job = MobileCatalog(
          shelf,
          services: model,
          fastPath: true,
          openPages: (t) =>
              _Pages(t, html, calls, waitForChapter: model.started.future),
        ).lookup(firstChapter(), token).timeout(const Duration(seconds: 3));
        final child = await model.started.future.timeout(
          const Duration(seconds: 2),
        );
        if (cancel) {
          token.cancel();
          await expectLater(job, throwsA(isA<DioException>()));
        } else {
          expect((await job)!.source, 'a.example');
          expect(token.isCancelled, isFalse);
        }
        expect(child.isCancelled, isTrue);
      });
    }

    test('快速通道保留两个可用站，失败站不干扰；锁定的更新章仍阻止旧结果', () async {
      final model = _Model([
        for (final host in [
          'a.example',
          'www.a.example',
          'b.example',
          'bad.example',
        ])
          Uri.https(host, '/book'),
      ], []);
      addTearDown(model.close);
      for (final host in ['a.example', 'b.example']) {
        html['https://$host/book'] =
            '<h1>星河</h1><main><a href="/3">第3章</a></main>';
        html['https://$host/3'] = '<h1>第3章</h1><article>${'正文' * 60}</article>';
      }
      final catalog = MobileCatalog(
        shelf,
        services: model,
        fastPath: true,
        openPages: (t) => _Pages(t, html, calls),
      );
      final hit = (await catalog.lookup(query('novel'), CancelToken()))!;
      expect(hit.source, 'a.example');
      expect(hit.alternatives.single.source, 'b.example');
      expect(model.messagesSeen.single, contains('bad.example'));
      html['https://bad.example/book'] =
          '<h1>星河</h1><main><a class="vip" href="/4">第4章</a></main>';
      final request = query('novel');
      await expectLater(
        catalog.lookup(request, CancelToken()),
        throwsA(isA<CatalogFailure>()),
      );
      expect(request.minimumLatest, 4);
    });

    test('AI 仅可添加已检查的受限页，验证页、无关编号和正常页不受影响', () async {
      final model = _SiteModel(
        [
          for (final host in [
            'paid.example',
            'captcha.example',
            'read.example',
          ])
            Uri.https(host, '/book'),
        ],
        {
          for (final host in [
            'paid.example',
            'captcha.example',
            'read.example',
          ])
            host: _Model([], [
              (
                'inspect_pages',
                {
                  'ids': [0, 1, 2],
                },
              ),
              (
                'block_sites',
                {
                  'ids': [0, 1, 2, 999],
                },
              ),
              ('search_web', {'query': '星系'}),
            ]),
        },
      );
      addTearDown(model.close);
      html = {
        'https://paid.example/book': '<div class="paywall">付费阅读</div>',
        'https://captcha.example/book': '<div class="captcha">验证码</div>',
        'https://read.example/book': '<h1>星河</h1><a href="/1">第一章</a>',
      };
      final catalog = MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      );
      await expectLater(
        catalog.lookup(query('novel'), CancelToken()),
        throwsA(isA<CatalogFailure>()),
      );
      expect(
        SiteBlacklist.entries.where((e) => e.source == 'ai').single.host,
        'paid.example',
      );
      expect(model.searches, hasLength(1));
      final seen = model.scripts['read.example']!.messagesSeen.last;
      expect(seen, isNot(contains('paid.example')));
      expect(seen, contains('read.example'));
    });

    test('工具清單固定可見，尚未編排就送入時回覆清楚狀態', () async {
      const base = 'https://tools.example';
      final model = _Model(
        [Uri.parse('$base/book')],
        [
          (
            'send_to_reader',
            {
              'choices': [0],
            },
          ),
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
              'target': 1,
              'ranges': [
                [1, 1, 3],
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
      final body = '完整正文' * 60;
      html = {
        '$base/book': '<h1>星河</h1><main><a href="/3">第三回</a></main>',
        '$base/3': '<h1>第三回</h1><article><p>$body</p></article>',
      };
      final found = await MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      ).lookup(query('novel'), CancelToken());
      expect(found!.shelfCopy!.toc.single.title, '第三回');
      const all = [
        'inspect_pages',
        'browse_links',
        'arrange_chapters',
        'send_to_reader',
        'reject_selection',
        'search_web',
      ];
      expect(model.toolLists, isNotEmpty);
      expect(
        model.toolLists.every((names) => names.toSet().containsAll(all)),
        isTrue,
      );
      expect(model.messagesSeen.join(), contains('arrange_chapters first'));
    });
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
              'target': 1,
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
              'target': 0,
              'ranges': [
                [0, 0, 1],
              ],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 1,
              'target': 0,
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
      expect(MobileCatalog.sourceSample(found), isNull);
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
              'target': 2,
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
      final sample = MobileCatalog.sourceSample(found)!;
      expect(sample.title, '星河');
      expect(sample.detail, Uri.parse('$base/comic'));
      expect(sample.chapter, Uri.parse('$base/chapter/2'));
      found.shelfCopy!.toc.last.putVariable(
        'public.primary',
        '$base/chapter/1',
      );
      expect(MobileCatalog.sourceSample(found), isNull);
      found.shelfCopy!.toc.last.putVariable('public.primary', 'https://[');
      expect(MobileCatalog.sourceSample(found), isNull);
    });
    test('試讀不可入架；半話造成章號錯位時先修正，再送出完整目錄', () async {
      const base = 'https://issues.example';
      final model = _Model(
        [Uri.parse('$base/book')],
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
              'target': 3,
              'probe': true,
              'ranges': [
                [3, 3, 18],
              ],
            },
          ),
          (
            'send_to_reader',
            {
              'choices': [0],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'target': 3,
              'ranges': [
                [1, 5, 17],
              ],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'target': 3,
              'ranges': [
                [1, 1, 17],
                [3, 3, 18],
                [5, 5, 20],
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
        '$base/book':
            '<h1>星河</h1><a href="/17">第17話</a>'
            '<a href="/extra">第17.5話</a><a href="/18">第18話</a>'
            '<a href="/old">舊版第18話</a><a href="/20">第20話</a>',
        '$base/18':
            '<h1>星河 第18話</h1><main><img src="/p1"><img src="/p2"></main>',
      };
      final found =
          await MobileCatalog(
            shelf,
            services: model,
            openPages: (t) => _Pages(t, html, calls),
          ).lookup(
            CatalogQuery(
              const ChatReply(
                '',
                [(title: '星河', author: '', kind: 'comic')],
                catalog: true,
                chapter: 18,
              ),
            ),
            CancelToken(),
          );
      expect(
        model.messagesSeen.last,
        contains('target does not match assigned chapter'),
      );
      expect(model.messagesSeen.last, contains('probe only'));
      expect(calls, isNot(contains('$base/extra')));
      expect(found!.entries.single.title, '第18話');
      expect(found.shelfCopy!.toc.map(PublicBook.number), [17, 18, 20]);
      expect(found.entries.single.pages.map((p) => p.path), ['/p1', '/p2']);
    });
    test('同目錄修正錯號保留半話、舊版、圖片與閱讀位置，局部目錄不可改號', () async {
      const base = 'https://issues.example';
      final index = Uri.parse('$base/book');
      final book = PublicBook.create('星河', '', true);
      final page = _Pages(null, html, calls);
      addTearDown(page.close);
      final reader = PublicBook(page);
      BookChapter issue(String path, int n) =>
          BookChapter(url: '$base/$path', title: '第$path話', baseUrl: '$index')
            ..putVariable('public.order', '$n');
      html['$index'] = '<h1>星河</h1>';
      for (final key in ['17.5', '18', '20', 'old']) {
        html['$base/$key'] =
            '<h1>星河 第$key話</h1><main><img src="/$key-a"><img src="/$key-b"></main>';
      }
      reader.chosenDirectories[index] = [
        issue('17', 17),
        issue('17.5', 18),
        issue('18', 19),
        issue('old', 20),
        issue('20', 21),
      ];
      final original = await reader.collect(book, [index], chapter: 18);
      final saved = await shelf.save(book, original);
      await shelf.provider.bookDao.upsert(
        saved
          ..chapterIndex = 1
          ..durChapterTime = 42
          ..charOffset = 1,
      );
      final previous = await shelf.provider.chapterDao.getByBook(book.bookUrl);
      reader.chosenDirectories[index] = [issue('17', 17), issue('18', 18)];
      await expectLater(
        reader.collect(book, [index], previous: previous, chapter: 18),
        throwsFormatException,
      );
      reader.chosenDirectories[index] = [
        issue('16', 16),
        issue('17', 17),
        issue('18', 18),
        issue('20', 20),
      ];
      final corrected = await reader.collect(
        book,
        [index],
        previous: previous,
        chapter: 18,
      );
      expect(previous.map(PublicBook.number), [17, 18, 19, 20, 21]);
      expect(corrected.map(PublicBook.number), [16, 17, null, 18, null, 20]);
      expect(corrected.skip(1).map((r) => r.url), previous.map((r) => r.url));
      expect(PublicBook.sameVerifiedImages(previous[1], corrected[2]), isTrue);
      expect(PublicBook.images(corrected[3]).first.path, '/18-a');
      // A different chapter finishes preloading during the model call.
      final preloaded = previous.last.copyWith();
      await PublicBook.content(saved, preloaded, null, client: page);
      final updated = await shelf.save(
        book,
        corrected,
        checkedAgainst: previous,
      );
      expect(updated.chapterIndex, 2);
      expect(updated.charOffset, 1);
      expect(updated.durChapterTitle, '第17.5話');
      expect(
        await PublicBook.content(updated, corrected[4], null, client: page),
        contains('/old-a'),
      );
      final stored = await shelf.provider.chapterDao.getByBook(book.bookUrl);
      expect(PublicBook.sameVerifiedImages(preloaded, stored.last), isTrue);
      expect(PublicBook.number(stored.last), 20);
      expect(PublicBook.images(corrected.last), isEmpty);
      await expectLater(
        shelf.save(updated, previous, checkedAgainst: previous),
        throwsFormatException,
      );
      // A later refresh owns a new session, with no earlier query's latest
      // number or manually selected directory.
      final refreshed = await PublicBook(page)
          .collect(updated, [index], previous: stored, updating: true);
      expect(refreshed.map(PublicBook.number), [16, 17, null, 18, null, 20]);
      expect(refreshed.map((r) => r.url), stored.map((r) => r.url));
      await shelf.save(updated, refreshed, checkedAgainst: stored);
      final conflicting = refreshed.last.copyWith()
        ..putVariable('public.hashes', '["changed"]');
      await shelf.provider.chapterDao.updateFetchedChapter(conflicting);
      await expectLater(
        shelf.save(updated, stored, checkedAgainst: stored),
        throwsFormatException,
      );
      final latest = await shelf.provider.chapterDao.getByBook(book.bookUrl);
      expect(PublicBook.sameVerifiedImages(conflicting, latest.last), isTrue);
    });
    test('換源後按目前網址重編章號，原網址仍用於圖片快取和進度', () async {
      const base = 'https://new.example';
      final index = Uri.parse('$base/book');
      final book = PublicBook.create('星河', '', true)
        ..putVariable('public.mapped', '1');
      final page = _Pages(null, html, calls);
      addTearDown(page.close);
      final reader = PublicBook(page);
      BookChapter chapter(int n) =>
          BookChapter(url: '$base/$n', title: '第$n話', baseUrl: '$index')
            ..putVariable('public.order', '$n');
      html['$index'] = '<h1>星河</h1>';
      html['$base/2'] =
          '<h1>星河 第2話</h1><article><img src="/a"><img src="/b"></article>';
      final previous = [
        chapter(1),
        chapter(2).copyWith(url: 'https://old.example/2')
          ..putVariable('public.primary', '$base/2')
          ..putVariable('public.order', '3'),
      ];
      reader.chosenDirectories[index] = [chapter(1), chapter(2)];
      final toc = await reader.collect(
        book,
        [index],
        previous: previous,
        chapter: 2,
      );
      expect(toc.map(PublicBook.number), [1, 2]);
      expect(toc.last.url, previous.last.url);
      expect(PublicBook.primary(toc.last), Uri.parse('$base/2'));
      expect(PublicBook.images(toc.last).map((u) => u.path), ['/a', '/b']);
      final persisted = await shelf.save(book, toc);
      expect(await shelf.chapterIndex(persisted, previous.last.url), 1);
    });
    test('反序目錄檢查更新可校正末章號，只有原末章後的新網址計入新增', () async {
      const base = 'https://updates.example';
      final index = Uri.parse('$base/book');
      final book = PublicBook.create('星河', '', true)
        ..readConfig = ReadConfig(reverseToc: true);
      final page = _Pages(null, html, calls);
      addTearDown(page.close);
      final reader = PublicBook(page);
      final paths = ['1', '1.5', '2', '3'];
      html['$index'] =
          '<h1>星河</h1>${paths.map((p) => '<a href="/$p">第$p話</a>').join()}';
      for (final p in paths) {
        html['$base/$p'] =
            '<h1>星河 第$p話</h1><main><img src="/$p-a"><img src="/$p-b"></main>';
      }
      reader.chosenDirectories[index] = [
        for (final (i, p) in paths.indexed)
          BookChapter(url: '$base/$p', baseUrl: '$index', title: '第$p話')
            ..putVariable('public.order', '${i + 1}'),
      ];
      final saved = await shelf.save(book, await reader.collect(book, [index]));
      final model = _OfflineSearch([], [
        for (final end in [4, 5]) ...[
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
              'target': end,
              'ranges': [
                [1, 1, 1],
                [3, end, 2],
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
      ]);
      addTearDown(model.close);
      final catalog = MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      );
      expect((await catalog.check(saved, CancelToken())).newChapterCount, 0);
      final initial = jsonDecode(model.messagesSeen.first) as List;
      expect(jsonDecode(initial.last['content'])['inspect_first'], 0);
      final chapters = shelf.provider.chapterDao;
      final rows = await chapters.getByBook(saved.bookUrl);
      expect(rows.map(PublicBook.number), [3, 2, null, 1]);
      expect(rows.map((r) => r.url), paths.reversed.map((p) => '$base/$p'));
      html['$index'] = '${html['$index']}<a href="/4">第4話</a>';
      html['$base/4'] =
          '<h1>星河 第4話</h1><main><img src="/4-a"><img src="/4-b"></main>';
      expect((await catalog.check(saved, CancelToken())).newChapterCount, 1);
      expect((await chapters.getByBook(saved.bookUrl)).map(PublicBook.number), [
        4,
        3,
        2,
        null,
        1,
      ]);
    });
    test('長目錄核對末章章號，試讀與重新編排各自核對下一章連結', () async {
      const base = 'https://sequence.example';
      final model = _Model(
        [Uri.parse('$base/book')],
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
              'probe': true,
              'target': 1,
              'ranges': [
                [1, 1, 1],
              ],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'target': 1,
              'last_number': 52,
              'ranges': [
                [1, 51, 1],
              ],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'target': 1,
              'last_number': 52,
              'ranges': [
                [1, 50, 1],
                [51, 51, 52],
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
      html['$base/book'] =
          '<h1>星河</h1>${[for (var i = 1; i <= 52; i++)
            if (i != 51) '<a href="/c$i">第$i話</a>'].join()}'
          '<a href="/extra">第52.5話</a><h2>舊版</h2>'
          '<a href="/v54">54</a><a href="/v53">53</a>';
      html['$base/c1'] = '<h1>星河 第1話</h1><main><img src="/a"><img src="/b"></main><a rel="next" href="/c2">繼續</a>';
      final found =
          await MobileCatalog(
            shelf,
            services: model,
            openPages: (t) => _Pages(t, html, calls),
          ).lookup(
            CatalogQuery(
              const ChatReply(
                '',
                [(title: '星河', author: '', kind: 'comic')],
                catalog: true,
                chapter: 1,
              ),
            ),
            CancelToken(),
          );
      expect(model.messagesSeen.last, contains('confirm last_number'));
      final inspected = jsonDecode(model.messagesSeen[1]) as List;
      expect(jsonDecode(inspected.last['content']).single['numeric_runs'], [
        [1, 50, 1],
        [54, 53, 53],
      ]);
      expect(model.messagesSeen.last, contains('no readable content groups'));
      expect(found!.shelfCopy!.toc, hasLength(51));
      expect(PublicBook.number(found.shelfCopy!.toc.last), 52);
    });
    test('長目錄同時缺連結和章號，先提示模型，確認非正文後才略過', () async {
      const base = 'https://gap.example';
      final model = _Model(
        [Uri.parse('$base/book')],
        [
          (
            'inspect_pages',
            {
              'ids': [0],
            },
          ),
          for (final reviewed in [false, true])
            (
              'arrange_chapters',
              {
                'page': 0,
                'target': 1,
                'last_number': 53,
                'ranges': [
                  [1, 25, 1],
                  [27, 53, 27],
                ],
                if (reviewed) 'omit': [26],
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
      html['$base/book'] =
          '<h1>星河</h1>${[for (var i = 1; i <= 53; i++) '<a href="/c$i">${i == 26 ? '紀念插圖' : '第$i話'}</a>'].join()}';
      html['$base/c1'] =
          '<h1>星河 第1話</h1><main><img src="/a"><img src="/b"></main>';
      final found =
          await MobileCatalog(
            shelf,
            services: model,
            openPages: (t) => _Pages(t, html, calls),
          ).lookup(
            CatalogQuery(
              const ChatReply(
                '',
                [(title: '星河', author: '', kind: 'comic')],
                catalog: true,
                chapter: 1,
              ),
            ),
            CancelToken(),
          );
      expect(model.messagesSeen[2], contains('review skipped links'));
      expect(model.messagesSeen[2], contains('紀念插圖'));
      expect(found!.shelfCopy!.toc, hasLength(52));
      expect(PublicBook.number(found.shelfCopy!.toc[25]), 27);
    });
    test('模型按圖注頁碼選取圖片順序，錯序、重複與缺頁均不可送入閱讀器', () async {
      const base = 'https://art.example';
      final model = _Model(
        [Uri.parse('$base/issue')],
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
              'target': 0,
              'ranges': [
                [0, 0, 3],
              ],
            },
          ),
          (
            'send_to_reader',
            {
              'choices': [0],
            },
          ),
          for (final order in [
            [1, 2, 3],
            [2, 2, 1],
            [2, 3],
            [2, 3, 1],
          ])
            (
              'send_to_reader',
              {
                'choices': [0],
                'page_order': order,
              },
            ),
        ],
      );
      addTearDown(model.close);
      html['$base/issue'] =
          '<h1>星河 第3話</h1><article>${[3, 1, 2].map((n) => '<img alt="第三話 Page $n secret" src="/$n">').join()}</article>';
      final catalog = MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      );
      final found = (await catalog.lookup(query('comic'), CancelToken()))!;
      expect(model.messagesSeen.last, contains('caption_numbers'));
      expect(model.messagesSeen.last, contains('page_order required'));
      expect(model.messagesSeen.last, isNot(contains('secret')));
      expect(
        'invalid page_order'.allMatches(model.messagesSeen.last),
        hasLength(3),
      );
      expect(found.entries.single.pages.map((u) => u.path), ['/1', '/2', '/3']);
      final copy = found.shelfCopy!;
      final saved = await shelf.save(copy.info, copy.toc);
      final row = (await shelf.provider.chapterDao.getByBook(saved.bookUrl))
          .single;
      html['$base/issue'] = html['$base/issue']!.replaceAll('">', '?new">');
      final page = _Pages(null, html, calls);
      addTearDown(page.close);
      expect(
        await PublicBook.content(saved, row, null, force: true, client: page),
        '$base/1?new\n$base/2?new\n$base/3?new',
      );
      final stale = row.copyWith()..putVariable('public.hashes', '["stale"]');
      await PublicBook.rememberImages(stale);
      expect(
        PublicBook.sameVerifiedImages(
          row,
          (await shelf.provider.chapterDao.getByBook(saved.bookUrl)).single,
        ),
        isTrue,
      );
    });
    test('預載不得以文件順序快取亂序圖注，舊預載不得寫入另一圖片組', () async {
      const base = 'https://comic.example';
      final book = PublicBook.create('星河', '', true);
      final row = BookChapter(
        bookUrl: book.bookUrl,
        title: '第2話',
        url: '$base/2',
        baseUrl: '$base/book',
      )..putVariable('public.order', '2');
      final saved = await shelf.save(book, [row]);
      final page = _Pages(null, html, calls);
      addTearDown(page.close);
      String chapter(List<int> order) =>
          '<h1>星河 第2話</h1><article>${order.map((n) => '<img alt="Page $n" src="/p$n">').join()}</article>';
      html[row.url] = chapter([2, 1]);
      await expectLater(
        PublicBook.content(saved, row, null, client: page),
        throwsFormatException,
      );
      expect(calls, [row.url]);
      final dao = shelf.provider.chapterDao;
      Future<BookChapter> stored() async =>
          (await dao.getByBook(book.bookUrl)).single;
      expect(PublicBook.images(await stored()), isEmpty);
      html[row.url] = chapter([1, 2]);
      final stale = row.copyWith();
      await dao.updateFetchedChapter(
        row.copyWith()..putVariable('public.block', '1'),
      );
      expect(
        await PublicBook.content(saved, stale, null, client: page),
        '$base/p1\n$base/p2',
      );
      expect(PublicBook.images(await stored()), isEmpty);
      await dao.updateFetchedChapter(
        row.copyWith()..putVariable('public.pageOrder', '[2,1]'),
      );
      await PublicBook.rememberImages(stale);
      expect(PublicBook.images(await stored()), isEmpty);
      html[row.url] = chapter([2, 1]);
      expect(
        await PublicBook.content(saved, await stored(), null, client: page),
        '$base/p1\n$base/p2',
      );
      expect(PublicBook.images(await stored()), hasLength(2));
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
              'target': 0,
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
              'target': 0,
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
              'target': 3,
              'ranges': [
                [2, 999, 1],
              ],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'target': 3,
              'ranges': [
                [3, 2, 1],
                [5, 5, 2.5],
              ],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'target': 3,
              'ranges': [
                [3, 2, 1],
                [5, 5, 2],
              ],
            },
          ),
          (
            'arrange_chapters',
            {
              'page': 0,
              'target': 3,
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
              'target': 3,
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
      final history = jsonDecode(model.messagesSeen.last) as List;
      final feedback = history
          .where((m) => m['role'] == 'tool')
          .map((m) => jsonDecode(m['content'] as String))
          .whereType<Map>();
      expect(
        feedback.singleWhere(
          (m) => m['status'] == 'invalid range item',
        )['range'],
        2,
      );
      final overlap = feedback.singleWhere(
        (m) => m['status'] == 'invalid range or order',
      );
      expect(overlap['range'], 2);
      expect(overlap['must_be_greater_than'], 2);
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
    test('模型已核對的末章被鎖定時，不能用另一頁的前一章代替最新章', () async {
      const base = 'https://latest.example';
      final model = _Model(
        [Uri.parse('$base/book'), Uri.parse('$base/old')],
        [
          (
            'inspect_pages',
            {
              'ids': [0, 1],
            },
          ),
          for (final id in [0, 1])
            (
              'arrange_chapters',
              {
                'page': id,
                'target': 1,
                'ranges': [
                  [1, 1, 4 - id],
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
        '$base/book': '<h1>星河</h1><a class="vip" href="/4">第4章</a>',
        '$base/old': '<h1>星河</h1><a href="/3">第3章</a>',
        '$base/3': '<h1>星河 第3章</h1><article>${'舊文' * 60}</article>',
      };
      final request = query('novel');
      final catalog = MobileCatalog(
        shelf,
        services: model,
        openPages: (t) => _Pages(t, html, calls),
      );
      await expectLater(
        catalog.lookup(request, CancelToken()),
        throwsFormatException,
      );
      expect(request.minimumLatest, 4);
      expect(model.messagesSeen.last, contains('unreadable'));
      expect(calls, isNot(contains('$base/4')));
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
          isA<CatalogFailure>().having((e) => e.message, '原因', contains('搜索')),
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
