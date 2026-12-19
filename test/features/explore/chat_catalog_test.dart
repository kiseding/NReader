import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/features/explore/chat_catalog.dart';
import 'package:night_reader/features/explore/chat_reply.dart';
import 'package:night_reader/features/explore/discovery_chat.dart';

const book = (title: '星河', author: '', kind: 'comic');
const search = '''<a title="星河番外" href="/Comic/comicInfo/id/42"></a>
<a title="星河" href="/Comic/comicInfo/id/2"></a>''';
const page = '''<h1>星河</h1><a class="works-ft-new" href="/ComicView/index/id/2/cid/71"></a>
<span class="works-chapter-item"><a href="/ComicView/index/id/2/cid/50">9 啟程</a><i class="ui-icon-free"></i></span>
<span class="works-chapter-item"><a href="/ComicView/index/id/42/cid/4">別本書</a></span>
<span class="works-chapter-item"><a href="/ComicView/index/id/2/cid/71" title="更新時間 2026-10-03">10 重逢</a><i class="ui-icon-pay"></i></span>''';
final index = comicIndex(search, book.title)!;
final catalog = comicDirectory(page, book.title, index)!;
final freeCatalog = comicDirectory(
  page.replaceAll('ui-icon-pay', 'ui-icon-free'),
  book.title,
  index,
)!;
const query = ChatReply('', [book], catalog: true, count: 1);

void main() {
  test('找書訊息只傳文字，移除圖片網址和內嵌資料', () {
    expect(
      discoveryText('第1話 https://cdn.example/a.jpg data:image/png;base64,ABC'),
      '第1話 [已省略] [已省略]',
    );
  });
  ChatCatalog strip({
    int last = 2,
    String second = 'https://cdn.example/10.png?x=3',
  }) => ChatCatalog.fromLibrary({
    'free_checked': true,
    'collection': true,
    'chapters': [
      {
        'title': '第10話',
        'url': 'https://weibo.com/user/post',
        'pages': [
          {'page': 1, 'url': 'https://cdn.example/2.png'},
          {'page': last, 'url': second},
        ],
      },
    ],
  });
  test('跨站圖片清單須連續、可開啟且無重複', () {
    expect(strip().entries.single.pages.length, 2);
    expect(() => strip(last: 3), throwsFormatException);
    for (final url in [
      'javascript:test',
      'http://cdn.example/img',
      'https://cdn.example/2.png',
    ]) {
      expect(() => strip(second: url), throwsFormatException);
    }
    const prior = ChatReply('', [book], chapter: 10, catalog: true);
    for (final question in ['微博也是', '我说的链接是图片链接', '贴吧和知乎也找找']) {
      final reply = const ChatReply(
        '好',
        [],
      ).resolve(question, [book], lastQuery: prior);
      expect(reply.catalog, isTrue);
      expect(reply.chapter, 10);
    }
  });
  testWidgets('逐頁開圖和複製整話都使用圖片直連', (t) async {
    Uri? opened;
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await t.pumpWidget(
      MaterialApp(
        home: DiscoveryChat(
          ask: (_, _) async => query.catalogHistory(),
          lookup: (_, _) async => strip(),
          launcher: (uri) async {
            opened = uri;
            return true;
          },
        ),
      ),
    );
    await t.enterText(find.byType(TextField), '帮我整理《星河》第10话图片链接');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pumpAndSettle();
    expect(find.text('打開完整目錄'), findsNothing);
    for (final action in ['第 2 頁', '複製整話圖片連結']) {
      await t.tap(find.text('第10話'));
      await t.pumpAndSettle();
      await t.tap(find.text(action));
      await t.pumpAndSettle();
    }
    expect(opened.toString(), 'https://cdn.example/10.png?x=3');
    expect(copied, 'https://cdn.example/2.png\nhttps://cdn.example/10.png?x=3');
  });
  test('拒絕未支援的動作，依追問決定數量和章號', () {
    expect(
      () => ChatReply.parse('{"action":"download","books":[],"text":"ok"}'),
      throwsFormatException,
    );
    final reply = ChatReply.parse(
      '{"action":"catalog","books":[{"title":"星河","kind":"comic"}],"count":300}',
    );
    expect(reply.count, 20);
    expect(reply.books.single, book);
    expect(reply.resolve('最近五話', []).count, 5);
    expect(reply.resolve('最近两话', []).count, 2);
    expect(reply.resolve('最近的十二话', []).count, 12);
    expect(reply.resolve('最近二十話', []).count, 20);
    expect(catalog.select(reply.resolve('第9话', [])).single.title, '9 啟程');
    expect(catalog.select(reply.resolve('第1章', [])), isEmpty);
    expect(
      const ChatReply('看首頁', []).resolve('漫画《星河》更到哪里了', []).books.single,
      book,
    );
  });
  test('一人之下連續追問以本次數量、媒體與書名為準', () {
    const comic = (title: '一人之下', author: '米二', kind: 'comic');
    const card = ChatReply('這部很精彩', [comic]);
    expect(card.resolve('一人之下漫画', []).catalog, isTrue);
    expect(card.resolve('《一人之下》 漫畫', []).catalog, isTrue);
    expect(card.resolve('推薦一人之下漫畫', []).catalog, isFalse);
    expect(card.resolve('一人之下小說', []).catalog, isFalse);
    const wrong = ChatReply('', [comic], catalog: true, chapter: 208);
    final latest = wrong.resolve('帮我整理最近五话', [comic]);
    expect(latest.chapter, isNull);
    expect(latest.count, 5);
    expect(latest.books.single, comic);
    const plain = ChatReply('https://example.org/', []);
    expect(plain.resolve('最近几话', [comic]).count, 3);
    expect(plain.resolve('最近几话', [comic]).books.single, comic);
    expect(plain.resolve('最近几话', [comic, book]).catalog, isFalse);
    expect(wrong.resolve('小说《一人之下》最新一章', [comic]).books.single.kind, 'novel');
    expect(wrong.resolve('漫画《星河》最近几话', [comic]).books.single, book);
  });
  test('漫畫目錄遵守公開查詢範圍並核對指定作者', () {
    expect(
      allowsComicLookup('User-agent: *\nDisallow: /Comic/', index),
      isFalse,
    );
    expect(
      allowsComicLookup('User-agent: Nreader\nDisallow: /', index),
      isFalse,
    );
    expect(
      allowsComicLookup('User-agent: *\nDisallow: /Login/', index),
      isTrue,
    );
    const signed = '<a class="works-author-name">甲</a>$page';
    expect(comicDirectory(signed, '星河', index, author: '乙'), isNull);
    expect(comicDirectory(signed, '星河', index, author: '甲'), isNotNull);
  });
  test('推薦只保留指定類別的書卡和說明，追問沿用顯示的作品', () {
    const novel = (title: '夜航', author: '某人', kind: 'novel');
    const mixed = ChatReply('漫畫星河，小說夜航', [book, novel]);
    final result = mixed.resolve('輕鬆的小說', []);
    expect(result.books, [novel]);
    expect(result.text, isNot(contains('星河')));
    expect(
      const ChatReply('', []).resolve('最新一章', result.books).books.single,
      novel,
    );
    expect(mixed.resolve('推荐悬疑漫画', []).books, [book]);
    expect(mixed.resolve('漫画和小说都行', []).books, [book, novel]);
    expect(const ChatReply('星河', [book]).resolve('推荐小说', []).books, isEmpty);
  });
  test('一般推薦不查目錄，追問指定作品可從書名號辨認漫畫', () {
    const suggestion = ChatReply('推薦這一本', [book]);
    for (final q in ['推荐最近完结的漫画', '推荐最新的小说', '直接给我推荐一本']) {
      expect(suggestion.resolve(q, []).catalog, isFalse);
    }
    final query = const ChatReply(
      'https://fake.example/',
      [],
    ).resolve('帮我整理《星河》最近三话', []);
    expect(query.books.single, book);
    expect(query.text, isEmpty);
  });
  test('比對正傳、站內作品編號、最新話、日期和付費標記', () {
    expect(index.path, '/Comic/comicInfo/id/2');
    expect(comicDirectory(page, '其他作品', index), isNull);
    expect(
      comicDirectory(page.replaceFirst('cid/71', 'cid/3'), '星河', index),
      isNull,
    );
    expect(catalog.entries.map((e) => e.title), ['10 重逢', '9 啟程']);
    expect(catalog.entries.first.date, '2026-10-03');
    expect(catalog.entries.first.locked, isTrue);
    expect(catalog.entries.last.locked, isFalse);
  });
  test('書庫只接受同站 HTTPS 作品與章節頁', () {
    ChatCatalog result(String link, {bool verified = true}) =>
        ChatCatalog.fromLibrary({
          if (verified) 'free_checked': true,
          'url': 'https://book.example/book',
          'chapters': [
            {'title': '章節', 'url': link},
          ],
        });
    for (final link in [
      'javascript:alert(0)',
      'https://book.example/',
      'https://bad.example/1',
    ]) {
      expect(() => result(link), throwsFormatException);
    }
    const valid = 'https://book.example/2';
    expect(() => result(valid, verified: false), throwsFormatException);
    expect(result(valid).entries.single.url.toString(), valid);
  });
  test('收費、舊章、試讀都接著找，無免費來源時不放寬', () async {
    final token = CancelToken();
    final lookups = <CatalogLookup>[
      (_, _) async => catalog,
      (q, _) async {
        expect(q.minimumLatest, 10);
        return const ChatCatalog('舊目錄', [CatalogEntry('9 啟程')]);
      },
      (_, _) async => const ChatCatalog('預覽', [CatalogEntry('10 试读')]),
    ];
    expect(await lookupCatalog(query, token, lookups), isNull);
    expect(
      await lookupCatalog(query, token, [
        ...lookups,
        (_, _) async => freeCatalog,
      ]),
      freeCatalog,
    );
    const specific = ChatReply('', [book], catalog: true, chapter: 9);
    final retry = const ChatReply(
      '我再找找',
      [],
    ).resolve('我要免费的', [book], lastQuery: specific);
    expect(retry.chapter, 9);
    expect(await lookupCatalog(retry, token, lookups), catalog);
  });
  test('一個來源失敗會接著找，取消後不再請求', () async {
    final token = CancelToken();
    expect(
      await lookupCatalog(query, token, [
        (_, _) async => throw const FormatException(),
        (_, _) async => freeCatalog,
      ]),
      freeCatalog,
    );
    expect(
      await lookupCatalog(query, token, [
        (_, t) async {
          t.cancel();
          return null;
        },
        (_, _) async => fail('已取消'),
      ]),
      isNull,
    );
  });
  testWidgets('一人之下漫畫：找書服務未提供網頁時提示原因，重試直接核對來源', (t) async {
    var asks = 0, tries = 0;
    await t.pumpWidget(
      MaterialApp(
        home: DiscoveryChat(
          ask: (_, _) async {
            asks++;
            return '{"action":"recommend","text":"漫畫","books":[{"title":"一人之下","author":"米二","kind":"comic"}]}';
          },
          lookup: (query, _) async {
            expect(query.book.title, '一人之下');
            if (++tries == 1) throw const CatalogFailure('找書服務沒有回傳可用的網頁來源。');
            return strip();
          },
        ),
      ),
    );
    await t.enterText(find.byType(TextField), '一人之下漫画');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pumpAndSettle();
    expect(find.textContaining('沒有回傳可用的網頁來源'), findsOneWidget);
    await t.tap(find.text('重試查詢'));
    await t.pumpAndSettle();
    expect(find.text('第10話'), findsOneWidget);
    expect(asks, 1);
  });
  testWidgets('查目錄時開新對話會中止請求並丟棄結果', (t) async {
    CancelToken? lookupToken;
    await t.pumpWidget(
      MaterialApp(
        home: DiscoveryChat(
          ask: (_, _) async =>
              const ChatReply('', [book], catalog: true).catalogHistory(),
          lookup: (_, token) async {
            lookupToken = token;
            await token.whenCancel;
            return catalog;
          },
        ),
      ),
    );
    await t.enterText(find.byType(TextField), '最近几话');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pump();
    expect(lookupToken?.isCancelled, isFalse);
    await t.tap(find.byIcon(Icons.add_rounded));
    await t.pumpAndSettle();
    expect(lookupToken?.isCancelled, isTrue);
    expect(find.text('10 重逢'), findsNothing);
  });
  testWidgets('追問時忽略模型提供的首頁與假話數，打開真實章節並只回傳狀態', (t) async {
    var calls = 0;
    Uri? opened;
    final queries = <Suggestion>[];
    final prompts = <List<String>>[];
    await t.pumpWidget(
      MaterialApp(
        home: DiscoveryChat(
          ask: (messages, _) async {
            prompts.add(messages.map((m) => m.content).toList());
            calls++;
            if (calls == 1) {
              return '{"action":"recommend","text":"試試這部","books":[{"title":"星河","kind":"comic"}]}';
            }
            return calls == 2 ? '更新到999話，https://fake.example/' : '還想看什麼？';
          },
          lookup: (b, _) async {
            queries.add(b.book);
            return freeCatalog;
          },
          launcher: (uri) async {
            opened = uri;
            return true;
          },
        ),
      ),
    );
    Future<void> send(String text) async {
      await t.enterText(find.byType(TextField), text);
      await t.tap(find.byIcon(Icons.arrow_upward_rounded));
      await t.pumpAndSettle();
    }

    await send('推薦漫畫');
    expect(queries, isEmpty);
    await send('最新一话');
    expect(queries, [book]);
    expect(find.textContaining('999'), findsNothing);
    expect(find.text('9 啟程'), findsNothing);
    await t.tap(find.text('10 重逢'));
    await t.pumpAndSettle();
    expect(opened.toString(), 'https://ac.qq.com/ComicView/index/id/2/cid/71');
    await send('換個題材');
    final history = prompts.last.reversed.elementAt(1);
    expect(jsonDecode(history)['result']['status'], 'found');
    expect(history, isNot(contains('重逢')));
    expect(history, isNot(contains('https://')));
  });
  testWidgets('查不到可直接重試，保留指定章號且不重問模型', (t) async {
    var asks = 0, tries = 0;
    await t.pumpWidget(
      MaterialApp(
        home: DiscoveryChat(
          ask: (_, _) async {
            asks++;
            return ChatReply(
              '',
              [book],
              catalog: true,
              chapter: 9,
            ).catalogHistory();
          },
          lookup: (_, _) async => ++tries == 1 ? null : catalog,
        ),
      ),
    );
    await t.enterText(find.byType(TextField), '上一篇');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pumpAndSettle();
    await t.tap(find.text('重試查詢'));
    await t.pumpAndSettle();
    expect(find.text('9 啟程'), findsOneWidget);
    expect(find.text('10 重逢'), findsNothing);
    expect(asks, 1);
  });
}
