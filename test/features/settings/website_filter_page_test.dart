import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/reader_agent/site_blacklist.dart';
import 'package:night_reader/features/settings/website_filter_page.dart';
import 'package:night_reader/shared/theme/app_style.dart';
import 'package:night_reader/shared/theme/custom_app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<void> open(WidgetTester tester, Brightness brightness) async {
    SharedPreferences.setMockInitialValues({});
    SiteBlacklist.resetForTesting();
    tester.view.physicalSize = const Size(430, 920);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(AppStyle.paper, brightness),
        home: const WebsiteFilterPage(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('网站过滤器'), findsOneWidget);
  }

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  testWidgets('添加、编辑、取消和移除均使用确认时的输入', (tester) async {
    await open(tester, Brightness.light);
    await tap(tester, '添加站点');
    await tester.enterText(find.byType(TextField).first, 'www.example.com');
    await tester.enterText(find.byType(TextField).last, '登录');
    await tap(tester, '添加');
    expect(SiteBlacklist.entries.first.reason, '登录');
    await tap(tester, 'example.com');
    await tester.enterText(find.byType(TextField).first, 'books.example');
    await tap(tester, '保存');
    await tap(tester, 'books.example');
    await tester.enterText(find.byType(TextField).first, 'ignore.example');
    await tap(tester, '取消');
    expect(SiteBlacklist.entries.first.host, 'books.example');
    await tester.tap(find.byTooltip('移除').first);
    await tester.pumpAndSettle();
    expect(SiteBlacklist.entries, hasLength(SiteBlacklist.presets.length));
  });

  testWidgets('移除预设、粘贴导入和链接校验', (tester) async {
    await open(tester, Brightness.dark);
    expect(find.text('ac.qq.com'), findsOneWidget);
    await tester.tap(find.byTooltip('移除').first);
    await tester.pumpAndSettle();
    expect(SiteBlacklist.contains(Uri.https('ac.qq.com', '/')), isFalse);
    await tap(tester, '粘贴导入');
    await tester.enterText(find.byType(TextField), 'one.example\ntwo.example');
    await tap(tester, '导入');
    expect(SiteBlacklist.entries.take(2).map((e) => e.host), [
      'one.example',
      'two.example',
    ]);
    await tap(tester, '从链接导入');
    await tester.enterText(
      find.byType(TextField),
      'http://localhost/sites.txt',
    );
    await tap(tester, '导入');
    expect(find.text('请输入指向公开文件的 HTTPS 链接。'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });
}
