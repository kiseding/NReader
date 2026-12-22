// AI 模式進場播完、還沒點「AI」，聊天頁就在畫面靜止時建好、畫過一幀；
// 第一次切過去和第二次一樣畫完第一幀就開始換，不停 0.1 秒。整個 App
// （記憶體資料庫）跑一次。

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/reader_agent/agent_mode.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/features/search/search_page.dart';
import 'package:night_reader/features/explore/discovery_chat.dart';
import 'package:night_reader/features/explore/explore_page.dart';
import 'package:night_reader/shared/navigation/app_transition_switch.dart';
import 'package:night_reader/shared/widgets/glass/floating_tab_bar.dart';
import 'package:night_reader/shared/widgets/skeleton/skeleton_shapes.dart';

import '../../support/app_harness.dart';
import '../../support/navigation_budget.dart';

void main() {
  const config = AgentConfig(baseUrl: 'https://api.example/v1', model: 'demo');
  testWidgets('普通模式可搜尋、返回書架；新增和移除 API 即時更新導覽', (tester) async {
    setUpPhone(tester);
    FlutterSecureStorage.setMockInitialValues({});
    await tester.runAsync(() async {
      await setUpApp();
      await seedLibrary(withContent: false);
      await AgentMode.load();
    });
    await pumpApp(tester);
    FloatingTabBar tabs() => tester.widget(find.byType(FloatingTabBar));
    Iterable<String> labels() => tabs().items.map((e) => e.label);
    expect(labels(), ['書架', '搜尋', '设置']);
    expect(find.byType(SearchPage, skipOffstage: false), findsOneWidget);
    expect(find.byType(DiscoveryChat, skipOffstage: false), findsNothing);
    await tester.tap(find.byIcon(Icons.search_rounded).last);
    await settle(tester);
    expect(find.byType(SearchPage), findsOneWidget);
    await tester.enterText(find.byType(TextField), '未送出的搜尋');
    FocusManager.instance.primaryFocus?.unfocus();
    await settle(tester);
    await goBack(tester);
    await settle(tester);
    expect(tabs().currentIndex, 0);
    await tester.tap(find.text('设置').last);
    await settle(tester);
    final toggle = find.text('AI 模式');
    await tester.ensureVisible(toggle);
    await settle(tester);
    await tester.tap(toggle);
    await settle(tester);
    expect(AgentMode.enabled.value, isFalse);
    final api = await config.save();
    await tester.pump();
    await tester.tap(toggle);
    await settle(tester);
    expect(labels(), ['書架', '搜尋', 'AI', '设置']);
    expect(tabs().currentIndex, 3);
    await tester.tap(find.text('AI').last);
    await settle(tester);
    expect(find.byType(DiscoveryChat), findsOneWidget);
    await AgentProfiles.remove(api.serviceId);
    await settle(tester);
    expect(labels(), ['書架', '搜尋', '设置']);
    expect(tabs().currentIndex, 1);
    expect(find.text('未送出的搜尋'), findsOneWidget);
    expect(find.byType(DiscoveryChat, skipOffstage: false), findsNothing);
    await tearDownApp(tester);
  });

  testWidgets('the AI tab is built and drawn after the launch, before it '
      'is tapped, and the first switch to it does not rest', (tester) async {
    setUpPhone(tester);
    await tester.runAsync(() async {
      await setUpApp();
      FlutterSecureStorage.setMockInitialValues({});
      await config.save();
      await AgentMode.setEnabled(true);
      await seedLibrary(withContent: false);
      await seedSiteSource();
    });
    await pumpApp(tester);

    // 預建聊天頁，手動打開選單才會載入書源清單。
    expect(find.byType(SearchPage, skipOffstage: false), findsOneWidget);
    final explore = find.byType(DiscoveryChat, skipOffstage: false);
    expect(explore, findsOneWidget);
    expect(find.byType(DiscoveryChat), findsNothing);
    expect(find.byType(ExplorePage, skipOffstage: false), findsNothing);
    expect(
      find.descendant(
        of: explore,
        matching: find.byType(TextField, skipOffstage: false),
        skipOffstage: false,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: explore,
        matching: find.byType(SkeletonBox, skipOffstage: false),
        skipOffstage: false,
      ),
      findsNothing,
    );
    expect(TickerMode.valuesOf(tester.element(explore)).enabled, isFalse);

    AppTransitionSwitch transition() =>
        tester.widget<AppTransitionSwitch>(find.byType(AppTransitionSwitch));
    await tester.tap(
      find.descendant(
        of: find.byType(FloatingTabBar),
        matching: find.text('AI'),
      ),
    );
    await tester.pump();
    expect(transition().held, isTrue);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(transition().held, isFalse, reason: '第一次切到 AI 不再停 0.1 秒');
    expect(TickerMode.valuesOf(tester.element(explore)).enabled, isTrue);
    await settle(tester);
    expect(transition().outgoing, isNull);

    await tester.enterText(find.byType(TextField), '還沒送出的草稿');
    FocusManager.instance.primaryFocus?.unfocus();
    await settle(tester);
    for (final tab in ['書架', 'AI']) {
      await tester.tap(
        find.descendant(
          of: find.byType(FloatingTabBar),
          matching: find.text(tab),
        ),
      );
      await settle(tester);
    }
    expect(find.text('還沒送出的草稿'), findsOneWidget);

    await tester.tap(find.byTooltip('更多'));
    await settle(tester);
    await tester.tap(find.text('浏览书源'));
    await settle(tester);
    expect(find.text(kSiteName), findsOneWidget);

    await tearDownApp(tester);
  });
}
