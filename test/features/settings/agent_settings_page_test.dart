import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/features/settings/agent_settings_page.dart';
import 'package:night_reader/shared/theme/app_style.dart';
import 'package:night_reader/shared/theme/custom_app_theme.dart';

void main() {
  Future<void> open(WidgetTester tester, String url) async {
    FlutterSecureStorage.setMockInitialValues({});
    expect((await AgentConfig.load()).engine, SearchEngine.disabled);
    await AgentConfig(
      baseUrl: url,
      model: 'deepseek-flash',
      engine: SearchEngine.bing,
    ).save();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(AppStyle.paper, Brightness.light),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<AgentConfig>(
                builder: (_) => const AgentSettingsPage(),
              ),
            ),
            child: const Text('打开'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('跨站搜索'));
    await tester.pumpAndSettle();
    expect(find.text('Bing（免密钥）'), findsOneWidget);
    await tester.tap(find.text('跨站搜索'));
    await tester.pumpAndSettle();
    expect(find.text('默认'), findsOneWidget);
    expect(find.text('SearXNG'), findsOneWidget);
    expect(find.text('Tavily'), findsOneWidget);
    expect(find.text('关闭'), findsOneWidget);
  }

  testWidgets('跨站搜尋選擇預設後顯示 API 說明，儲存後再開仍選中', (tester) async {
    await open(tester, 'https://api.deepseek.com/v1');
    await tester.tap(find.text('默认'));
    await tester.pumpAndSettle();
    expect(find.text('只使用 API 自带搜索'), findsOneWidget);
    expect((await AgentConfig.load()).engine, SearchEngine.bing);
    await tester.ensureVisible(find.text('保存设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存设置'));
    await tester.pumpAndSettle();
    expect((await AgentConfig.load()).engine, SearchEngine.native);
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('默认'), findsOneWidget);
    expect(find.text('只使用 API 自带搜索'), findsOneWidget);
  });

  testWidgets('聚合閘道可以選擇並儲存 API 自帶搜尋', (tester) async {
    await open(tester, 'https://api.relaycore.cn/v1');
    expect(find.textContaining('支持兼容网关'), findsOneWidget);
    await tester.tap(find.text('默认'));
    await tester.pumpAndSettle();
    expect(find.text('只使用 API 自带搜索'), findsOneWidget);
    await tester.ensureVisible(find.text('保存设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存设置'));
    await tester.pumpAndSettle();
    final config = await AgentConfig.load();
    expect(config.engine, SearchEngine.native);
    expect(config.baseUrl, 'https://api.relaycore.cn/v1');
  });
}
