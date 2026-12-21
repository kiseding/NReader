import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/platform/app_file_selection_service.dart';
import 'package:night_reader/core/reader_agent/site_blacklist.dart';
import 'package:night_reader/shared/share_json_file.dart';
import 'package:night_reader/shared/theme/app_tokens.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/lists/grouped_list.dart';
import 'package:night_reader/shared/widgets/popups/app_dialogs.dart';
import 'package:night_reader/shared/widgets/popups/app_notice.dart';
import 'package:night_reader/shared/widgets/skeleton/grouped_list_skeleton.dart';

class WebsiteFilterPage extends StatefulWidget {
  const WebsiteFilterPage({super.key});

  @override
  State<WebsiteFilterPage> createState() => _WebsiteFilterPageState();
}

class _WebsiteFilterPageState extends State<WebsiteFilterPage> {
  var _entries = const <SiteBlacklistEntry>[];
  var _loading = true;
  CancelToken? _download;

  @override
  void dispose() {
    _download?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      await SiteBlacklist.load();
    } catch (_) {
      if (mounted) AppNotice.of(context).show('无法读取网站过滤器设置。');
    }
    if (!mounted) return;
    setState(() {
      _entries = SiteBlacklist.entries;
      _loading = false;
    });
  }

  Future<void> _apply(Future<void> Function() operation) async {
    try {
      await operation();
      if (mounted) setState(() => _entries = SiteBlacklist.entries);
    } catch (error) {
      if (mounted && !(error is DioException && CancelToken.isCancel(error))) {
        AppNotice.of(context).show(
          error is FormatException && error.message.isNotEmpty
              ? error.message
              : '操作失败，请检查文件、链接或存储权限。',
        );
      }
    }
  }

  Future<void> _edit([SiteBlacklistEntry? entry]) async {
    final result = await showStatefulAppAlert<({String host, String reason})>(
      context: context,
      fieldTexts: [entry?.host ?? '', entry?.reason ?? ''],
      builder: (context, _, fields) => AppAlert<bool>(
        title: entry == null ? '添加站点' : '编辑站点',
        message: '填写域名或 HTTPS 网址。该站点及其子域名会从搜索候选中移除。',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: fields[0],
              autofocus: true,
              autocorrect: false,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                labelText: context.ui('域名'),
                hintText: 'example.com',
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            TextField(
              controller: fields[1],
              maxLength: SiteBlacklist.maxReasonLength,
              decoration: InputDecoration(
                labelText: context.ui('原因（可选）'),
                hintText: context.ui('付费阅读或需要登录'),
              ),
            ),
          ],
        ),
        actions: [
          const AppAlertAction(label: '取消', value: false),
          AppAlertAction(label: entry == null ? '添加' : '保存', value: true),
        ],
        onAction: (ok) => Navigator.of(context)
            .pop(ok ? (host: fields[0].text, reason: fields[1].text) : null),
      ),
    );
    if (!mounted || result == null) return;
    await _apply(
      () => SiteBlacklist.edit(
        result.host,
        reason: result.reason,
        previous: entry?.host,
      ),
    );
  }

  Future<void> _add() => _edit();

  void _imported(int count) {
    if (mounted) {
      AppNotice.of(context)
          .show(count == 0 ? '这些站点已在过滤器中。' : '已导入 $count 个新站点。');
    }
  }

  Future<void> _importFile() => _apply(() async {
    final path = await AppFileSelectionService.instance.pickWebsiteFilterPath();
    if (!mounted || path == null) return;
    _imported(await SiteBlacklist.importFile(path));
  });

  Future<void> _import({required bool link}) async {
    final text = await showStatefulAppAlert<String>(
      context: context,
      fieldTexts: const [''],
      builder: (context, _, fields) => AppAlert<bool>(
        title: link ? '从链接导入' : '粘贴过滤规则',
        message: link
            ? '填写公开 HTTPS 文件链接。导入时不会上传现有过滤规则。'
            : '支持 JSON 或每行一个域名，忽略以 # 开头的行。',
        content: TextField(
          controller: fields.single,
          autofocus: true,
          autocorrect: false,
          keyboardType: link ? TextInputType.url : TextInputType.multiline,
          minLines: link ? 1 : 4,
          maxLines: link ? 1 : 8,
          decoration: InputDecoration(
            hintText: link
                ? 'https://example.com/sites.json'
                : 'example.com\npaid.example.org',
          ),
        ),
        actions: const [
          AppAlertAction(label: '取消', value: false),
          AppAlertAction(label: '导入', value: true),
        ],
        onAction: (ok) =>
            Navigator.of(context).pop(ok ? fields.single.text : null),
      ),
    );
    if (!mounted || text == null || text.trim().isEmpty) return;
    await _apply(() async {
      if (!link) {
        _imported(await SiteBlacklist.importText(text));
        return;
      }
      final token = CancelToken();
      setState(() => _download = token);
      try {
        _imported(await SiteBlacklist.importUrl(text, token));
      } finally {
        if (mounted) setState(() => _download = null);
      }
    });
  }

  Future<void> _remove(SiteBlacklistEntry entry) async {
    await _apply(() => SiteBlacklist.remove(entry.host));
  }

  Future<void> _export() async {
    await _apply(
      () => shareJsonFile(
        SiteBlacklist.exportJson(),
        fileName: 'nreader-website-filter.json',
        fallbackName: 'sites',
        what: '网站过滤器',
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    extendBodyBehindAppBar: true,
    appBar: const GlassNavHeader(title: '网站过滤器'),
    body: GroupedListView(
      ready: !_loading,
      children: [
        const GroupedSection(
          children: [
            GroupedHelpRow(
              title: '搜索过滤',
              sections: [
                (
                  heading: '作用',
                  items: [
                    '网站过滤器会在本机批量过滤搜索结果，向 AI 返回去重后的候选域名。预设含腾讯动漫、哔哩哔哩漫画、知乎、百度贴吧等，点站点可编辑，点垃圾桶可移除。',
                    'AI 核对时可追加发现付费墙、试读或登录限制的站点。移除后会记住你的选择，避免 AI 再次添加。',
                    '跨站搜索会排除过滤器中的域名及其子域名。已有书源和阅读记录不变。规则只保存在本机，最多 500 条。导入会合并去重，保留已有备注。',
                    '文件或链接支持 UTF-8 文本和 JSON，最大 2 MB。导出文件包含域名、原因和来源，分享前请检查备注。',
                  ],
                ),
              ],
            ),
          ],
        ),
        GroupedSection(
          children: [
            GroupedRow(
              leading: const GroupedIconTile(Icons.add_circle_outline_rounded),
              title: '添加站点',
              subtitle: '手动输入域名或网址',
              onTap: _add,
            ),
            GroupedRow(
              leading: const GroupedIconTile(Icons.file_upload_outlined),
              title: '从文件导入',
              subtitle: 'JSON 或每行一个域名',
              onTap: _importFile,
            ),
            GroupedRow(
              leading: const GroupedIconTile(Icons.link_rounded),
              title: _download == null ? '从链接导入' : '取消导入',
              subtitle: '读取公开 HTTPS 文件',
              onTap: _download == null
                  ? () => _import(link: true)
                  : () => _download?.cancel(),
            ),
            GroupedRow(
              leading: const GroupedIconTile(Icons.content_paste_rounded),
              title: '粘贴导入',
              subtitle: '直接粘贴域名列表或 JSON',
              onTap: () => _import(link: false),
            ),
            GroupedRow(
              leading: const GroupedIconTile(Icons.ios_share_rounded),
              title: '导出为文件',
              subtitle: '通过系统分享 JSON 文件',
              enabled: _entries.isNotEmpty,
              onTap: _entries.isEmpty ? null : _export,
            ),
          ],
        ),
        GroupedSection(
          children: [
            GroupedRow(title: '已过滤 ${_entries.length} 个站点', heading: true),
            if (_entries.isEmpty)
              const GroupedRow(
                title: '暂无站点',
                subtitle: '当前没有设置过滤规则。',
                showChevron: false,
              ),
            for (final entry in _entries)
              GroupedRow(
                key: ValueKey(entry.host),
                title: entry.host,
                subtitle: [
                  context.ui(switch (entry.source) {
                    'preset' => '预设',
                    'ai' => 'AI 添加',
                    'import' => '导入',
                    _ => '手动添加',
                  }),
                  if (entry.reason.isNotEmpty) entry.reason,
                ].join(' · '),
                translateTitle: false,
                translateSubtitle: false,
                trailing: _RemoveButton(() => unawaited(_remove(entry))),
                showChevron: false,
                onTap: () => unawaited(_edit(entry)),
              ),
          ],
        ),
      ],
    ),
  );
}

class _RemoveButton extends StatelessWidget implements GroupedSkeletonItem {
  const _RemoveButton(this.onPressed);
  final VoidCallback onPressed;

  @override
  GroupedItemShape skeletonShape(
    BuildContext context, {
    required double width,
  }) => groupedPartShape(
    const SizedBox.square(
      dimension: 44,
      child: Icon(Icons.delete_outline_rounded, size: 22),
    ),
    context,
  );

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 44,
    child: IconButton(
      tooltip: context.ui('移除'),
      icon: const Icon(Icons.delete_outline_rounded, size: 22),
      onPressed: onPressed,
    ),
  );
}
