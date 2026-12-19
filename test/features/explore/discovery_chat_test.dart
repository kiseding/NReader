import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/comic/local_comic_library.dart';
import 'package:night_reader/features/explore/chat_reply.dart';
import 'package:night_reader/features/explore/discovery_chat.dart';
import 'package:night_reader/features/explore/personal_library.dart';
import 'package:path/path.dart' as p;

const _reply = '''```json
{"text":"試試這部","books":[{"title":"星河","author":"小雨","kind":"comic"},{"title":"星河","author":"小雨","kind":"comic"},{"title":"錯誤","kind":"other"}]}
```''';

void main() {
  test('推薦理由還原多跳脫的換行，保留書名和一般對話原文', () {
    const title = r'星河\night';
    const text = '輕鬆的小說：\\n\\n- 《$title》\\r\\n- 《夜航》\n試試看。';
    ChatReply parse(String action) => ChatReply.parse(
      jsonEncode({
        'action': action,
        'text': text,
        'books': [
          {'title': title, 'kind': 'novel'},
        ],
      }),
    );
    final reply = parse('recommend');
    expect(reply.text, '輕鬆的小說：\n\n- 《$title》\n- 《夜航》\n試試看。');
    expect(reply.books.single.title, title);
    expect(parse('chat').text, text);
    expect(parse('catalog').text, text);
  });

  test('不推薦時保留純文字，拒絕截斷的 JSON', () {
    expect(ChatReply.parse('喜歡推理嗎？').text, '喜歡推理嗎？');
    expect(() => ChatReply.parse('{"books":['), throwsFormatException);
    expect(ChatReply.parse(_reply).books.single.kind, 'comic');
  });
  testWidgets('不需書源即可對話、追問、打開書卡和開始新對話', (t) async {
    final calls = <List<String>>[];
    await t.pumpWidget(
      MaterialApp(
        home: DiscoveryChat(
          ask: (messages, token) async {
            calls.add(messages.skip(1).map((e) => e.content).toList());
            return calls.length == 1 ? _reply : '還想看什麼？';
          },
        ),
      ),
    );
    await t.enterText(find.byType(TextField), '找漫畫');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pumpAndSettle();
    expect(find.text('漫畫 · 小雨'), findsOneWidget);
    await t.tap(find.text('星河'));
    await t.pumpAndSettle();
    expect(find.text('交給個人書庫找書並追更'), findsOneWidget);
    expect(find.text('搜尋已有書源'), findsOneWidget);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    await t.tap(find.text('換一本'));
    await t.pumpAndSettle();
    expect(calls.last, ['找漫畫', _reply, '換一本']);
    await t.tap(find.byIcon(Icons.add_rounded));
    await t.pumpAndSettle();
    await t.tap(find.text('懸疑漫畫'));
    await t.pumpAndSettle();
    expect(calls.last, ['懸疑漫畫']);
  });
  testWidgets('小螢幕叫出鍵盤，輸入三行後仍能送出', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 568);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetViewInsets);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          extendBody: true,
          bottomNavigationBar: const SizedBox(height: 76),
          body: DiscoveryChat(ask: (_, _) async => _reply),
        ),
      ),
    );
    await t.enterText(find.byType(TextField), '想找漫畫\n已完結\n冒險');
    t.view.viewInsets = const FakeViewPadding(bottom: 300);
    await t.pumpAndSettle();
    final send = find.byIcon(Icons.arrow_upward_rounded);
    expect(t.getBottomLeft(send).dy, lessThan(268));
    await t.tap(send);
    t.view.resetViewInsets();
    await t.pumpAndSettle();
    expect(find.text('星河'), findsOneWidget);
  });
  testWidgets('取消和失敗都保留草稿，上一個請求不能覆蓋新對話', (t) async {
    final stale = Completer<String>();
    var count = 0;
    await t.pumpWidget(
      MaterialApp(
        home: DiscoveryChat(
          ask: (messages, token) async {
            count++;
            if (count == 1) {
              await token.whenCancel;
              return _reply;
            }
            if (count == 2) throw const FormatException();
            return stale.future;
          },
        ),
      ),
    );
    final field = find.byType(TextField);
    await t.enterText(field, '試讀');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pump();
    await t.tap(find.byIcon(Icons.stop_rounded));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(field).controller!.text, '試讀');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(field).controller!.text, '試讀');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pump();
    await t.tap(find.byIcon(Icons.add_rounded));
    stale.complete(_reply);
    await t.pumpAndSettle();
    expect(find.text('星河'), findsNothing);
    expect(t.widget<TextField>(field).controller!.text, isEmpty);
  });
  test('整本 CBZ 按話分開交給本地漫畫匯入，拒絕未知路徑', () {
    final temp = Directory.systemTemp.createTempSync('chat-comic-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final file = File(p.join(temp.path, 'book.cbz'));
    final dir = p.join(temp.path, 'book');
    final archive = Archive();
    archive.addFile(
      ArchiveFile.bytes('chapters.json', utf8.encode('["序章","初遇"]')),
    );
    for (final path in ['00002/001.jpg', '00001/002.jpg', '00001/001.jpg']) {
      archive.addFile(ArchiveFile.string(path, path));
    }
    file.writeAsBytesSync(ZipEncoder().encode(archive));
    expect(splitLibraryComic(file.path, dir), ['序章', '初遇']);
    expect(LocalComicLibrary.discover(dir).map((chapter) => chapter.title), [
      '00001',
      '00002',
    ]);
    archive.addFile(ArchiveFile.string('../001.jpg', 'bad'));
    file.writeAsBytesSync(ZipEncoder().encode(archive));
    expect(() => splitLibraryComic(file.path, dir), throwsFormatException);
  });
}
