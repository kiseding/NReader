import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:night_reader/core/backup/backup_service.dart';
import 'package:night_reader/core/backup/restore_service.dart';
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/diagnostics/app_log_service.dart';
import 'package:night_reader/core/exception/user_error.dart';
import 'package:night_reader/core/platform/app_file_selection_service.dart';
import 'package:night_reader/core/sync/cloud_sync_client.dart';
import 'package:night_reader/core/sync/sync_service.dart';
import 'package:night_reader/core/sync/sync_settings.dart';
import 'package:night_reader/core/sync/sync_store.dart';
import 'package:night_reader/features/audiobook/audiobook_player.dart';
import 'package:night_reader/features/settings/full_sync_dialog.dart';
import 'package:night_reader/features/settings/launch_screen_theme_sync.dart';
import 'package:night_reader/features/settings/local_book_sync_dialog.dart';
import 'package:night_reader/features/settings/restore_confirm_dialog.dart';
import 'package:night_reader/features/settings/sync_space_page.dart';
import 'package:night_reader/features/settings/sync_status_text.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/theme/app_tokens.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/lists/grouped_list.dart';
import 'package:night_reader/shared/widgets/loading_spinner.dart';
import 'package:night_reader/shared/widgets/popups/app_dialogs.dart';
import 'package:night_reader/shared/widgets/popups/app_notice.dart';
import 'package:night_reader/shared/widgets/skeleton/grouped_list_skeleton.dart';
import 'package:share_plus/share_plus.dart';

/// 备份与同步页（参考 `kiseding/koyze-music` SyncScreen 架构）：
/// 支持自建 / Cloudflare Workers 账号同步服务器，同时保留 WebDAV、Google 云端硬盘与本地备份。
class BackupSyncPage extends StatefulWidget {
  const BackupSyncPage({super.key});

  @override
  State<BackupSyncPage> createState() => _BackupSyncPageState();
}

enum _ArchiveAction { backup, restore }

class _BackupSyncPageState extends State<BackupSyncPage> {
  final _userCtrl = TextEditingController();
  final _passCtrl = TextEditingController();

  final SyncService _sync = SyncService.instance;
  final SyncSettings _settings = SyncSettings();

  _ArchiveAction? _running;
  bool get _isProcessing => _running != null;
  bool _loaded = false;

  String? _cloudUrl;
  CloudServerAccount? _cloudAccount;
  bool _isLoginMode = true;
  bool _obscurePass = true;
  bool _authBusy = false;
  String? _bannerMessage;
  bool _bannerIsError = false;

  @override
  void initState() {
    super.initState();
    _sync.status.addListener(_onSyncStatus);
    unawaited(_loadAll());
  }

  Future<void> _loadAll() async {
    try {
      await _sync.load();
      final url = await _settings.cloudServerUrl();
      final account = await _settings.cloudServerAccount();
      if (mounted) {
        _cloudUrl = url;
        _cloudAccount = account;
      }
    } catch (error, stackTrace) {
      AppLog.e('读取同步状态失败', error: error, stackTrace: stackTrace);
    } finally {
      if (mounted) setState(() => _loaded = true);
    }
  }

  @override
  void dispose() {
    _sync.status.removeListener(_onSyncStatus);
    _userCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  void _onSyncStatus() {
    if (mounted) setState(() {});
  }

  void _setBanner(String message, {bool isError = false}) {
    if (!mounted) return;
    setState(() {
      _bannerMessage = message;
      _bannerIsError = isError;
    });
  }

  /// 参考 koyze-music `SyncServerField`：支持 https:// 与 http:// 切换 + 连通性检测。
  Future<void> _editServerUrl() async {
    final current = _cloudUrl ?? '';
    var scheme = current.startsWith('http://') ? 'http://' : 'https://';
    final initialHost = current.replaceFirst(RegExp(r'^https?://'), '');
    final ctrl = TextEditingController(text: initialHost);
    String? testMsg;
    bool testOk = false;
    bool testing = false;

    final savedUrl = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(borderRadius: AppRadius.topSheetXl),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) {
          final colorScheme = Theme.of(sheetCtx).colorScheme;
          Future<void> runTest() async {
            final host = ctrl.text.trim();
            if (host.isEmpty) {
              setSheetState(() {
                testOk = false;
                testMsg = '请先输入服务器域名或局域网 IP:端口';
              });
              return;
            }
            setSheetState(() {
              testing = true;
              testMsg = null;
            });
            CloudSyncClient? client;
            try {
              final normalized = CloudSyncClient.normalizeServerUrl(
                host.startsWith('http://') || host.startsWith('https://')
                    ? host
                    : '$scheme$host',
              );
              client = CloudSyncClient(baseUrl: normalized);
              final res = await client.ping();
              setSheetState(() {
                testOk = true;
                testMsg =
                    '连接成功 · ${res.latency.inMilliseconds} ms${res.version != null ? ' (${res.version})' : ''}';
              });
            } catch (e) {
              setSheetState(() {
                testOk = false;
                testMsg = e is SyncStoreException ? e.message : '无法连接服务器';
              });
            } finally {
              client?.close();
              setSheetState(() => testing = false);
            }
          }

          return Padding(
            padding: EdgeInsets.fromLTRB(
              20,
              16,
              20,
              20 + MediaQuery.viewInsetsOf(sheetCtx).bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  context.ui('同步服务器地址'),
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: colorScheme.onSurface,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  context.ui(
                    '填写自建同步服务或 Cloudflare Workers 地址，末尾无需加 /api。局域网 Docker 可切换 http://。',
                  ),
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.4,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    SegmentedButton<String>(
                      showSelectedIcon: false,
                      segments: const [
                        ButtonSegment(value: 'https://', label: Text('HTTPS')),
                        ButtonSegment(value: 'http://', label: Text('HTTP')),
                      ],
                      selected: {scheme},
                      onSelectionChanged: (v) =>
                          setSheetState(() => scheme = v.first),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: ctrl,
                        autofocus: true,
                        keyboardType: TextInputType.url,
                        decoration: InputDecoration(
                          hintText: scheme == 'https://'
                              ? 'sync.example.com'
                              : '192.168.1.10:8787',
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: AppRadius.cardMd,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                if (testMsg != null) ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Icon(
                        testOk
                            ? Icons.check_circle_rounded
                            : Icons.error_outline_rounded,
                        size: 16,
                        color: testOk ? Colors.green : colorScheme.error,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          testMsg!,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: testOk ? Colors.green : colorScheme.error,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 16),
                Row(
                  children: [
                    CupertinoButton.tinted(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      minimumSize: const Size(0, 38),
                      borderRadius: AppRadius.cardMd,
                      onPressed: testing ? null : runTest,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          testing
                              ? const LoadingSpinner(size: 15, strokeWidth: 2)
                              : const Icon(
                                  Icons.wifi_tethering_rounded,
                                  size: 18,
                                ),
                          const SizedBox(width: 6),
                          Text(context.ui('测试连接')),
                        ],
                      ),
                    ),
                    const Spacer(),
                    CupertinoButton(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      minimumSize: const Size(0, 38),
                      onPressed: () => Navigator.of(sheetCtx).pop(),
                      child: Text(context.ui('取消')),
                    ),
                    const SizedBox(width: 6),
                    CupertinoButton.filled(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      minimumSize: const Size(0, 38),
                      borderRadius: AppRadius.cardMd,
                      onPressed: () {
                        final raw = ctrl.text.trim();
                        if (raw.isEmpty) return;
                        try {
                          final normalized = CloudSyncClient.normalizeServerUrl(
                            raw.startsWith('http://') ||
                                    raw.startsWith('https://')
                                ? raw
                                : '$scheme$raw',
                          );
                          Navigator.of(sheetCtx).pop(normalized);
                        } on SyncStoreException catch (e) {
                          setSheetState(() {
                            testOk = false;
                            testMsg = e.message;
                          });
                        }
                      },
                      child: Text(context.ui('保存地址')),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
    ctrl.dispose();
    if (!mounted || savedUrl == null) return;
    await _settings.setCloudServerUrl(savedUrl);
    await _loadAll();
    _setBanner('已保存同步服务器：$savedUrl');
  }

  Future<void> _submitAuth() async {
    if (_authBusy) return;
    final url = _cloudUrl;
    if (url == null || url.isEmpty) {
      _setBanner('请先设置同步服务器地址', isError: true);
      await _editServerUrl();
      return;
    }
    setState(() {
      _authBusy = true;
      _bannerMessage = null;
    });
    final client = CloudSyncClient(baseUrl: url);
    try {
      final result = _isLoginMode
          ? await client.login(
              username: _userCtrl.text,
              password: _passCtrl.text,
            )
          : await client.register(
              username: _userCtrl.text,
              password: _passCtrl.text,
            );
      final account = (
        url: url,
        username: result.username,
        role: result.role,
        token: result.token,
      );
      await _sync.useCloudServer(account);
      if (!mounted) return;
      _passCtrl.clear();
      await _loadAll();
      _setBanner('${_isLoginMode ? '登录' : '注册'}成功：${account.username}');
      if (mounted) await runFullSync(context, _sync);
    } on SyncStoreException catch (e) {
      _setBanner(e.message, isError: true);
    } catch (e) {
      _setBanner('操作失败：$e', isError: true);
    } finally {
      client.close();
      if (mounted) setState(() => _authBusy = false);
    }
  }

  Future<void> _changePassword() async {
    final account = _cloudAccount;
    if (account == null) return;
    final oldCtrl = TextEditingController();
    final newCtrl = TextEditingController();
    final ok = await showAppAlert<bool>(
      context: context,
      title: '修改密码',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(height: 8),
          TextField(
            controller: oldCtrl,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: '当前密码',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: newCtrl,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: '新密码（至少 6 位）',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: const [
        AppAlertAction(label: '取消', value: false),
        AppAlertAction(label: '确认修改', value: true),
      ],
    );
    final oldPass = oldCtrl.text;
    final newPass = newCtrl.text;
    oldCtrl.dispose();
    newCtrl.dispose();
    if (ok != true || !mounted) return;
    final client = CloudSyncClient(baseUrl: account.url, token: account.token);
    try {
      await client.changePassword(oldPassword: oldPass, newPassword: newPass);
      _setBanner('密码修改成功');
    } on SyncStoreException catch (e) {
      _setBanner(e.message, isError: true);
    } finally {
      client.close();
    }
  }

  Future<void> _logoutCloud() async {
    final confirmed = await showAppConfirm(
      context: context,
      title: '退出云同步账号？',
      message: '本机已有的书架、阅读进度、书源与设置都会完整保留。',
      confirmLabel: '退出登录',
    );
    if (!confirmed || !mounted) return;
    await _sync.disable();
    await _loadAll();
    _setBanner('已退出登录');
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<Object?>(
      canPop: !_isProcessing,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        AppNotice.of(context).show('处理中，完成后才能离开');
      },
      child: _buildScaffold(),
    );
  }

  Widget _buildScaffold() {
    final status = _sync.status.value;
    final scheme = Theme.of(context).colorScheme;
    final chrome = AppChrome.of(context);
    final cloudLoggedIn =
        status.space == SyncSpace.cloudServer && _cloudAccount != null;

    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: const GlassNavHeader(title: '备份与同步'),
      body: GroupedListView(
        // 同步空間與上次同步時間讀好前留白，讀好了直接換場成內容。
        ready: _loaded,
        children: [
          // 1. Koyze 风格云端同步服务器与账号状态卡片
          GroupedSection(
            header: '云端账号同步（Koyze 风格）',
            children: [
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.dns_outlined,
                  tint: AppTint.azurite,
                ),
                title: '同步服务器',
                subtitle: _cloudUrl ?? '点击填写自建服务器或 Workers 地址',
                translateSubtitle: _cloudUrl == null,
                trailing: Icon(
                  Icons.edit_outlined,
                  size: 18,
                  color: chrome.sectionText,
                ),
                showChevron: false,
                onTap: _editServerUrl,
              ),
              GroupedRow(
                leading: GroupedIconTile(
                  cloudLoggedIn
                      ? Icons.cloud_done_rounded
                      : Icons.cloud_off_rounded,
                  tint: cloudLoggedIn ? AppTint.moss : AppTint.ink,
                ),
                title: cloudLoggedIn
                    ? '已登录：${_cloudAccount!.username}'
                    : '未登录云同步账号',
                translateTitle: !cloudLoggedIn,
                subtitle: cloudLoggedIn
                    ? '角色：${_cloudAccount!.role} · ${syncStatusSubtitle(status)}'
                    : '登录后可在多台设备间自动同步进度与书库',
                showChevron: false,
              ),
            ],
          ),

          // 状态提示条
          if (_bannerMessage != null)
            _SyncSkeletonBlock(
              height: 56,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppGrouped.margin,
                  AppSpacing.md,
                  AppGrouped.margin,
                  0,
                ),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: (_bannerIsError ? scheme.error : scheme.primary)
                        .withValues(alpha: 0.1),
                    borderRadius: AppRadius.cardLg,
                    border: Border.all(
                      color: (_bannerIsError ? scheme.error : scheme.primary)
                          .withValues(alpha: 0.3),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        _bannerIsError
                            ? Icons.error_outline_rounded
                            : Icons.info_outline_rounded,
                        size: 18,
                        color: _bannerIsError ? scheme.error : scheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          context.ui(_bannerMessage!),
                          style: TextStyle(
                            fontSize: 13.5,
                            color: _bannerIsError
                                ? scheme.error
                                : scheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          // 同步进行中进度条（同 koyze-music SyncScreen）
          if (status.running)
            _SyncSkeletonBlock(
              height: 76,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppGrouped.margin,
                  AppSpacing.md,
                  AppGrouped.margin,
                  0,
                ),
                child: Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: chrome.groupedSurface,
                    borderRadius: AppGrouped.cardRadius,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const LoadingSpinner(size: 16, strokeWidth: 2),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              context.ui(syncStatusSubtitle(status) ?? '正在同步…'),
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w500,
                                color: scheme.onSurface,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      ClipRRect(
                        borderRadius: AppRadius.pillShape,
                        child: const LinearProgressIndicator(minHeight: 4),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          // 2. 登录 / 注册卡片（仅未登录云账号且未启用第三方空间时优先展示）
          if (!cloudLoggedIn)
            GroupedSection(
              children: [
                _SyncSkeletonBlock(
                  height: 260,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SegmentedButton<bool>(
                          showSelectedIcon: false,
                          segments: [
                            ButtonSegment(
                              value: true,
                              label: Text(context.ui('账号登录')),
                            ),
                            ButtonSegment(
                              value: false,
                              label: Text(context.ui('注册新账号')),
                            ),
                          ],
                          selected: {_isLoginMode},
                          onSelectionChanged: (v) =>
                              setState(() => _isLoginMode = v.first),
                        ),
                        const SizedBox(height: 14),
                        TextField(
                          controller: _userCtrl,
                          textInputAction: TextInputAction.next,
                          decoration: InputDecoration(
                            labelText: context.ui('用户名'),
                            prefixIcon: const Icon(Icons.person_outline_rounded),
                            border: OutlineInputBorder(
                              borderRadius: AppRadius.cardMd,
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _passCtrl,
                          obscureText: _obscurePass,
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => unawaited(_submitAuth()),
                          decoration: InputDecoration(
                            labelText: context.ui('密码'),
                            prefixIcon: const Icon(Icons.lock_outline_rounded),
                            suffixIcon: IconButton(
                              icon: Icon(
                                _obscurePass
                                    ? Icons.visibility_off_outlined
                                    : Icons.visibility_outlined,
                              ),
                              onPressed: () =>
                                  setState(() => _obscurePass = !_obscurePass),
                            ),
                            border: OutlineInputBorder(
                              borderRadius: AppRadius.cardMd,
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        SizedBox(
                          height: 48,
                          child: CupertinoButton.filled(
                            borderRadius: AppRadius.cardMd,
                            padding: const EdgeInsets.symmetric(horizontal: 20),
                            onPressed: _authBusy
                                ? null
                                : () => unawaited(_submitAuth()),
                            child: _authBusy
                                ? const LoadingSpinner(size: 18, strokeWidth: 2)
                                : Text(
                                    context.ui(_isLoginMode ? '登录并同步' : '注册并登录'),
                                    style: const TextStyle(
                                      fontSize: 15.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),

          // 3. 同步操作区
          GroupedSection(
            header: '同步操作',
            children: [
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.sync_rounded,
                  tint: AppTint.azurite,
                ),
                title: '立即全面同步',
                subtitle: syncStatusSubtitle(status),
                enabled: status.enabled,
                showChevron: false,
                onTap: status.enabled
                    ? () => unawaited(runFullSync(context, _sync))
                    : null,
              ),
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.file_open_outlined,
                  tint: AppTint.azurite,
                ),
                title: '同步本地书',
                subtitle: '双向同步导入的 TXT / EPUB / 漫画原文件',
                enabled: status.enabled,
                showChevron: false,
                onTap: status.enabled
                    ? () => unawaited(runLocalBookSync(context, _sync))
                    : null,
              ),
              if (cloudLoggedIn) ...[
                GroupedRow(
                  leading: const GroupedIconTile(
                    Icons.key_outlined,
                    tint: AppTint.tea,
                  ),
                  title: '修改密码',
                  onTap: () => unawaited(_changePassword()),
                ),
                GroupedRow(
                  leading: const GroupedIconTile(
                    Icons.logout_rounded,
                    tint: AppTint.rust,
                  ),
                  title: '退出云同步账号',
                  destructive: true,
                  showChevron: false,
                  onTap: () => unawaited(_logoutCloud()),
                ),
              ],
            ],
          ),

          // 4. 同步范围说明卡片（参考 koyze-music _buildScope）
          GroupedSection(
            header: '同步范围',
            children: [
              _SyncSkeletonBlock(
                height: 112,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _scopeRow(
                        context,
                        Icons.cloud_done_outlined,
                        '跨设备同步：书架、分组、阅读进度、书签、划线标注、阅读统计、书源、替换规则、外观与阅读偏好。',
                        AppTint.moss.color,
                      ),
                      const SizedBox(height: 10),
                      _scopeRow(
                        context,
                        Icons.phonelink_lock_outlined,
                        '仅保存在本机：AI 服务 API 密钥、应用锁设置、同步账号凭证。',
                        chrome.sectionText,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),

          // 5. 其他同步方式与本地备份
          GroupedSection(
            header: '其他同步空间与本地备份',
            children: [
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.cloud_queue_rounded,
                  tint: AppTint.azurite,
                ),
                title: '其他同步空间',
                subtitle: '切换或配置 WebDAV / Google 云端硬盘',
                value: switch (status.space) {
                  SyncSpace.none => '未设定',
                  SyncSpace.webdav => 'WebDAV',
                  SyncSpace.googleDrive => 'Google 云端硬盘',
                  SyncSpace.cloudServer => '云同步服务器',
                },
                onTap: () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => const SyncSpacePage(),
                    ),
                  );
                  await _loadAll();
                },
              ),
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.backup_outlined,
                  tint: AppTint.tea,
                ),
                title: '建立本地备份',
                subtitle: '导出 ZIP 压缩包以便离线归档',
                enabled: !_isProcessing,
                trailing: _running == _ArchiveAction.backup
                    ? const LoadingSpinner(size: 18, strokeWidth: 2)
                    : null,
                onTap: _isProcessing ? null : _handleManualBackup,
              ),
              GroupedRow(
                leading: const GroupedIconTile(
                  Icons.restore_rounded,
                  tint: AppTint.tea,
                ),
                title: '从备份档还原',
                subtitle: '从本地备份 ZIP 恢复书架、书源与设置',
                enabled: !_isProcessing,
                trailing: _running == _ArchiveAction.restore
                    ? const LoadingSpinner(size: 18, strokeWidth: 2)
                    : null,
                onTap: _isProcessing ? null : _handleManualRestore,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _scopeRow(
    BuildContext context,
    IconData icon,
    String text,
    Color iconColor,
  ) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(icon, size: 17, color: iconColor),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            context.ui(text),
            style: TextStyle(
              fontSize: 13,
              height: 1.45,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _handleManualBackup() async {
    setState(() => _running = _ArchiveAction.backup);
    try {
      final file = await BackupService().createBackupZip();
      if (!mounted) return;
      if (file != null && await file.exists()) {
        await SharePlus.instance.share(
          ShareParams(files: [XFile(file.path)], text: 'NReader 备份档'),
        );
      } else if (mounted) {
        AppNotice.of(context).show(failureMessage('建立备份', '没有产生备份档'));
      }
    } catch (e) {
      if (mounted) {
        AppNotice.of(context).show(failureMessage('备份', e));
      }
    } finally {
      if (mounted) setState(() => _running = null);
    }
  }

  Future<void> _handleManualRestore() async {
    final path = await AppFileSelectionService.instance.pickBackupArchivePath();
    if (!mounted) return;
    if (path == null) return;

    final choice = await confirmRestore(context);
    if (choice == null || !mounted) return;

    final file = File(path);
    final navigator = Navigator.of(context, rootNavigator: true);
    setState(() => _running = _ArchiveAction.restore);
    try {
      final result = await RestoreService().restoreFromZip(
        file,
        restoreSettings: choice.restoreSettings,
      );
      if (choice.restoreSettings && result.restoredAny && navigator.mounted) {
        await LaunchScreenThemeSync.prepareNextLaunch(navigator.context);
      }
      if (!mounted) return;
      final failed = result.failedFiles.join('、');
      final message = result.invalidArchive
          ? failureMessage('还原', '这不是可用的 NReader 备份档')
          : result.failedFiles.isEmpty && result.restoredAny
          ? '还原完成，重新启动 App 后生效'
          : result.failedFiles.isEmpty
          ? '备份档里没有可还原的资料'
          : result.restoredAny
          ? failureMessage('导入$failed', '部分资料已还原，重新启动 App 后生效')
          : failureMessage('还原', '$failed 无法导入');
      AppNotice.of(context).show(message);
    } catch (e) {
      if (mounted) {
        AppNotice.of(context).show(failureMessage('还原', e));
      }
    } finally {
      unawaited(AudiobookPlayer.followRestoreIfOpen());
      if (mounted) setState(() => _running = null);
    }
  }
}

class _SyncSkeletonBlock extends StatelessWidget
    implements GroupedSkeletonItem {
  const _SyncSkeletonBlock({required this.height, required this.child});

  final double height;
  final Widget child;

  @override
  GroupedItemShape skeletonShape(
    BuildContext context, {
    required double width,
  }) => GroupedItemShape(height);

  @override
  Widget build(BuildContext context) => child;
}
