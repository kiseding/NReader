// 點分頁換頁（書架、搜尋、設定）的每一幀成本，從點下去到換頁播完、骨架
// 換成內容後再觀察 60 幀（ADR 0018）。用法見 `test/support/frame_budget.dart`；帶
// `frame_budget` 標籤，平常的全套測試跳過。
@Tags(['frame_budget'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/shared/widgets/glass/floating_tab_bar.dart';

import '../support/app_harness.dart';
import '../support/navigation_budget.dart';
import '../support/screenshot.dart';

void main() {
  setUpAll(loadScreenshotFonts);

  testWidgets('switching tabs', (tester) async {
    setUpPhone(tester);
    await tester.runAsync(() async {
      await setUpApp(databaseInIsolate: true);
      await seedLibrary();
      await seedSiteSource();
      await installFakeSite();
    });
    await pumpApp(tester);
    await rest(tester);

    final items = tester
        .widget<FloatingTabBar>(find.byType(FloatingTabBar))
        .items;
    // 比較舊版與新版時，依同一個位置操作，即使第二個分頁的用途不同。
    final middle = items[1].label;
    final settings = items.last.label;
    String position(String label) => label == middle ? '中間分頁' : label;
    Finder tab(String label) => find.descendant(
      of: find.byType(FloatingTabBar),
      matching: find.text(label),
    );
    Future<void> tapTab(String label) => tester.tap(tab(label));
    // 第二輪是建好之後的樣子。
    for (final round in ['第一輪', '第二輪']) {
      for (final (from, to) in [
        ('書架', middle),
        (middle, '書架'),
        ('書架', settings),
        (settings, middle),
        (middle, '書架'),
      ]) {
        expect(tabSettled(tester, from), isTrue, reason: '應從$from 出發');
        await measureNavigation(
          tester,
          '$round ${position(from)}→${position(to)}',
          action: () => tapTab(to),
          settled: () => tabSettled(tester, to),
        );
        await rest(tester);
      }
    }

    // 換頁還沒播完就點回書架。
    await tapTab(settings);
    await rest(tester);
    expect(selectedTab(tester), settings);
    var returned = false;
    var switching = false;
    await measureNavigation(
      tester,
      '設定→中間分頁後立刻→書架',
      action: () => tapTab(middle),
      onFrame: (frame) async {
        if (frame != 12) return;
        await tapTab('書架');
        returned = true;
      },
      settled: () {
        if (returned) return tabSettled(tester, '書架');
        switching =
            selectedTab(tester) == middle && !tabSettled(tester, middle);
        return false;
      },
    );
    expect(switching, isTrue, reason: '切回書架前應仍在切換到$middle');

    // 每格送一次移動，量到中途切進第二頁和放手後的換頁。
    await rest(tester);
    final from = tester.getCenter(tab('書架'));
    final to = tester.getCenter(tab(settings));
    late TestGesture gesture;
    var visited = false;
    var released = false;
    await measureNavigation(
      tester,
      '拖著膠囊 書架→中間分頁→設定',
      action: () async {
        gesture = await tester.startGesture(from);
      },
      onFrame: (frame) async {
        if (frame < 24) {
          await gesture.moveTo(Offset.lerp(from, to, (frame + 1) / 24)!);
        } else if (frame == 24) {
          await gesture.up();
          released = true;
        }
      },
      settled: () {
        if (!released) visited |= selectedTab(tester) == middle;
        return released && tabSettled(tester, settings);
      },
    );
    expect(visited, isTrue, reason: '拖曳途中應切進$middle');

    await tearDownApp(tester);
  });
}
