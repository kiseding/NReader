import 'package:flutter/material.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/lists/grouped_list.dart';
import 'package:night_reader/shared/widgets/popups/app_dialogs.dart';
import 'package:night_reader/shared/widgets/popups/app_notice.dart';
import 'package:night_reader/shared/widgets/popups/discard_changes_scope.dart';

class AgentSettingsPage extends StatefulWidget {
  const AgentSettingsPage({super.key});
  @override
  State<AgentSettingsPage> createState() => _AgentSettingsPageState();
}

class _AgentSettingsPageState extends State<AgentSettingsPage> {
  final _url = TextEditingController(),
      _key = TextEditingController(),
      _model = TextEditingController(),
      _search = TextEditingController(),
      _searchKey = TextEditingController();
  static const _labels = {
    SearchEngine.disabled: '關閉',
    SearchEngine.bing: 'Bing（免金鑰）',
    SearchEngine.searxng: 'SearXNG',
    SearchEngine.tavily: 'Tavily',
  };
  AgentConfig _original = const AgentConfig();
  bool get _dirty =>
      _url.text != _original.baseUrl ||
      _key.text != _original.key ||
      _model.text != _original.model ||
      _engine != _original.engine ||
      _search.text != _original.searchUrl ||
      _searchKey.text != _original.searchKey;
  var _engine = SearchEngine.disabled;
  bool _ready = false, _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final config = await AgentConfig.load();
      if (!mounted) return;
      _original = config;
      _url.text = config.baseUrl;
      _key.text = config.key;
      _model.text = config.model;
      _engine = config.engine;
      _search.text = config.searchUrl;
      _searchKey.text = config.searchKey;
    } catch (_) {
      if (mounted) AppNotice.of(context).show('無法讀取設定，請重新填寫。');
    }
    if (mounted) {
      for (final c in [_url, _key, _model, _search, _searchKey]) {
        c.addListener(_edited);
      }
      setState(() => _ready = true);
    }
  }

  void _edited() => setState(() {});

  @override
  void dispose() {
    for (final c in [_url, _key, _model, _search, _searchKey]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _pick() async {
    final selected = await showAppActionSheet<SearchEngine>(
      context: context,
      title: '跨站搜尋',
      actions: [
        for (final e in _labels.entries)
          AppSheetAction(
            value: e.key,
            label: e.value,
            selected: e.key == _engine,
          ),
      ],
    );
    if (mounted && selected != null) setState(() => _engine = selected);
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final config = AgentConfig(
        baseUrl: _url.text.trim(),
        model: _model.text.trim(),
        key: _key.text.trim(),
        engine: _engine,
        searchUrl: _engine == SearchEngine.searxng ? _search.text.trim() : '',
        searchKey: _engine == SearchEngine.tavily ? _searchKey.text.trim() : '',
      );
      if (!config.configured &&
          (config.key.isNotEmpty ||
              config.baseUrl.isNotEmpty ||
              config.model.isNotEmpty)) {
        throw const AgentFailure('請填寫服務網址和模型名稱。');
      }
      await config.save();
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        AppNotice.of(context).show(e is AgentFailure ? e.message : '無法儲存設定。');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => DiscardChangesScope(
    dirty: _dirty,
    blocked: _saving,
    child: Scaffold(
      extendBodyBehindAppBar: true,
      appBar: const GlassNavHeader(title: 'AI 服務'),
      body: GroupedListView(
        ready: _ready,
        children: [
          GroupedSection(
            header: 'OpenAI 相容服務',
            children: [
              GroupedTextFieldRow(
                label: '服務網址',
                controller: _url,
                hintText: 'https://api.openai.com/v1',
                keyboardType: TextInputType.url,
                onChanged: (_) {
                  if (_key.text.isNotEmpty) _key.clear();
                },
              ),
              GroupedTextFieldRow(
                label: '金鑰',
                controller: _key,
                obscureText: true,
                keyboardType: TextInputType.visiblePassword,
              ),
              GroupedTextFieldRow(
                label: '模型',
                controller: _model,
                hintText: '支援工具呼叫的模型',
              ),
            ],
          ),
          GroupedSection(
            children: [
              GroupedRow(title: '跨站搜尋', value: _labels[_engine], onTap: _pick),
              if (_engine == SearchEngine.searxng)
                GroupedTextFieldRow(
                  label: '搜尋網址',
                  controller: _search,
                  hintText: 'https://search.example',
                  keyboardType: TextInputType.url,
                ),
              if (_engine == SearchEngine.tavily)
                GroupedTextFieldRow(
                  label: '搜尋金鑰',
                  controller: _searchKey,
                  obscureText: true,
                  keyboardType: TextInputType.visiblePassword,
                ),
            ],
          ),
          const GroupedSection(
            children: [
              GroupedHelpRow(
                title: '會送出什麼',
                sections: [
                  (
                    heading: '模型',
                    items: [
                      '目前問題與最近六輪對話。找書時模型可多次查看公開網站的主機名、標題、章名、導覽標籤、文字長度、段落數、圖片張數、排序方式與圖注中的候選頁碼。對模型編排的目錄，主動換源或檢查更新時會傳送該書的書名、作者、類別及指定章號。搜尋與模型呼叫可能另計費。',
                    ],
                  ),
                  (
                    heading: '跨站搜尋',
                    items: [
                      '將搜尋關鍵字送給指定搜尋服務。手機會直接連線檢查公開章節，不把正文或圖片送給模型。',
                      '開啟後，入架和修復自動生成的書源時，模型可查看公開站名、搜尋欄位、網頁結構與作品標題。手機驗證兩部作品後啟用書源。可能另計費；關閉跨站搜尋可停止新的生成與修復。',
                    ],
                  ),
                  (
                    heading: '本機設定',
                    items: ['金鑰存入裝置安全儲存區，不隨 Nreader 備份或同步。變更服務網址會清空金鑰。'],
                  ),
                ],
              ),
            ],
          ),
          GroupedSection(
            children: [
              GroupedRow(
                title: '儲存',
                accent: true,
                showChevron: false,
                onTap: _saving ? null : _save,
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
