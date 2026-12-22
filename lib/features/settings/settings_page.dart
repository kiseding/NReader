import 'dart:async';

import 'package:flutter/material.dart';
import 'package:night_reader/core/constant/app_name.dart';
import 'package:night_reader/core/reader_agent/agent_mode.dart';
import 'package:night_reader/core/network/image_proxy.dart';
import 'package:night_reader/features/about/about_page.dart';
import 'package:night_reader/features/bookmarks/bookmarks_page.dart';
import 'package:night_reader/features/settings/agent_settings_page.dart';
import 'package:night_reader/features/settings/appearance_settings_page.dart';
import 'package:night_reader/features/settings/backup_sync_page.dart';
import 'package:night_reader/features/settings/reading_settings_page.dart';
import 'package:night_reader/features/settings/tts_settings_page.dart';
import 'package:night_reader/features/settings/website_filter_page.dart';
import 'package:night_reader/features/source_manager/source_manager_page.dart';
import 'package:night_reader/shared/navigation/app_page_transition.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/glass/glass_menu.dart';
import 'package:night_reader/shared/widgets/lists/grouped_list.dart';
import 'package:night_reader/shared/widgets/popups/app_dialogs.dart';

/// 「设置」中心：针对手机单手操作优化的分组卡片排版。
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  void _push(BuildContext context, Widget page) {
    Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  }

  bool _impliesBack(BuildContext context) {
    ModalRoute.canPopOf(context);
    return pageRouteOf(context)?.impliesAppBarDismissal ?? false;
  }

  Future<void> _pickImageProxy(BuildContext rowContext) async {
    final picked = await showGlassMenu<ImageProxyMode>(
      context: rowContext,
      anchor: globalRectOf(rowContext),
      entries: [
        for (final mode in ImageProxyMode.values)
          GlassMenuItem(
            value: mode,
            label: mode.label,
            checked: mode == ImageProxyService.mode,
          ),
      ],
    );
    if (picked == null) return;
    if (picked == ImageProxyMode.custom) {
      if (!rowContext.mounted) return;
      final controller = TextEditingController(
        text: ImageProxyService.customUrl,
      );
      final saved = await showAppAlert<bool>(
        context: rowContext,
        title: '自定义图片加速代理',
        message: '支持 {url} 与 {ref} 占位符，或直接填写前缀（如 https://example.workers.dev/img?url=）',
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: 'https://your-worker.workers.dev/img?url={url}&ref={ref}',
          ),
        ),
        actions: const [
          AppAlertAction(label: '取消', value: false),
          AppAlertAction(label: '保存', value: true),
        ],
      );
      final entered = controller.text;
      controller.dispose();
      if (saved != true) return;
      await ImageProxyService.setCustomUrl(entered);
    }
    await ImageProxyService.setMode(picked);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: GlassNavHeader(
        title: '设置',
        automaticallyImplyLeading: _impliesBack(context),
      ),
      body: GroupedListView(
        children: [
          GroupedSection(
            header: '阅读体验',
            children: [
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.tune_rounded,
                  tint: AppTint.cinnabar,
                ),
                title: '阅读偏好',
                subtitle: '排版间距、点击区域、翻页与繁简设置',
                onTap: () => _push(context, const ReadingSettingsPage()),
              ),
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.palette_outlined,
                  tint: AppTint.aubergine,
                ),
                title: '外观与主题',
                subtitle: '深浅模式、界面风格、字体与显示语言',
                onTap: () => _push(context, const AppearanceSettingsPage()),
              ),
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.volume_up_rounded,
                  tint: AppTint.moss,
                ),
                title: '朗读与语音',
                subtitle: '语音引擎、语速音调与后台听书',
                onTap: () => _push(context, const TtsSettingsPage()),
              ),
              ValueListenableBuilder<ImageProxyMode>(
                valueListenable: ImageProxyService.modeListenable,
                builder: (rowContext, _, _) => GroupedRow(
                  leading: const GroupedIconTile(
                    Icons.bolt_rounded,
                    tint: AppTint.azurite,
                  ),
                  title: '图片加速',
                  subtitle: '漫画与封面加速，遇防盗链自动回退直连',
                  value: ImageProxyService.displaySummary,
                  showChevron: false,
                  onTap: () => _pickImageProxy(rowContext),
                ),
              ),
            ],
          ),
          GroupedSection(
            header: '书库与智能',
            children: [
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.bookmarks_outlined,
                  tint: AppTint.gold,
                ),
                title: '阅读记录',
                subtitle: '阅读时长统计、书签与划线标注',
                onTap: () => unawaited(BookmarksPage.open(context)),
              ),
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.source_outlined,
                  tint: AppTint.azurite,
                ),
                title: '书源管理',
                subtitle: '导入、校验与管理在线书源规则',
                onTap: () => _push(context, const SourceManagerPage()),
              ),
              ListenableBuilder(
                listenable: Listenable.merge([
                  AgentMode.available,
                  AgentMode.enabled,
                ]),
                builder: (context, _) {
                  final available = AgentMode.available.value;
                  final value = AgentMode.enabled.value;
                  void toggle(bool next) =>
                      unawaited(AgentMode.setEnabled(next));
                  return GroupedRow(
                    leading: const GroupedIconTile(
                      Icons.view_week_outlined,
                      tint: AppTint.tea,
                    ),
                    title: 'AI 模式',
                    subtitle: '在底部导航栏显示 AI 分页',
                    enabled: available,
                    showChevron: false,
                    onTap: available
                        ? () => GroupedSwitch.toggle(value, toggle)
                        : null,
                    trailing: GroupedSwitch(
                      value: value,
                      onChanged: available ? toggle : null,
                    ),
                  );
                },
              ),
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.auto_awesome_outlined,
                  tint: AppTint.aubergine,
                ),
                title: 'AI 服务',
                subtitle: '模型配置、思考等级、上下文与联网搜索',
                onTap: () => _push(context, const AgentSettingsPage()),
              ),
              GroupedRow(
                leading: const GroupedIconTile(Icons.filter_alt_outlined),
                title: '网站过滤器',
                subtitle: '自动过滤搜索结果，管理预设和 AI 添加的站点',
                onTap: () => _push(context, const WebsiteFilterPage()),
              ),
            ],
          ),
          GroupedSection(
            header: '数据与关于',
            children: [
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.cloud_sync_outlined,
                  tint: AppTint.tea,
                ),
                title: '备份与同步',
                subtitle: '云端账号同步、WebDAV 与本地备份恢复',
                onTap: () => _push(context, const BackupSyncPage()),
              ),
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.info_outline_rounded,
                  tint: AppTint.ink,
                ),
                title: '关于 $kAppDisplayName',
                subtitle: '版本信息、权限、下载队列与日志',
                onTap: () => _push(context, const AboutPage()),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
