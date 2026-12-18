import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/storage/bounded_zip_archive.dart';
import 'package:night_reader/features/bookshelf/bookshelf_provider.dart';
import 'package:night_reader/shared/widgets/popups/app_dialogs.dart';
import 'package:night_reader/shared/widgets/popups/app_notice.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import 'chat_catalog.dart';
import 'chat_reply.dart';

/// Only the lifetime of this tab. Never send library credentials to a redirect.
class PersonalLibrary {
  Dio? _api;
  bool _busy = false;
  bool get connected => _api != null;

  Future<ChatCatalog?> catalog(CatalogQuery query, CancelToken token) async {
    final book = query.book;
    final api = _api;
    if (api == null) return null;
    final kind = book.kind == 'comic' ? '漫畫' : '小說';
    final response = await api.post<Map<String, dynamic>>(
      '/catalog',
      cancelToken: token,
      options: book.kind == 'comic'
          ? Options(receiveTimeout: const Duration(minutes: 10))
          : null,
      data: {
        'title': book.title,
        'author': book.author,
        'kind': book.kind,
        'query': '${book.title} ${book.author} $kind 免費閱讀 目錄',
        'count': query.reply.count,
        'chapter': ?query.reply.chapter,
        'minimum_latest': ?query.minimumLatest,
      },
    );
    if (api != _api || response.data == null) return null;
    final result = ChatCatalog.fromLibrary(response.data!);
    if (book.kind == 'comic' &&
        result.entries.any((row) => row.pages.isEmpty)) {
      throw const FormatException();
    }
    return result;
  }

  void close() {
    _api?.close(force: true);
    _api = null;
  }

  Future<bool> _connect(BuildContext context) async {
    String host = '', token = '';
    final ok = await showAppConfirm(
      context: context,
      title: '個人追更書庫',
      confirmLabel: '連線',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(context.ui('連線後，書庫會搜尋免費來源，並保存漫畫的來源及逐頁圖片連結。權杖只保留到這次關閉 App。')),
          TextField(
            autocorrect: false,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(labelText: context.ui('HTTPS 網址')),
            onChanged: (s) => host = s.trim(),
          ),
          TextField(
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(labelText: context.ui('書庫權杖')),
            onChanged: (s) => token = s.trim(),
          ),
        ],
      ),
    );
    if (!ok || !context.mounted) return false;
    final uri = Uri.tryParse(host);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        token.length < 32) {
      AppNotice.of(context).show('請填寫完整的 HTTPS 網址和書庫權杖');
      return false;
    }
    _api = Dio(
      BaseOptions(
        baseUrl: host.replaceFirst(RegExp(r'/+$'), ''),
        headers: {'Authorization': 'Bearer $token'},
        followRedirects: false,
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 100),
      ),
    );
    return true;
  }

  Future<void> open(BuildContext context, {Suggestion? book}) async {
    if (_busy) return;
    _busy = true;
    try {
      if (_api == null && !await _connect(context)) return;
      if (!context.mounted) return;
      final api = _api!;
      if (book != null) {
        final kind = book.kind == 'comic' ? '漫畫' : '小說';
        await api.post<void>(
          '/books',
          data: {
            'title': book.title,
            'kind': book.kind,
            'author': book.author,
            'query': '${book.title} ${book.author} $kind 免費 目錄',
          },
        );
      }
      while (context.mounted) {
        final response = await api.get<List<dynamic>>('/books');
        if (!context.mounted) return;
        final rows = response.data!.cast<Map<String, dynamic>>();
        final selected = await showAppActionSheet<int>(
          context: context,
          title: '個人追更書庫',
          message: rows.isEmpty ? '點聊天裡的書卡，就能交給書庫找書。' : null,
          actions: [
            for (final (i, row) in rows.indexed)
              AppSheetAction(
                value: i,
                label: row['title'] as String,
                subtitle: _summary(row),
              ),
            const AppSheetAction(value: -1, label: '重新整理', icon: Icons.refresh),
            const AppSheetAction(value: -2, label: '中斷連線', icon: Icons.logout),
          ],
        );
        if (selected == null || !context.mounted) return;
        if (selected == -2) {
          close();
          return;
        }
        if (selected < 0) continue;
        final row = rows[selected];
        final id = row['id'] as String;
        if (!RegExp(r'^[a-f0-9-]{36}$').hasMatch(id)) {
          throw const FormatException();
        }
        final action = await showAppActionSheet<String>(
          context: context,
          title: row['title'] as String,
          message: _summary(row),
          actions: [
            if (row['file'] != '')
              const AppSheetAction(
                value: 'download',
                label: '下載到書架',
                icon: Icons.download_outlined,
              ),
            if (row['status'] != 'checking')
              AppSheetAction(
                value: 'check',
                label: row['status'] == 'paused' ? '繼續追更' : '立即檢查',
              ),
            if (row['status'] != 'paused')
              const AppSheetAction(value: 'pause', label: '暫停追更'),
          ],
        );
        if (!context.mounted) return;
        if (action == 'download') {
          await _import(context, api, row);
          return;
        }
        if (action != null) {
          await api.post<void>(
            '/books/$id',
            queryParameters: {'pause': action == 'pause'},
          );
        }
      }
    } on DioException catch (e) {
      close();
      if (context.mounted) {
        AppNotice.of(context)
            .show(e.response?.statusCode == 401 ? '書庫權杖不正確' : '書庫連線失敗，請重新連線');
      }
    } catch (_) {
      if (context.mounted) AppNotice.of(context).show('書庫資料或檔案無法讀取');
    } finally {
      _busy = false;
    }
  }

  String _summary(Map<String, dynamic> row) {
    final state = switch (row['status']) {
      'checking' => '檢查中',
      'ready' => '追更中',
      'paused' => '已暫停',
      'failed' => '檢查失敗',
      _ => '排隊中',
    };
    return [
      row['kind'] == 'comic' ? '漫畫' : '小說',
      if (row['author'] case final String author when author.isNotEmpty) author,
      state,
      '${row['count']} 章',
      if (row['host'] != '') row['host'],
      if (row['error'] != '') row['error'],
    ].join(' · ');
  }

  Future<void> _import(
    BuildContext context,
    Dio api,
    Map<String, dynamic> row,
  ) async {
    final shelf = context.read<BookshelfProvider>();
    AppNotice.of(context).show('正在下載，完成後會加入書架');
    final temp = await (await getTemporaryDirectory()).createTemp('library-');
    try {
      final comic = row['kind'] == 'comic';
      final title = (row['title'] as String)
          .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f.]'), '_')
          .trim();
      if (title.isEmpty) throw const FormatException();
      final path = p.join(temp.path, '$title.${comic ? 'cbz' : 'epub'}');
      final token = CancelToken();
      await api.download(
        '/books/${row['id']}/file',
        path,
        cancelToken: token,
        onReceiveProgress: (count, total) {
          if (count > 1100000000 || total > 1100000000) token.cancel();
        },
      );
      final dir = p.join(temp.path, title);
      final titles = comic
          ? await Isolate.run(() => splitLibraryComic(path, dir))
          : null;
      if (!context.mounted) return;
      final ok = comic
          ? await shelf.importLocalComic(dir, libraryTitles: titles) != null
          : await shelf.importLocalBookPath(
              path,
              askUpdate: (book) async =>
                  context.mounted &&
                  await showAppConfirm(
                    context: context,
                    title: '更新書架上的同名作品？',
                    message: book.name,
                    translateMessage: false,
                    confirmLabel: '更新',
                  ),
            );
      if (context.mounted) AppNotice.of(context).show(ok ? '已加入書架' : '無法加入書架');
    } finally {
      await temp.delete(recursive: true);
    }
  }
}

List<String> splitLibraryComic(String path, String dir) {
  final zip = BoundedZipArchive.open(path, limits: ArchiveLimits.comic);
  try {
    zip.checkDeclaredSize();
    final manifest = zip.entry('chapters.json');
    if (manifest == null || manifest.declaredSize > 6000000) {
      throw const FormatException();
    }
    final data = jsonDecode(utf8.decode(manifest.read()));
    if (data is! List ||
        data.isEmpty ||
        data.length > 5000 ||
        data.any((t) => t is! String || t.trim().isEmpty || t.length > 500)) {
      throw const FormatException();
    }
    final pages = List.generate(data.length, (_) => <int>{});
    for (final file in zip.files) {
      if (file.name == 'chapters.json') continue;
      final parts = RegExp(r'^(\d{5})/(\d{3}\.jpg)$').firstMatch(file.name);
      if (parts == null) throw const FormatException();
      final i = int.parse(parts[1]!) - 1;
      final page = int.parse(parts[2]!.substring(0, 3));
      if (i < 0 ||
          i >= pages.length ||
          page < 1 ||
          page > 180 ||
          file.declaredSize == 0) {
        throw const FormatException();
      }
      pages[i].add(page);
      final chapter = Directory(p.join(dir, parts[1]!))
        ..createSync(recursive: true);
      File(p.join(chapter.path, parts[2]!)).writeAsBytesSync(file.read());
    }
    for (final chapter in pages) {
      if (chapter.isEmpty || chapter.any((page) => page > chapter.length)) {
        throw const FormatException();
      }
    }
    return data.cast<String>();
  } finally {
    zip.close();
  }
}
