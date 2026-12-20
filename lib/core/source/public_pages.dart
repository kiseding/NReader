import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:night_reader/core/network/cloudflare.dart';
import 'package:night_reader/core/network/local_network.dart';
import 'package:night_reader/core/utils/encoding_detect.dart';
import 'package:night_reader/core/utils/illustration_markers.dart';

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
  PublicPages(this.token, {Dio? client, this.respectRobots = false})
    : _client = client ?? _create();
  final CancelToken? token;
  final Dio _client;
  final bool respectRobots;
  final _rules = <String, Future<String>>{};

  static const _defaultUserAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

  static Dio _create() =>
      Dio(
          BaseOptions(
            connectTimeout: const Duration(seconds: 8),
            receiveTimeout: const Duration(seconds: 12),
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
        if (attempt >= 2 || token?.isCancelled == true || !_interrupted(e)) {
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

  static bool _sameSiteHost(String a, String b) =>
      a == b || a == 'www.$b' || b == 'www.$a';

  static const _redirectCodes = {301, 302, 303, 307, 308};
  static const _inspectErrorCodes = {403, 429, 503};

  Future<Uint8List> _transfer(
    Uri uri,
    Uri? document,
    bool robots,
    bool image,
  ) async {
    var current = uri;
    late Response<ResponseBody> response;
    for (var hop = 0; ; hop++) {
      final headers = <String, Object>{};
      if (image && document != null && valid(document)) {
        // Same information a browser sends for a cross-origin image. Never
        // disclose the document path, query, user info or fragment.
        headers['Referer'] = '${document.origin}/';
      }
      response = await _client.getUri<ResponseBody>(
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
        : 3000000;
    await for (final chunk in response.data!.stream) {
      if (token?.isCancelled == true) throw token!.cancelError!;
      if (bytes.length + chunk.length > max) {
        throw const FormatException();
      }
      bytes.add(chunk);
    }
    // RFC 9309 §2.3.1.3 permits access for unavailable robots.txt. Respect
    // rate limiting (429) and keep the normal 200 requirement for content.
    return robots && response.statusCode! >= 400
        ? Uint8List(0)
        : bytes.takeBytes();
  }

  Future<String> read(Uri uri) async =>
      EncodingDetect.decodeResponse(await _get(uri), null);

  Future<Uint8List> image(Uri uri, {Uri? document}) async {
    final bytes = await _get(uri, image: true, document: document);
    final size = ImageSize.ofBytes(bytes);
    if (size == null ||
        size.width < 100 ||
        size.height < 100 ||
        size.width * size.height > 100000000) {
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
