import 'dart:async';

import 'package:flutter/material.dart';
import 'package:night_reader/core/constant/app_name.dart';
import 'package:night_reader/features/about/about_page.dart';
import 'package:night_reader/features/about/check_update_row.dart';
import 'package:night_reader/features/bookmarks/bookmarks_page.dart';
import 'package:night_reader/features/settings/agent_settings_page.dart';
import 'package:night_reader/features/settings/appearance_settings_page.dart';
import 'package:night_reader/features/settings/backup_sync_page.dart';
import 'package:night_reader/features/settings/reading_settings_page.dart';
import 'package:night_reader/features/settings/tts_settings_page.dart';
import 'package:night_reader/features/source_manager/source_manager_page.dart';
import 'package:night_reader/shared/navigation/app_page_transition.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/lists/grouped_list.dart';

/// 「我的」设置中心：针对手机单手操作优化的分组卡片排版。
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  void _push(BuildContext context, Widget page) {
    Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  }

  bool _impliesBack(BuildContext context) {
    ModalRoute.canPopOf(context);
    return pageRouteOf(context)?.impliesAppBarDismissal ?? false;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: GlassNavHeader(
        title: '我的',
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
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.auto_awesome_outlined,
                  tint: AppTint.aubergine,
                ),
                title: 'AI 服务',
                subtitle: '模型配置、思考等级、上下文与联网搜索',
                onTap: () => _push(context, const AgentSettingsPage()),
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
              const CheckUpdateRow(),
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
