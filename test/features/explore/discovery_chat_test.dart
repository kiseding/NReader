import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/comic/local_comic_library.dart';
import 'package:night_reader/core/models/book/book_chapter.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/reader_agent/generated_sources.dart';
import 'package:night_reader/core/source/public_book.dart';
import 'package:night_reader/features/explore/chat_catalog.dart';
import 'package:night_reader/features/explore/chat_reply.dart';
import 'package:night_reader/features/explore/chat_session_store.dart';
import 'package:night_reader/features/explore/discovery_chat.dart';
import 'package:night_reader/features/explore/personal_library.dart';
import 'package:night_reader/features/source_login/public_verification_page.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

const _reply = '''```json
{"text":"試試這部","books":[{"title":"星河","author":"小雨","kind":"comic"},{"title":"星河","author":"小雨","kind":"comic"},{"title":"錯誤","kind":"other"}]}
```''';

class _ChatModels extends AgentServices {
  _ChatModels(super.config, this.calls);
  final List<String> calls;
  @override
  Future<List<String>> listModels(CancelToken token) async => [
    'base',
    'other-model',
  ];
  @override
  Future<Map> complete(
    List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>> tools,
    CancelToken token,
  ) async {
    calls.add(config.model);
    return {'content': 'reply from ${config.model}'};
  }
}

void main() {
  testWidgets('會話 API 保留草稿和歷史，實際發送、切會話、重開、切回預設都一致', (t) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await const AgentConfig(
      name: 'base',
      baseUrl: 'https://example.org/v1',
      model: 'base',
    ).save();
    final other = await const AgentConfig(
      name: 'other',
      baseUrl: 'https://other.example/v1',
      model: 'other-default',
    ).save(add: true);
    final calls = <String>[];
    Future<void> open() async {
      await t.pumpWidget(
        MaterialApp(
          home: DiscoveryChat(createServices: (c) => _ChatModels(c, calls)),
        ),
      );
      await t.pumpAndSettle();
    }

    Future<void> tap(Finder finder) async {
      await t.tap(finder);
      await t.pumpAndSettle();
    }

    await open();
    await t.enterText(find.byType(TextField), 'first');
    await tap(find.byTooltip('切换当前会话 API'));
    await tap(find.text('other'));
    await tap(find.byTooltip('取消'));
    expect(find.text('base · base'), findsOneWidget);
    expect(find.text('first'), findsOneWidget);
    expect((await ChatSessionStore().loadAll()), isEmpty);
    await tap(find.byTooltip('切换当前会话 API'));
    await tap(find.text('other'));
    await tap(find.text('other-model'));
    expect(find.text('first'), findsOneWidget);
    expect(find.textContaining('other-model'), findsOneWidget);
    await tap(find.byTooltip('思考等级'));
    await tap(find.text('低'));
    final profiles = await AgentProfiles.load();
    expect(profiles.primary.reasoningEffort, ReasoningEffort.auto);
    expect(
      profiles.find(other.serviceId)?.reasoningEffort,
      ReasoningEffort.low,
    );
    expect(profiles.find(other.serviceId)?.model, 'other-default');
    expect((await AgentConfig.load()).model, 'base');
    await tap(find.byIcon(Icons.arrow_upward_rounded));
    expect(calls, ['other-model']);
    final selectedSession = (await ChatSessionStore().loadAll()).single;
    expect(selectedSession.modelChoice, (
      serviceId: other.serviceId,
      model: 'other-model',
    ));
    await tap(find.byTooltip('新对话'));
    expect(find.text('base · base'), findsOneWidget);
    await tap(find.byTooltip('会话列表'));
    await tap(find.text('first').first);
    expect(find.text('other · other-model'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    await open();
    expect(find.text('other · other-model'), findsOneWidget);
    await tap(find.byTooltip('切换当前会话 API'));
    await tap(find.text('跟随默认 API'));
    expect(find.textContaining('base'), findsOneWidget);
    expect(find.text('reply from other-model'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'second');
    await tap(find.byIcon(Icons.arrow_upward_rounded));
    expect(calls, ['other-model', 'base']);
    final session = (await ChatSessionStore().loadAll()).single;
    expect(session.modelChoice, isNull);
    expect(session.turns, hasLength(2));
  });

  testWidgets('會話跟隨指定 API 的預設模型，摘要與回覆使用同一服務，密鑰不進會話', (t) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await const AgentConfig(
      baseUrl: 'https://main.example',
      model: 'main',
    ).save();
    final other = await const AgentConfig(
      baseUrl: 'https://other.example',
      model: 'other',
      key: 'mock-value',
      contextLengthK: 1,
    ).save(add: true);
    final store = ChatSessionStore();
    await t.runAsync(
      () => store.saveSession(
        store.newSession().copyWith(
          modelChoice: (serviceId: other.serviceId, model: null),
          turns: [
            for (var i = 0; i < 2; i++)
              AiChatTurn(
                id: '$i',
                question: '问题',
                raw: '内容' * 500,
                reply: const ChatReply('回答', []),
              ),
          ],
        ),
      ),
    );
    await other.copyWith(model: 'next').save(replacing: other);
    final calls = <String>[];
    final hosts = <String>[];
    await t.pumpWidget(
      MaterialApp(
        home: DiscoveryChat(
          createServices: (c) {
            hosts.add(c.chat.host);
            return _ChatModels(c, calls);
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '请继续');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pumpAndSettle();
    expect(hosts, ['other.example']);
    expect(calls, ['next', 'next']);
    final saved = (await store.loadAll()).single;
    expect(saved.contextSummary, 'reply from next');
    expect(saved.modelChoice, (serviceId: other.serviceId, model: null));
    final json = jsonEncode(saved.toJson());
    expect(json.contains(other.baseUrl), isFalse);
    expect(json.contains(other.key), isFalse);
  });

  testWidgets('只輸入書名不等長對話摘要，下一次聊天仍會壓縮歷史', (t) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await const AgentConfig(
      baseUrl: 'https://main.example',
      model: 'main',
      engine: SearchEngine.bing,
      contextLengthK: 1,
    ).save();
    final calls = <String>[];
    final chapters = <int?>[];
    await t.pumpWidget(
      MaterialApp(
        home: DiscoveryChat(
          createServices: (c) => _ChatModels(c, calls),
          lookup: (query, _) async {
            chapters.add(query.reply.chapter);
            return null;
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    Future<void> send(String text) async {
      await t.enterText(find.byType(TextField), text);
      await t.tap(find.byIcon(Icons.arrow_upward_rounded));
      await t.pumpAndSettle();
    }

    await send('推荐${'故事' * 450}');
    await send('推荐${'小说' * 450}');
    expect(calls, hasLength(2));
    await send('星河');
    expect(chapters, [1]);
    expect(calls, hasLength(2));
    await send('还有什么推荐？');
    expect(calls, hasLength(4));
  });

  testWidgets('已選 API 失效、設定讀取失敗時保留草稿且不改投預設或使用快取', (t) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await const AgentConfig(
      baseUrl: 'https://main.example',
      model: 'main',
    ).save();
    final other = await const AgentConfig(
      baseUrl: 'https://other.example',
      model: 'other',
    ).save(add: true);
    final store = ChatSessionStore();
    await t.runAsync(
      () => store.saveSession(
        store.newSession().copyWith(
          modelChoice: (serviceId: other.serviceId, model: null),
        ),
      ),
    );
    final calls = <String>[];
    await t.pumpWidget(
      MaterialApp(
        home: DiscoveryChat(createServices: (c) => _ChatModels(c, calls)),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('other.example · other'), findsOneWidget);
    await other.copyWith(key: 'rotated').save(replacing: other);
    await t.enterText(find.byType(TextField), '草稿');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pumpAndSettle();
    expect(find.text('重新选择 API'), findsOneWidget);
    expect(find.text('草稿'), findsOneWidget);
    expect(calls, isEmpty);
    await t.tap(find.byTooltip('切换当前会话 API'));
    await t.pumpAndSettle();
    await t.tap(find.text('跟随默认 API'));
    await t.pumpAndSettle();
    expect(find.text('main.example · main'), findsOneWidget);
    FlutterSecureStorage.setMockInitialValues({AgentConfig.preference: '{'});
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pumpAndSettle();
    expect(find.text('草稿'), findsOneWidget);
    expect(find.text('main.example · main'), findsNothing);
    expect(calls, isEmpty);
  });
  group('从已保存的对话加入源', () {
    final uri = Uri.parse('https://books.example/novel');
    final blocked = SourceVerificationRequired(uri: uri, statusCode: 403);
    Future<void> start(
      WidgetTester t,
      Future<GeneratedSourceResult> Function(CancelToken) generate, {
      bool multiple = false,
      void Function(Uri)? onSample,
    }) async {
      SharedPreferences.setMockInitialValues({});
      final store = ChatSessionStore();
      final book = PublicBook.create('星河', '', false)..originName = uri.host;
      final link = uri.resolve('/novel/1');
      final row = BookChapter(
        url: '$link',
        title: '第1章',
        baseUrl: '$uri',
        bookUrl: book.bookUrl,
      );
      PublicBook.mapChapter(row, 1, null);
      final other = Uri.https('other.example', '/read/1');
      final second = row.copyWith(
        url: '$other',
        title: '第一章 星夜',
        baseUrl: '${other.resolve('/read')}',
      );
      final catalog = ChatCatalog(
        uri.host,
        [CatalogEntry(row.title, url: link, chapterUrl: row.url)],
        shelfCopy: (info: book, toc: [row]),
        alternatives: [
          if (multiple)
            ChatCatalog(
              other.host,
              [CatalogEntry(second.title, url: other, chapterUrl: second.url)],
              shelfCopy: (
                info: book.copyWith(originName: other.host),
                toc: [second],
              ),
            ),
        ],
      );
      const reply = ChatReply('', [
        (title: '星河', author: '', kind: 'novel'),
      ], catalog: true);
      await t.runAsync(
        () => store.saveSession(
          store.newSession().copyWith(
            turns: [
              AiChatTurn(
                id: 'verification',
                question: '星河',
                raw: reply.catalogHistory(),
                reply: reply,
                catalog: catalog,
              ),
            ],
          ),
        ),
      );
      await t.pumpWidget(
        MaterialApp(
          home: DiscoveryChat(
            generateSource: (sample, token) {
              onSample?.call(sample.chapter);
              return generate(token);
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      if (multiple) {
        expect(find.text('第1章'), findsNWidgets(2));
        expect(find.text('第一章 星夜'), findsOneWidget);
        await t.tap(find.text('other.example'));
        await t.pumpAndSettle();
        expect(find.text('第1章'), findsOneWidget);
        expect(find.text('第一章 星夜'), findsNWidgets(2));
      }
      await t.tap(find.text('加入源'));
      await t.pump();
    }

    testWidgets('同一书卡切换站点，章节与生成书源所用样本一起切换', (t) async {
      Uri? selected;
      await start(
        t,
        (_) async => throw const AgentFailure('测试结束'),
        multiple: true,
        onSample: (uri) => selected = uri,
      );
      await t.pumpAndSettle();
      expect(selected, Uri.https('other.example', '/read/1'));
    });
    for (final action in ['取消', '返回', '完成']) {
      testWidgets('$action：仅明确完成后重试一次', (t) async {
        var calls = 0;
        await start(t, (token) async {
          calls++;
          throw blocked;
        });
        await t.pumpAndSettle();
        expect(find.byType(PublicVerificationPage), findsNothing);
        expect(find.text('去验证'), findsOneWidget);
        await t.tap(find.text(action == '取消' ? '取消' : '去验证'));
        await t.pumpAndSettle();
        if (action != '取消') {
          final page = find.byType(PublicVerificationPage);
          expect(t.widget<PublicVerificationPage>(page).uri, uri);
          expect(find.textContaining('无法打开验证页面'), findsOneWidget);
          expect(find.byTooltip('已验证，重试'), findsNothing);
          if (action == '返回') {
            await t.binding.handlePopRoute();
          } else {
            // 模拟具备 WebView 的平台从验证页明确返回 true。
            Navigator.of(t.element(page)).pop(true);
          }
          await t.pumpAndSettle();
        }
        expect(calls, action == '完成' ? 2 : 1);
        expect(find.text('去验证'), findsNothing);
        expect(find.byType(PublicVerificationPage), findsNothing);
      });
    }
    testWidgets('AI 服务拒绝访问不会打开网站验证', (t) async {
      await start(t, (_) async => throw const AgentFailure('AI 服务 HTTP 403'));
      await t.pumpAndSettle();
      expect(find.text('去验证'), findsNothing);
      expect(find.byType(PublicVerificationPage), findsNothing);
    });
    testWidgets('请求超时保留失败状态，迟到的验证响应不弹窗', (t) async {
      await start(t, (token) async {
        token.cancel();
        throw blocked;
      });
      await t.pumpAndSettle();
      expect(find.textContaining('生成书源失败 ·'), findsWidgets);
      expect(find.text('去验证'), findsNothing);
    });
    testWidgets('退出页面取消生成请求，迟到的响应不打开验证页', (t) async {
      late CancelToken request;
      await start(t, (token) async {
        request = token;
        await token.whenCancel;
        throw blocked;
      });
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
      expect(request.isCancelled, isTrue);
      expect(t.takeException(), isNull);
    });
    testWidgets('切换会话后旧请求被取消，即使迟到也不弹验证', (t) async {
      late CancelToken request;
      await start(t, (token) async {
        request = token;
        await token.whenCancel;
        throw blocked;
      });
      expect(request.isCancelled, isFalse);
      await t.tap(find.byTooltip('新对话'));
      await t.pumpAndSettle();
      expect(request.isCancelled, isTrue);
      expect(find.text('去验证'), findsNothing);
      expect(find.text('加入源'), findsNothing);
    });
  });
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
    expect(find.text('漫画'), findsWidgets);
    expect(find.text('小雨'), findsWidgets);
    await t.tap(find.text('星河'));
    await t.pumpAndSettle();
    expect(find.text('交给个人书库追更'), findsOneWidget);
    expect(find.text('搜索已有书源'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '換一本');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pumpAndSettle();
    expect(calls.last, ['找漫畫', _reply, '換一本']);
    await t.tap(find.byIcon(Icons.add_rounded));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '懸疑漫畫');
    await t.tap(find.byIcon(Icons.arrow_upward_rounded));
    await t.pumpAndSettle();
    expect(calls.last, ['懸疑漫畫']);
  });
  testWidgets('小螢幕提示只佔一行，輸入三行後仍能在鍵盤上方送出', (t) async {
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
    final field = find.byType(TextField);
    final bar = find
        .ancestor(of: field, matching: find.byType(Container))
        .first;
    expect(t.getSize(bar).height, 50);
    await t.enterText(field, '想找漫畫\n已完結\n冒險');
    t.view.viewInsets = const FakeViewPadding(bottom: 300);
    await t.pumpAndSettle();
    expect(t.getSize(bar).height, greaterThan(50));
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
