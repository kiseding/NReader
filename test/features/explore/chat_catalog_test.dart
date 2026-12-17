import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/features/explore/chat_catalog.dart';
import 'package:night_reader/features/explore/chat_reply.dart';
import 'package:night_reader/features/explore/discovery_chat.dart';

const book = (title: '星河', author: '', kind: 'comic');
const search = '''<a title="星河番外" href="/Comic/comicInfo/id/42"></a>
<a title="星河" href="/Comic/comicInfo/id/2"></a>''';
const page = '''<h1>星河</h1><a class="works-ft-new" href="/ComicView/index/id/2/cid/71"></a>
<span class="works-chapter-item"><a href="/ComicView/index/id/2/cid/50">9 啟程</a></span>
<span class="works-chapter-item"><a href="/ComicView/index/id/42/cid/4">別本書</a></span>
<span class="works-chapter-item"><a href="/ComicView/index/id/2/cid/71" title="更新時間 2026-10-03">10 重逢</a><i class="ui-icon-pay"></i></span>''';
final index = comicIndex(search, book.title)!;
final catalog = comicDirectory(page, book.title, index)!;

void main() {
  test('只在連線後提供書庫介面，動作、參數和實作一致', () {
    final offline = discoveryPrompt(libraryConnected: false);
    expect(offline.role, 'system');
    expect(offline.content, isNot(contains('POST /catalog')));
    final online = discoveryPrompt(libraryConnected: true).content;
    for (final action in [
      'chat',
      'recommend',
      'catalog',
      'publicComic',
      'sourceCatalog',
      'POST /catalog',
      'chapter_missing',
    ]) {
      expect(online, contains(action));
    }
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
    final result = ChatCatalog.fromLibrary({
      'url': 'https://book.example/book',
      'chapters': [
        for (final link in [
          'javascript:alert(0)',
          'https://book.example/',
          'https://bad.example/1',
          'https://book.example/2',
        ])
          {'title': '章節', 'url': link},
      ],
    });
    expect(result.entries.single.url.toString(), 'https://book.example/2');
  });
  test('一個來源失敗會接著找，取消後不再請求', () async {
    final token = CancelToken();
    expect(
      await lookupCatalog(book, token, [
        (_, _) async => throw const FormatException(),
        (_, _) async => catalog,
      ]),
      catalog,
    );
    expect(
      await lookupCatalog(book, token, [
        (_, t) async {
          t.cancel();
          return null;
        },
        (_, _) async => fail('已取消'),
      ]),
      isNull,
    );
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
            queries.add(b);
            return catalog;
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
