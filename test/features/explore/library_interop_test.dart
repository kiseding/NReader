import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/comic/comic_chapter_files.dart';
import 'package:night_reader/core/comic/local_comic_library.dart';
import 'package:night_reader/core/local_book/epub_parser.dart';
import 'package:night_reader/features/explore/personal_library.dart';
import 'package:path/path.dart' as p;

void main() {
  // 兩份樣本由 server/books.py 產生，只有合成的文字和純色圖。
  final fixtures = p.join('test', 'fixtures', 'library');
  late String root;
  setUp(() {
    final dir = Directory.systemTemp.createTempSync('nr-interop-');
    root = dir.path;
    addTearDown(() => dir.deleteSync(recursive: true));
  });
  test('個人書庫的 EPUB 可讀取書名、作者、目錄與正文', () async {
    final txt = p.join(root, 'out', 'text.txt');
    final info = await EpubParser.convert(p.join(fixtures, 'book.epub'), txt);
    expect(info.author, 'Test');
    expect(info.title, 'Journey');
    expect(info.chapters.map((c) => c.title), ['Chapter 1', 'Chapter 2']);
    expect(await File(txt).readAsString(), contains('Story line < & > 2'));
  });
  test('個人書庫的 CBZ 保留章名、頁序，拆分後可按話讀取', () async {
    final dir = p.join(root, 'comic');
    expect(splitLibraryComic(p.join(fixtures, 'book.cbz'), dir), [
      'Chapter 1',
      'Chapter 2',
    ]);
    final sources = LocalComicLibrary.discover(dir);
    expect(sources.length, 2);
    for (final (i, source) in sources.indexed) {
      final stored = LocalComicLibrary.store(source, p.join(root, 'read'))!;
      final pages = await ComicChapterFiles.open(
        p.join(root, 'read', stored.fileName),
      );
      expect(pages.pages.single.height, 201 + i);
    }
  });
}
