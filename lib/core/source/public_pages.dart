import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:night_reader/core/network/local_network.dart';
import 'package:night_reader/core/utils/illustration_markers.dart';

/// Public HTML and comic pages have a separate client. No source rules,
/// redirects, stored cookies, login headers or model credentials.
class PublicPages {
  PublicPages(this.token, {Dio? client}) : _client = client ?? _create();
  final CancelToken? token;
  final Dio _client;
  final _rules = <String, Future<String>>{};

  static Dio _create() =>
      Dio(
          BaseOptions(
            connectTimeout: const Duration(seconds: 5),
            receiveTimeout: const Duration(seconds: 8),
            followRedirects: false,
            headers: {'User-Agent': 'Nreader/1.0'},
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
      (uri.path.length > 1 ||
          // Some publishers give each work a dedicated subdomain.
          uri.path == '/' &&
              RegExp(r'^[a-z0-9-]+\.5000yan\.com$').hasMatch(uri.host)) &&
      !uri.hasFragment &&
      uri.toString().length <= 4096 &&
      !isLocalNetworkSourceUrl(uri.toString());

  Future<Uint8List> _get(
    Uri uri, {
    bool robots = false,
    bool image = false,
  }) async {
    if (!valid(uri) || token?.isCancelled == true) {
      throw const FormatException();
    }
    if (!robots) {
      final rules = await (_rules[uri.origin] ??= _get(
        uri.resolve('/robots.txt'),
        robots: true,
      ).then(utf8.decode));
      if (!allowed(rules, uri)) throw const FormatException('網站不開放自動存取');
    }
    final response = await _client.getUri<ResponseBody>(
      uri,
      cancelToken: token,
      options: Options(
        responseType: ResponseType.stream,
        followRedirects: false,
        validateStatus: (s) => s == 200 || robots && s == 404,
      ),
    );
    final bytes = BytesBuilder(copy: false);
    final max = robots
        ? 512000
        : image
        ? 16000000
        : 3000000;
    await for (final chunk in response.data!.stream) {
      if (bytes.length + chunk.length > max || token?.isCancelled == true) {
        throw const FormatException();
      }
      bytes.add(chunk);
    }
    return response.statusCode == 404 ? Uint8List(0) : bytes.takeBytes();
  }

  Future<String> read(Uri uri) async => utf8.decode(await _get(uri));

  Future<Uint8List> image(Uri uri) async {
    final bytes = await _get(uri, image: true);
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
      if (key == 'disallow' &&
          path.startsWith(
            value.split('*').first.replaceFirst(RegExp(r'\$$'), ''),
          )) {
        return false;
      }
    }
    return true;
  }
}
