import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:synchronized/synchronized.dart';
import 'package:uuid/uuid.dart';
import 'package:xml/xml.dart';

import '../chinese/chinese_utils.dart';
import 'agent_mode.dart';
import 'site_blacklist.dart';

class AgentFailure implements Exception {
  const AgentFailure(this.message, {this.transient = false, this.status});
  final String message;
  final bool transient;
  final int? status;
}

/// Kelivo search service option names. Credentials never go into catalog calls.
enum SearchEngine { disabled, native, bing, searxng, tavily }

/// Server-side search protocols. The configured service owns every request.
enum NativeSearch { none, deepseek, openai, chat, gemini, claude }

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

/// A null choice follows the global default; a null model follows the API's default.
typedef SessionModel = ({String serviceId, String? model});

/// API configurations are ordered with the global default first. Serialize
/// migration and read-modify-write operations on the single secure item.
class AgentProfiles {
  static final _lock = Lock();
  const AgentProfiles.empty() : entries = const [];
  AgentProfiles._(Iterable<AgentConfig> values)
    : entries = List.unmodifiable(values);

  final List<AgentConfig> entries;
  AgentConfig get primary => entries.firstOrNull ?? const AgentConfig();

  AgentConfig? find(String? id) => id == null
      ? primary
      : entries.where((c) => c.serviceId == id).firstOrNull;

  AgentConfig resolve(SessionModel? choice) {
    final config = find(choice?.serviceId);
    if (config == null) {
      throw const AgentFailure('此会话的 API 已删除或更改，请重新选择 API。');
    }
    final model = choice?.model;
    if (model == null) return config;
    if (!config.acceptsModelId(model)) {
      throw const AgentFailure('此会话的模型名称无效，请重新选择模型。');
    }
    return config.copyWith(model: model);
  }

  static Future<AgentProfiles> load() => _lock.synchronized(_read);

  static Future<AgentProfiles> _read() async {
    final value = await AgentConfig._storage.read(key: AgentConfig.preference);
    if (value == null) return const AgentProfiles.empty();
    final data = jsonDecode(value) as Map;
    if (!data.containsKey('profiles')) {
      // Older chats already refer to the single service as 'legacy'.
      final legacy = AgentConfig._decode(data);
      final migrated = AgentProfiles._([legacy]);
      await migrated._write();
      return migrated;
    }
    final entries = <AgentConfig>[];
    final ids = <String>{};
    for (final raw in data['profiles'] as List) {
      if (raw case {'serviceId': final String id}
          when id.isNotEmpty && ids.add(id)) {
        entries.add(AgentConfig._decode(raw));
      } else {
        throw const FormatException('Invalid API profiles');
      }
    }
    return AgentProfiles._(entries);
  }

  static Future<void> setDefault(String id) => _change(id, remove: false);
  static Future<void> remove(String id) => _change(id, remove: true);

  static Future<void> _change(String id, {required bool remove}) =>
      _lock.synchronized(() async {
        final current = await _read();
        final selected = current.find(id);
        if (selected == null) throw const AgentFailure('找不到此 API。');
        await AgentProfiles._([
          if (!remove) selected,
          for (final entry in current.entries)
            if (entry.serviceId != id) entry,
        ])._write();
      });

  Future<void> _write() async {
    await AgentConfig._storage.write(
      key: AgentConfig.preference,
      value: jsonEncode({
        'profiles': [for (final c in entries) c._encode()],
      }),
    );
    await AgentMode.updateProfiles(entries);
  }
}

class AgentConfig {
  const AgentConfig({
    this.baseUrl = '',
    this.model = '',
    this.serviceId = '',
    this.name = '',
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
  final String name;
  String get label =>
      name.isNotEmpty ? name : Uri.tryParse(baseUrl)?.host ?? '';
  String get description =>
      name.isEmpty ? model : '${Uri.tryParse(baseUrl)?.host ?? ''} · $model';
  // Opaque binding for the session; never store a key or URL in chat.
  final String serviceId;
  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  /// A gateway may mistakenly echo request data in its list of models.
  bool acceptsModelId(String id) {
    if (id.trim().isEmpty || id.contains(_control) || id.contains('://')) {
      return false;
    }
    for (final secret in [baseUrl, key, searchKey]) {
      if (id == secret || (secret.length >= 8 && id.contains(secret))) {
        return false;
      }
    }
    return true;
  }

  final SearchEngine engine;
  final ReasoningEffort reasoningEffort;

  /// 上下文 Token 上限（单位 K，1K = 1024 tokens；0 表示不限制，全部携带）。
  final int contextLengthK;

  /// 是否在 AI 对话中展示详细的思考过程与执行步骤（默认关闭，保持界面简洁）。
  final bool showProcessDetails;

  int get contextTokenBudget => contextLengthK <= 0 ? 0 : contextLengthK * 1024;

  static const preference = 'reader_agent.config';
  static const nativeUnavailable =
      '当前 API 未提供可用的联网搜索或来源引用。请检查模型和网关支持，或改选 Bing、SearXNG 或 Tavily。';
  static const _storage = FlutterSecureStorage();
  bool get configured => baseUrl.isNotEmpty && model.isNotEmpty;

  /// Full validation used to decide whether AI mode can be enabled.
  void validateForMode() => _validate();
  String get identity =>
      jsonEncode([serviceId, baseUrl, model, engine.name, searchUrl]);

  /// Explicit API search works on any compatible endpoint. Keep the original
  /// opt-in boundary for people who selected an independent search engine.
  NativeSearch get nativeSearch {
    final uri = Uri.tryParse(baseUrl.trim());
    if (uri == null || uri.scheme != 'https') return NativeSearch.none;
    final name = model.trim().toLowerCase();
    if (engine == SearchEngine.native) {
      if (!configured) return NativeSearch.none;
      if (uri.path.replaceFirst(RegExp(r'/+$'), '').endsWith('/responses')) {
        return NativeSearch.openai;
      }
      if (name.contains('deepseek')) return NativeSearch.deepseek;
      if (name.contains('gemini')) return NativeSearch.gemini;
      if (name.contains('claude')) return NativeSearch.claude;
      if (name.contains('search-preview') ||
          name.contains('search-api') ||
          name.contains('sonar') ||
          name.contains('qwen')) {
        return NativeSearch.chat;
      }
      return NativeSearch.openai;
    }
    final host = uri.host.toLowerCase();
    if (host == 'api.deepseek.com' && _deepSeekFlashModels.contains(name)) {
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
    String? name,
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
    name: name ?? this.name,
    baseUrl: baseUrl ?? this.baseUrl,
    serviceId: serviceId,
    model: model ?? this.model,
    key: key ?? (baseUrl == null || baseUrl == this.baseUrl ? this.key : ''),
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

  /// Preserve gateway tenant prefixes, including for fully specified endpoints.
  Uri get _apiBase {
    final base = endpoint(baseUrl);
    final path = base.path
        .replaceFirst(RegExp(r'/+$'), '')
        .replaceFirst(RegExp(r'/(chat/completions|responses)$'), '');
    return base.replace(path: path);
  }

  Uri _apiPath(String suffix) {
    final base = _apiBase;
    return base.replace(path: '${base.path}/$suffix');
  }

  Uri get chat => _apiPath('chat/completions');
  Uri get responses => _apiPath('responses');

  Uri? get _geminiSearchUri {
    final id = model.trim().split('/').last;
    if (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]*$').hasMatch(id)) return null;
    final base = _apiBase;
    final prefix = base.path.replaceFirst(RegExp(r'/v1(beta)?(/openai)?$'), '');
    return base.replace(path: '$prefix/v1beta/models/$id:generateContent');
  }

  static Future<AgentConfig> load({SessionModel? choice}) async =>
      (await AgentProfiles.load()).resolve(choice);

  factory AgentConfig._decode(Map data) {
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
      name: data['name']?.toString() ?? '',
      baseUrl: data['baseUrl']?.toString() ?? '',
      // A legacy installation has one existing service. Editing its URL or
      // key allocates a fresh ID, just like a newly configured one.
      serviceId: (data['serviceId']?.toString().isNotEmpty ?? false)
          ? data['serviceId'].toString()
          : 'legacy',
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

  void _validate() {
    if (!configured) {
      throw const AgentFailure('请填写服务地址和模型名称。');
    }
    endpoint(baseUrl);
    if (!acceptsModelId(model)) throw const AgentFailure('请填写有效的模型名称。');
    if (engine == SearchEngine.searxng) endpoint(searchUrl);
    if (engine == SearchEngine.tavily && searchKey.isEmpty) {
      throw const AgentFailure('请填写 Tavily 搜索密钥。');
    }
  }

  Map<String, Object> _encode() => {
    'name': name,
    'baseUrl': baseUrl,
    'serviceId': serviceId,
    'model': model,
    'key': key,
    'reasoningEffort': reasoningEffort.name,
    'contextLengthK': contextLengthK,
    'showProcessDetails': showProcessDetails,
    'search': {'type': engine.name, 'url': searchUrl, 'apiKey': searchKey},
  };

  /// A stale editor must never overwrite the default or restore a deleted API.
  Future<AgentConfig> save({AgentConfig? replacing, bool add = false}) =>
      AgentProfiles._lock.synchronized(() async {
        _validate();
        final profiles = await AgentProfiles._read();
        final next = [...profiles.entries];
        var index = next.length;
        AgentConfig? old;
        if (!add && (next.isNotEmpty || serviceId.isNotEmpty)) {
          index = next.indexWhere((entry) => entry.serviceId == serviceId);
          if (index < 0 ||
              replacing == null ||
              jsonEncode(next[index]._encode()) !=
                  jsonEncode(replacing._encode())) {
            throw const AgentFailure('此 API 已更改，请重新打开后再编辑。');
          }
          old = next.removeAt(index);
        }
        final changed =
            old == null ||
            old.baseUrl != baseUrl ||
            old.key != key ||
            old.searchUrl != searchUrl ||
            old.searchKey != searchKey;
        final saved = changed
            ? AgentConfig._decode({
                ..._encode(),
                'serviceId': const Uuid().v4(),
              })
            : this;
        next.insert(index, saved);
        await AgentProfiles._(next)._write();
        return saved;
      });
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
    Map<String, String> headers = const {},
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
            ...headers,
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
      if (!token.isCancelled && reasoning != null && reasoning.isNotEmpty) {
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

  /// List the service's advertised IDs without making any inference requests.
  Future<List<String>> listModels(CancelToken token) async {
    final data = await _request(
      config._apiPath('models'),
      token,
      key: config.key,
      service: '模型列表服务',
      receiveTimeout: const Duration(seconds: 15),
    );
    if (token.isCancelled) throw token.cancelError!;
    final rows = data['data'];
    if (rows is! List) throw const AgentFailure('服务未返回兼容的模型列表。');
    final models = <String>{};
    for (final row in rows) {
      if (row case {'id': final String raw}) {
        final id = raw.trim();
        if (config.acceptsModelId(id)) models.add(id);
      }
    }
    return models.toList();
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
  static final _bingNoiseToken = RegExp(
    r'^(?:'
    r'小[说說]|漫[画畫]|有[声聲][书書]?|免[费費]|在[线線]|[线線]上|[阅閱][读讀]|[观觀]看|'
    r'全本|完本|全集|全文|[无無][弹彈]窗|[无無][删刪][减減]|精校版?|最新|'
    r'章[节節]|目[录錄]|列表|'
    r'第?\d+[话話章卷回集篇]?'
    r')+$',
  );

  /// Bing RSS reduces verbose multi-part Chinese queries to the first character.
  /// Strip generic reading boilerplate while preserving a distinctive qualifier
  /// (such as an author name or source keyword) so retries remain effective.
  static String bingQuery(String query, {String title = '', bool? comic}) {
    const brackets = r'[\s《》「」『』“”"（）()]+';
    final kind = comic == null
        ? ''
        : comic
        ? '漫画'
        : '小说';
    final text = ChineseUtils.t2s(query.trim());
    if (!_cjk.hasMatch(text)) return text;
    final name = ChineseUtils.t2s(
      title.trim(),
    ).replaceAll(RegExp(brackets), '');
    final tokens = text
        .split(RegExp(r'\s+'))
        .map((t) => t.replaceAll(RegExp(brackets), ''))
        .where((t) => t.isNotEmpty)
        .toList();
    if (tokens.isEmpty) return text;
    final extra = tokens
        .skip(1)
        .where((t) => !_bingNoiseToken.hasMatch(t))
        .take(1)
        .toList();
    if (_cjk.hasMatch(name) && name.runes.length >= 2) {
      final compact = tokens.join();
      if (compact.startsWith(name)) {
        final rest = compact.substring(name.length);
        if (rest.isEmpty || _bingNoiseToken.hasMatch(rest)) {
          return '$name$kind';
        }
        return extra.isNotEmpty ? '$name ${extra.first}' : compact;
      }
    }
    final first = tokens.first;
    if (first.runes.length >= 2) {
      return extra.isEmpty ? first : '$first ${extra.first}';
    }
    return text;
  }

  static List<String> _cjkCoreTerms(String query) {
    final cleaned = ChineseUtils.t2s(
      query.trim(),
    ).replaceAll(RegExp(r'[《》「」『』“”"（）()]+'), ' ');
    final terms = <String>[];
    for (final raw in cleaned.split(RegExp(r'\s+'))) {
      if (!_cjk.hasMatch(raw) || raw.runes.length < 2) continue;
      if (_bingNoiseToken.hasMatch(raw)) continue;
      final stripped = raw.replaceFirst(
        RegExp(
          r'(?:小[说說]|漫[画畫]|有[声聲][书書]?|在[线線][阅閱][读讀]|免[费費][阅閱][读讀]|全文[阅閱][读讀]|章[节節]目[录錄]|在[线線]|免[费費]|全文|目[录錄])$',
        ),
        '',
      );
      if (stripped.runes.length >= 2 && _cjk.hasMatch(stripped)) {
        terms.add(stripped);
      } else {
        terms.add(raw);
      }
    }
    return terms;
  }

  /// Detects when cn.bing.com RSS degrades a Chinese query into unrelated
  /// single-character dictionary/encyclopedia/spam results.
  static bool isBingPoisoned(String query, List<Object?> results) {
    if (results.length < 5) return false;
    final terms = _cjkCoreTerms(query);
    if (terms.isEmpty) return false;
    for (final row in results) {
      if (row is! Map) continue;
      final title = ChineseUtils.t2s((row['title'] ?? '').toString());
      if (title.isEmpty) continue;
      if (terms.any(title.contains)) return false;
    }
    return true;
  }

  Future<List<Map<String, String>>> _search360Fallback(
    String query,
    CancelToken token, {
    int page = 1,
  }) async {
    try {
      final response = await _client.getUri<ResponseBody>(
        Uri.https('www.so.com', '/s', {
          'q': query,
          if (page > 1) 'pn': '$page',
        }),
        cancelToken: token,
        options: Options(
          responseType: ResponseType.stream,
          receiveTimeout: const Duration(seconds: 8),
          headers: const {
            'User-Agent':
                'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
            'Accept-Language': 'zh-CN,zh;q=0.9',
          },
          validateStatus: (s) => s == 200,
        ),
      );
      final bytes = <int>[];
      await for (final block in response.data!.stream) {
        if (token.isCancelled) return const [];
        if (bytes.length + block.length > 1500000) break;
        bytes.addAll(block);
      }
      final html = utf8.decode(bytes, allowMalformed: true);
      if (html.contains('访问异常') || html.contains('验证码')) {
        return const [];
      }
      final out = <Map<String, String>>[];
      final itemRe = RegExp(
        r'<li[^>]+class="[^"]*res-list[^"]*"[^>]*>[\s\S]*?</li>',
        caseSensitive: false,
      );
      final urlRe = RegExp(r'data-mdurl="(https?://[^"]+)"');
      final titleRe = RegExp(r'<h3[^>]*>([\s\S]*?)</h3>', caseSensitive: false);
      for (final m in itemRe.allMatches(html)) {
        final block = m[0]!;
        final urlMatch = urlRe.firstMatch(block);
        if (urlMatch == null) continue;
        final rawTitle = titleRe.firstMatch(block)?[1] ?? '';
        final title = rawTitle
            .replaceAll(RegExp(r'<[^>]+>'), '')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        out.add({'url': urlMatch[1]!, 'title': title});
        if (out.length >= 12) break;
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  final _unsupportedSearch = <NativeSearch>{};
  NativeSearch? _workingSearch;

  Future<List<Uri>> search(String query, CancelToken token) async {
    await SiteBlacklist.load();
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
          Uri.https('cn.bing.com', '/search', {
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
          body: {'query': query, 'max_results': 20, 'include_answer': false},
        );
    }
    final results = data['results'];
    if (results is! List) throw const AgentFailure('搜索服务未返回结果列表。');
    final urls = <Uri>{};
    final poisoned =
        config.engine == SearchEngine.bing && isBingPoisoned(query, results);
    if (!poisoned) {
      for (final row in results) {
        if (row is Map) {
          _addSearchUrl(urls, row['url'], row['title']);
          if (urls.length >= 16) break;
        }
      }
    }
    if (config.engine == SearchEngine.bing &&
        results.length >= 5 &&
        (poisoned || urls.length < 4) &&
        !token.isCancelled) {
      final cleanQuery = query.trim();
      final fallbackRows = await _search360Fallback(cleanQuery, token, page: 1);
      for (final row in fallbackRows) {
        _addSearchUrl(urls, row['url'], row['title']);
        if (urls.length >= 16) break;
      }
      if (fallbackRows.isNotEmpty && urls.length < 3 && !token.isCancelled) {
        final hasIntent = RegExp(r'在线|免费|全文|目录|章节|阅读').hasMatch(cleanQuery);
        final page2Query = hasIntent || !_cjk.hasMatch(cleanQuery)
            ? cleanQuery
            : '$cleanQuery 在线阅读';
        final moreRows = await _search360Fallback(page2Query, token, page: 2);
        for (final row in moreRows) {
          _addSearchUrl(urls, row['url'], row['title']);
          if (urls.length >= 16) break;
        }
      }
    }
    return urls.toList();
  }

  /// Try at most two formats on the same origin. Never retry auth errors,
  /// throttling or transient failures with another protocol.
  Future<List<Uri>?> _nativeSearch(String query, CancelToken token) async {
    final first = config.nativeSearch;
    if (first == NativeSearch.none) return null;
    final apiOnly = config.engine == SearchEngine.native;
    final protocols = <NativeSearch>{
      ?_workingSearch,
      first,
      if (apiOnly)
        first == NativeSearch.openai ? NativeSearch.chat : NativeSearch.openai,
    };
    for (final protocol in protocols) {
      if (token.isCancelled) throw token.cancelError!;
      if (_unsupportedSearch.contains(protocol)) continue;
      try {
        final data = await _searchRequest(protocol, query, token);
        if (data == null) continue;
        if (data['error'] != null || data['status'] == 'failed') {
          throw const AgentFailure('API 联网搜索失败，请检查模型和服务权限。');
        }
        final urls = _searchSources(data);
        // Some relays silently ignore the tool and only return model prose.
        if (urls == null) continue;
        _workingSearch = protocol;
        return urls;
      } on AgentFailure catch (error) {
        if (token.isCancelled) rethrow;
        if (const {400, 404, 405, 422}.contains(error.status)) {
          _unsupportedSearch.add(protocol);
          continue;
        }
        if (apiOnly) rethrow;
        return null;
      }
    }
    return null;
  }

  static const _searchPrompt =
      '你是找书搜索助手。必须使用联网搜索查找可直接免费在线阅读该作品目录和正文的中文公开网页，只返回中文站点，严格排除英文、日文、韩文等外文网站，同时避开付费官网、百科、问答、豆瓣和视频站，只返回搜索结果中的来源。';

  Future<Map?> _searchRequest(
    NativeSearch protocol,
    String query,
    CancelToken token,
  ) async {
    const service = 'API 联网搜索';
    final model = config.model;
    if (protocol == NativeSearch.openai) {
      return _request(
        config.responses,
        token,
        service: service,
        key: config.key,
        body: {
          'model': model,
          'instructions': _searchPrompt,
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
    }
    if (protocol == NativeSearch.gemini) {
      final uri = config._geminiSearchUri;
      if (uri == null) return null;
      return _request(
        uri,
        token,
        service: service,
        headers: {if (config.key.isNotEmpty) 'x-goog-api-key': config.key},
        body: {
          'contents': [
            {
              'role': 'user',
              'parts': [
                {'text': '$_searchPrompt\n$query'},
              ],
            },
          ],
          'tools': [
            {'google_search': <String, dynamic>{}},
          ],
        },
      );
    }
    if (protocol == NativeSearch.claude) {
      return _request(
        config._apiPath('messages'),
        token,
        service: service,
        headers: {
          if (config.key.isNotEmpty) 'x-api-key': config.key,
          'anthropic-version': '2023-06-01',
        },
        body: {
          'model': model,
          'max_tokens': 1024,
          'system': _searchPrompt,
          'messages': [
            {'role': 'user', 'content': query},
          ],
          'tools': [
            {
              'type': 'web_search_20250305',
              'name': 'web_search',
              'max_uses': 1,
            },
          ],
        },
      );
    }
    return _request(
      config.chat,
      token,
      service: service,
      key: config.key,
      body: {
        'model': model,
        'messages': [
          {'role': 'system', 'content': _searchPrompt},
          {'role': 'user', 'content': query},
        ],
        if (protocol == NativeSearch.deepseek) ...{
          'tools': [
            {'type': 'deepseek_web_search'},
          ],
          'thinking': {'type': 'disabled'},
        } else if (model.toLowerCase().contains('qwen')) ...{
          'enable_search': true,
          'search_options': {'forced_search': true},
        } else if (!model.toLowerCase().contains('sonar'))
          'web_search_options': <String, dynamic>{},
        'stream': false,
      },
    );
  }

  /// A completed search may have zero usable URLs. A reply with no search
  /// metadata at all is different: the gateway may have ignored the tool.
  List<Uri>? _searchSources(Map data) {
    final urls = <Uri>{};
    var searched = false;
    void sources(Object? rows) {
      if (rows is! List) return;
      searched = true;
      for (final row in rows) {
        if (row is Map) {
          _addSearchUrl(urls, row['url'], row['title']);
        } else if (row is String) {
          _addSearchUrl(urls, row, null);
        }
      }
    }

    void annotations(Object? notes) {
      if (notes is! List) return;
      for (final note in notes.whereType<Map>()) {
        if (note['url_citation'] case final Map citation) {
          sources([citation]);
        } else if (note['type'] == 'url_citation' ||
            note['type'] == 'web_search_result_location') {
          sources([note]);
        }
      }
    }

    sources(data['search_results']);
    sources(data['citations']);
    final message = switch (data['choices']) {
      [{'message': final Map message}, ...] => message,
      _ => const {},
    };
    sources(message['search_results']);
    sources(message['citations']);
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
          searched = true;
          sources(call['sources']);
        }
      }
    }
    // Keep the search engine's ranking before appending inline citations.
    annotations(message['annotations']);
    if (data['candidates'] case final List candidates) {
      for (final candidate in candidates.whereType<Map>()) {
        if (candidate['groundingMetadata'] case {
          'groundingChunks': final List chunks,
        }) {
          searched = true;
          for (final chunk in chunks.whereType<Map>()) {
            if (chunk['web'] case final Map web) {
              _addSearchUrl(urls, web['uri'], web['title']);
            }
          }
        }
      }
    }
    if (data['content'] case final List blocks) {
      for (final block in blocks.whereType<Map>()) {
        if (block['type'] == 'web_search_tool_result') {
          if (block['content'] case {'type': 'web_search_tool_result_error'}) {
            throw const AgentFailure('API 联网搜索工具调用失败，请检查服务权限或稍后重试。');
          }
          sources(block['content']);
        }
        annotations(block['citations']);
      }
    }
    final output = data['output'];
    if (output is List) {
      for (final item in output.whereType<Map>()) {
        if (item['type'] == 'web_search_call' &&
            (item['status'] == null || item['status'] == 'completed')) {
          searched = true;
          if (item['action'] case final Map action) sources(action['sources']);
        }
        final parts = item['content'];
        if (parts is List) {
          for (final part in parts.whereType<Map>()) {
            annotations(part['annotations']);
          }
        }
      }
    }
    return searched ? urls.toList() : null;
  }

  void _addSearchUrl(Set<Uri> urls, Object? value, [Object? title]) {
    if (urls.length >= 16 ||
        value is! String ||
        value.isEmpty ||
        value.length > 4096) {
      return;
    }
    final uri = Uri.tryParse(value)?.removeFragment();
    if (uri == null || !SiteBlacklist.allows(uri)) {
      return;
    }
    urls.add(uri);
    if (title is String && title.trim().isNotEmpty) {
      searchTitles[uri] = title.trim();
    }
  }
}
