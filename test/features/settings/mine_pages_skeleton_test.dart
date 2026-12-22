// 已就緒的設定清單直接顯示；非同步載入的備份頁先留白。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/app_update/app_version.dart';
import 'package:night_reader/features/settings/settings_page.dart';
import 'package:night_reader/shared/widgets/lists/grouped_list.dart';
import 'package:night_reader/shared/widgets/skeleton/skeleton.dart';

import '../../support/app_harness.dart';
import '../../support/skeleton_match.dart';

const _mine = '设置（從閱讀器推入）';

const _pages = [_mine, '阅读偏好', '外观与主题', '朗读与语音', '备份与同步', '关于 NReader'];

void main() {
  // App 的單例服務綁在第一個測試的非同步環境（見 app_screens_test），每一頁
  // 在同一個測試裡依序開，之間重建整個 App。
  testWidgets('設定未讀好時留白，已知項目直接顯示且進場後位置不變', (tester) async {
    setUpPhone(tester);
    await tester.runAsync(() async {
      await setUpApp();
      // App 啟動時就讀好版號（configureDependencies）。
      await AppVersion.current();
    });
    for (final page in _pages) {
      await tester.runAsync(() => resetPrefs(const {}));
      await pumpApp(tester);
      if (page == _mine) {
        tester
            .state<NavigatorState>(find.byType(Navigator).first)
            .push(
              MaterialPageRoute<void>(builder: (_) => const SettingsPage()),
            );
      } else {
        await tester.tap(find.text('设置').first);
        await settle(tester, const Duration(milliseconds: 900));
        final row = find.text(page).first;
        await tester.ensureVisible(row);
        await tester.pump();
        await tester.tap(row);
      }
      await tester.pump();
      final list = find.byType(GroupedListView, skipOffstage: false).last;
      final route = ModalRoute.of(tester.element(list))!;
      expect(route.isFirst, isFalse, reason: page);
      while (!route.animation!.isCompleted) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final shapes = find.descendant(
        of: list,
        matching: find.byType(SkeletonShapes),
      );
      final waiting = page == '备份与同步';
      final content = contentLayoutOf(tester, list);
      if (waiting) {
        expect(skeletonLayoutOf(tester, shapes).marks, isEmpty);
      } else {
        expect(shapes, findsNothing, reason: page);
        expect(content.marks, isNotEmpty, reason: page);
      }
      await settle(tester, const Duration(milliseconds: 300));
      for (var i = 0; i < 100; i++) {
        if (find.byType(SkeletonShapes).evaluate().isEmpty) break;
        await settle(tester, const Duration(milliseconds: 100));
      }
      if (waiting) {
        expect(find.text('同步服务器'), findsOneWidget);
        expect(find.text('立即全面同步'), findsOneWidget);
        expect(find.byType(SkeletonShapes), findsNothing);
      } else {
        expect(
          contentLayoutOf(tester, list).cards,
          content.cards,
          reason: page,
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester, const Duration(milliseconds: 300));
    }
    // 讓 App 留下的計時器跑完，測試才能正常結束。
    await tester.pump(const Duration(minutes: 1));
  });
}
