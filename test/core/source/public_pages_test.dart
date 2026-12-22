import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/network/cloudflare.dart';
import 'package:night_reader/core/reader_agent/generated_sources.dart';
import 'package:night_reader/core/source/public_pages.dart';

class _Network implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  final replies = <ResponseBody>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    requests.add(options);
    return replies.removeAt(0);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final uri = Uri.parse('https://read.example/book?q=private');
  late _Network network;
  late PublicPages pages;
  late CancelToken token;
  setUp(() {
    network = _Network();
    token = CancelToken();
    pages = PublicPages(token, client: Dio()..httpClientAdapter = network);
    addTearDown(pages.close);
  });

  for (final (status, body, expected) in [
    (403, 'Forbidden', BlockedPage.none),
    (403, 'IP归属地不受信任', BlockedPage.blocked),
    (429, 'Too many requests', BlockedPage.none),
    (503, 'window._cf_chl_opt', BlockedPage.challenge),
    (403, '', BlockedPage.challenge),
  ]) {
    test(
      '$status $expected: only explicit challenges offer verification',
      () async {
        network.replies.add(
          ResponseBody.fromString(
            body,
            status,
            headers: {
              if (body.isEmpty) 'cf-mitigated': ['challenge'],
            },
          ),
        );
        await expectLater(
          pages.read(uri),
          throwsA(
            isA<PublicPageHttpException>()
                .having((e) => e.blocked, 'classification', expected)
                .having(
                  (e) => publicPageFailure(e) is SourceVerificationRequired,
                  'verification',
                  expected == BlockedPage.challenge,
                )
                .having(
                  (e) => publicPageFailure(e).message,
                  'message',
                  allOf(contains('HTTP $status'), isNot(contains('private'))),
                ),
          ),
        );
        expect(network.requests, hasLength(1));
      },
    );
  }

  test('ordinary 503 retries, a cancelled request stays cancelled', () async {
    network.replies.addAll([
      ResponseBody.fromString('maintenance', 503),
      ResponseBody.fromString('online', 200),
    ]);
    expect(await pages.read(uri), 'online');
    token.cancel();
    await expectLater(pages.read(uri), throwsA(same(token.cancelError)));
    expect(network.requests, hasLength(2));
  });

  test(
    'redirects are checked against the original host, cookies stay out',
    () async {
      for (final host in ['www.read.example', 'www.www.read.example']) {
        network.replies.add(
          ResponseBody.fromString(
            '',
            302,
            headers: {
              'location': ['https://$host/book'],
              'set-cookie': ['session=example'],
            },
          ),
        );
      }
      await expectLater(pages.read(uri), throwsFormatException);
      expect(network.requests, hasLength(2));
      for (final request in network.requests) {
        expect(request.followRedirects, isFalse);
        expect(
          request.headers.keys.map((k) => k.toLowerCase()),
          isNot(anyElement(isIn(['cookie', 'authorization']))),
        );
      }
    },
  );

  test('redirects between www/m/wap subdomains on same site are allowed', () async {
    network.replies.addAll([
      ResponseBody.fromString(
        '',
        302,
        headers: {
          'location': ['https://m.read.example/book'],
        },
      ),
      ResponseBody.fromString('mobile-book', 200),
    ]);
    final page = await pages.readPage(uri);
    expect(page.body, 'mobile-book');
    expect(page.finalUri, Uri.parse('https://m.read.example/book'));
  });
}
