import 'package:night_reader/core/models/search/search_book.dart';

/// 一次搜尋：[books] 是合併後的書，照搜尋頁的相關度排。
typedef CatalogSearchResult = ({
  List<SearchBook> books,
  int sources,
  int failed,
  int pending,
});

class CatalogUnreadable implements Exception {
  const CatalogUnreadable(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 一章：[number] 是第幾章，[total] 是這本書有幾章（不算分卷標題）。
typedef CatalogChapter = ({String title, String text, int number, int total});

/// 正文與詳情驗證用的純文字：插圖換成「（插圖）」、換行標籤與網站寫成字面
/// 的 `\n`（反斜線加 n）換成換行、其他標籤拿掉、空行合併。
String catalogPlainText(String raw) => raw
    .replaceAll(RegExp(r'\\r\\n|\\n'), '\n')
    .replaceAll(RegExp(r'<img\b[^>]*>', caseSensitive: false), '（插圖）')
    .replaceAll(RegExp(r'<br\s*/?>|</p>', caseSensitive: false), '\n')
    .replaceAll(RegExp(r'<[^>]+>'), '')
    .split('\n')
    .map((line) => line.trim())
    .where((line) => line.isNotEmpty)
    .join('\n');
