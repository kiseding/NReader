import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/models/book/book_chapter.dart';
import 'package:night_reader/core/source/public_book.dart';
import 'package:night_reader/features/explore/chat_catalog.dart';
import 'package:night_reader/features/explore/chat_reply.dart';
import 'package:night_reader/features/explore/chat_session_store.dart';
import 'package:night_reader/features/explore/mobile_catalog.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('會話只保存 API 識別碼和選定模型，舊會話與清除選擇都跟隨預設', () async {
    SharedPreferences.setMockInitialValues({});
    final store = ChatSessionStore();
    const choice = 'opaque-service-id';
    const model = 'selected-model';
    final first = store.newSession().copyWith(
      modelChoice: (serviceId: choice, model: model),
    );
    final serialized = jsonEncode(first.toJson());
    expect(serialized, contains(choice));
    expect(serialized, contains(model));
    expect(serialized, isNot(contains('https://')));
    expect(serialized, isNot(contains('apiKey')));
    await store.saveSession(first.copyWith(isPinned: true));
    await store.saveSession(store.newSession());
    final restored = await ChatSessionStore().loadAll();
    expect(restored.first.modelChoice, (serviceId: choice, model: model));
    expect(restored.last.modelChoice, isNull);
    final reset = restored.first.copyWith(useDefaultModel: true);
    expect(reset.toJson(), isNot(contains('modelChoice')));
    expect(jsonEncode(reset.toJson()), isNot(contains('baseUrl')));
    expect(jsonEncode(reset.toJson()), isNot(contains('key')));
    expect(
      AiChatSession.fromJson({
        ...reset.toJson(),
        'modelChoice': {'model': 'x'},
      }).modelChoice,
      (serviceId: '', model: null),
    );
    final follow = first.copyWith(
      modelChoice: (serviceId: choice, model: null),
    );
    expect(follow.toJson()['modelChoice'], {'serviceId': choice});
    expect(
      AiChatSession.fromJson(follow.toJson()).modelChoice,
      follow.modelChoice,
    );
    expect(
      AiChatSession.fromJson({
        'modelChoice': {'serviceId': choice, 'model': 123},
      }).modelChoice,
      (serviceId: choice, model: ''),
    );
    expect(
      AiChatSession.fromJson({
        ...reset.toJson(),
        'modelChoice': {'serviceId': choice, 'model': 'legacy-model'},
      }).modelChoice?.serviceId,
      choice,
    );
    expect(
      AiChatSession.fromJson({
        ...reset.toJson(),
        'modelChoice': {'serviceId': choice, 'model': 'legacy-model'},
      }).modelChoice?.model,
      'legacy-model',
    );
    await store.saveSession(reset);
    expect((await store.loadAll()).first.modelChoice, isNull);
  });

  test('ChatCatalog 序列化与会话重载后完整保留目录和生源样本', () async {
    SharedPreferences.setMockInitialValues({});
    final book = PublicBook.create('进击的巨人', '谏山创', true)
      ..originName = 'songzimanhua.com'
      ..tocUrl = 'https://songzimanhua.com/comic/aot';
    final chapter = BookChapter(
      url: 'https://songzimanhua.com/comic/aot/1',
      title: '第1话',
      baseUrl: 'https://songzimanhua.com/comic/aot',
      bookUrl: book.bookUrl,
      index: 0,
    );
    PublicBook.mapChapter(chapter, 1, null);

    final catalog = ChatCatalog(
      'songzimanhua.com',
      [
        CatalogEntry(
          '第1话',
          order: 1,
          url: Uri.parse('https://songzimanhua.com/comic/aot/1'),
          chapterUrl: chapter.url,
        ),
      ],
      shelfCopy: (info: book, toc: [chapter]),
    );

    // 验证 JSON 往返完整保留 shelfCopy 和 sourceSample
    final encoded = jsonEncode(catalog.toJson());
    final restored = ChatCatalog.tryFromJson(jsonDecode(encoded) as Map);
    expect(restored, isNotNull);
    expect(restored!.source, 'songzimanhua.com');
    expect(restored.shelfCopy, isNotNull);
    expect(restored.shelfCopy!.toc.length, 1);
    expect(restored.shelfCopy!.info.name, '进击的巨人');
    expect(MobileCatalog.sourceSample(restored), isNotNull);

    // 验证 ChatSessionStore 保存并重新加载后，turn.catalog 自动恢复
    final store = ChatSessionStore();
    final session = store
        .newSession(title: '进击的巨人漫画')
        .copyWith(
          turns: [
            AiChatTurn(
              id: 'turn-1',
              question: '进击的巨人漫画',
              raw: '{"action":"catalog","books":[{"title":"进击的巨人","author":"谏山创","kind":"comic"}]}',
              reply: const ChatReply('', [
                (title: '进击的巨人', author: '谏山创', kind: 'comic'),
              ], catalog: true),
              catalog: catalog,
            ),
          ],
        );
    await store.saveSession(session);

    final loaded = await ChatSessionStore().loadAll();
    expect(loaded, hasLength(1));
    expect(loaded.single.turns.single.catalog, isNotNull);
    expect(loaded.single.turns.single.catalog!.shelfCopy!.toc.length, 1);
    expect(
      MobileCatalog.sourceSample(loaded.single.turns.single.catalog!),
      isNotNull,
    );
  });
}
