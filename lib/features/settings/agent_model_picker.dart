import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/theme/app_tokens.dart';
import 'package:night_reader/shared/widgets/loading_spinner.dart';
import 'package:night_reader/shared/widgets/popups/popup_routes.dart';

/// Null cancels; the empty string resets a conversation to the default.
Future<String?> pickAgentModel(
  BuildContext context,
  AgentConfig config, {
  String? sessionModel,
  AgentServices Function(AgentConfig)? createServices,
}) {
  FocusScope.of(context).unfocus();
  final origin = PopupOrigin.of(context);
  return pushAppSheet<String>(
    origin: origin,
    isScrollControlled: true,
    useSafeArea: true,
    shape: const RoundedRectangleBorder(borderRadius: AppRadius.topSheetXl),
    builder: (_) => origin.wrap(
      _ModelPicker(
        config: config,
        sessionModel: sessionModel,
        createServices: createServices ?? AgentServices.new,
      ),
    ),
  );
}

class _ModelPicker extends StatefulWidget {
  const _ModelPicker({
    required this.config,
    required this.sessionModel,
    required this.createServices,
  });
  final AgentConfig config;
  final String? sessionModel;
  final AgentServices Function(AgentConfig) createServices;

  @override
  State<_ModelPicker> createState() => _ModelPickerState();
}

class _ModelPickerState extends State<_ModelPicker> {
  final _token = CancelToken();
  List<String> _models = const [];
  String? _error;
  bool _loading = true;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _token.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final services = widget.createServices(widget.config);
    try {
      final models = await services.listModels(_token);
      if (!mounted) return;
      _models = models;
      _error = models.isEmpty ? '服务没有列出模型，可手动输入名称。' : null;
    } catch (e) {
      _error = e is AgentFailure ? e.message : '无法获取模型列表，请重试或手动输入。';
    } finally {
      services.close();
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.sessionModel != null;
    final current = widget.sessionModel ?? widget.config.model;
    final scheme = Theme.of(context).colorScheme;
    final query = _query.toLowerCase();
    final models = _models
        .where((m) => m.toLowerCase().contains(query))
        .toList();
    final manual =
        !models.contains(_query) && widget.config.acceptsModelId(_query);
    void select(String value) => Navigator.of(context).pop(value);
    return SafeArea(
      top: false,
      child: FractionallySizedBox(
        heightFactor: .72,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 8, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      context.ui(session ? '切换当前会话模型' : '选择默认模型'),
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  if (_loading)
                    const Padding(
                      padding: EdgeInsets.all(12),
                      child: LoadingSpinner(size: 18, strokeWidth: 2),
                    )
                  else
                    IconButton(
                      tooltip: context.ui('刷新模型列表'),
                      icon: const Icon(Icons.refresh_rounded),
                      onPressed: () {
                        setState(() {
                          _models = const [];
                          _loading = true;
                          _error = null;
                        });
                        _load();
                      },
                    ),
                  IconButton(
                    tooltip: context.ui('取消'),
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: TextField(
                autocorrect: false,
                enableSuggestions: false,
                onChanged: (value) => setState(() => _query = value.trim()),
                decoration: InputDecoration(
                  hintText: context.ui('搜索或输入模型名称'),
                  prefixIcon: const Icon(Icons.search_rounded, size: 20),
                  isDense: true,
                  filled: true,
                  fillColor: AppChrome.of(context).groupedBackground,
                  border: const OutlineInputBorder(
                    borderRadius: AppRadius.cardLg,
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            Expanded(
              child: CustomScrollView(
                slivers: [
                  if (session)
                    SliverToBoxAdapter(
                      child: ListTile(
                        title: Text(context.ui('跟随默认模型')),
                        subtitle: Text(widget.config.model),
                        trailing: current.isEmpty
                            ? Icon(Icons.check_rounded, color: scheme.primary)
                            : null,
                        onTap: () => select(''),
                      ),
                    ),
                  if (_error != null)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                          context.ui(_error!),
                          style: TextStyle(color: scheme.onSurfaceVariant),
                        ),
                      ),
                    ),
                  if (manual)
                    SliverToBoxAdapter(
                      child: ListTile(
                        title: Text(context.ui('使用输入的模型名称')),
                        subtitle: Text(
                          _query,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: const Icon(Icons.edit_outlined),
                        onTap: () => select(_query),
                      ),
                    ),
                  SliverList.builder(
                    itemCount: models.length,
                    itemBuilder: (context, i) {
                      final id = models[i];
                      return ListTile(
                        title: Text(id),
                        selected: current == id,
                        trailing: current == id
                            ? const Icon(Icons.check_rounded)
                            : null,
                        onTap: () => select(id),
                      );
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
