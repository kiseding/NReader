import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:xml/xml.dart';

import '../chinese/chinese_utils.dart';
import '../source/public_pages.dart';

class AgentFailure implements Exception {
  const AgentFailure(this.message, {this.transient = false, this.status});
  final String message;
  final bool transient;
  final int? status;
}

/// Kelivo search service option names. Credentials never go into catalog calls.
enum SearchEngine { disabled, native, bing, searxng, tavily }

/// Official model endpoints that can search the web with a server-side tool.
/// Compatible gateways usually do not forward these tools, so they keep using
/// the independent [SearchEngine] selected by the reader.
enum NativeSearch { none, deepseek, openai }

/// 思考等级（参考 Kelivo ReasoningLevel）。
enum ReasoningEffort {
  auto,
  off,
  low,
  medium,
  high;

  String get label => switch (this) {
    ReasoningEffort.auto => '自动',
    ReasoningEffort.off => '关闭',
    ReasoningEffort.low => '低',
    ReasoningEffort.medium => '中',
    ReasoningEffort.high => '高',
  };

  String get description => switch (this) {
    ReasoningEffort.auto => '跟随模型默认思考策略',
    ReasoningEffort.off => '关闭深度思考，响应更快',
    ReasoningEffort.low => '轻量思考，适合简单查询',
    ReasoningEffort.medium => '均衡思考，适合找书与目录整理',
    ReasoningEffort.high => '深度思考，适合复杂站点解析',
  };
}

/// AI 执行过程中的单条可见活动（思考、搜索、查网页、整理目录、校验正文等）。
enum AgentActivityKind {
  thinking,
  reasoning,
  searching,
  inspecting,
  arranging,
  verifying,
  error,
}

class AgentActivity {
  AgentActivity({
    required this.kind,
    required this.title,
    this.detail,
    this.done = false,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final AgentActivityKind kind;
  final String title;
  final String? detail;
  final bool done;
  final DateTime timestamp;

  /// 是否为工具调用/读写步骤（区别于纯模型思考文本）。
  bool get isToolStep =>
      kind != AgentActivityKind.thinking && kind != AgentActivityKind.reasoning;

  AgentActivity copyWith({String? title, String? detail, bool? done}) =>
      AgentActivity(
        kind: kind,
        title: title ?? this.title,
        detail: detail ?? this.detail,
        done: done ?? this.done,
        timestamp: timestamp,
      );

  Map<String, dynamic> toJson() => {
    'kind': kind.name,
    'title': title,
    if (detail != null) 'detail': detail,
    'done': done,
    'ts': timestamp.millisecondsSinceEpoch,
  };

  factory AgentActivity.fromJson(Map json) {
    final rawKind = json['kind']?.toString() ?? '';
    final kind = AgentActivityKind.values.firstWhere(
      (k) => k.name == rawKind,
      orElse: () => AgentActivityKind.thinking,
    );
    return AgentActivity(
      kind: kind,
      title: json['title']?.toString() ?? '',
      detail: json['detail']?.toString(),
      done: json['done'] == true,
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        (json['ts'] as num?)?.toInt() ?? 0,
      ),
    );
  }
}

typedef AgentActivityCallback = void Function(AgentActivity activity);

class AgentConfig {
  const AgentConfig({
    this.baseUrl = '',
    this.model = '',
    this.key = '',
    this.engine = SearchEngine.disabled,
    this.searchUrl = '',
    this.searchKey = '',
    this.reasoningEffort = ReasoningEffort.auto,
    this.contextLengthK = defaultContextLengthK,
    this.showProcessDetails = false,
  });

  /// 默认上下文长度（单位 K tokens；128 = 128K = 131072 tokens；0 表示不限）。
  static const int defaultContextLengthK = 128;

  /// 常用上下文长度预设（单位 K tokens；0 表示不限）。
  static const List<int> contextLengthPresets = [4, 8, 16, 32, 64, 128, 256, 0];

  final String baseUrl, model, key, searchUrl, searchKey;
  final SearchEngine engine;
  final ReasoningEffort reasoningEffort;

  /// 上下文 Token 上限（单位 K，1K = 1024 tokens；0 表示不限制，全部携带）。
  final int contextLengthK;

  /// 是否在 AI 对话中展示详细的思考过程与执行步骤（默认关闭，保持界面简洁）。
  final bool showProcessDetails;

  int get contextTokenBudget => contextLengthK <= 0 ? 0 : contextLengthK * 1024;

  static const preference = 'reader_agent.config';
  static const nativeUnavailable =
      '当前服务或模型不支持 API 自带搜索，请选择 Bing、SearXNG 或 Tavily。';
  static const _storage = FlutterSecureStorage();
  bool get configured => baseUrl.isNotEmpty && model.isNotEmpty;
  String get identity => jsonEncode([baseUrl, model, engine.name, searchUrl]);

  /// Only official endpoints with a documented server-side search tool use it.
  /// OpenAI-compatible relays are intentionally excluded even when they proxy
  /// the same models, because they may drop provider tools.
  NativeSearch get nativeSearch {
    final uri = Uri.tryParse(baseUrl.trim());
    if (uri == null || uri.scheme != 'https') return NativeSearch.none;
    final host = uri.host.toLowerCase();
    if (host == 'api.deepseek.com' &&
        _deepSeekFlashModels.contains(model.trim().toLowerCase())) {
      return NativeSearch.deepseek;
    }
    if (host == 'api.openai.com') return NativeSearch.openai;
    return NativeSearch.none;
  }

  /// `deepseek-flash` is the documented name; the two older names still route
  /// to the same Flash model according to DeepSeek's pricing page.
  static const _deepSeekFlashModels = {
    'deepseek-flash',
    'deepseek-v4-flash',
    'deepseek-v4-flash-vision-exp',
  };

  AgentConfig copyWith({
    String? baseUrl,
    String? model,
    String? key,
    SearchEngine? engine,
    String? searchUrl,
    String? searchKey,
    ReasoningEffort? reasoningEffort,
    int? contextLengthK,
    bool? showProcessDetails,
  }) => AgentConfig(
    baseUrl: baseUrl ?? this.baseUrl,
    model: model ?? this.model,
    key: key ?? this.key,
    engine: engine ?? this.engine,
    searchUrl: searchUrl ?? this.searchUrl,
    searchKey: searchKey ?? this.searchKey,
    reasoningEffort: reasoningEffort ?? this.reasoningEffort,
    contextLengthK: contextLengthK ?? this.contextLengthK,
    showProcessDetails: showProcessDetails ?? this.showProcessDetails,
  );

  static String contextLengthLabel(int k) => k <= 0 ? '不限' : '${k}K';

  /// 估算单条消息文本的 Token 数（中英文与 JSON 混合场景）。
  static int estimateTokens(String text) {
    if (text.isEmpty) return 0;
    var cjk = 0;
    var other = 0;
    for (final rune in text.runes) {
      if ((rune >= 0x4E00 && rune <= 0x9FFF) ||
          (rune >= 0x3400 && rune <= 0x4DBF) ||
          (rune >= 0x3000 && rune <= 0x303F) ||
          (rune >= 0xFF00 && rune <= 0xFFEF)) {
        cjk++;
      } else {
        other++;
      }
    }
    return (cjk * 1.2 + other * 0.28).ceil() + 4;
  }

  static Uri endpoint(String input) {
    final uri = Uri.tryParse(input.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const AgentFailure('请填写完整的 HTTPS 服务地址，不含账密、查询参数或片段。');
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

  /// OpenAI Responses endpoint. Official OpenAI search tools are only exposed
  /// there; Chat Completions has no equivalent server-side tool.
  Uri get responses {
    final base = endpoint(baseUrl);
    final path = base.path.replaceFirst(RegExp(r'/+$'), '');
    if (path.endsWith('/responses')) return base.replace(path: path);
    const chatTail = '/chat/completions';
    final prefix = path.endsWith(chatTail)
        ? path.substring(0, path.length - chatTail.length)
        : path;
    return base.replace(path: '$prefix/responses');
  }

  static Future<AgentConfig> load() async {
    final value = await _storage.read(key: preference);
    if (value == null) return const AgentConfig();
    final data = jsonDecode(value) as Map;
    final search = (data['search'] as Map?) ?? const {};
    final rawEngine = search['type']?.toString() ?? SearchEngine.disabled.name;
    final engine = SearchEngine.values.firstWhere(
      (e) => e.name == rawEngine,
      orElse: () => SearchEngine.disabled,
    );
    final rawEffort = data['reasoningEffort']?.toString() ?? '';
    final effort = ReasoningEffort.values.firstWhere(
      (e) => e.name == rawEffort,
      orElse: () => ReasoningEffort.auto,
    );
    final rawContextK = data['contextLengthK'];
    final contextLengthK = switch (rawContextK) {
      int v when v >= 0 && v <= 1024 => v,
      num v when v >= 0 && v <= 1024 => v.toInt(),
      _ => defaultContextLengthK,
    };
    return AgentConfig(
      baseUrl: data['baseUrl']?.toString() ?? '',
      model: data['model']?.toString() ?? '',
      key: data['key']?.toString() ?? '',
      engine: engine,
      searchUrl: search['url']?.toString() ?? '',
      searchKey: search['apiKey']?.toString() ?? '',
      reasoningEffort: effort,
      contextLengthK: contextLengthK,
      showProcessDetails: data['showProcessDetails'] == true,
    );
  }

  Future<void> save() async {
    if (baseUrl.isNotEmpty) endpoint(baseUrl);
    if (engine == SearchEngine.native && nativeSearch == NativeSearch.none) {
      throw const AgentFailure(nativeUnavailable);
    }
    if (engine == SearchEngine.searxng) endpoint(searchUrl);
    if (engine == SearchEngine.tavily && searchKey.isEmpty) {
      throw const AgentFailure('请填写 Tavily 搜索密钥。');
    }
    await _storage.write(
      key: preference,
      value: jsonEncode({
        'baseUrl': baseUrl,
        'model': model,
        'key': key,
        'reasoningEffort': reasoningEffort.name,
        'contextLengthK': contextLengthK,
        'showProcessDetails': showProcessDetails,
        'search': {'type': engine.name, 'url': searchUrl, 'apiKey': searchKey},
      }),
    );
  }
}

/// One transport per operation. No shared cookies, authorization or log hooks.
class AgentServices {
  AgentServices(this.config, {Dio? client, this.onActivity})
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
  AgentActivityCallback? onActivity;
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
        throw AgentFailure('$service未提供可用的搜索入口。');
      }
      final bytes = <int>[];
      await for (final block in response.data!.stream) {
        if (token.isCancelled) throw token.cancelError!;
        if (bytes.length + block.length > 2000000) {
          throw AgentFailure('$service响应过大。');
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
        throw AgentFailure('$service响应超时，请稍后重试。', transient: true);
      }
      throw AgentFailure(
        status == null
            ? '$service连接失败，请检查网络与网址。'
            : '$service响应 HTTP $status，请检查网址、密钥和服务权限。',
        transient: status == null || const {502, 503, 504}.contains(status),
        status: status,
      );
    } on FormatException {
      /* invalid JSON */
    }
    throw AgentFailure('$service未返回有效的${rss ? ' RSS' : ' JSON'} 数据。');
  }

  Map<String, dynamic> _buildReasoningParams({bool toolCall = false}) {
    final effort = config.reasoningEffort;
    // 工具调用（找书与生成书源选规则）在「自动」档默认降为 low 思考，避免推理模型在纯结构化 JSON 选择上消耗 15~30s。
    final effective = effort == ReasoningEffort.auto && toolCall
        ? ReasoningEffort.low
        : effort;
    if (effective == ReasoningEffort.auto) return const {};
    final lowerModel = config.model.toLowerCase();
    final lowerUrl = config.baseUrl.toLowerCase();
    if (effective == ReasoningEffort.off) {
      if (lowerModel.contains('qwen') || lowerUrl.contains('dashscope')) {
        return const {'enable_thinking': false};
      }
      return const {'reasoning_effort': 'none'};
    }
    return {'reasoning_effort': effective.name};
  }

  Future<Map> complete(
    List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>> tools,
    CancelToken token,
  ) async {
    final reasoningParams = _buildReasoningParams(toolCall: tools.isNotEmpty);
    Future<Map> send({required bool includeReasoning}) => _request(
      config.chat,
      token,
      service: '模型服务',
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
        if (tools.isNotEmpty) 'tools': tools,
        if (tools.isNotEmpty) 'tool_choice': 'auto',
        if (includeReasoning) ...reasoningParams,
      },
    );

    Map data;
    try {
      data = await send(includeReasoning: reasoningParams.isNotEmpty);
    } on AgentFailure catch (e) {
      // 部分非推理模型不接受 reasoning_effort / enable_thinking，遇到 HTTP 400 自动回退重发一次。
      if (reasoningParams.isNotEmpty &&
          !token.isCancelled &&
          e.message.contains('HTTP 400')) {
        data = await send(includeReasoning: false);
      } else {
        rethrow;
      }
    }
    if (data['choices'] case [{'message': final Map message}, ...]) {
      final reasoning = (message['reasoning_content'] ?? message['reasoning'])
          ?.toString()
          .trim();
      if (reasoning != null && reasoning.isNotEmpty) {
        onActivity?.call(
          AgentActivity(
            kind: AgentActivityKind.reasoning,
            title: '模型思考过程',
            detail: reasoning,
            done: true,
          ),
        );
      }
      return message;
    }
    throw const AgentFailure('模型未返回有效的对话结果。');
  }

  /// 测试当前配置的连通性与响应延迟。
  Future<({Duration latency, String reply})> testConnection(
    CancelToken token,
  ) async {
    final watch = Stopwatch()..start();
    final message = await complete(
      const [
        {'role': 'user', 'content': '请只回复 OK'},
      ],
      const [],
      token,
    );
    watch.stop();
    final content = (message['content'] ?? '').toString().trim();
    return (latency: watch.elapsed, reply: content.isEmpty ? 'OK' : content);
  }

  static final _cjk = RegExp(r'[\u3400-\u9fff]');

  /// 百科/社交/视频站点，以及采用付费墙、App 引导或图片加密/拼图保护而无法以公开静态页
  /// 完整阅读的商业平台主域；在跨站搜索结果中过滤掉，避免占用候选名额或误把试读/引导图当作正文。
  static const Set<String> _unsupportedHostSuffixes = {
    // 商业付费/DRM/App 限制漫画与小说平台
    'ac.qq.com',
    'manga.bilibili.com',
    'bilibilicomics.com',
    'kuaikanmanhua.com',
    'dongmanmanhua.cn',
    'webtoons.com',
    'kanman.com',
    'manhuatai.com',
    'mkzhan.com',
    'zymk.cn',
    'u17.com',
    'qidian.com',
    'jjwxc.net',
    'fanqienovel.com',
    'fqnovel.com',
    'zongheng.com',
    'faloo.com',
    '17k.com',
    'hongxiu.com',
    'readnovel.com',
    'xxsy.net',
    'xs8.cn',
    'ciweimao.com',
    'sfacg.com',
    'weread.qq.com',
    'book.qq.com',
    'yuedu.163.com',
    'ireader.com.cn',
    'zhangyue.com',
    'shuqi.com',
    'heiyan.com',
    'motie.com',
    // 百科/影音/社区等非阅读站
    'baike.baidu.com',
    'baike.sogou.com',
    'baike.so.com',
    'wikipedia.org',
    'moegirl.org.cn',
    'douban.com',
    'zhihu.com',
    'bilibili.com',
    'weibo.com',
    'tieba.baidu.com',
    'xiaohongshu.com',
    'youtube.com',
    'v.qq.com',
    'iqiyi.com',
    'youku.com',
    'mgtv.com',
    'bgm.tv',
    'bangumi.tv',
    'myanimelist.net',
  };

  /// 判断域名是否属于已知不支持静态公开阅读的商业加密/付费墙或非阅读站点。
  static bool isUnsupportedPublicHost(String host) {
    final normalized = host.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    for (final suffix in _unsupportedHostSuffixes) {
      if (normalized == suffix || normalized.endsWith('.$suffix')) {
        return true;
      }
    }
    return false;
  }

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

  bool _nativeSearchUnsupported = false;

  Future<List<Uri>> search(String query, CancelToken token) async {
    final native = config.engine == SearchEngine.disabled
        ? null
        : await _nativeSearch(query, token);
    if (native != null && native.isNotEmpty) return native;
    final Map data;
    switch (config.engine) {
      case SearchEngine.disabled:
        throw const AgentFailure('尚未开启跨站搜索。请在「AI 服务」设置搜索引擎，或启用书源。');
      case SearchEngine.native:
        if (native == null) {
          throw const AgentFailure(AgentConfig.nativeUnavailable);
        }
        return native;
      case SearchEngine.bing:
        data = await _request(
          Uri.https('www.bing.com', '/search', {
            'q': bingQuery(query),
            'format': 'rss',
          }),
          token,
          service: 'Bing 搜索',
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
          service: 'SearXNG 搜索',
        );
      case SearchEngine.tavily:
        data = await _request(
          Uri.https('api.tavily.com', '/search'),
          token,
          service: 'Tavily 搜索',
          key: config.searchKey,
          body: {'query': query, 'max_results': 10, 'include_answer': false},
        );
    }
    final results = data['results'];
    if (results is! List) throw const AgentFailure('搜索服务未返回结果列表。');
    final urls = <Uri>{};
    for (final row in results) {
      if (row case {'url': final String value} when value.length <= 4096) {
        final uri = Uri.tryParse(value)?.removeFragment();
        if (uri != null &&
            PublicPages.valid(uri) &&
            !isUnsupportedPublicHost(uri.host)) {
          urls.add(uri);
          if (row['title'] case final String title) searchTitles[uri] = title;
        }
        if (urls.length == 10) break;
      }
    }
    return urls.toList();
  }

  /// Only an explicitly selected independent engine can receive a fallback.
  Future<List<Uri>?> _nativeSearch(String query, CancelToken token) async {
    if (_nativeSearchUnsupported) return null;
    final provider = config.nativeSearch;
    if (provider == NativeSearch.none) return null;
    try {
      return switch (provider) {
        NativeSearch.deepseek => await _deepSeekSearch(query, token),
        NativeSearch.openai => await _openAiSearch(query, token),
        NativeSearch.none => null,
      };
    } on AgentFailure catch (error) {
      if (token.isCancelled) rethrow;
      // The endpoint or model does not accept the server tool. Remember it
      // for this session and keep using the selected engine. Auth and rate
      // limit responses stay retryable so a fixed key or later quota recovers.
      if (const {400, 404, 405, 422}.contains(error.status)) {
        _nativeSearchUnsupported = true;
      }
      if (config.engine == SearchEngine.native) rethrow;
      return null;
    }
  }

  Future<List<Uri>> _deepSeekSearch(String query, CancelToken token) async {
    final data = await _request(
      config.chat,
      token,
      service: 'DeepSeek 联网搜索',
      key: config.key,
      body: {
        'model': config.model,
        'messages': [
          {
            'role': 'system',
            'content': '你是找书搜索助手。必须使用联网搜索查找与查询相关的公开网页，只返回搜索结果中的来源。',
          },
          {'role': 'user', 'content': query},
        ],
        'tools': [
          {'type': 'deepseek_web_search'},
        ],
        // Simple search instead of multi-step deep search.
        'thinking': {'type': 'disabled'},
        'stream': false,
      },
    );
    if (data['error'] != null) {
      throw const AgentFailure('DeepSeek 联网搜索失败，请稍后重试。', transient: true);
    }
    final message = switch (data['choices']) {
      [{'message': final Map message}, ...] => message,
      _ => null,
    };
    if (message == null) return const [];
    final urls = <Uri>{};
    final steps = message['server_tool_calls'];
    if (steps is List) {
      for (final step in steps.whereType<Map>()) {
        final calls = step['calls'];
        if (calls is! List) continue;
        for (final call in calls.whereType<Map>()) {
          if (call['type'] != 'deepseek_web_search' ||
              call['status'] != 'completed' ||
              (call['kind'] != 'search' && call['kind'] != 'deep_search')) {
            continue;
          }
          final sources = call['sources'];
          if (sources is List) {
            for (final source in sources.whereType<Map>()) {
              _addSearchUrl(urls, source['url'], source['title']);
            }
          }
        }
      }
    }
    final notes = message['annotations'];
    if (notes is List) {
      for (final note in notes.whereType<Map>()) {
        if (note['url_citation'] case final Map citation) {
          _addSearchUrl(urls, citation['url'], citation['title']);
        }
      }
    }
    return urls.toList();
  }

  Future<List<Uri>> _openAiSearch(String query, CancelToken token) async {
    final data = await _request(
      config.responses,
      token,
      service: 'OpenAI 联网搜索',
      key: config.key,
      body: {
        'model': config.model,
        'instructions': '你是找书搜索助手。必须使用联网搜索查找与查询相关的公开网页，只返回搜索结果中的来源。',
        'input': query,
        'tools': [
          {'type': 'web_search'},
        ],
        'tool_choice': 'required',
        'include': ['web_search_call.action.sources'],
        'store': false,
        'stream': false,
      },
    );
    if (data['error'] != null || data['status'] == 'failed') {
      throw const AgentFailure('OpenAI 联网搜索失败，请稍后重试。', transient: true);
    }
    final urls = <Uri>{};
    final output = data['output'];
    if (output is List) {
      for (final item in output.whereType<Map>()) {
        if (item['action'] case {'sources': final List sources}) {
          for (final source in sources.whereType<Map>()) {
            _addSearchUrl(urls, source['url'], source['title']);
          }
        }
        final parts = item['content'];
        if (parts is List) {
          for (final part in parts.whereType<Map>()) {
            final notes = part['annotations'];
            if (notes is List) {
              for (final note in notes.whereType<Map>()) {
                if (note['url_citation'] case final Map citation) {
                  _addSearchUrl(urls, citation['url'], citation['title']);
                } else if (note['type'] == 'url_citation') {
                  _addSearchUrl(urls, note['url'], note['title']);
                }
              }
            }
          }
        }
      }
    }
    return urls.toList();
  }

  void _addSearchUrl(Set<Uri> urls, Object? value, [Object? title]) {
    if (urls.length >= 10 ||
        value is! String ||
        value.isEmpty ||
        value.length > 4096) {
      return;
    }
    final uri = Uri.tryParse(value)?.removeFragment();
    if (uri == null ||
        !PublicPages.valid(uri) ||
        isUnsupportedPublicHost(uri.host)) {
      return;
    }
    urls.add(uri);
    if (title is String && title.trim().isNotEmpty) {
      searchTitles[uri] = title.trim();
    }
  }
}
