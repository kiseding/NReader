import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/source/catalog_access.dart';
import 'package:night_reader/features/search/catalog_library.dart';

void main() {
  test(
    'chapter text for verification keeps the words, marks pictures and drops '
    'tags and blank lines',
    () {
      expect(
        catalogPlainText(
          '　　第一段<b>粗體</b>\n\n<img src="a.jpg" alt="x">\n  第二段  \n',
        ),
        '第一段粗體\n（插圖）\n第二段',
      );
    },
  );

  // 笔趣阁 biquge345 的簡介原文寫著反斜線加 n；只有這個的簡介不算有簡介。
  test(
    'a literal backslash-n from the site is a line break for verification',
    () {
      expect(catalogPlainText(r'第一行\n第二行'), '第一行\n第二行');
      expect(catalogPlainText(r'\n'), isEmpty);
    },
  );

  test('network failures say what the site did', () {
    final options = RequestOptions();
    expect(
      catalogNetworkFailure(
        DioException.badResponse(
          statusCode: 503,
          requestOptions: options,
          response: Response(requestOptions: options, statusCode: 503),
        ),
      ),
      '網站回應 503',
    );
    expect(
      catalogNetworkFailure(
        DioException.connectionTimeout(
          timeout: const Duration(seconds: 5),
          requestOptions: options,
        ),
      ),
      '連線逾時',
    );
  });
}
