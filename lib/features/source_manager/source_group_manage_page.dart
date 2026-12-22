import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:night_reader/core/exception/user_error.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/widgets/app_state_view.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/glass/glass_menu.dart';
import 'package:night_reader/shared/widgets/lists/grouped_list.dart';
import 'package:night_reader/shared/widgets/lists/swipe_actions.dart';
import 'package:night_reader/shared/widgets/popups/app_dialogs.dart';
import 'package:night_reader/shared/widgets/popups/app_notice.dart';
import 'package:night_reader/shared/widgets/skeleton/grouped_list_skeleton.dart';

import 'source_manager_provider.dart';
import 'widgets/source_group_dialogs.dart';

class SourceGroupManagePage extends StatelessWidget {
  const SourceGroupManagePage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: GlassNavHeader(
        title: '书源分组管理',
        actions: [
          Consumer<SourceManagerProvider>(
            builder: (context, provider, _) => GlassIconButton(
              icon: Icons.add_rounded,
              tooltip: '新增分組',
              onPressed: provider.isMutationBusy
                  ? null
                  : () => _showEditDialog(context),
            ),
          ),
        ],
      ),
      body: Consumer<SourceManagerProvider>(
        builder: (context, provider, child) {
          final groups = provider.userGroups;
          final allSources = provider.allSources;
          final mutationEnabled = !provider.isMutationBusy;

          if (groups.isEmpty) {
            return Padding(
              padding: EdgeInsets.only(top: MediaQuery.paddingOf(context).top),
              child: AppStateView(
                icon: Icons.folder_outlined,
                title: '尚未建立自定义分组',
                description: allSources.isEmpty
                    ? '先导入或由 AI 生成书源后，即可按类别整理分组。'
                    : '当前共有 ${allSources.length} 个未分组书源，点击下方按钮新建分组。',
                primaryAction: AppStateAction(
                  label: '新增分组',
                  icon: Icons.add_rounded,
                  onPressed: mutationEnabled
                      ? () => _showEditDialog(context)
                      : null,
                ),
              ),
            );
          }

          final groupedUrls = <String>{};
          final stats = <String, ({int total, int enabled})>{};
          final byUrl = {for (final s in allSources) s.bookSourceUrl: s};
          for (final group in groups) {
            final urls = provider.sourceUrlsInGroup(group);
            groupedUrls.addAll(urls);
            var enabledCount = 0;
            for (final url in urls) {
              if (byUrl[url]?.enabled == true) enabledCount++;
            }
            stats[group] = (total: urls.length, enabled: enabledCount);
          }
          final ungroupedSources = allSources
              .where((s) => !groupedUrls.contains(s.bookSourceUrl))
              .toList();

          return SwipeActionsGroup(
            child: GroupedListView(
              children: [
                AppStatCard(
                  items: [
                    AppStatItem(
                      label: '自定义分组',
                      value: '${groups.length}',
                      tint: AppTint.gold,
                    ),
                    AppStatItem(
                      label: '已分组书源',
                      value: '${groupedUrls.length}',
                      tint: AppTint.azurite,
                    ),
                    AppStatItem(
                      label: '未分组书源',
                      value: '${ungroupedSources.length}',
                    ),
                  ],
                ),
                GroupedSection(
                  header: '自定义分组（${groups.length}）',
                  children: [
                    for (final group in groups)
                      SwipeActions(
                        key: ValueKey(group),
                        enabled: mutationEnabled,
                        leading: [
                          SwipeAction(
                            label: '分享',
                            icon: Icons.share_outlined,
                            color: AppTint.azurite.color,
                            onPressed: () =>
                                _shareGroup(context, provider, group),
                          ),
                        ],
                        trailing: [
                          SwipeAction(
                            label: '重命名',
                            icon: Icons.edit_outlined,
                            color: AppTint.tea.color,
                            onPressed: () =>
                                _showEditDialog(context, oldName: group),
                          ),
                          SwipeAction(
                            label: '删除',
                            icon: Icons.delete_outline_rounded,
                            color: AppTint.rust.color,
                            destructive: true,
                            onPressed: () =>
                                _confirmDelete(context, provider, group),
                          ),
                        ],
                        child: _GroupRow(
                          group: group,
                          totalCount: stats[group]?.total ?? 0,
                          enabledCount: stats[group]?.enabled ?? 0,
                          enabled: mutationEnabled,
                          onTap: () =>
                              _manageGroupMembers(context, provider, group),
                          onMenu: (anchorContext) =>
                              _showGroupMenu(anchorContext, provider, group),
                        ),
                      ),
                  ],
                ),
                if (ungroupedSources.isNotEmpty)
                  GroupedSection(
                    header: '未分组书源',
                    children: [
                      GroupedRow(
                        translateTitle: false,
                        title: '未分组书源',
                        subtitle:
                            '共 ${ungroupedSources.length} 个书源尚未归类，点击快速新建分组',
                        leading: const GroupedIconTile(
                          Icons.folder_off_outlined,
                          tint: AppTint.tea,
                        ),
                        value: '${ungroupedSources.length}',
                        enabled: mutationEnabled,
                        onTap: () => _showEditDialog(
                          context,
                          candidateSources: ungroupedSources,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _manageGroupMembers(
    BuildContext context,
    SourceManagerProvider provider,
    String group,
  ) async {
    final before = provider.sourceUrlsInGroup(group);
    final picked = await showSourceGroupMemberPicker(
      context,
      actionLabel: '管理成员',
      group: group,
      sources: provider.allSources,
      selectedUrls: before,
      allowEmpty: true,
    );
    if (picked == null || !context.mounted) return;
    final toAdd = picked.difference(before);
    final toRemove = before.difference(picked);
    if (toAdd.isEmpty && toRemove.isEmpty) return;
    try {
      if (toAdd.isNotEmpty) {
        await provider.selectionAddToGroups(toAdd, group);
      }
      if (toRemove.isNotEmpty) {
        await provider.selectionRemoveFromGroups(toRemove, group);
      }
      if (context.mounted) {
        AppNotice.of(context).show(
          picked.isEmpty
              ? '已清空分组「$group」'
              : '已更新分组「$group」（共 ${picked.length} 个书源）',
        );
      }
    } catch (error) {
      if (context.mounted) {
        AppNotice.of(context).show(failureMessage('更新分组成员', error));
      }
    }
  }

  Future<void> _showGroupMenu(
    BuildContext anchorContext,
    SourceManagerProvider provider,
    String group,
  ) async {
    final action = await showGlassMenu<String>(
      context: anchorContext,
      anchor: globalRectOf(anchorContext),
      entries: const [
        GlassMenuItem(
          value: 'members',
          label: '管理分组成员',
          icon: Icons.checklist_rounded,
        ),
        GlassMenuItem(
          value: 'share',
          label: '分享此分组书源',
          icon: Icons.share_outlined,
        ),
        GlassMenuItem(
          value: 'rename',
          label: '重命名分组',
          icon: Icons.edit_outlined,
        ),
        GlassMenuDivider(),
        GlassMenuItem(
          value: 'delete',
          label: '删除分组',
          icon: Icons.delete_outline_rounded,
          destructive: true,
        ),
      ],
    );
    if (action == null || !anchorContext.mounted) return;
    switch (action) {
      case 'members':
        await _manageGroupMembers(anchorContext, provider, group);
      case 'share':
        _shareGroup(anchorContext, provider, group);
      case 'rename':
        await _showEditDialog(anchorContext, oldName: group);
      case 'delete':
        await _confirmDelete(anchorContext, provider, group);
    }
  }

  void _shareGroup(
    BuildContext context,
    SourceManagerProvider p,
    String groupName,
  ) async {
    final urls = p.sourceUrlsInGroup(groupName);

    if (urls.isEmpty) {
      AppNotice.of(context).show('该分组下暂无书源');
      return;
    }

    try {
      await p.shareSourcesByUrls(urls, fileName: '$groupName.legado');
    } catch (error) {
      if (context.mounted) {
        AppNotice.of(context).show(failureMessage('分享分组', error));
      }
    }
  }

  Future<void> _showEditDialog(
    BuildContext context, {
    String? oldName,
    List<BookSource>? candidateSources,
  }) async {
    final provider = context.read<SourceManagerProvider>();
    final name = await showSourceGroupNameDialog(
      context,
      title: oldName == null ? '新增分组' : '重命名分组',
      initial: oldName,
    );
    if (name == null || !context.mounted || name == oldName) return;
    try {
      if (oldName == null) {
        // 分组由书源组成：选完至少一个成员才写入数据库。
        final urls = await showSourceGroupMemberPicker(
          context,
          actionLabel: '加入',
          group: name,
          sources: candidateSources ?? provider.allSources,
        );
        if (urls == null || urls.isEmpty) {
          if (context.mounted) {
            AppNotice.of(context).show('沒選書源，沒有建立「$name」');
          }
          return;
        }
        await provider.selectionAddToGroups(urls, name);
      } else {
        await provider.renameGroup(oldName, name);
      }
    } catch (error) {
      if (context.mounted) {
        AppNotice.of(context).show(failureMessage('保存分组', error));
      }
    }
  }

  Future<void> _confirmDelete(
    BuildContext context,
    SourceManagerProvider provider,
    String name,
  ) async {
    // 從選單進來時 [context] 是這一列的，刪掉後就不在了，先取好提示。
    final notices = AppNotice.of(context);
    final confirmed = await showAppConfirm(
      context: context,
      title: '删除分组「$name」？',
      message: '书源本身不会被删除，只会移除该分组标签。',
      confirmLabel: '删除',
    );
    if (!confirmed) return;
    try {
      await provider.deleteGroup(name);
      // 確認框開著時清單被別的工作占住（例如開始校驗）就不會刪，不能說刪了。
      if (!provider.userGroups.contains(name)) notices.show('已刪除分組');
    } catch (error) {
      notices.show(failureMessage('删除分组', error));
    }
  }
}

/// 分组行：点击直接管理分组成员；右侧数量徽标 + 独立按钮打开快捷菜单；不透明底让滑动动作藏在行下方。
class _GroupRow extends StatelessWidget
    implements GroupedRowLike, GroupedSkeletonItem {
  const _GroupRow({
    required this.group,
    required this.totalCount,
    required this.enabledCount,
    required this.enabled,
    required this.onTap,
    required this.onMenu,
  });

  final String group;
  final int totalCount;
  final int enabledCount;
  final bool enabled;
  final VoidCallback onTap;
  final ValueChanged<BuildContext> onMenu;

  @override
  bool get hasLeading => true;

  GroupedRow _row(BuildContext context) => GroupedRow(
    translateTitle: false,
    title: group,
    subtitle: '已启用 $enabledCount / $totalCount',
    leading: const GroupedIconTile(Icons.folder_rounded, tint: AppTint.gold),
    enabled: enabled,
    showChevron: false,
    trailing: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AppBadge(label: '$totalCount', tint: AppTint.gold, compact: true),
        const SizedBox(width: 2),
        Builder(
          builder: (buttonContext) => IconButton(
            tooltip: '更多操作',
            icon: Icon(
              Icons.more_horiz_rounded,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            onPressed: enabled ? () => onMenu(buttonContext) : null,
          ),
        ),
      ],
    ),
    onTap: onTap,
    onLongPress: () => onMenu(context),
  );

  @override
  GroupedItemShape skeletonShape(
    BuildContext context, {
    required double width,
  }) => _row(context).skeletonShape(context, width: width);

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: AppChrome.of(context).groupedSurface,
      child: _row(context),
    );
  }
}
