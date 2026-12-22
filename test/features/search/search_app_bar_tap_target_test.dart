import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:night_reader/core/database/app_database.dart';
import 'package:night_reader/core/database/dao/ai_find_dao.dart';
import 'package:night_reader/core/database/dao/book_dao.dart';
import 'package:night_reader/core/database/dao/book_source_dao.dart';
import 'package:night_reader/core/database/dao/search_book_dao.dart';
import 'package:night_reader/core/database/dao/search_keyword_dao.dart';
import 'package:night_reader/features/search/search_page.dart';
import 'package:night_reader/shared/theme/app_style.dart';
import 'package:night_reader/shared/theme/custom_app_theme.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/lists/search_field.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/tap_reach.dart';

/// 搜尋頁頂端的返回與下一排膠囊的點擊範圍。
void main() {
  late AppDatabase db;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final getIt = GetIt.instance;
    await getIt.reset();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    getIt
      ..registerSingleton<SharedPreferences>(
        await SharedPreferences.getInstance(),
      )
      ..registerSingleton<BookDao>(BookDao(db))
      ..registerSingleton<BookSourceDao>(BookSourceDao(db))
      ..registerSingleton<SearchBookDao>(SearchBookDao(db))
      ..registerSingleton<SearchKeywordDao>(SearchKeywordDao(db))
      ..registerSingleton<AiFindDao>(AiFindDao(db));
  });

  tearDown(() async {
    await db.close();
    await GetIt.instance.reset();
  });

  Future<void> pumpSearch(WidgetTester tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(AppStyle.paper, Brightness.light),
        home: const SearchPage(),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder pressOf(IconData icon) =>
      find.ancestor(of: find.byIcon(icon), matching: find.byType(PressScale));

  testWidgets('返回鈕保留 44 點擊範圍，搜尋框右側沒有重複 AI 入口', (tester) async {
    await pumpSearch(tester);
    final back = find.byIcon(Icons.arrow_back_ios_new_rounded);
    final sparkle = find.byIcon(Icons.auto_awesome_outlined);
    final field = tester.getRect(find.byType(SearchField));

    // 圖示離螢幕邊與搜尋框的距離：和擴大點擊範圍之前一樣。
    expect(tester.getCenter(back).dx, 30);
    expect(sparkle, findsNothing);
    expect(field.left, 54);
    expect(field.right, 400 - 26);

    final y = tester.getCenter(back).dy;
    final backPress = pressOf(Icons.arrow_back_ios_new_rounded);
    expect(tapReaches(tester, Offset(10.5, y), backPress), isTrue);
    expect(tapReaches(tester, Offset(53.5, y), backPress), isTrue);
    expect(tapReaches(tester, Offset(54.5, y), backPress), isFalse);
    expect(tester.getSize(backPress).height, 44);
  });

  testWidgets('the capsule row reaches 44 tall, the capsules stay 34', (
    tester,
  ) async {
    await pumpSearch(tester);
    final capsule = find.byType(GlassCapsule).first;
    final rect = tester.getRect(capsule);
    expect(rect.height, GlassCapsule.height);

    expect(
      tapReaches(tester, rect.topCenter + const Offset(0, -4.5), capsule),
      isTrue,
    );
    expect(
      tapReaches(tester, rect.bottomCenter + const Offset(0, 4.5), capsule),
      isTrue,
    );
    expect(
      tapReaches(tester, rect.topCenter + const Offset(0, -5.5), capsule),
      isFalse,
    );
    expect(
      tapReaches(tester, rect.bottomCenter + const Offset(0, 5.5), capsule),
      isFalse,
    );
  });
}
