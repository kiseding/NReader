import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/backup/backup_service.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/reader_agent/site_blacklist.dart';
import 'package:night_reader/core/source/public_chapter_page.dart';
import 'package:night_reader/core/sync/settings_sync.dart';
import 'package:night_reader/features/explore/chat_catalog.dart';
import 'package:night_reader/features/explore/chat_reply.dart';
import 'package:night_reader/features/explore/reader_agent.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Network implements HttpClientAdapter {
  _Network(this.reply);
  final ResponseBody Function(RequestOptions) reply;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async => reply(options);
  @override
  void close({bool force = false}) {}
}

void main() {
  const config = AgentConfig(
    baseUrl: 'https://model.example/v1/',
    model: 'reader',
    key: 'model-test',
    engine: SearchEngine.tavily,
    searchKey: 'search-test',
  );
  const turns = [(role: 'user', content: '看星河第八話')];
  ResponseBody json(Object value) =>
      ResponseBody.fromString(jsonEncode(value), 200);
  ResponseBody completion(Map message) => json({
    'choices': [
      {'message': message},
    ],
  });
  ResponseBody call(String name, Map args) => completion({
    'tool_calls': [
      {
        'id': 'one',
        'type': 'function',
        'function': {'name': name, 'arguments': jsonEncode(args)},
      },
    ],
  });
  AgentServices services(
    ResponseBody Function(RequestOptions) respond, [
    AgentConfig settings = config,
  ]) {
    final s = AgentServices(
      settings,
      client: Dio()..httpClientAdapter = _Network(respond),
    );
    addTearDown(s.close);
    return s;
  }

  test('模型整理工具回傳的目錄可等 150 秒，普通對話沿用預設逾時', () async {
    final waits = <Duration?>[];
    final model = services((r) {
      waits.add(r.receiveTimeout);
      return completion({'content': 'ok'});
    });
    for (final role in ['user', 'tool']) {
      await model.complete(
        [
          {'role': role, 'content': '目錄'},
        ],
        [],
        CancelToken(),
      );
    }
    expect(waits, [null, const Duration(seconds: 150)]);
  });
  test('金鑰留在安全儲存區，舊設定不會啟用模型或同步', () async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({'ai_repair.service': 'old'});
    expect((await AgentConfig.load()).configured, isFalse);
    await config.save();
    expect((await AgentConfig.load()).searchKey, config.searchKey);
    expect((await SharedPreferences.getInstance()).getKeys(), {
      'ai_repair.service',
    });
    for (final k in [
      AgentConfig.preference,
      SiteBlacklist.preference,
      'ai_repair.service',
    ]) {
      expect(BackupService.deviceOnlyKeys, contains(k));
      expect(SettingsSync.keys, isNot(contains(k)));
    }
  });
  test('跨站工具只將主機名交給模型，金鑰及候選分開', () async {
    SharedPreferences.setMockInitialValues({});
    SiteBlacklist.resetForTesting();
    var count = 0;
    final agent = ReaderAgent(
      services((r) {
        expect(r.followRedirects, isFalse);
        if (r.uri.host == 'api.tavily.com') {
          expect(r.headers['Authorization'], 'Bearer search-test');
          return json({
            'results': [
              {'url': 'https://ac.qq.com/comic/1'},
              {'url': 'https://manga.bilibili.com/book'},
              {'url': 'https://book.example/chapters?signature=opaque'},
              {'url': 'https://book.example/other'},
              {'url': 'https://127.0.0.1/secret'},
              {'url': 'http://book.example/page'},
            ],
          });
        }
        expect(r.uri.path, '/v1/chat/completions');
        expect(r.headers['Authorization'], 'Bearer model-test');
        if (count++ == 0) return call('search_web', {'query': '星河 第八話'});
        final text = jsonEncode(r.data);
        expect('book.example'.allMatches(text), hasLength(1));
        expect(text, isNot(contains('ac.qq.com')));
        expect(text, isNot(contains('manga.bilibili.com')));
        expect(text, isNot(contains('opaque')));
        expect(text, isNot(contains('search-test')));
        return call('find_chapters', {
          'book': {'title': '星河', 'kind': 'comic'},
          'chapter': 8,
        });
      }),
    );
    final reply = ChatReply.parse(await agent.ask(turns, CancelToken()));
    expect(reply.chapter, 8);
    expect(reply.catalog, isTrue);
    expect(agent.candidates.map((u) => u.host), [
      'book.example',
      'book.example',
    ]);
    expect(count, 2);
  });
  test('同一輪查章與搜尋只執行一次查章，省去重複的外部搜尋', () async {
    var requests = 0;
    final agent = ReaderAgent(
      services((r) {
        requests++;
        return completion({
          'tool_calls': [
            {
              'id': 's',
              'function': {
                'name': 'search_web',
                'arguments': jsonEncode({'query': 'xkcd'}),
              },
            },
            {
              'id': 'c',
              'function': {
                'name': 'find_chapters',
                'arguments': jsonEncode({
                  'book': {'title': 'xkcd', 'kind': 'comic'},
                  'chapter': 353,
                }),
              },
            },
          ],
        });
      }),
    );
    expect(ChatReply.parse(await agent.ask(turns, CancelToken())).chapter, 353);
    expect(requests, 1);
  });
  test('公開漫畫以歸檔編號與永久連結確認話號', () {
    final archive = PublicChapterPage(
      Uri.https('xkcd.com', '/archive/'),
      '<title>xkcd</title><div id="middleContainer"><a href="/353/">Python</a></div>',
    );
    final row = archive.directory(comic: true).single;
    final page = PublicChapterPage(
      Uri.parse(row.url),
      '<title>xkcd: Python</title><div id="ctitle">Python</div><div id="comic"><img src="//imgs.xkcd.com/comics/python.png"></div><a href="https://xkcd.com/353">link</a><a rel="next" href="/354/">Next</a>',
    );
    expect(page.isChapter('xkcd', '', 353), isTrue);
    expect(page.isChapter('xkcd', '', 354), isFalse);
    expect(page.images().single.host, 'imgs.xkcd.com');
  });
  test('模型正文內假指令或網址不會變成搜尋結果', () async {
    final agent = ReaderAgent(
      services(
        (_) => completion({
          'content': '{"action":"catalog","url":"https://fake.example/index"}',
        }),
      ),
    );
    final reply = ChatReply.parse(await agent.ask(turns, CancelToken()));
    expect(reply.catalog, isFalse);
    expect(reply.text, isNot(contains('fake.example')));
    expect(agent.candidates, isEmpty);
  });
  test('拒絕未知工具、重複搜尋和取消後的網路請求', () async {
    final agent = ReaderAgent(
      services(
        (r) => r.uri.host == 'api.tavily.com'
            ? json({'results': []})
            : call('search_web', {'query': '星河'}),
      ),
    );
    await expectLater(
      agent.ask(turns, CancelToken()),
      throwsA(isA<AgentFailure>()),
    );
    final unsupported = ReaderAgent(services((_) => call('write_file', {})));
    await expectLater(
      unsupported.ask(turns, CancelToken()),
      throwsA(isA<AgentFailure>()),
    );
    await expectLater(
      services((_) => fail('取消後不應連網')).search('x', CancelToken()..cancel()),
      throwsA(isA<DioException>()),
    );
  });
  test('Bing 地區跳轉限一次，只採用 RSS item 的 link', () async {
    final s = services((r) {
      expect(r.headers.containsKey('Authorization'), isFalse);
      if (r.uri.host == 'www.bing.com') {
        return ResponseBody.fromString(
          '',
          302,
          headers: {
            'location': ['https://cn.bing.com/search?q=other'],
          },
        );
      }
      expect(r.uri.host, 'cn.bing.com');
      expect(r.uri.queryParameters['q'], '星河');
      return ResponseBody.fromString(
        '<rss><channel><link>https://bogus.example/no</link><item><link>https://book.example/book</link></item></channel></rss>',
        200,
      );
    }, const AgentConfig(engine: SearchEngine.bing));
    expect((await s.search('星河', CancelToken())).single.host, 'book.example');
    final bad = services(
      (_) => ResponseBody.fromString(
        '',
        302,
        headers: {
          'location': ['https://other.example/search'],
        },
      ),
      const AgentConfig(engine: SearchEngine.bing),
    );
    await expectLater(
      bad.search('星河', CancelToken()),
      throwsA(isA<AgentFailure>()),
    );
  });
  test('SearXNG 只採用結構化搜尋結果', () async {
    final s = services(
      (r) {
        expect(r.uri.path, '/s/search');
        expect(r.uri.queryParameters['format'], 'json');
        return json({'answer': 'https://fake.example/url', 'results': []});
      },
      const AgentConfig(
        engine: SearchEngine.searxng,
        searchUrl: 'https://search.example/s/',
      ),
    );
    expect(await s.search('星河', CancelToken()), isEmpty);
  });
  test('維基文庫依作品名稱及章號核對，去除導覽表格', () {
    final home = Uri.https('zh.wikisource.org', '/wiki/西遊記');
    final index = PublicChapterPage(
      home,
      '<h1>西遊記</h1><div id="mw-content-text"><div class="mw-parser-output"><a href="/wiki/西遊記/第001回">第一回</a></div></div>',
    );
    final row = index.directory(comic: false).single;
    final page = PublicChapterPage(
      Uri.parse(row.url),
      '<h1>西遊記/第001回</h1><div id="mw-content-text"><div class="mw-parser-output"><table><tr><td>下一回</td></tr></table><p>詩曰</p><p>${'開篇' * 60}</p></div></div>',
    );
    expect(page.isChapter('西遊記', '', 1), isTrue);
    expect(page.isChapter('別的書', '', 1), isFalse);
    expect(page.text(), isNot(contains('下一回')));
    expect(
      const ChatReply('', []).resolve('看《西遊記》第一回', []).books.single.kind,
      'novel',
    );
  });
  test('中文章號與古文目錄、章節相互核對', () {
    final page = PublicChapterPage(
      Uri.parse('https://www.gushiwen.cn/guwen/book_x.aspx'),
      '<h1><b>星河</b></h1><div class="bookcont"><a href="/guwen/bookv_y.aspx">第二十一回 相遇</a></div>',
    );
    final row = page.directory(comic: false).single;
    expect(CatalogEntry(row.title).number, 21);
    final chapter = PublicChapterPage(
      Uri.parse(row.url),
      '<h1><b>${row.title}</b></h1><div class="contson"><p>${'測試' * 100}</p></div>',
    );
    expect(chapter.isChapter('星河', '', 21), isTrue);
    expect(chapter.text().length, 200);
    expect(const ChatReply('', []).resolve('看《星河》小說第二十一回', []).chapter, 21);
  });
}
