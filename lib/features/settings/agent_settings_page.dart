import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/theme/app_tokens.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/lists/grouped_list.dart';
import 'package:night_reader/shared/widgets/loading_spinner.dart';
import 'package:night_reader/shared/widgets/popups/app_dialogs.dart';
import 'package:night_reader/shared/widgets/popups/app_notice.dart';
import 'package:night_reader/shared/widgets/popups/discard_changes_scope.dart';
import 'package:night_reader/shared/widgets/skeleton/grouped_list_skeleton.dart';

import 'agent_model_picker.dart';

class AgentSettingsPage extends StatefulWidget {
  const AgentSettingsPage({
    super.key,
    this.createServices,
    this.profileId,
    this.addProfile = false,
  });
  final AgentServices Function(AgentConfig)? createServices;
  final String? profileId;
  final bool addProfile;
  @override
  State<AgentSettingsPage> createState() => _AgentSettingsPageState();
}

class _AgentSettingsPageState extends State<AgentSettingsPage> {
  final _url = TextEditingController(),
      _key = TextEditingController(),
      _name = TextEditingController(),
      _model = TextEditingController(),
      _search = TextEditingController(),
      _searchKey = TextEditingController();

  static const _labels = {
    SearchEngine.native: '默认',
    SearchEngine.disabled: '关闭',
    SearchEngine.bing: 'Bing（免密钥）',
    SearchEngine.searxng: 'SearXNG',
    SearchEngine.tavily: 'Tavily',
  };

  static const _contextPresets = AgentConfig.contextLengthPresets;

  AgentConfig _original = const AgentConfig();
  AgentProfiles _profiles = const AgentProfiles.empty();
  bool get _dirty =>
      _name.text != _original.name ||
      _url.text != _original.baseUrl ||
      _key.text != _original.key ||
      _model.text != _original.model ||
      _engine != _original.engine ||
      _search.text != _original.searchUrl ||
      _searchKey.text != _original.searchKey ||
      _reasoningEffort != _original.reasoningEffort ||
      _contextLengthK != _original.contextLengthK ||
      _showProcessDetails != _original.showProcessDetails;

  var _engine = SearchEngine.disabled;
  var _reasoningEffort = ReasoningEffort.auto;
  int _contextLengthK = AgentConfig.defaultContextLengthK;
  bool _showProcessDetails = false;
  bool _ready = false, _saving = false, _testing = false;
  bool _loadFailed = false;
  bool _obscureKey = true;
  String? _testResult;
  bool _testSuccess = false;
  CancelToken? _testToken;

  @override
  void initState() {
    super.initState();
    for (final c in [_name, _url, _key, _model, _search, _searchKey]) {
      c.addListener(_edited);
    }
    _load();
  }

  Future<void> _load() async {
    try {
      final profiles = await AgentProfiles.load();
      if (!mounted) return;
      final config = widget.addProfile
          ? const AgentConfig()
          : profiles.find(widget.profileId) ??
                (throw const AgentFailure('此 API 已删除，请返回设置页重新选择。'));
      _profiles = profiles;
      _obscureKey = true;
      _original = config;
      _name.text = config.name;
      _url.text = config.baseUrl;
      _key.text = config.key;
      _model.text = config.model;
      _engine = config.engine;
      _search.text = config.searchUrl;
      _searchKey.text = config.searchKey;
      _reasoningEffort = config.reasoningEffort;
      _contextLengthK = config.contextLengthK;
      _showProcessDetails = config.showProcessDetails;
      setState(() {
        _ready = true;
        _loadFailed = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadFailed = true);
      AppNotice.of(context)
          .show(e is AgentFailure ? e.message : '无法读取 API 设置，请重试。');
    }
  }

  AgentConfig? _tested;

  void _edited() => setState(() {
    final tested = _tested;
    if (tested != null &&
        (_url.text.trim() != tested.baseUrl ||
            _key.text.trim() != tested.key ||
            _model.text.trim() != tested.model)) {
      _testToken?.cancel();
      _testToken = null;
      _testing = false;
      _tested = null;
      _testResult = null;
    }
  });

  @override
  void dispose() {
    _testToken?.cancel();
    for (final c in [_name, _url, _key, _model, _search, _searchKey]) {
      c.dispose();
    }
    super.dispose();
  }

  AgentConfig _draftConfig() => _original.copyWith(
    name: _name.text.trim(),
    baseUrl: _url.text.trim(),
    model: _model.text.trim(),
    key: _key.text.trim(),
    engine: _engine,
    searchUrl: _engine == SearchEngine.searxng ? _search.text.trim() : '',
    searchKey: _engine == SearchEngine.tavily ? _searchKey.text.trim() : '',
    reasoningEffort: _reasoningEffort,
    contextLengthK: _contextLengthK,
    showProcessDetails: _showProcessDetails,
  );

  Future<void> _pickModel() async {
    final config = _draftConfig();
    try {
      AgentConfig.endpoint(config.baseUrl);
      final selected = await pickAgentModel(
        context,
        config,
        createServices: widget.createServices,
      );
      if (!mounted ||
          selected == null ||
          _url.text.trim() != config.baseUrl ||
          _key.text.trim() != config.key) {
        return;
      }
      _model.text = selected;
    } on AgentFailure catch (e) {
      if (mounted) AppNotice.of(context).show(e.message);
    }
  }

  Future<void> _pickSearchEngine() async {
    final selected = await showAppActionSheet<SearchEngine>(
      context: context,
      title: '跨站搜索',
      actions: [
        for (final e in _labels.entries)
          AppSheetAction(
            value: e.key,
            label: e.value,
            subtitle: e.key == SearchEngine.native
                ? '只使用 API 自带搜索，支持兼容网关'
                : null,
            selected: e.key == _engine,
          ),
      ],
    );
    if (mounted && selected != null) setState(() => _engine = selected);
  }

  Future<void> _pickReasoningEffort() async {
    final selected = await showAppActionSheet<ReasoningEffort>(
      context: context,
      title: '思考等级',
      message: '控制推理模型的思考深度；普通模型选「自动」即可',
      actions: [
        for (final level in ReasoningEffort.values)
          AppSheetAction(
            value: level,
            label: level.label,
            subtitle: level.description,
            selected: level == _reasoningEffort,
          ),
      ],
    );
    if (mounted && selected != null) {
      setState(() => _reasoningEffort = selected);
    }
  }

  Future<void> _pickContextLength() async {
    final selected = await showAppActionSheet<int>(
      context: context,
      title: '上下文长度',
      message: '按 Token（K）限制每次携带的历史上下文，1K = 1024 tokens，超出时自动裁剪较早对话',
      actions: [
        for (final k in _contextPresets)
          AppSheetAction(
            value: k,
            label: AgentConfig.contextLengthLabel(k),
            selected: k == _contextLengthK,
          ),
        const AppSheetAction(
          value: -1,
          label: '自定义长度（K）…',
          icon: Icons.edit_outlined,
        ),
      ],
    );
    if (!mounted || selected == null) return;
    if (selected == -1) {
      final ctrl = TextEditingController(
        text: _contextLengthK == 0 ? '' : '$_contextLengthK',
      );
      final confirmed = await showAppAlert<bool>(
        context: context,
        title: '自定义上下文长度',
        message: '输入 0–1024（单位 K tokens，0 表示不限）',
        content: Padding(
          padding: const EdgeInsets.only(top: AppSpacing.sm),
          child: TextField(
            controller: ctrl,
            autofocus: true,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              hintText: '例如 32',
              suffixText: 'K',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: const [
          AppAlertAction(label: '取消', value: false),
          AppAlertAction(label: '确定', value: true),
        ],
      );
      final input = confirmed == true ? ctrl.text : null;
      ctrl.dispose();
      if (!mounted || input == null) return;
      final parsed = int.tryParse(input.trim());
      if (parsed == null || parsed < 0 || parsed > 1024) {
        AppNotice.of(context).show('请输入 0 到 1024 之间的整数（单位 K）。');
        return;
      }
      setState(() => _contextLengthK = parsed);
      return;
    }
    setState(() => _contextLengthK = selected);
  }

  Future<void> _testConnection() async {
    if (_testing) return;
    final config = _draftConfig();
    if (!config.configured) {
      AppNotice.of(context).show('请先填写服务地址和模型名称。');
      return;
    }
    final token = CancelToken();
    _tested = config;
    _testToken = token;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final services = (widget.createServices ?? AgentServices.new)(config);
    try {
      AgentConfig.endpoint(config.baseUrl);
      final res = await services.testConnection(token);
      if (!mounted || token.isCancelled) return;
      setState(() {
        _testSuccess = true;
        _testResult = '连接成功 · ${res.latency.inMilliseconds} ms';
      });
    } catch (e) {
      if (!mounted || token.isCancelled) return;
      setState(() {
        _testSuccess = false;
        _testResult = e is AgentFailure ? e.message : '连接测试失败，请检查地址与密钥。';
      });
    } finally {
      services.close();
      if (mounted && identical(_testToken, token)) {
        setState(() {
          _testing = false;
          _testToken = null;
        });
      }
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final config = _draftConfig();
      final saved = await config.save(
        replacing: widget.addProfile ? null : _original,
        add: widget.addProfile,
      );
      if (mounted) Navigator.of(context).pop(saved);
    } catch (e) {
      if (mounted) {
        AppNotice.of(context).show(e is AgentFailure ? e.message : '无法保存设置。');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _openProfile({AgentConfig? profile, bool add = false}) async {
    await Navigator.of(context).push<AgentConfig>(
      MaterialPageRoute(
        builder: (_) => AgentSettingsPage(
          createServices: widget.createServices,
          profileId: profile?.serviceId,
          addProfile: add,
        ),
      ),
    );
    if (mounted) await _load();
  }

  Future<void> _manageProfile(AgentConfig profile) async {
    final action = await showAppActionSheet<String>(
      context: context,
      title: profile.label.isEmpty ? 'API' : profile.label,
      actions: [
        const AppSheetAction(value: 'edit', label: '编辑 API'),
        if (_profiles.primary.serviceId != profile.serviceId)
          const AppSheetAction(value: 'default', label: '设为默认 API'),
        const AppSheetAction(
          value: 'delete',
          label: '删除 API',
          destructive: true,
        ),
      ],
    );
    if (!mounted || action == null) return;
    if (action == 'edit') {
      await _openProfile(profile: profile);
      return;
    }
    if (action == 'delete') {
      final confirmed = await showAppConfirm(
        context: context,
        title: '删除此 API？',
        message: '使用此 API 的会话会保留对话记录，并提示重新选择 API。',
        confirmLabel: '删除',
        irreversible: true,
      );
      if (!confirmed || !mounted) return;
    }
    try {
      if (action == 'default') {
        await AgentProfiles.setDefault(profile.serviceId);
      } else {
        await AgentProfiles.remove(profile.serviceId);
      }
      await _load();
    } catch (_) {
      if (mounted) AppNotice.of(context).show('无法更新 API 列表，请重试。');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_loadFailed) {
      return Scaffold(
        appBar: const GlassNavHeader(title: 'AI 服务'),
        body: Center(
          child: TextButton(
            onPressed: _load,
            child: Text(context.ui('重新读取 API 设置')),
          ),
        ),
      );
    }
    return DiscardChangesScope(
      dirty: _dirty,
      blocked: _saving,
      child: Scaffold(
        extendBodyBehindAppBar: true,
        appBar: const GlassNavHeader(title: 'AI 服务'),
        body: GroupedListView(
          ready: _ready,
          children: [
            if (widget.profileId == null && !widget.addProfile)
              GroupedSection(
                header: '已保存的 API',
                children: [
                  for (var i = 0; i < _profiles.entries.length; i++)
                    GroupedRow(
                      leading: GroupedIconTile(
                        i == 0 ? Icons.star_rounded : Icons.cloud_outlined,
                        tint: i == 0 ? AppTint.azurite : AppTint.moss,
                      ),
                      title: _profiles.entries[i].label.isEmpty
                          ? 'API ${i + 1}'
                          : _profiles.entries[i].label,
                      translateTitle: false,
                      translateSubtitle: false,
                      subtitle: _profiles.entries[i].description,
                      value: i == 0 ? '默认' : null,
                      onTap: _saving || _dirty
                          ? null
                          : () => _manageProfile(_profiles.entries[i]),
                    ),
                  GroupedRow(
                    leading: const GroupedIconTile(
                      Icons.add_rounded,
                      tint: AppTint.azurite,
                    ),
                    title: '添加 API',
                    onTap: _saving || _dirty
                        ? null
                        : () => _openProfile(add: true),
                  ),
                ],
              ),
            GroupedSection(
              header: widget.addProfile
                  ? '添加 API'
                  : widget.profileId != null
                  ? '编辑 API'
                  : '默认 API',
              children: [
                GroupedTextFieldRow(
                  label: 'API 名称',
                  controller: _name,
                  hintText: '例如：个人网关',
                ),
              ],
            ),
            GroupedSection(
              header: 'OpenAI 兼容服务',
              children: [
                GroupedTextFieldRow(
                  label: '服务地址',
                  controller: _url,
                  hintText: 'https://api.openai.com/v1',
                  keyboardType: TextInputType.url,
                  onChanged: (_) {
                    if (_key.text.isNotEmpty) _key.clear();
                  },
                ),
                GroupedTextFieldRow(
                  label: '密钥',
                  controller: _key,
                  hintText: 'sk-...',
                  obscureText: _obscureKey,
                  keyboardType: TextInputType.visiblePassword,
                  suffix: _VisibilitySuffix(
                    obscure: _obscureKey,
                    tooltip: context.ui(_obscureKey ? '显示密钥' : '隐藏密钥'),
                    onTap: () => setState(() => _obscureKey = !_obscureKey),
                  ),
                ),
                GroupedTextFieldRow(
                  label: '模型',
                  controller: _model,
                  hintText: '支持工具调用的模型（如 gpt-4o / deepseek-chat）',
                ),
                GroupedRow(
                  leading: const GroupedIconTile(
                    Icons.list_alt_rounded,
                    tint: AppTint.azurite,
                  ),
                  title: '检测可用模型',
                  onTap: _saving ? null : _pickModel,
                ),
                GroupedRow(
                  leading: const GroupedIconTile(
                    Icons.wifi_tethering_rounded,
                    tint: AppTint.azurite,
                  ),
                  title: _testing ? '正在测试连接…' : '测试模型连接',
                  subtitle: _testResult,
                  showChevron: false,
                  trailing: _testing
                      ? const LoadingSpinner(size: 18, strokeWidth: 2)
                      : _testResult != null
                      ? Icon(
                          _testSuccess
                              ? Icons.check_circle_rounded
                              : Icons.error_outline_rounded,
                          size: 20,
                          color: _testSuccess ? Colors.green : scheme.error,
                        )
                      : null,
                  onTap: _testing ? null : () => unawaited(_testConnection()),
                ),
              ],
            ),
            GroupedSection(
              header: '推理与上下文（参考 Kelivo）',
              children: [
                GroupedRow(
                  leading: const GroupedIconTile(
                    Icons.psychology_alt_outlined,
                    tint: AppTint.aubergine,
                  ),
                  title: '思考等级',
                  subtitle: _reasoningEffort.description,
                  value: _reasoningEffort.label,
                  onTap: _pickReasoningEffort,
                ),
                GroupedRow(
                  leading: const GroupedIconTile(
                    Icons.forum_outlined,
                    tint: AppTint.moss,
                  ),
                  title: '上下文长度',
                  subtitle: '每次请求携带的历史对话 Token 上限',
                  value: AgentConfig.contextLengthLabel(_contextLengthK),
                  onTap: _pickContextLength,
                ),
                GroupedSwitchRow(
                  leading: const GroupedIconTile(
                    Icons.visibility_outlined,
                    tint: AppTint.azurite,
                  ),
                  title: '显示模型思考过程',
                  value: _showProcessDetails,
                  onChanged: (v) => setState(() => _showProcessDetails = v),
                ),
              ],
            ),
            GroupedSection(
              header: '联网找书',
              children: [
                GroupedRow(
                  leading: const GroupedIconTile(
                    Icons.travel_explore_rounded,
                    tint: AppTint.azurite,
                  ),
                  title: '跨站搜索',
                  subtitle: switch (_engine) {
                    SearchEngine.disabled => null,
                    SearchEngine.native => '只使用 API 自带搜索',
                    _ =>
                      _draftConfig().nativeSearch == NativeSearch.none
                          ? null
                          : '官方端点优先用 API 自带联网搜索，失败回退 ${_labels[_engine]}',
                  },
                  value: _labels[_engine],
                  onTap: _pickSearchEngine,
                ),
                if (_engine == SearchEngine.searxng)
                  GroupedTextFieldRow(
                    label: '搜索地址',
                    controller: _search,
                    hintText: 'https://search.example',
                    keyboardType: TextInputType.url,
                  ),
                if (_engine == SearchEngine.tavily)
                  GroupedTextFieldRow(
                    label: '搜索密钥',
                    controller: _searchKey,
                    obscureText: true,
                    keyboardType: TextInputType.visiblePassword,
                  ),
              ],
            ),
            const GroupedSection(
              children: [
                GroupedHelpRow(
                  title: '隐私与数据说明',
                  sections: [
                    (
                      heading: '模型请求',
                      items: [
                        '检测可用模型会使用当前 API 的地址和密钥请求模型列表，不发送对话。可用「测试模型连接」验证基本对话，找书还需要模型支持工具调用。',
                        '发送当前问题与设定上限内的最近历史对话。找书时模型会查看公开网站标题、目录链接结构与图片分组信息，正文与图片校验在手机本地完成。',
                      ],
                    ),
                    (
                      heading: '跨站搜索',
                      items: [
                        '「默认」只把搜索关键词发给当前会话选择的 API。服务需要支持联网搜索并返回来源，自动匹配接口时可能请求两次并产生费用。选择独立引擎时，支持的官方 DeepSeek 和 OpenAI 端点优先用 API 搜索，失败或无结果才转给所选引擎；聚合网关直接用所选引擎。手机直接核对章节，确认后才加入书架。',
                        '搜索结果先在手机上批量过滤。可在「设置 → 网站过滤器」编辑预设和 AI 添加的站点，过滤规则不会发给模型或搜索引擎。',
                        '有两个以上候选站点时，子代理按站点并行核对，最多同时核对 4 站。需要时会分别调用模型，可能增加费用。点选书卡中的站点即可切换目录，无需重新搜索。',
                      ],
                    ),
                    (
                      heading: '本机安全存储',
                      items: [
                        '所有 API 密钥均存储在设备安全存储区，不随备份或云同步上传。修改服务地址会自动清空该 API 的密钥。会话只保存服务识别码和所选模型名称，不保存地址或密钥。',
                      ],
                    ),
                  ],
                ),
              ],
            ),
            _SaveButtonBlock(
              saving: _saving,
              label: context.ui('保存设置'),
              onPressed: _saving ? null : _save,
            ),
          ],
        ),
      ),
    );
  }
}

class _VisibilitySuffix extends StatelessWidget implements GroupedSkeletonItem {
  const _VisibilitySuffix({
    required this.obscure,
    required this.tooltip,
    required this.onTap,
  });

  final bool obscure;
  final String tooltip;
  final VoidCallback onTap;

  @override
  GroupedItemShape skeletonShape(
    BuildContext context, {
    required double width,
  }) => groupedGlyphShape(20);

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: tooltip,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Icon(
          obscure ? Icons.visibility_off_outlined : Icons.visibility_outlined,
          size: 20,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    ),
  );
}

class _SaveButtonBlock extends StatelessWidget implements GroupedSkeletonItem {
  const _SaveButtonBlock({
    required this.saving,
    required this.label,
    required this.onPressed,
  });

  final bool saving;
  final String label;
  final VoidCallback? onPressed;

  @override
  GroupedItemShape skeletonShape(
    BuildContext context, {
    required double width,
  }) => const GroupedItemShape(52 + AppGrouped.sectionGap + AppSpacing.lg);

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppGrouped.margin,
      AppGrouped.sectionGap,
      AppGrouped.margin,
      AppSpacing.lg,
    ),
    child: SizedBox(
      height: 52,
      child: CupertinoButton.filled(
        onPressed: onPressed,
        borderRadius: AppRadius.cardLg,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: saving
            ? const LoadingSpinner(size: 20, strokeWidth: 2)
            : Text(
                label,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
      ),
    ),
  );
}
