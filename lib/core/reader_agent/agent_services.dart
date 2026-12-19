import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:xml/xml.dart';

import '../chinese/chinese_utils.dart';
import '../source/public_pages.dart';

class AgentFailure implements Exception {
  const AgentFailure(this.message, {this.transient = false});
  final String message;
  final bool transient;
}

/// Kelivo search service option names. Credentials never go into catalog calls.
enum SearchEngine { disabled, bing, searxng, tavily }

class AgentConfig {
  const AgentConfig({
    this.baseUrl = '',
    this.model = '',
    this.key = '',
    this.engine = SearchEngine.disabled,
    this.searchUrl = '',
    this.searchKey = '',
  });
  final String baseUrl, model, key, searchUrl, searchKey;
  final SearchEngine engine;
  static const preference = 'reader_agent.config';
  static const _storage = FlutterSecureStorage();
  bool get configured => baseUrl.isNotEmpty && model.isNotEmpty;
  String get identity => jsonEncode([baseUrl, model, engine.name, searchUrl]);

  static Uri endpoint(String input) {
    final uri = Uri.tryParse(input.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const AgentFailure('請填寫完整的 HTTPS 服務網址，不含帳密、查詢參數或片段。');
    }
    return uri;
  }

  Uri get chat {
    final base = endpoint(baseUrl);
    final path = base.path.replaceFirst(RegExp(r'/+$'), '');
    return base.replace(
      path: path.endsWith('/chat/completions')
          ? path
          : '$path/chat/completions',
    );
  }

  static Future<AgentConfig> load() async {
    final value = await _storage.read(key: preference);
    if (value == null) return const AgentConfig();
    final data = jsonDecode(value) as Map;
    final search = data['search'] as Map;
    return AgentConfig(
      baseUrl: data['baseUrl'],
      model: data['model'],
      key: data['key'],
      engine: SearchEngine.values.byName(search['type']),
      searchUrl: search['url'],
      searchKey: search['apiKey'],
    );
  }

  Future<void> save() async {
    if (baseUrl.isNotEmpty) endpoint(baseUrl);
    if (engine == SearchEngine.searxng) endpoint(searchUrl);
    if (engine == SearchEngine.tavily && searchKey.isEmpty) {
      throw const AgentFailure('請填寫 Tavily 搜尋金鑰。');
    }
    await _storage.write(
      key: preference,
      value: jsonEncode({
        'baseUrl': baseUrl,
        'model': model,
        'key': key,
        'search': {'type': engine.name, 'url': searchUrl, 'apiKey': searchKey},
      }),
    );
  }
}

/// One transport per operation. No shared cookies, authorization or log hooks.
class AgentServices {
  AgentServices(this.config, {Dio? client})
    : _client =
          client ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 60),
              sendTimeout: const Duration(seconds: 20),
            ),
          );
  final AgentConfig config;
  final searchTitles = <Uri, String>{};
  final Dio _client;
  void close() => _client.close(force: true);

  Future<Map> _request(
    Uri uri,
    CancelToken token, {
    Map<String, dynamic>? body,
    String key = '',
    required String service,
    bool rss = false,
    Duration? receiveTimeout,
  }) async {
    if (token.isCancelled) throw token.cancelError!;
    try {
      final response = await _client.requestUri<ResponseBody>(
        uri,
        data: body,
        cancelToken: token,
        options: Options(
          responseType: ResponseType.stream,
          receiveTimeout: receiveTimeout,
          receiveDataWhenStatusError: false,
          method: body == null ? 'GET' : 'POST',
          followRedirects: false,
          validateStatus: (status) => status == 200 || rss && status == 302,
          headers: {
            'Accept': rss
                ? 'application/rss+xml, application/xml'
                : 'application/json',
            if (key.isNotEmpty) 'Authorization': 'Bearer $key',
          },
        ),
      );
      if (response.statusCode == 302) {
        final target = Uri.tryParse(response.headers.value('location') ?? '');
        await response.data!.stream.listen(null).cancel();
        if (rss &&
            uri.host == 'www.bing.com' &&
            target?.host == 'cn.bing.com' &&
            target?.scheme == 'https' &&
            target?.path == '/search') {
          // Repeat only our original query on a fixed regional host.
          return await _request(
            uri.replace(host: 'cn.bing.com'),
            token,
            service: service,
            rss: true,
          );
        }
        throw AgentFailure('$service未提供可用的搜尋入口。');
      }
      final bytes = <int>[];
      await for (final block in response.data!.stream) {
        if (token.isCancelled) throw token.cancelError!;
        if (bytes.length + block.length > 2000000) {
          throw AgentFailure('$service回應過大。');
        }
        bytes.addAll(block);
      }
      final text = utf8.decode(bytes);
      if (rss) {
        if (text.contains('<!DOCTYPE')) throw const FormatException();
        final doc = XmlDocument.parse(text);
        final channel = doc.rootElement.getElement('channel');
        if (doc.rootElement.name.local != 'rss' || channel == null) {
          throw const FormatException();
        }
        return {
          'results': [
            for (final item in channel.findElements('item'))
              {
                'url': item.getElement('link')?.innerText.trim(),
                'title': item.getElement('title')?.innerText.trim(),
              },
          ],
        };
      }
      final parsed = jsonDecode(text);
      if (parsed is Map) return parsed;
    } on DioException catch (e) {
      if (token.isCancelled) rethrow;
      final status = e.response?.statusCode;
      if (e.type == DioExceptionType.receiveTimeout) {
        throw AgentFailure('$service回應逾時，請稍後重試。', transient: true);
      }
      throw AgentFailure(
        status == null
            ? '$service連線失敗，請檢查網路與網址。'
            : '$service回應 HTTP $status，請檢查網址、金鑰和服務權限。',
        transient: status == null || const {502, 503, 504}.contains(status),
      );
    } on FormatException {
      /* invalid JSON */
    }
    throw AgentFailure('$service未回傳有效的${rss ? ' RSS' : ' JSON'} 資料。');
  }

  Future<Map> complete(
    List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>> tools,
    CancelToken token,
  ) async {
    final data = await _request(
      config.chat,
      token,
      service: '模型服務',
      key: config.key,
      // Non-streaming models may take over a minute to plan hundreds of links.
      receiveTimeout:
          messages.lastOrNull?['role'] == 'tool' ||
              tools.singleOrNull?['function']?['name'] == 'select_rules'
          ? const Duration(seconds: 150)
          : null,
      body: {
        'model': config.model,
        'messages': messages,
        'stream': false,
        'tools': tools,
        'tool_choice': 'auto',
      },
    );
    if (data['choices'] case [{'message': final Map message}, ...]) {
      return message;
    }
    throw const AgentFailure('模型未回傳有效的對話結果。');
  }

  static final _cjk = RegExp(r'[\u3400-\u9fff]');

  /// Bing RSS reduces some multi-part Chinese queries to the first character.
  /// Keep one leading name phrase; when the known title prefixes a compact
  /// query, collapse it to title plus kind.
  static String bingQuery(String query, {String title = '', bool? comic}) {
    const brackets = r'[\s《》「」『』“”"]+';
    final kind = comic == null
        ? ''
        : comic
        ? '漫画'
        : '小说';
    final text = ChineseUtils.t2s(query.trim());
    if (!_cjk.hasMatch(text)) return text;
    final name = ChineseUtils.t2s(title.trim())
        .replaceAll(RegExp(brackets), '');
    if (_cjk.hasMatch(name) && name.runes.length >= 2) {
      final compact = text.replaceAll(RegExp(brackets), '');
      if (compact.startsWith(name)) return '$name$kind';
    }
    final first = text
        .split(RegExp(r'\s+'))
        .first
        .replaceAll(RegExp(r'^[《「『“"（(]+|[》」』”"）)]+$'), '');
    return first.runes.length >= 2 ? first : text;
  }

  Future<List<Uri>> search(String query, CancelToken token) async {
    final Map data;
    switch (config.engine) {
      case SearchEngine.disabled:
        throw const AgentFailure('尚未開啟跨站搜尋。請在「AI 服務」設定搜尋引擎，或啟用書源。');
      case SearchEngine.bing:
        data = await _request(
          Uri.https('www.bing.com', '/search', {
            'q': bingQuery(query),
            'format': 'rss',
          }),
          token,
          service: 'Bing 搜尋',
          rss: true,
        );
      case SearchEngine.searxng:
        final base = AgentConfig.endpoint(config.searchUrl);
        final path = base.path.replaceFirst(RegExp(r'/+$'), '');
        data = await _request(
          base.replace(
            path: path.endsWith('/search') ? path : '$path/search',
            queryParameters: {'q': query, 'format': 'json'},
          ),
          token,
          service: 'SearXNG 搜尋',
        );
      case SearchEngine.tavily:
        data = await _request(
          Uri.https('api.tavily.com', '/search'),
          token,
          service: 'Tavily 搜尋',
          key: config.searchKey,
          body: {'query': query, 'max_results': 10, 'include_answer': false},
        );
    }
    final results = data['results'];
    if (results is! List) throw const AgentFailure('搜尋服務未回傳結果清單。');
    final urls = <Uri>{};
    for (final row in results) {
      if (row case {'url': final String value} when value.length <= 4096) {
        final uri = Uri.tryParse(value)?.removeFragment();
        if (uri != null && PublicPages.valid(uri)) {
          urls.add(uri);
          if (row['title'] case final String title) searchTitles[uri] = title;
        }
        if (urls.length == 10) break;
      }
    }
    return urls.toList();
  }
}
