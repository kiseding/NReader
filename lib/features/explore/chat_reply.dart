import 'dart:convert';

import 'package:night_reader/core/ai_repair/ai_chat_client.dart';

const discoveryPrompt = AiMessage.system(
  '''你是 Nreader 的找書助手。使用讀者的語言接續對話，了解喜好，回答小說、漫畫相關問題。可以先問一個有用的問題。推薦時列出一到三部真實作品並簡述理由，不劇透，不捏造書名、作者、更新或可用來源。沒有查過網站，不能聲稱已驗證或已下載。
只回傳 JSON，格式為 {"text":"給讀者的話","books":[{"title":"原書名","author":"作者不確定時留空","kind":"novel 或 comic"}]}。不推薦時 books 用空陣列。''',
);

typedef Suggestion = ({String title, String author, String kind});

class ChatReply {
  const ChatReply(this.text, this.books);
  final String text;
  final List<Suggestion> books;

  factory ChatReply.parse(String raw) {
    final content = raw
        .trim()
        .replaceFirst(RegExp(r'^```(?:json)?\s*'), '')
        .replaceFirst(RegExp(r'\s*```$'), '');
    if (content.isEmpty) throw const FormatException();
    Object? data;
    try {
      data = jsonDecode(content);
    } on FormatException {
      if (content.startsWith('{')) rethrow;
      return ChatReply(content, const []);
    }
    if (data case {'text': final String text, 'books': final List books}) {
      final result = <Suggestion>[];
      for (final item in books) {
        if (item case {
          'title': final String title,
          'kind': final String kind,
        }) {
          if (!{'novel', 'comic'}.contains(kind) ||
              title.trim().isEmpty ||
              title.length > 120) {
            continue;
          }
          final author = item['author'];
          final book = (
            title: title.trim(),
            author: author is String && author.length <= 100
                ? author.trim()
                : '',
            kind: kind,
          );
          if (!result.contains(book)) result.add(book);
          if (result.length == 3) break;
        }
      }
      if (text.trim().isNotEmpty || result.isNotEmpty) {
        return ChatReply(text.trim(), result);
      }
    }
    throw const FormatException();
  }
}
