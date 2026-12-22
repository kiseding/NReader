import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:night_reader/core/network/backstage_webview.dart';
import 'package:night_reader/core/network/cloudflare.dart';
import 'package:night_reader/core/network/image_proxy.dart';
import 'package:night_reader/core/network/local_network.dart';
import 'package:night_reader/core/utils/encoding_detect.dart';
import 'package:night_reader/core/utils/illustration_markers.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// 公開網頁請求收到 HTTP 403 / 429 / 503 等拒絕或人機驗證回應。
class PublicPageHttpException implements Exception {
  const PublicPageHttpException({
    required this.uri,
    required this.statusCode,
    required this.blocked,
  });

  final Uri uri;
  final int statusCode;
  final BlockedPage blocked;

  bool get isChallenge => blocked == BlockedPage.challenge;

  @override
  String toString() =>
      'PublicPageHttpException($statusCode, blocked: ${blocked.name}, host: ${uri.host})';
}

/// Public HTML and comic pages have a separate client. No source rules,
/// automatic redirects, stored cookies, login headers or model credentials.
class PublicPages {
  PublicPages(
    this.token, {
    Dio? client,
    this.respectRobots = false,
    this.maxDocumentBytes = 3000000,
  }) : _client = client ?? _create();
  final int maxDocumentBytes;
  final CancelToken? token;
  final Dio _client;
  final bool respectRobots;
  final _rules = <String, Future<String>>{};
  final _lastFinalUri = <Uri, Uri>{};

  static const _defaultUserAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

  static Dio _create() =>
      Dio(
          BaseOptions(
            connectTimeout: const Duration(seconds: 8),
            receiveTimeout: const Duration(seconds: 15),
            followRedirects: false,
            headers: {
              'User-Agent': _defaultUserAgent,
              'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
            },
          ),
        )
        ..httpClientAdapter = IOHttpClientAdapter(
          createHttpClient: () => HttpClient()
            ..findProxy = ((_) => 'DIRECT')
            ..connectionFactory = (uri, _, _) async {
              final addresses = await publicAddressesOf(uri.host);
              final task = connectToAny(addresses, 443);
              final socket = task.socket.then<Socket>((s) async {
                try {
                  return await SecureSocket.secure(s, host: uri.host);
                } catch (_) {
                  s.destroy();
                  rethrow;
                }
              });
              socket.ignore();
              return ConnectionTask.fromSocket(socket, task.cancel);
            },
        );

  static bool valid(Uri uri) =>
      uri.scheme == 'https' &&
      uri.port == 443 &&
      uri.userInfo.isEmpty &&
      uri.host.contains('.') &&
      uri.path.startsWith('/') &&
      !uri.hasFragment &&
      uri.toString().length <= 4096 &&
      !isLocalNetworkSourceUrl(uri.toString());

  Future<Uint8List> _get(
    Uri uri, {
    Uri? document,
    bool robots = false,
    bool image = false,
  }) async {
    if (token?.isCancelled == true) throw token!.cancelError!;
    if (!valid(uri)) {
      throw const FormatException();
    }
    if (respectRobots && !robots) {
      final rules = await _robots(uri.origin);
      if (!allowed(rules, uri)) throw const FormatException('網站不開放自動存取');
    }
    // Retry the individual transfer, including stream interruptions. A robots
    // request is shared by concurrent pages; never fall back to empty rules.
    for (var attempt = 0; ; attempt++) {
      if (token?.isCancelled == true) throw token!.cancelError!;
      try {
        return await _transfer(uri, document, robots, image);
      } on Exception catch (e) {
        final maxAttempts = image ? 2 : 1;
        if (attempt >= maxAttempts ||
            token?.isCancelled == true ||
            !_interrupted(e)) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: 250 * (attempt + 1)));
      }
    }
  }

  Future<String> _robots(String origin) async {
    final cached = _rules[origin];
    if (cached != null) return cached;
    final future = _get(
      Uri.parse(origin).resolve('/robots.txt'),
      robots: true,
    ).then(utf8.decode);
    _rules[origin] = future;
    try {
      return await future;
    } catch (_) {
      if (identical(_rules[origin], future)) unawaited(_rules.remove(origin));
      rethrow;
    }
  }

  static bool _interrupted(Exception error) => switch (error) {
    PublicPageHttpException(:final statusCode, :final blocked) =>
      statusCode == 503 && blocked == BlockedPage.none,
    DioException e => switch (e.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.connectionError => true,
      DioExceptionType.badResponse => const {
        502,
        503,
        504,
      }.contains(e.response?.statusCode),
      DioExceptionType.unknown =>
        e.error is SocketException || e.error is HttpException,
      _ => false,
    },
    SocketException() || HttpException() => true,
    _ => false,
  };

  static String _stripSingleSitePrefix(String host) {
    for (final prefix in const ['www.', 'm.', 'wap.']) {
      if (host.startsWith(prefix)) return host.substring(prefix.length);
    }
    return host;
  }

  static bool _sameSiteHost(String a, String b) =>
      a == b || _stripSingleSitePrefix(a) == _stripSingleSitePrefix(b);

  static const _redirectCodes = {301, 302, 303, 307, 308};
  static const _inspectErrorCodes = {403, 429, 503};

  Future<({Uint8List bytes, Uri finalUri})> _transferWithUri(
    Uri uri,
    Uri? document,
    bool robots,
    bool image, {
    String method = 'GET',
    String? postBody,
    String? contentType,
  }) async {
    var current = uri;
    var currentMethod = method;
    var currentBody = postBody;
    late Response<ResponseBody> response;
    for (var hop = 0; ; hop++) {
      final headers = <String, Object>{};
      if (image && document != null && valid(document)) {
        // Same information a browser sends for a cross-origin image. Never
        // disclose the document path, query, user info or fragment.
        headers['Referer'] = '${document.origin}/';
      }
      if (currentMethod == 'POST' && contentType != null) {
        headers['Content-Type'] = contentType;
      }
      response = currentMethod == 'POST'
          ? await _client.postUri<ResponseBody>(
              current,
              data: currentBody,
              cancelToken: token,
              options: Options(
                headers: headers.isEmpty ? null : headers,
                responseType: ResponseType.stream,
                followRedirects: false,
                validateStatus: (s) =>
                    s == 200 ||
                    (s != null && _redirectCodes.contains(s)) ||
                    (!robots && s != null && _inspectErrorCodes.contains(s)),
              ),
            )
          : await _client.getUri<ResponseBody>(
              current,
              cancelToken: token,
              options: Options(
                headers: headers.isEmpty ? null : headers,
                responseType: ResponseType.stream,
                receiveTimeout: image ? const Duration(seconds: 20) : null,
                followRedirects: false,
                validateStatus: (s) =>
                    s == 200 ||
                    (s != null && _redirectCodes.contains(s)) ||
                    (!robots && s != null && _inspectErrorCodes.contains(s)) ||
                    (robots && s != null && s >= 400 && s < 500 && s != 429),
              ),
            );
      final status = response.statusCode ?? 0;
      if (!_redirectCodes.contains(status)) break;
      final loc = response.headers.value('location')?.trim() ?? '';
      await response.data?.stream.listen(null).cancel();
      if (hop >= 3 || loc.isEmpty) {
        throw const FormatException('网页跳转次数过多');
      }
      final next = current.resolve(loc);
      if (!valid(next) || (!image && !_sameSiteHost(uri.host, next.host))) {
        throw const FormatException('网页跳转目标不受支持');
      }
      if (respectRobots &&
          !robots &&
          !allowed(await _robots(next.origin), next)) {
        throw const FormatException('網站不開放自動存取');
      }
      current = next;
      // HTTP 301/302/303 after POST converts to GET per RFC 9110.
      if (currentMethod == 'POST' &&
          (status == 301 || status == 302 || status == 303)) {
        currentMethod = 'GET';
        currentBody = null;
      }
    }
    final status = response.statusCode ?? 0;
    if (!robots && status != 200) {
      final previewBytes = BytesBuilder(copy: false);
      const previewCap = 32768;
      final stream = response.data?.stream;
      if (stream != null) {
        try {
          await for (final chunk in stream) {
            if (previewBytes.length < previewCap) {
              final remaining = previewCap - previewBytes.length;
              previewBytes.add(
                chunk.length <= remaining ? chunk : chunk.sublist(0, remaining),
              );
            }
            if (previewBytes.length >= previewCap ||
                token?.isCancelled == true) {
              break;
            }
          }
        } on Exception {
          // Even when the body is interrupted, status and headers are useful.
        }
      }
      if (token?.isCancelled == true) throw token!.cancelError!;
      final body = utf8.decode(previewBytes.takeBytes(), allowMalformed: true);
      final blocked = classifyBlockedPage(
        statusCode: status,
        headers: response.headers.map,
        body: body,
      );
      throw PublicPageHttpException(
        uri: current,
        statusCode: status,
        blocked: blocked,
      );
    }
    final bytes = BytesBuilder(copy: false);
    final max = robots
        ? 512000
        : image
        ? 16000000
        : maxDocumentBytes;
    await for (final chunk in response.data!.stream) {
      if (token?.isCancelled == true) throw token!.cancelError!;
      if (bytes.length + chunk.length > max) {
        throw const FormatException();
      }
      bytes.add(chunk);
    }
    // RFC 9309 §2.3.1.3 permits access for unavailable robots.txt. Respect
    // rate limiting (429) and keep the normal 200 requirement for content.
    if (!robots && !image && current != uri) {
      _lastFinalUri[uri] = current;
    }
    return (
      bytes: robots && response.statusCode! >= 400
          ? Uint8List(0)
          : bytes.takeBytes(),
      finalUri: current,
    );
  }

  Future<Uint8List> _transfer(
    Uri uri,
    Uri? document,
    bool robots,
    bool image,
  ) async => (await _transferWithUri(uri, document, robots, image)).bytes;

  Future<String> read(Uri uri) async =>
      EncodingDetect.decodeResponse(await _get(uri), null);

  /// 读取公开网页并返回最终跳转后的 URL（用于识别站内搜索 302 直跳作品详情页）。
  /// 经由 [read] 调用以兼容仅覆写 [read] 的测试替身。
  Future<({String body, Uri finalUri})> readPage(Uri uri) async {
    _lastFinalUri.remove(uri);
    final body = await read(uri);
    final finalUri = _lastFinalUri.remove(uri) ?? uri;
    return (body: body, finalUri: finalUri);
  }

  /// 以 POST 表单提交站内搜索并返回最终页面与跳转后的 URL。
  Future<({String body, Uri finalUri})> postPage(
    Uri uri,
    String formBody, {
    String contentType = 'application/x-www-form-urlencoded',
  }) async {
    if (token?.isCancelled == true) throw token!.cancelError!;
    if (!valid(uri)) throw const FormatException();
    final res = await _transferWithUri(
      uri,
      null,
      false,
      false,
      method: 'POST',
      postBody: formBody,
      contentType: contentType,
    );
    return (
      body: EncodingDetect.decodeResponse(res.bytes, null),
      finalUri: res.finalUri,
    );
  }

  /// 通用前端渲染补全脚本：
  /// 1. 触发滚动并将懒加载属性补齐到空的或 blob: 的 <img> 上；
  /// 2. 对采用 XHR/blob 模式（如 CryptoJS 解密后保存在全局变量里但不写 img.src）的漫画站，
  ///    自动从常见已解密全局数组提取真实图片链接并注入标准 <img> 节点，最后返回完整 HTML。
  static const _renderExtractJs = r'''
(function() {
  try { window.dispatchEvent(new Event('scroll')); } catch (_) {}
  var attrs = ['data-original', 'data-src', 'data-lazy-src', 'data-url', 'data-echo', 'data-img'];
  var imgs = document.querySelectorAll('img');
  var realCount = 0;
  for (var i = 0; i < imgs.length; i++) {
    var img = imgs[i];
    var src = (img.getAttribute('src') || '').trim();
    if (!src || src.indexOf('blob:') === 0 || src.indexOf('data:') === 0) {
      for (var j = 0; j < attrs.length; j++) {
        var v = (img.getAttribute(attrs[j]) || '').trim();
        if (v && v.indexOf('data:') !== 0 && v.indexOf('blob:') !== 0) {
          img.setAttribute('src', v);
          src = v;
          break;
        }
      }
    }
    if (/^(?:https?:)?\/\//i.test(src) && !/logo|icon|avatar/i.test(src)) {
      realCount++;
    }
  }
  var dbg = 'real=' + realCount + ' p=' + (typeof window.params);
  if (realCount < 3) {
    var list = null;
    var domain = '';
    var useB64 = false;
    var p = window.params;
    if (p && typeof p === 'object') {
      var cand = p.chapter_images || p.images || p.imgList || p.picList || p.pages;
      if (Array.isArray(cand) && cand.length >= 2) {
        list = cand;
        domain = p.images_domain || (Array.isArray(p.images_hosts) && p.images_hosts[0]) || p.cdnurl || p.domain || p.img_domain || '';
        useB64 = !!p.images_base64;
      }
      dbg += ' pkeys=' + Object.keys(p).slice(0, 8).join(',');
    }
    if (!list) {
      var globals = ['chapterImages', 'chapter_images', 'imgList', 'picList', 'comicImages', 'pages'];
      for (var k = 0; k < globals.length; k++) {
        var g = window[globals[k]];
        if (Array.isArray(g) && g.length >= 2) {
          list = g;
          break;
        }
      }
    }
    if (list && list.length >= 2) {
      var host = document.getElementById('chapter-images') || document.getElementById('nreader-js-images');
      if (!host) {
        host = document.createElement('div');
        host.id = 'nreader-js-images';
        (document.body || document.documentElement).appendChild(host);
      }
      var html = '';
      var seen = Object.create(null);
      var injected = 0;
      var firstUrl = '';
      for (var m = 0; m < list.length; m++) {
        var raw = list[m];
        var item = (raw && typeof raw === 'object')
          ? String(raw.url || raw.src || raw.img || raw.path || '').trim()
          : String(raw || '').trim();
        if (!item) continue;
        var full = item;
        if (!/^(?:https?:)?\/\//i.test(full)) {
          if (domain) {
            var tail = useB64 ? btoa(unescape(encodeURIComponent(full))) : full;
            full = domain.replace(/\/+$/, '') + '/' + tail.replace(/^\/+/, '');
          } else {
            full = location.origin + '/' + full.replace(/^\/+/, '');
          }
        }
        if (full.indexOf('//') === 0) full = location.protocol + full;
        if (seen[full]) continue;
        seen[full] = true;
        if (!firstUrl) firstUrl = full;
        injected++;
        html += '<img src="' + full.replace(/"/g, '&quot;') + '" />';
      }
      if (html) host.innerHTML = html;
      dbg += ' inj=' + injected + ' first=' + firstUrl.slice(0, 80);
    }
  }
  return '<!--nreader-dbg:' + dbg + '-->' + document.documentElement.outerHTML;
})()
''';

  static const _desktopUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';

  static Future<void> _renderQueue = Future<void>.value();

  /// 按需通过后台无头 WebView 加载页面并执行前端 JS（用于 CryptoJS / Vue / React
  /// 等静态 HTML 正文或图片容器为空的动态页面）。
  /// 使用全局串行队列限制同一时间仅运行 1 个后台 WebView，避免与书架预加载并发争抢主线程。
  Future<String?> render(Uri uri, {int delayMs = 400}) async {
    if (token?.isCancelled == true || !valid(uri)) return null;
    if (BackstageWebView.delegate == null && WebViewPlatform.instance == null) {
      return null;
    }
    final prev = _renderQueue;
    final gate = Completer<void>();
    _renderQueue = prev.then((_) => gate.future);
    try {
      await prev;
      if (token?.isCancelled == true) return null;
      final isMobileHost =
          uri.host.startsWith('m.') || uri.host.startsWith('wap.');
      final ua = isMobileHost ? _defaultUserAgent : _desktopUserAgent;
      final sw = Stopwatch()..start();
      try {
        final response = await BackstageWebView(
          url: '$uri',
          delayTime: delayMs,
          javaScript: _renderExtractJs,
          headerMap: {'User-Agent': ua},
        ).getStrResponse().timeout(const Duration(seconds: 35));
        if (token?.isCancelled == true) return null;
        final body = response['body']?.toString() ?? '';
        if (kDebugMode) {
          final dbg = RegExp(r'<!--nreader-dbg:([^>]*)-->')
              .firstMatch(body)
              ?.group(1);
          debugPrint(
            '[PublicPages.render] $uri ok in ${sw.elapsedMilliseconds}ms len=${body.length} $dbg',
          );
        }
        if (body.isEmpty || body.length > 4000000) return null;
        return body;
      } catch (e) {
        if (kDebugMode) {
          debugPrint(
            '[PublicPages.render] $uri failed in ${sw.elapsedMilliseconds}ms: $e',
          );
        }
        return null;
      }
    } finally {
      if (!gate.isCompleted) gate.complete();
    }
  }

  Future<Uint8List> image(Uri uri, {Uri? document}) async {
    final proxied = await ImageProxyService.tryFetchBytes(
      uri,
      referer: document,
    );
    final bytes = proxied ?? await _get(uri, image: true, document: document);
    final size = ImageSize.ofBytes(bytes);
    if (size == null ||
        size.width < 100 ||
        size.height < 100 ||
        size.width * size.height > 100000000) {
      if (proxied != null) {
        ImageProxyService.markBypassed(uri.host);
        final direct = await _get(uri, image: true, document: document);
        final directSize = ImageSize.ofBytes(direct);
        if (directSize != null &&
            directSize.width >= 100 &&
            directSize.height >= 100 &&
            directSize.width * directSize.height <= 100000000) {
          return direct;
        }
      }
      throw const FormatException('圖片格式或尺寸不符');
    }
    return bytes;
  }

  void close() => _client.close(force: true);

  // Match robots path globs literally between wildcards. Do not treat a
  // suffix restriction such as /*.ext$ as a ban on the entire origin.
  static bool _matchesPath(String pattern, String path) {
    final exact = pattern.endsWith(r'$');
    final parts = (exact ? pattern.substring(0, pattern.length - 1) : pattern)
        .split('*');
    if (!path.startsWith(parts.first)) return false;
    var offset = parts.first.length;
    for (var i = 1; i < parts.length; i++) {
      final literal = parts[i];
      if (exact && i == parts.length - 1) {
        return offset + literal.length <= path.length && path.endsWith(literal);
      }
      final pos = path.indexOf(literal, offset);
      if (pos < 0) return false;
      offset = pos + literal.length;
    }
    return !exact || offset == path.length;
  }

  static bool allowed(String rules, Uri uri) {
    var applies = false;
    var grouped = false;
    final path = uri.path + (uri.hasQuery ? '?${uri.query}' : '');
    for (final line in const LineSplitter().convert(rules)) {
      final row = line.split('#').first.trim();
      final split = row.indexOf(':');
      if (split < 1) continue;
      final key = row.substring(0, split).trim().toLowerCase();
      final value = row.substring(split + 1).trim();
      if (key == 'user-agent') {
        final agent = value.toLowerCase();
        applies = (grouped && applies) || agent == '*' || agent == 'nreader';
        grouped = true;
        continue;
      }
      grouped = false;
      if (!applies || value.isEmpty) continue;
      if (key == 'crawl-delay' || key == 'request-rate') return false;
      if (key == 'disallow' && _matchesPath(value, path)) {
        return false;
      }
    }
    return true;
  }
}
