import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/reader_agent/site_blacklist.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Network implements HttpClientAdapter {
  _Network(this.reply);
  final ResponseBody Function(RequestOptions) reply;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    requests.add(options);
    return reply(options);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(Object value, [int status = 200]) => ResponseBody.fromString(
  jsonEncode(value),
  status,
  headers: {
    Headers.contentTypeHeader: ['application/json; charset=utf-8'],
  },
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SiteBlacklist.resetForTesting();
  });
  test('模型列表只用目前服務的網址與金鑰，保留閘道路徑、順序和大小寫', () async {
    final network = _Network(
      (_) => _json({
        'data': [
          {'id': ' vendor/B '},
          {'id': 'A'},
          {'id': 'vendor/B'},
          {'id': 'a'},
          {'id': 42},
          null,
          {'id': ''},
          {'id': 'x\ny'},
          {'id': 'test-credential'},
          {'id': 'prefix-test-credential'},
          {'id': 'separate'},
          {'id': 'https://example.org/tenant/v1'},
        ],
      }),
    );
    for (final path in ['/', '/chat/completions/', '/responses']) {
      final services = AgentServices(
        AgentConfig(
          baseUrl: 'https://example.org/tenant/v1$path',
          key: 'test-credential',
          searchKey: 'separate',
        ),
        client: Dio()..httpClientAdapter = network,
      );
      addTearDown(services.close);
      expect(await services.listModels(CancelToken()), ['vendor/B', 'A', 'a']);
      final request = network.requests.last;
      expect(request.uri.toString(), 'https://example.org/tenant/v1/models');
      expect(request.method, 'GET');
      expect(request.data, isNull);
      expect(request.followRedirects, isFalse);
      expect(request.headers['Authorization'], 'Bearer test-credential');
    }
    expect(network.requests, hasLength(3));
  });

  test('無金鑰服務、空列表、錯誤格式、認證失敗和取消', () async {
    final responses = [
      _json({'data': []}),
      _json({'data': {}}),
      _json({'error': 'private'}, 401),
    ];
    final network = _Network((_) => responses.removeAt(0));
    final services = AgentServices(
      const AgentConfig(baseUrl: 'https://example.org'),
      client: Dio()..httpClientAdapter = network,
    );
    addTearDown(services.close);
    expect(await services.listModels(CancelToken()), isEmpty);
    expect(network.requests.single.headers, isNot(contains('Authorization')));
    await expectLater(
      services.listModels(CancelToken()),
      throwsA(isA<AgentFailure>()),
    );
    await expectLater(
      services.listModels(CancelToken()),
      throwsA(
        isA<AgentFailure>()
            .having((e) => e.status, 'status', 401)
            .having((e) => e.message, 'message', isNot(contains('private'))),
      ),
    );
    await expectLater(
      services.listModels(CancelToken()..cancel()),
      throwsA(isA<DioException>()),
    );
    expect(network.requests, hasLength(3));
  });

  test('可保存多個 API，修改其中一項時保留其他 API', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const firstDraft = AgentConfig(
      name: '主要服務',
      baseUrl: 'https://example.org/v1',
      model: 'base',
    );
    final first = await firstDraft.save();
    final second = await const AgentConfig(
      name: '備用服務',
      baseUrl: 'https://backup.example/v1',
      model: 'backup-model',
      key: 'credential-sentinel',
    ).save(add: true);

    expect(first.serviceId, isNotEmpty);
    expect(second.serviceId, isNot(first.serviceId));
    expect((await AgentConfig.load()).serviceId, first.serviceId);
    expect(
      (await AgentConfig.load(
        choice: (serviceId: second.serviceId, model: null),
      )).model,
      'backup-model',
    );

    final updated = await first.copyWith(model: 'next').save(replacing: first);
    final profiles = await AgentProfiles.load();
    expect(updated.serviceId, first.serviceId);
    expect(profiles.primary.model, 'next');
    expect(profiles.entries.map((profile) => profile.serviceId), [
      first.serviceId,
      second.serviceId,
    ]);
    final secureValue = const FlutterSecureStorage().read(
      key: AgentConfig.preference,
    );
    expect(await secureValue, contains('credential-sentinel'));
  });

  test('可設定預設項與刪除 API，其他服務識別碼維持不變', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final primary = await const AgentConfig(
      name: '第一項',
      baseUrl: 'https://first.example/v1',
      model: 'first-model',
    ).save();
    final secondary = await const AgentConfig(
      name: '第二項',
      baseUrl: 'https://second.example/v1',
      model: 'second-model',
    ).save(add: true);

    await AgentProfiles.setDefault(secondary.serviceId);
    expect((await AgentConfig.load()).serviceId, secondary.serviceId);
    expect(
      (await AgentConfig.load(
        choice: (serviceId: primary.serviceId, model: null),
      )).model,
      'first-model',
    );

    await AgentProfiles.remove(primary.serviceId);
    final remaining = await AgentProfiles.load();
    expect(remaining.entries, hasLength(1));
    expect(remaining.primary.serviceId, secondary.serviceId);
    await expectLater(
      AgentConfig.load(choice: (serviceId: primary.serviceId, model: null)),
      throwsA(isA<AgentFailure>()),
    );
    await AgentProfiles.remove(secondary.serviceId);
    expect((await AgentProfiles.load()).entries, isEmpty);
    expect((await AgentConfig.load()).configured, isFalse);
    await expectLater(
      secondary.save(replacing: secondary),
      throwsA(isA<AgentFailure>()),
    );
    expect((await AgentProfiles.load()).entries, isEmpty);
  });

  test('並行新增不漏項，過期草稿不得覆寫新模型或復原舊綁定', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const draft = AgentConfig(baseUrl: 'https://test.example', model: 'a');
    final first = await draft.save();
    await Future.wait([
      for (final name in ['b', 'c']) draft.copyWith(name: name).save(add: true),
    ]);
    final updated = await first.copyWith(model: 'next').save(replacing: first);
    await expectLater(
      first.save(replacing: first),
      throwsA(isA<AgentFailure>()),
    );
    await expectLater(
      draft.save(replacing: const AgentConfig()),
      throwsA(isA<AgentFailure>()),
    );
    final profiles = await AgentProfiles.load();
    expect(profiles.entries, hasLength(3));
    expect(
      profiles.resolve((serviceId: first.serviceId, model: null)).model,
      updated.model,
    );
    for (final invalid in ['', 'a\nb', 'https://test.example']) {
      expect(
        () => profiles.resolve((serviceId: first.serviceId, model: invalid)),
        throwsA(isA<AgentFailure>()),
      );
    }
  });

  test('舊單配置仍可讀取，變更 URL 或密鑰後舊會話 API 綁定失效', () async {
    FlutterSecureStorage.setMockInitialValues({
      AgentConfig.preference: jsonEncode({
        'baseUrl': 'https://example.org/v1',
        'model': 'original',
      }),
    });
    final original = await AgentConfig.load();
    final migratedStorage = await const FlutterSecureStorage().read(
      key: AgentConfig.preference,
    );
    expect(migratedStorage, contains('profiles'));
    expect(migratedStorage, contains(original.serviceId));
    var current = await original
        .copyWith(model: 'updated', contextLengthK: 8)
        .save(replacing: original);
    final changed = await AgentConfig.load();
    expect(changed.serviceId, original.serviceId);
    expect(changed.model, 'updated');
    expect(changed.contextLengthK, 8);
    for (final mutate in <AgentConfig Function(AgentConfig)>[
      (config) => config.copyWith(key: 'new'),
      (config) => config.copyWith(baseUrl: 'https://example.net'),
      (config) => config.copyWith(
        engine: SearchEngine.searxng,
        searchUrl: 'https://search.example',
      ),
      (config) => config.copyWith(searchUrl: 'https://other-search.example'),
      (config) => config.copyWith(
        engine: SearchEngine.tavily,
        searchKey: 'mock-search',
      ),
      (config) => config.copyWith(searchKey: 'changed-search'),
    ]) {
      final previous = current;
      final next = await mutate(previous).save(replacing: previous);
      final profiles = await AgentProfiles.load();
      expect(profiles.primary.serviceId, next.serviceId);
      expect(next.serviceId, isNot(previous.serviceId));
      await expectLater(
        AgentConfig.load(choice: (serviceId: previous.serviceId, model: null)),
        throwsA(isA<AgentFailure>()),
      );
      current = await AgentConfig.load();
      await expectLater(
        AgentConfig.load(choice: (serviceId: original.serviceId, model: null)),
        throwsA(isA<AgentFailure>()),
      );
      expect(current.serviceId, next.serviceId);
    }
  });

  test('選定的 API 會用會話指定的模型與自身密鑰送出請求', () async {
    FlutterSecureStorage.setMockInitialValues({});
    await const AgentConfig(
      name: '第一個 API',
      baseUrl: 'https://first.example/v1',
      model: 'first-model',
      key: 'first-credential',
    ).save();
    final selected = await const AgentConfig(
      name: '第二個 API',
      baseUrl: 'https://selected.example/v1',
      model: 'selected-model',
      key: 'selected-credential',
    ).save(add: true);
    final network = _Network(
      (_) => _json({
        'choices': [
          {
            'message': {'content': 'OK'},
          },
        ],
      }),
    );
    final services = AgentServices(
      await AgentConfig.load(
        choice: (serviceId: selected.serviceId, model: 'session-model'),
      ),
      client: Dio()..httpClientAdapter = network,
    );
    addTearDown(services.close);
    await services.testConnection(CancelToken());
    expect((network.requests.single.data as Map)['model'], 'session-model');
    expect(network.requests.single.uri.host, 'selected.example');
    expect(
      (network.requests.single.headers['Authorization'] as String),
      'Bearer selected-credential',
    );
  });
  test('未選預設檔時，僅官方端點與支援的模型可優先使用 API 自帶搜尋', () {
    expect(
      const AgentConfig(
        baseUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-flash',
      ).nativeSearch,
      NativeSearch.deepseek,
    );
    expect(
      const AgentConfig(
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o',
      ).nativeSearch,
      NativeSearch.openai,
    );
    expect(
      const AgentConfig(
        baseUrl: 'https://api.relaycore.cn/v1',
        model: 'deepseek-flash',
      ).nativeSearch,
      NativeSearch.none,
    );
    expect(
      const AgentConfig(
        baseUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-v4-flash',
      ).nativeSearch,
      NativeSearch.deepseek,
    );
    expect(
      const AgentConfig(
        baseUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-v4-pro',
      ).nativeSearch,
      NativeSearch.none,
    );
    expect(
      const AgentConfig(
        baseUrl: 'http://api.deepseek.com/v1',
        model: 'deepseek-flash',
      ).nativeSearch,
      NativeSearch.none,
    );
  });

  test('Responses 端點接在服務地址後，不重複 chat 後綴', () {
    expect(
      const AgentConfig(
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o',
      ).responses.toString(),
      'https://api.openai.com/v1/responses',
    );
    expect(
      const AgentConfig(
        baseUrl: 'https://api.openai.com/v1/chat/completions',
        model: 'gpt-4o',
      ).responses.toString(),
      'https://api.openai.com/v1/responses',
    );
  });

  test('預設檔使用官方 DeepSeek 聯網搜尋並只取結構化來源', () async {
    final adapter = _Network((options) {
      expect(
        options.uri.toString(),
        'https://api.deepseek.com/v1/chat/completions',
      );
      expect(options.headers['Authorization'], 'Bearer model-key');
      final body = options.data as Map;
      expect(body['model'], 'deepseek-flash');
      expect(body['tools'], [
        {'type': 'deepseek_web_search'},
      ]);
      expect(body['thinking'], {'type': 'disabled'});
      expect(body['stream'], isFalse);
      return _json({
        'choices': [
          {
            'message': {
              'content': '正文提到的 https://prose.example/ 不能當來源',
              'server_tool_calls': [
                {
                  'calls': [
                    {
                      'type': 'deepseek_web_search',
                      'status': 'completed',
                      'kind': 'search',
                      'sources': [
                        {
                          'type': 'url',
                          'url': 'https://book.example/a',
                          'title': '來源甲',
                        },
                        {'type': 'url', 'url': 'http://book.example/not-https'},
                        {'type': 'url', 'url': 'https://127.0.0.1/local'},
                        {'type': 'url', 'url': 'https://zhihu.com/question/1'},
                      ],
                    },
                  ],
                },
              ],
              'annotations': [
                {
                  'type': 'url_citation',
                  'url_citation': {
                    'url': 'https://book.example/b',
                    'title': '來源乙',
                  },
                },
              ],
            },
          },
        ],
      });
    });
    final services = AgentServices(
      const AgentConfig(
        baseUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-flash',
        key: 'model-key',
        engine: SearchEngine.native,
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    final urls = await services.search('星河 漫畫', CancelToken());
    expect(urls.map((u) => u.toString()), [
      'https://book.example/a',
      'https://book.example/b',
    ]);
    expect(services.searchTitles[urls.first], '來源甲');
    expect(services.searchTitles[urls.last], '來源乙');
    expect(adapter.requests, hasLength(1));
  });

  test('原生搜尋失敗回退所選引擎，之後不再重試失敗的服務端工具', () async {
    var native = 0;
    var bing = 0;
    final adapter = _Network((options) {
      if (options.uri.host == 'api.deepseek.com') {
        native++;
        return _json({
          'error': {'message': 'tool not supported'},
        }, 400);
      }
      expect(options.uri.host, 'www.bing.com');
      bing++;
      return ResponseBody.fromString(
        '<rss><channel><item><link>https://book.example/bing$bing</link>'
        '<title>Bing</title></item></channel></rss>',
        200,
        headers: {
          Headers.contentTypeHeader: ['application/rss+xml; charset=utf-8'],
        },
      );
    });
    final services = AgentServices(
      const AgentConfig(
        baseUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-flash',
        key: 'model-key',
        engine: SearchEngine.bing,
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    final first = await services.search('星河', CancelToken());
    final second = await services.search('星河 2', CancelToken());
    expect(first.single.toString(), 'https://book.example/bing1');
    expect(second.single.toString(), 'https://book.example/bing2');
    expect(native, 1);
    expect(bing, 2);
  });

  test('官方端點暫時限流時回退，下次仍先嘗試原生搜尋', () async {
    var native = 0;
    final adapter = _Network((options) {
      if (options.uri.host == 'api.openai.com') {
        native++;
        if (native == 1) {
          return _json({
            'error': {'message': 'rate limited'},
          }, 429);
        }
        return _json({
          'status': 'completed',
          'output': [
            {
              'type': 'web_search_call',
              'action': {
                'sources': [
                  {'type': 'url', 'url': 'https://book.example/native'},
                ],
              },
            },
          ],
        });
      }
      expect(options.uri.host, 'www.bing.com');
      return ResponseBody.fromString(
        '<rss><channel><item><link>https://book.example/bing</link>'
        '<title>Bing</title></item></channel></rss>',
        200,
        headers: {
          Headers.contentTypeHeader: ['application/rss+xml; charset=utf-8'],
        },
      );
    });
    final services = AgentServices(
      const AgentConfig(
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o',
        key: 'openai-key',
        engine: SearchEngine.bing,
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    final first = await services.search('星河', CancelToken());
    final second = await services.search('星河 2', CancelToken());
    expect(first.single.toString(), 'https://book.example/bing');
    expect(second.single.toString(), 'https://book.example/native');
    expect(native, 2);
  });

  test('官方 OpenAI 使用 Responses 的 web_search 並解析來源與引用', () async {
    final adapter = _Network((options) {
      expect(options.uri.toString(), 'https://api.openai.com/v1/responses');
      expect(options.headers['Authorization'], 'Bearer openai-key');
      final body = options.data as Map;
      expect(body['model'], 'gpt-4o');
      expect(body['tools'], [
        {'type': 'web_search'},
      ]);
      expect(body['tool_choice'], 'required');
      expect(body['include'], ['web_search_call.action.sources']);
      expect(body['store'], isFalse);
      expect(body['stream'], isFalse);
      return _json({
        'status': 'completed',
        'output': [
          {
            'type': 'web_search_call',
            'action': {
              'type': 'search',
              'sources': [
                {
                  'type': 'url',
                  'url': 'https://book.example/openai',
                  'title': 'OpenAI 來源',
                },
              ],
            },
          },
          {
            'type': 'message',
            'content': [
              {
                'type': 'output_text',
                'text': '...',
                'annotations': [
                  {
                    'type': 'url_citation',
                    'url': 'https://book.example/cite',
                    'title': '引用',
                  },
                ],
              },
            ],
          },
        ],
      });
    });
    final services = AgentServices(
      const AgentConfig(
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o',
        key: 'openai-key',
        engine: SearchEngine.tavily,
        searchKey: 'tavily-key',
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    final urls = await services.search('星河', CancelToken());
    expect(urls.map((u) => u.toString()), [
      'https://book.example/openai',
      'https://book.example/cite',
    ]);
    expect(services.searchTitles[urls.last], '引用');
    expect(adapter.requests, hasLength(1));
  });

  test('原生搜尋沒有來源時回退所選引擎', () async {
    var bing = 0;
    final adapter = _Network((options) {
      if (options.uri.host == 'api.openai.com') {
        return _json({
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': '這次沒有搜尋'},
              ],
            },
          ],
        });
      }
      bing++;
      return ResponseBody.fromString(
        '<rss><channel><item><link>https://book.example/fallback</link>'
        '<title>Fallback</title></item></channel></rss>',
        200,
        headers: {
          Headers.contentTypeHeader: ['application/rss+xml; charset=utf-8'],
        },
      );
    });
    final services = AgentServices(
      const AgentConfig(
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o',
        key: 'openai-key',
        engine: SearchEngine.bing,
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    final urls = await services.search('星河', CancelToken());
    expect(urls.single.toString(), 'https://book.example/fallback');
    expect(bing, 1);
  });

  test('預設檔只用 OpenAI，無來源或服務失敗時不外送給其他引擎', () async {
    var calls = 0;
    final adapter = _Network((options) {
      expect(options.uri.toString(), 'https://api.openai.com/v1/responses');
      if (++calls == 1) {
        return _json({
          'output': [
            {
              'type': 'web_search_call',
              'status': 'completed',
              'action': {'sources': []},
            },
          ],
        });
      }
      return _json({'error': 'rate limited'}, 429);
    });
    final services = AgentServices(
      const AgentConfig(
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o',
        engine: SearchEngine.native,
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    expect(await services.search('星河', CancelToken()), isEmpty);
    await expectLater(
      services.search('星河', CancelToken()),
      throwsA(isA<AgentFailure>().having((e) => e.status, 'status', 429)),
    );
    expect(adapter.requests, hasLength(2));
  });

  test('RelayCore 以完整模型名呼叫 DeepSeek 工具，不轉往官方站', () async {
    const config = AgentConfig(
      baseUrl: 'https://api.relaycore.cn/v1',
      model: 'deepseek-v4.1-flash-1214',
      engine: SearchEngine.native,
    );
    final adapter = _Network((options) {
      expect(
        options.uri.toString(),
        'https://api.relaycore.cn/v1/chat/completions',
      );
      expect(options.followRedirects, isFalse);
      final body = options.data as Map;
      expect(body['model'], config.model);
      expect(body['tools'], [
        {'type': 'deepseek_web_search'},
      ]);
      return _json({
        'choices': [
          {
            'message': {
              'annotations': [
                {'type': 'url_citation', 'url': 'https://book.example/gateway'},
              ],
            },
          },
        ],
      });
    });
    final services = AgentServices(
      config,
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    expect(
      (await services.search('星河', CancelToken())).single.path,
      '/gateway',
    );
    expect(adapter.requests, hasLength(1));
  });

  test('自訂模型嘗試 Responses 後改用 Chat，保留路徑前綴並記住成功協議', () async {
    const config = AgentConfig(
      baseUrl: 'https://proxy.example/tenant/v1/chat/completions/',
      model: 'custom-model',
      engine: SearchEngine.native,
    );
    final adapter = _Network((request) {
      expect(request.uri.host, 'proxy.example');
      if (request.uri.path == '/tenant/v1/responses') return _json({}, 404);
      expect(request.uri.path, '/tenant/v1/chat/completions');
      expect(request.data, contains('web_search_options'));
      return _json({
        'citations': [
          'https://book.example/chat#part',
          'https://127.0.0.1/private',
        ],
      });
    });
    final service = AgentServices(
      config,
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(service.close);
    for (final query in ['星河', '星河 第二章']) {
      expect(
        (await service.search(query, CancelToken())).single.toString(),
        'https://book.example/chat',
      );
    }
    expect(adapter.requests, hasLength(3));
  });

  test('閘道忽略工具只回文字時改試同站 Responses，絕不採用文字網址', () async {
    const config = AgentConfig(
      baseUrl: 'https://gateway.example/v1',
      model: 'deepseek-custom',
      engine: SearchEngine.native,
    );
    final adapter = _Network((request) {
      expect(request.uri.host, 'gateway.example');
      if (request.uri.path == '/v1/chat/completions') {
        return _json({
          'choices': [
            {
              'message': {'content': 'https://invented.example/'},
            },
          ],
        });
      }
      expect(request.uri.path, '/v1/responses');
      return _json({
        'output': [
          {
            'type': 'web_search_call',
            'action': {
              'sources': [
                {'url': 'https://book.example/verified'},
              ],
            },
          },
        ],
      });
    });
    final service = AgentServices(
      config,
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(service.close);
    expect(
      (await service.search('星河', CancelToken())).single.path,
      '/verified',
    );
    expect(adapter.requests, hasLength(2));
  });

  test('Gemini 以同站 generateContent 搜尋並解析 groundingChunks', () async {
    const config = AgentConfig(
      baseUrl: 'https://proxy.example/team/v1beta/openai/',
      model: 'gemini-2.5-flash',
      key: 'test',
      engine: SearchEngine.native,
    );
    final adapter = _Network((request) {
      expect(
        request.uri.toString(),
        'https://proxy.example/team/v1beta/models/gemini-2.5-flash:generateContent',
      );
      expect(request.headers['x-goog-api-key'], 'test');
      expect(request.headers, isNot(contains('Authorization')));
      expect(request.data['tools'], [
        {'google_search': {}},
      ]);
      return _json({
        'candidates': [
          {
            'groundingMetadata': {
              'groundingChunks': [
                {
                  'web': {'uri': 'https://book.example/g', 'title': '星河'},
                },
              ],
            },
          },
        ],
      });
    });
    final service = AgentServices(
      config,
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(service.close);
    final uri = (await service.search('星河', CancelToken())).single;
    expect(uri.path, '/g');
    expect(service.searchTitles[uri], '星河');
  });

  test('Claude 以同站 Messages 搜尋並合併去重結構化引用', () async {
    const config = AgentConfig(
      baseUrl: 'https://proxy.example/team/v1',
      model: 'claude-sonnet-4',
      key: 'test',
      engine: SearchEngine.native,
    );
    final adapter = _Network((request) {
      expect(request.uri.toString(), 'https://proxy.example/team/v1/messages');
      expect(request.headers['x-api-key'], 'test');
      expect(request.headers['anthropic-version'], '2023-06-01');
      expect(request.data['tools'].single['name'], 'web_search');
      return _json({
        'content': [
          {
            'type': 'web_search_tool_result',
            'content': [
              {'type': 'web_search_result', 'url': 'https://book.example/c'},
            ],
          },
          {
            'type': 'text',
            'citations': [
              {
                'type': 'web_search_result_location',
                'url': 'https://book.example/c#ref',
              },
            ],
          },
        ],
      });
    });
    final service = AgentServices(
      config,
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(service.close);
    expect((await service.search('星河', CancelToken())).single.path, '/c');
  });

  test('聚合閘道拒絕兩種搜尋協議時明確提示，不外送或重複嘗試', () async {
    const config = AgentConfig(
      baseUrl: 'https://proxy.example/v1',
      model: 'qwen-plus',
      engine: SearchEngine.native,
    );
    final adapter = _Network((r) {
      expect(r.uri.host, 'proxy.example');
      if (r.uri.path.endsWith('/completions')) {
        expect(r.data['enable_search'], isTrue);
      }
      return _json({}, 400);
    });
    final services = AgentServices(
      config,
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    final unsupported = throwsA(
      isA<AgentFailure>().having(
        (e) => e.message,
        'message',
        AgentConfig.nativeUnavailable,
      ),
    );
    await expectLater(services.search('星河', CancelToken()), unsupported);
    await expectLater(services.search('星河 别名', CancelToken()), unsupported);
    expect(adapter.requests, hasLength(2));
  });

  test('閘道已選 Bing 時不會嘗試任何 API 搜尋協議', () async {
    final adapter = _Network((request) {
      expect(request.uri.host, 'www.bing.com');
      expect(request.headers, isNot(contains('Authorization')));
      return ResponseBody.fromString('<rss><channel/></rss>', 200);
    });
    final services = AgentServices(
      const AgentConfig(
        baseUrl: 'https://api.relaycore.cn/v1',
        model: 'deepseek-v4.1-flash-1214',
        key: 'model-test',
        engine: SearchEngine.bing,
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    expect(await services.search('novel', CancelToken()), isEmpty);
    expect(adapter.requests, hasLength(1));
  });

  test('跨站搜尋關閉時不呼叫原生工具', () async {
    final adapter = _Network((options) {
      fail('不應發出請求');
    });
    final services = AgentServices(
      const AgentConfig(
        baseUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-flash',
        key: 'model-key',
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    await expectLater(
      services.search('星河', CancelToken()),
      throwsA(
        isA<AgentFailure>().having(
          (e) => e.message,
          'message',
          contains('尚未开启跨站搜索'),
        ),
      ),
    );
    expect(adapter.requests, isEmpty);
  });

  test('独立搜索结果在返回前按网站过滤器规则排除主域名及子域名', () async {
    await SiteBlacklist.edit('paid.example.com', reason: 'VIP');
    final adapter = _Network((request) {
      expect(request.uri.host, 'www.bing.com');
      return ResponseBody.fromString(
        '''<rss><channel>
          <item><title>收费</title><link>https://chapter.paid.example.com/a</link></item>
          <item><title>公开</title><link>https://free.example.org/book</link></item>
        </channel></rss>''',
        200,
        headers: {
          Headers.contentTypeHeader: ['application/rss+xml; charset=utf-8'],
        },
      );
    });
    final services = AgentServices(
      const AgentConfig(
        baseUrl: 'https://proxy.example/v1',
        model: 'custom',
        engine: SearchEngine.bing,
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    final found = await services.search('星河', CancelToken());
    expect(found, [Uri.parse('https://free.example.org/book')]);
    expect(services.searchTitles[found.single], '公开');
  });

  test('原生搜索先排除前十个受限结果，再保留十条有效来源和标题', () async {
    await SiteBlacklist.edit('paid.example.com');
    final adapter = _Network(
      (request) => _json({
        'search_results': [
          for (final host in ['m.paid.example.com', 'open.example.org'])
            for (var i = 0; i < 12; i++)
              {'url': 'https://$host/book/$i', 'title': '书 $i'},
        ],
      }),
    );
    final services = AgentServices(
      const AgentConfig(
        baseUrl: 'https://proxy.example/v1',
        model: 'deepseek-flash',
        engine: SearchEngine.native,
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    final found = await services.search('星河', CancelToken());
    expect(found, hasLength(10));
    expect(found.every((u) => u.host == 'open.example.org'), isTrue);
    expect(services.searchTitles.keys, orderedEquals(found));
    expect(
      adapter.requests.single.data.toString(),
      isNot(contains('paid.example.com')),
    );
  });

  test('链接导入只读取公开文件，不发送鉴权或已有名单', () async {
    await SiteBlacklist.edit('existing.example');
    final adapter = _Network((request) {
      expect(request.uri.toString(), 'https://list.example/sites.txt');
      expect(request.data, isNull);
      expect(request.headers, isNot(contains('Authorization')));
      expect(request.followRedirects, isFalse);
      return ResponseBody.fromString('login.example\npaid.example', 200);
    });
    expect(
      await SiteBlacklist.importUrl(
        'https://list.example/sites.txt',
        CancelToken(),
        client: Dio()..httpClientAdapter = adapter,
      ),
      2,
    );
    expect(SiteBlacklist.entries, hasLength(SiteBlacklist.presets.length + 3));
  });

  test('链接导入取消或超过 2 MB 均不合并部分内容', () async {
    const link = 'https://list.example/sites.txt';
    await SiteBlacklist.load();
    final before = SiteBlacklist.exportJson();
    await expectLater(
      SiteBlacklist.importUrl(
        link,
        CancelToken()..cancel(),
        client: Dio()..httpClientAdapter = _Network((_) => fail('已取消')),
      ),
      throwsA(isA<DioException>()),
    );
    await expectLater(
      SiteBlacklist.importUrl(
        link,
        CancelToken(),
        client: Dio()
          ..httpClientAdapter = _Network(
            (_) => ResponseBody.fromString(
              'extra.example\n${' ' * (2 * 1024 * 1024)}',
              200,
            ),
          ),
      ),
      throwsFormatException,
    );
    expect(SiteBlacklist.exportJson(), before);
  });

  test('SearXNG 先排除预设，移除后下一次搜索立即生效', () async {
    final adapter = _Network(
      (r) => _json({
        'results': [
          for (var i = 0; i < 10; i++) {'url': 'https://tieba.baidu.com/p/$i'},
          {'url': 'https://read.example/book'},
        ],
      }),
    );
    final services = AgentServices(
      const AgentConfig(
        engine: SearchEngine.searxng,
        searchUrl: 'https://search.example',
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(services.close);
    expect(
      (await services.search('星河', CancelToken())).single.host,
      'read.example',
    );
    await SiteBlacklist.remove('tieba.baidu.com');
    expect(
      (await services.search('星河', CancelToken())).first.host,
      'tieba.baidu.com',
    );
  });
}
