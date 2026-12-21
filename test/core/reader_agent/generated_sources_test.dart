import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:night_reader/core/network/cloudflare.dart';
import 'package:night_reader/core/database/app_database.dart';
import 'package:night_reader/core/database/dao/book_source_dao.dart';
import 'package:night_reader/core/database/dao/chapter_dao.dart';
import 'package:night_reader/core/comic/comic_chapter_download.dart';
import 'package:night_reader/core/engine/web_book/complete_content_fetcher.dart';
import 'package:night_reader/core/source/chapter_content_kind.dart';
import 'package:night_reader/core/storage/book_toc_replacer.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/reader_agent/generated_sources.dart';
import 'package:night_reader/core/reader_agent/source_inference.dart';
import 'package:night_reader/core/source/public_book.dart';
import 'package:night_reader/core/source/public_pages.dart';
import 'package:night_reader/core/source/static_source.dart';
import 'package:night_reader/core/source_switch/same_book.dart';

class _Model extends AgentServices {
  _Model() : super(const AgentConfig());
  final requests = <String>[];
  bool invalid = false;
  bool captions = true;
  List<String> shapes = const [];
  List<List<int>> keep = const [];
  @override
  Future<Map> complete(
    List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>> tools,
    CancelToken token,
  ) async {
    requests.add(jsonEncode(messages));
    final data = jsonDecode(messages.last['content']) as Map;
    final args = <String, dynamic>{
      for (final k
          in (tools.single['function']['parameters']['required'] as List))
        k: 0,
    };
    if (data.containsKey('other')) {
      final names = (data['other'] as List).map((item) => item[1]).toList();
      args['other'] = names.indexOf('青山');
      if (names.contains('月光')) {
        args['alternatives'] = [names.indexOf('月光')];
      }
    }
    if (data['groups'] case final List groups) {
      args['priority'] = [
        for (final s in shapes) groups.indexWhere((g) => g[1] == s),
      ];
    }
    if (data.containsKey('ties')) args['keep'] = keep;
    if (data.containsKey('order') && captions) args['order'] = 1;
    if (invalid) args['search'] = 42;
    return {
      'tool_calls': [
        {
          'function': {'name': 'select_rules', 'arguments': jsonEncode(args)},
        },
      ],
    };
  }
}

class _Web extends PublicPages {
  _Web(super.token);
  final calls = <Uri>[];
  bool comic = false, fixed = false, duplicate = false, gated = false;
  String home =
      '<meta property="og:site_name" content="月光書屋"><form action="/search"><input type="search" name="q"></form><a href="/b">青山</a>';
  String css = 'toc';
  final overrides = <String, String>{};
  final errors = <String, Exception>{};
  @override
  Future<String> read(Uri uri) async {
    calls.add(uri);
    if (errors[uri.path] case final error?) throw error;
    if (overrides[uri.path] case final body?) return body;
    if (uri.path == '/') return home;
    if (uri.path == '/search') {
      const a = '<h3><a href="/a">星河</a></h3>';
      const b = '<h3><a href="/b">青山</a></h3>';
      if (fixed) return a + b;
      return switch (uri.queryParameters['q']) {
        '星河' => a,
        '青山' => b,
        '月光' => '<h3><a href="/c">月光</a></h3>',
        _ => '',
      };
    }
    final id = uri.pathSegments.first;
    final title = id == 'a'
        ? '星河'
        : id == 'c'
        ? '月光'
        : '青山';
    if (uri.path == '/$id') {
      return '<meta property="og:novel:author" content="小風"><h1>$title</h1><section class="$css"><a href="/$id/1">第一回</a><a href="/$id/2">第二回</a></section><a href="/home">首頁</a>';
    }
    if (gated && id == 'b') return '<input type=password>';
    final body = comic
        ? '<main><img src="/$id/p2" alt="圖2"><img src="/$id/p1" alt="圖1"></main>'
        : '<article><p>${'從前的故事$title' * 30}</p></article>';
    return '<h1>$title${uri.path.endsWith('1') ? '第一回' : '第二回'}</h1>$body';
  }

  @override
  Future<Uint8List> image(Uri uri, {Uri? document}) async {
    calls.add(uri);
    return Uint8List.fromList(
      utf8.encode(duplicate ? uri.pathSegments.last : uri.path),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late BookSourceDao dao;
  late ChapterDao chapters;
  late GeneratedSources manager;
  late SourceInference inference;
  late _Web web;
  late _Model model;
  final seed = (
    title: '星河',
    kind: BookSourceKind.novel,
    detail: Uri.parse('https://read.example/a'),
    chapter: Uri.parse('https://read.example/a/1'),
  );
  final comic = (
    title: seed.title,
    kind: BookSourceKind.comic,
    detail: seed.detail,
    chapter: seed.chapter,
  );
  setUp(() {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    dao = BookSourceDao(db);
    chapters = ChapterDao(db);
    manager = GeneratedSources(dao);
    final token = CancelToken();
    model = _Model();
    web = _Web(token);
    inference = SourceInference(model, web, token);
    addTearDown(web.close);
    addTearDown(model.close);
  });

  test('會話的 API 已失效時，手動加入源提示重選，背景生成也不改用預設 API', () async {
    FlutterSecureStorage.setMockInitialValues({});
    await const AgentConfig(
      baseUrl: 'https://main.example',
      model: 'main',
    ).save();
    const choice = (serviceId: 'removed', model: 'old');
    await expectLater(
      manager.generateAndEnable(seed, modelChoice: choice),
      throwsA(
        isA<AgentFailure>().having(
          (e) => e.message,
          '提示',
          contains('重新选择 API'),
        ),
      ),
    );
    await manager.schedule(seed, modelChoice: choice);
    expect(await dao.getAllPart(), isEmpty);
  });

  test('預設 128K；保留已存的 4K、32K 和不限', () async {
    expect(const AgentConfig().contextTokenBudget, 131072);
    for (final length in [null, 4, 32, 0]) {
      FlutterSecureStorage.setMockInitialValues({
        AgentConfig.preference: jsonEncode({'contextLengthK': ?length}),
      });
      final config = await AgentConfig.load();
      expect(config.contextLengthK, length ?? 128);
      expect(AgentConfig.contextLengthPresets, contains(config.contextLengthK));
    }
  });

  final splitSeed = (
    title: seed.title,
    kind: seed.kind,
    detail: seed.detail.resolve('/a/list'),
    chapter: seed.chapter,
  );
  void splitPages() {
    for (final (id, title) in [('a', '星河'), ('b', '青山')]) {
      web.overrides['/$id'] =
          '<h1>$title</h1><nav><a href="/$id/1">試讀</a>'
          '<a class="list" href="/$id/list">完整目錄</a></nav>';
      web.overrides['/$id/list'] =
          '<h1>$title</h1><section class="toc">'
          '<a href="/$id/1">第一回</a><a href="/$id/2">第二回</a></section>';
    }
  }

  test('搜尋連到詳情、完整目錄另頁：雙作品驗證並保留詳情網址', () async {
    splitPages();
    final source = (await manager.ensure(splitSeed, inference))!;
    expect(source.ruleBookInfo!.tocUrl, 'a.list');
    expect(GeneratedSources.sampleOf(source), splitSeed);
    expect(web.calls.map((u) => u.path), containsAll(['/b/list', '/b/2']));
    final site = StaticSource(BookSource.fromJson(source.toJson()), web);
    final book = (await site.search('星河')).single.toBook();
    expect(book.bookUrl, '${seed.detail}');
    expect(book.tocUrl, '${splitSeed.detail}');
    expect(await site.chapters(book), hasLength(2));
  });
  test('第二部目錄書名不符、入口不唯一時不寫入', () async {
    splitPages();
    web.overrides['/b/list'] = web.overrides['/b/list']!.replaceFirst(
      '青山',
      '星河',
    );
    await expectLater(
      manager.ensure(splitSeed, inference),
      throwsFormatException,
    );
    splitPages();
    web.overrides['/b'] =
        '${web.overrides['/b']}<a class="list" href="/c/list">另一部</a>';
    await expectLater(
      manager.ensure(splitSeed, inference),
      throwsFormatException,
    );
    expect(await dao.getAll(), isEmpty);
  });
  test('探測詳情與驗證第二部時保留驗證例外', () async {
    splitPages();
    for (final path in ['/a', '/b', '/b/2']) {
      final error = PublicPageHttpException(
        uri: seed.detail.resolve(path),
        statusCode: 403,
        blocked: BlockedPage.challenge,
      );
      web.errors
        ..clear()
        ..[path] = error;
      await expectLater(inference.generate(splitSeed), throwsA(same(error)));
    }
    expect(await dao.getAll(), isEmpty);
  });
  test('第二部試讀取消，不再換章重試或儲存', () async {
    splitPages();
    final token = CancelToken()..cancel();
    web.errors['/b/2'] = token.cancelError!;
    await expectLater(
      manager.ensure(splitSeed, inference),
      throwsA(same(token.cancelError)),
    );
    expect(web.calls.last.path, '/b/2');
    expect(await dao.getAll(), isEmpty);
  });

  test('兩本小說驗證後存入正式書源，重新載入可搜尋、換源、更新與閱讀', () async {
    final previous = GeneratedSources.applied.value;
    await manager.ensure(seed, inference);
    final source = (await dao.getEnabled()).single;
    expect(source.bookSourceName, '月光書屋（小说）');
    expect(source.bookSourceGroup, 'AI 自动生成');
    expect(source.enabledCookieJar, isFalse);
    expect(source.enabledExplore, isFalse);
    expect(GeneratedSources.sampleOf(source), seed);
    expect(web.calls.map((u) => u.path), containsAll(['/a/1', '/b/2']));
    expect(model.requests.join(), isNot(contains('從前的故事')));
    expect(model.requests.join(), isNot(contains('https://')));
    final site = StaticSource(BookSource.fromJson(source.toJson()), web);
    final book = (await site.search(
      '星河',
      filter: sameBookFilter('星河', '小風', checkAuthor: true),
    )).single.toBook();
    expect(PublicBook.owns(book), isFalse);
    final rows = await site.chapters(book);
    expect(rows.map((r) => r.title), ['第一回', '第二回']);
    expect(await site.content(book, rows.last), contains('從前的故事星河'));
    expect((await site.chapters(book, limit: 1)).single.url, rows.first.url);
    expect(
      (await manager.ensure(seed, inference))?.bookSourceUrl,
      source.bookSourceUrl,
    );
    expect(model.requests, hasLength(2));
    expect(await dao.getAll(), hasLength(1));
    expect(GeneratedSources.applied.value, previous + 1);
  });
  test('樣本書名找不到才報失效，查無其他作品與作者篩選不觸發修復', () async {
    final site = StaticSource((await manager.ensure(seed, inference))!, web);
    expect(await site.search('星河', filter: (_, _) => false), isEmpty);
    web.overrides['/search'] = '<section>沒有結果</section>';
    expect(await site.search('無此書'), isEmpty);
    await expectLater(site.search('星河'), throwsFormatException);
  });
  test('小說書源改名和分組後匯出再匯入，保留驗證類型及修復樣本', () async {
    final source = (await manager.ensure(seed, inference))!
      ..bookSourceName = '漫畫和小說'
      ..bookSourceGroup = '有聲與文字';
    final imported = BookSource.fromJson(source.toLegadoJson())
      ..prepareIncoming();
    expect(imported.sourceKind, BookSourceKind.novel);
    expect(GeneratedSources.sampleOf(imported), seed);
    final site = StaticSource(imported, web);
    final book = (await site.search('星河')).single.toBook();
    expect(await site.chapters(book), hasLength(2));
  });
  test('漫畫核對兩套圖片指紋與圖注順序，主機名備援，過期重抓不能替換已核對的圖片', () async {
    web.comic = true;
    web.home = '<a href="/search?q=abc">abc</a><a href="/b">青山</a>';
    await manager.ensure(comic, inference);
    final source = (await dao.getEnabled()).single;
    expect(source.bookSourceName, 'read.example（漫画）');
    final site = StaticSource(source, web);
    final book = (await site.search('星河')).single.toBook();
    expect(PublicBook.usesPublicImages(book), isTrue);
    final row = (await site.chapters(book)).last;
    expect(
      await site.content(book, row),
      'https://read.example/a/p1\nhttps://read.example/a/p2',
    );
    final old = row.variable;
    final content = await CompleteContentFetcher.fetch(source, book, row);
    expect(chapterContentUsable(BookSourceKind.comic, content), isTrue);
    expect(ComicChapterDownload.imageUrlsOf(content), [
      'https://read.example/a/p1',
      'https://read.example/a/p2',
    ]);
    web.duplicate = true;
    await expectLater(
      site.content(book, row, force: true),
      throwsFormatException,
    );
    expect(row.variable, old);
  });
  test('追更保留同一話的圖片與進度，目錄縮水時保留舊資料', () async {
    web.comic = true;
    final site = StaticSource((await manager.ensure(comic, inference))!, web);
    final book = (await site.search('星河')).single.toBook()
      ..durChapterTime = 1
      ..chapterIndex = 1;
    final rows = await site.chapters(book);
    await site.content(book, rows.last);
    await chapters.replaceByBook(book.bookUrl, rows);
    final replacer = BookTocReplacer(chapterDao: chapters);
    final result = await replacer.replace(book, await site.chapters(book));
    expect(
      PublicBook.sameVerifiedImages(result.chapters.last, rows.last),
      isTrue,
    );
    expect(book.chapterIndex, 1);
    await expectLater(
      replacer.replace(book, [rows.first]),
      throwsFormatException,
    );
    expect(await chapters.getByBook(book.bookUrl), hasLength(2));
  });
  for (final reason in ['固定搜尋結果', '第二本鎖定', '相同圖片', '空殼搜尋', '模型越界']) {
    test('$reason 不存入任何書源', () async {
      web.fixed = reason == '固定搜尋結果';
      web.gated = reason == '第二本鎖定';
      web.comic = web.duplicate = reason == '相同圖片';
      if (reason == '空殼搜尋') web.home = '<script>search()</script>';
      model.invalid = reason == '模型越界';
      await expectLater(
        manager.ensure(web.comic ? comic : seed, inference),
        throwsFormatException,
      );
      expect(await dao.getAll(), isEmpty);
    });
  }
  test('手動和停用來源原樣保留，另一類可以獨立建立', () async {
    final manual = BookSource(
      bookSourceUrl: 'https://read.example/custom',
      bookSourceName: '我的小說',
      enabled: false,
    );
    await dao.upsert(manual);
    expect((await manager.ensure(seed, inference))?.bookSourceName, '我的小說');
    expect(web.calls, isEmpty);
    web.comic = true;
    final saved = (await manager.ensure(comic, inference))!..enabled = false;
    await dao.upsert(saved);
    expect((await manager.ensure(comic, inference))!.enabled, isFalse);
    expect(await dao.getAll(), hasLength(2));
    expect(model.requests, hasLength(2));
  });
  test('修復重驗兩部作品，保留自訂名稱分組，失敗與並行修改不覆寫舊規則', () async {
    await manager.ensure(seed, inference);
    final saved = (await dao.getAll()).single
      ..bookSourceName = '收藏'
      ..bookSourceGroup = '自訂';
    await dao.upsert(saved);
    web.css = 'newList';
    final changed = (await manager.ensure(
      seed,
      inference,
      failedSource: saved,
    ))!;
    expect(changed.ruleToc!.chapterList, contains('newList'));
    expect(changed.bookSourceName, '收藏');
    expect(changed.bookSourceGroup, '自訂');
    web.gated = true;
    await expectLater(
      manager.ensure(seed, inference, failedSource: changed),
      throwsFormatException,
    );
    expect((await dao.getAll()).single.toJson(), changed.toJson());
    web.gated = false;
    web.css = 'again';
    expect(
      await manager.ensure(
        seed,
        inference,
        failedSource: changed,
        stillConfigured: () async {
          await dao.upsert(
            (await dao.getAll()).single
              ..bookSourceName = '已修改'
              ..enabled = false,
          );
          return true;
        },
      ),
      isNull,
    );
    final after = (await dao.getAll()).single;
    expect(after.bookSourceName, '已修改');
    expect(after.enabled, isFalse);
    expect(after.ruleToc!.chapterList, changed.ruleToc!.chapterList);
  });
  test('第一部候選不可讀時，只從模型確認的備選再驗一次', () async {
    web.gated = true;
    web.home += '<a href="/c">月光</a>';
    await manager.ensure(seed, inference);
    expect(
      web.calls.map((uri) => uri.path),
      containsAllInOrder(['/a/1', '/b/2', '/c/2']),
    );
    expect(await dao.getEnabled(), hasLength(1));
  });
  test('混合目錄由模型選出正篇與優先版本，保留半話並套用到另一本書', () async {
    model.shapes = ['新版#話', '第#話'];
    for (final (id, name) in [('a', '星河'), ('b', '青山')]) {
      web.overrides['/$id'] =
          '<h1>$name</h1><section class="toc"><a href="/$id/v">第1卷</a><a href="/$id/1">第1話</a><a href="/$id/half">第1.5話</a><a href="/$id/2">第2話</a><a href="/$id/new">新版2話</a><a href="/$id/ex">外傳1話</a></section>';
      web.overrides['/$id/1'] =
          '<title>$name-第1話</title><article><p>${name * 85}</p></article><a rel="next" href="/$id/half">繼續</a>';
      web.overrides['/$id/new'] =
          '<title>$name-新版2話</title><article><p>${name * 94}</p></article>';
    }
    await manager.ensure(seed, inference);
    final site = StaticSource((await dao.getEnabled()).single, web);
    for (final name in ['星河', '青山']) {
      final book = (await site.search(name)).single.toBook();
      expect((await site.chapters(book)).map((r) => r.title), [
        '第1話',
        '第1.5話',
        '新版2話',
      ]);
    }
  });
  for (final mixed in [false, true]) {
    test('${mixed ? '混合格式' : '單一格式'}同號上下篇由模型保留，新舊版擇一，重複標題去重並校正亂序', () async {
      model.shapes = ['第#話'];
      model.keep = [
        [0, 1],
        [1],
      ];
      web.overrides['/a'] =
          '<h1>星河</h1><section class="toc">${mixed ? '<a href="/a/v">第1卷</a>' : ''}<a href="/a/1">第1話 上</a><a href="/a/1b">第1話 下</a><a href="/a/3">第3話 舊版</a><a href="/a/3b">第3話 新版</a><a href="/a/2">第2話</a><a href="/a/2b">第2話</a></section>';
      web.overrides['/a/1'] =
          '<title>星河-第1話 上</title><article><p>${'星河' * 85}</p></article>';
      web.overrides['/b'] = '<h1>青山</h1><section class="toc"><a href="/b/1">第1話</a><a href="/b/2">第2話</a></section>';
      web.overrides['/b/2'] =
          '<title>青山-第2話</title><article><p>${'青山' * 85}</p></article>';
      final site = StaticSource((await manager.ensure(seed, inference))!, web);
      final book = (await site.search('星河')).single.toBook();
      expect((await site.chapters(book)).map((r) => r.title), [
        '第1話 上',
        '第1話 下',
        '第2話',
        '第3話 新版',
      ]);
    });
  }
  for (final reason in [
    '錯章',
    '錯作品',
    '分頁',
    '正文群變動',
    '圖注缺頁',
    '圖注亂序未選排序',
    '缺少部分圖注',
    '頁數不符',
  ]) {
    test('$reason 不得啟用', () async {
      web.comic = true;
      model.captions = reason != '圖注亂序未選排序' && reason != '缺少部分圖注';
      if (!model.captions) {
        web.overrides['/a/1'] =
            '<h1>星河第一回</h1><main><img src="/a/p1"><img src="/a/p2"></main>';
      }
      if (reason == '頁數不符') web.overrides['/a'] = '<h1>星河</h1><section class="toc"><a href="/a/1">第一回 (3p)</a></section>';
      for (final i in [1, 2]) {
        final title = reason == '錯作品' ? '星河' : '青山';
        final chapter = reason == '錯章'
            ? '第三回'
            : i == 1
            ? '第一回'
            : '第二回';
        final tag = reason == '正文群變動' ? 'section' : 'main';
        web.overrides['/b/$i'] =
            '<h1>$title$chapter</h1><$tag><img src="/b/p2" alt="圖${reason == '圖注缺頁' ? 3 : 2}"><img src="/b/p1" alt="${reason == '缺少部分圖注' ? '' : '圖1'}"></$tag>${reason == '分頁' ? '<a rel="next" href="/more">繼續</a>' : ''}';
      }
      await expectLater(
        manager.ensure(comic, inference),
        throwsFormatException,
      );
      expect(await dao.getAll(), isEmpty);
    });
  }
  for (final reason in ['取消', '服務變更', '並行刪除']) {
    test('$reason 不寫入或復活來源', () async {
      final before = reason == '並行刪除'
          ? await manager.ensure(seed, inference)
          : null;
      final result = await manager.ensure(
        seed,
        inference,
        failedSource: before,
        stillConfigured: () async {
          if (before != null) await dao.deleteByUrl(before.bookSourceUrl);
          if (reason == '取消') inference.token.cancel();
          return reason != '服務變更';
        },
      );
      expect(result, isNull);
      expect(await dao.getAll(), isEmpty);
    });
  }
  test('拒絕跨站、內網與自由格式規則，查詢詞只能佔一個欄位', () async {
    final source = (await manager.ensure(seed, inference))!;
    final site = StaticSource(source, web);
    expect(site.query('a&x=1').queryParameters, {'q': 'a&x=1'});
    for (final url in [
      'https://other.example/x',
      'http://read.example/x',
      'https://127.0.0.1/a',
    ]) {
      expect(() => site.checked(Uri.parse(url)), throwsFormatException);
    }
    source.ruleSearch!.bookList = '@js:alert(1)';
    await expectLater(site.search('星河'), throwsFormatException);
  });
}
