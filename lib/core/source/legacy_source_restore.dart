import 'package:night_reader/core/database/dao/book_source_dao.dart';
import 'package:night_reader/core/di/injection.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/core/source/book_source_service.dart';

import 'legacy_source_backups.dart';
import 'source_revision.dart';

import 'dart:convert';

import 'package:night_reader/core/network/local_network.dart';

/// 書源原本就用到的網站：功能性欄位（網址、標頭、登入、程式庫、各段規則）
/// 裡寫到的每個網址，加上建立書源時貼的 [pastedUrl]。說明（註解、變數說明）
/// 與名稱、分組不算：說明常寫作者的網站、發布頁、群組。
CredentialSites credentialSitesOf(BookSource source, {String? pastedUrl}) {
  final json = source.toJson()
    ..removeWhere((key, _) => _notFunctional.contains(key));
  final text = jsonEncode(json);
  return CredentialSites.of([
    source.bookSourceUrl,
    ?pastedUrl,
    for (final match in _urlPattern.allMatches(text)) 'http://${match[1]}',
  ]);
}

/// 書源 JSON 裡不是規則的欄位：寫給人看的說明、名稱與分組。
const Set<String> _notFunctional = {
  'bookSourceName',
  'bookSourceGroup',
  'bookSourceComment',
  'variableComment',
};

/// `https://主機`、`http://主機` 與不寫協定的 `//主機`：主機到路徑、查詢、
/// 引號、空白或 JSON 的跳脫字元為止；IPv6 寫在中括號裡。
final RegExp _urlPattern = RegExp(
  r'''(?:https?:)?//(\[[0-9a-f:.]+\]|[^\s/\\'"`<>?#,;{}()\[\]|^*!$&+=]+)''',
  caseSensitive: false,
);

/// AI 換了書源網址（[repaired] 對 [original]）時，登入資訊、登入標頭與
/// 書源變數跟不跟著搬：新網址還在原本就用到的網站（同一個可註冊網域換
/// 子網域）才搬；換到別的網域就不搬，讀者在新網站重新登入。
bool keepsLoginData(BookSource original, BookSource repaired) =>
    repaired.bookSourceUrl == original.bookSourceUrl ||
    credentialSitesOf(original).allowsUrl(repaired.bookSourceUrl);

/// 把書源還原成 AI 改之前的那份，並刪掉留著的改前版本。AI 換過網址開頭
/// 的，網址也換回去，書架上的書跟著搬回去；登入資訊與變數照套用時搬不搬
/// （[keepsLoginData]）：沒搬過去的，舊網址的本來就還在。
///
/// 傳回真的還原了沒：沒有改前版本、或書源已經刪掉了是 false。
Future<bool> restoreAiRepair(
  String sourceUrl, {
  LegacySourceBackups? backups,
}) async {
  final store = backups ?? LegacySourceBackups.instance;
  final json = await store.get(sourceUrl);
  if (json == null) return false;
  // 書源已經刪掉了（例如另一台同步刪的）：不還原，免得把它加回來。
  final current = await getIt<BookSourceDao>().getByUrl(sourceUrl);
  if (current == null) {
    await store.remove(sourceUrl);
    return false;
  }
  // 換回改前的規則也是改了一版：記下時間，匯入預覽才認得這是新的一版；
  // 規則和現在一樣就照現在的。
  final previous = BookSource.fromJson(json);
  previous.lastUpdateTime = rulesChanged(current, previous)
      ? DateTime.now().millisecondsSinceEpoch
      : current.lastUpdateTime;
  await BookSourceService().saveEditedSource(
    previous,
    previousUrl: previous.bookSourceUrl == sourceUrl ? null : sourceUrl,
    carryLoginData: keepsLoginData(previous, current),
  );
  await store.remove(sourceUrl);
  return true;
}
