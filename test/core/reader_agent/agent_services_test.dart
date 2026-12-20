import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';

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
  test('只在官方端點與支援的模型啟用 API 自帶搜尋', () {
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
      if (++calls == 1) return _json({'output': []});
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

  test('聚合閘道不接受預設檔，也不會送出搜尋請求', () async {
    const config = AgentConfig(
      baseUrl: 'https://api.relaycore.cn/v1',
      model: 'deepseek-flash',
      engine: SearchEngine.native,
    );
    final adapter = _Network((_) => fail('不應發出請求'));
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
    await expectLater(config.save(), unsupported);
    await expectLater(services.search('星河', CancelToken()), unsupported);
    expect(adapter.requests, isEmpty);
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
}
