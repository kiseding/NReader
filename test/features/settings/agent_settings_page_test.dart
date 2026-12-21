import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/features/settings/agent_settings_page.dart';
import 'package:night_reader/shared/theme/app_style.dart';
import 'package:night_reader/shared/theme/custom_app_theme.dart';

class _Models extends AgentServices {
  _Models(super.config, this.load);
  final Future<List<String>> Function(CancelToken) load;
  @override
  Future<List<String>> listModels(CancelToken token) => load(token);
}

void main() {
  testWidgets('設定損壞時不顯示空表單覆蓋原資料，重新讀取後恢復', (t) async {
    FlutterSecureStorage.setMockInitialValues({AgentConfig.preference: '{'});
    await t.pumpWidget(const MaterialApp(home: AgentSettingsPage()));
    await t.pumpAndSettle();
    expect(find.byType(EditableText), findsNothing);
    expect(
      await const FlutterSecureStorage().read(key: AgentConfig.preference),
      '{',
    );
    FlutterSecureStorage.setMockInitialValues({});
    await const AgentConfig(
      name: 'Restored',
      baseUrl: 'https://main.example',
      model: 'first',
    ).save();
    await t.tap(find.text('重新读取 API 设置'));
    await t.pumpAndSettle();
    expect(
      t.widget<EditableText>(find.byType(EditableText).first).controller.text,
      'Restored',
    );
  });

  testWidgets('新增、編輯、切換預設和刪除 API，換網址清除原密鑰', (t) async {
    FlutterSecureStorage.setMockInitialValues({});
    await const AgentConfig(
      name: 'Primary',
      baseUrl: 'https://main.example',
      model: 'first',
    ).save();
    t.view.physicalSize = const Size(460, 1250);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(AppStyle.paper, Brightness.dark),
        home: const AgentSettingsPage(),
      ),
    );
    await t.pumpAndSettle();
    Future<void> tap(String text) async {
      final target = find.text(text).first;
      await t.ensureVisible(target);
      await t.pumpAndSettle();
      await t.tap(target);
      await t.pumpAndSettle();
    }

    await tap('添加 API');
    final fields = find.byType(EditableText);
    await t.enterText(fields.at(0), 'Backup');
    await t.enterText(fields.at(1), 'https://backup.example');
    await t.enterText(fields.at(2), 'placeholder');
    await t.enterText(fields.at(3), 'second');
    await tap('保存设置');
    final added = (await AgentProfiles.load()).entries.last;
    expect(added.name, 'Backup');
    await tap('Backup');
    await tap('编辑 API');
    await t.enterText(fields.at(1), 'https://next.example');
    expect(t.widget<EditableText>(fields.at(2)).controller.text, isEmpty);
    await tap('保存设置');
    expect((await AgentProfiles.load()).find(added.serviceId), isNull);
    await tap('Backup');
    await tap('设为默认 API');
    expect((await AgentConfig.load()).model, 'second');
    await tap('Backup');
    await tap('删除 API');
    await tap('删除');
    expect((await AgentProfiles.load()).entries.single.name, 'Primary');
    expect(t.widget<EditableText>(fields.first).controller.text, 'Primary');
  });

  Future<void> draft(
    WidgetTester tester,
    AgentServices Function(AgentConfig) create,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(AppStyle.paper, Brightness.light),
        home: AgentSettingsPage(createServices: create),
      ),
    );
    await tester.pumpAndSettle();
    final fields = find.byType(EditableText);
    await tester.enterText(fields.at(0), '测试 API');
    await tester.enterText(fields.at(1), 'https://example.org/v1');
    await tester.enterText(fields.at(2), 'example');
    await tester.pumpAndSettle();
    await tester.tap(find.text('检测可用模型'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('未保存且模型留白時可檢測、搜尋及選取；套用到草稿', (t) async {
    late AgentConfig requested;
    await draft(t, (config) {
      requested = config;
      return _Models(config, (_) async => ['alpha', 'Vendor/Beta']);
    });
    expect(requested.baseUrl, 'https://example.org/v1');
    expect(requested.key, 'example');
    expect(requested.model, isEmpty);
    expect(find.text('alpha'), findsOneWidget);
    await t.enterText(find.byType(TextField).last, 'beta');
    await t.pumpAndSettle();
    expect(find.text('alpha'), findsNothing);
    await t.tap(find.text('Vendor/Beta'));
    await t.pumpAndSettle();
    expect(find.text('Vendor/Beta'), findsOneWidget);
    expect((await AgentConfig.load()).configured, isFalse);
    expect(find.text('测试模型连接'), findsOneWidget);
  });

  testWidgets('列表失敗可刷新、空列表可手動填入', (t) async {
    var calls = 0;
    await draft(
      t,
      (config) => _Models(config, (_) async {
        if (++calls == 1) throw const AgentFailure('HTTP 401');
        return [];
      }),
    );
    expect(find.text('HTTP 401'), findsOneWidget);
    await t.tap(find.byTooltip('刷新模型列表'));
    await t.pumpAndSettle();
    expect(find.textContaining('服务没有列出模型'), findsOneWidget);
    await t.enterText(find.byType(TextField).last, 'my-model');
    await t.pumpAndSettle();
    await t.tap(find.text('使用输入的模型名称'));
    await t.pumpAndSettle();
    expect(find.text('my-model'), findsOneWidget);
  });

  testWidgets('關閉選單取消請求，延遲結果不改草稿', (t) async {
    late CancelToken request;
    final lateReply = Completer<List<String>>();
    await draft(
      t,
      (config) => _Models(config, (token) {
        request = token;
        return lateReply.future;
      }),
    );
    await t.tap(find.byTooltip('取消'));
    await t.pumpAndSettle();
    expect(request.isCancelled, isTrue);
    lateReply.complete(['new']);
    await t.pumpAndSettle();
    expect(find.text('new'), findsNothing);
  });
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
    await tester.dragUntilVisible(
      find.text('跨站搜索'),
      find.text('检测可用模型'),
      const Offset(0, -300),
    );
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
    await tester.dragUntilVisible(
      find.text('跨站搜索'),
      find.text('检测可用模型'),
      const Offset(0, -300),
    );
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
