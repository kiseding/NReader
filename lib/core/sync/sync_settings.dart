import 'dart:math';

import 'package:night_reader/core/sync/cloud_sync_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 這台手機選的同步空間（ADR 0039 + Koyze 風格自建雲端同步伺服器）。
enum SyncSpace { none, webdav, googleDrive, cloudServer }

/// WebDAV 的網址、帳號、密碼。
typedef WebDavAccount = ({String url, String user, String password});

/// Koyze 風格雲端同步伺服器帳號資訊（Token 存在安全儲存區，不寫入 SharedPreferences）。
typedef CloudServerAccount = ({
  String url,
  String username,
  String role,
  String token,
});

/// 同步的設定與上次同步的結果，存在這台手機的偏好設定裡。
class SyncSettings {
  SyncSettings([this._prefs]);

  static const _spaceKey = 'sync.space';
  static const _urlKey = 'sync.webdav.url';
  static const _userKey = 'sync.webdav.user';
  static const _passwordKey = 'sync.webdav.password';

  /// 這台上次全面同步做完的時間，與那時的同步空間（[identity]）。時間只屬於
  /// 那個空間：換了空間（含還原備份改了設定）就不算，換回來才又算；只屬於
  /// 這台，備份不帶（`BackupService.deviceOnlyKeys`）。
  static const lastSyncKey = 'sync.last_success_at';
  static const lastSyncSpaceKey = 'sync.last_success_space';

  /// 用 Google 雲端硬碟時登入的帳號（電子郵件），給畫面顯示與分辨換了帳號。
  static const _googleAccountKey = 'sync.google.account';

  /// Koyze 風格雲端同步伺服器網址、使用者名稱與角色（Token 另存於安全儲存區）。
  static const _cloudUrlKey = 'sync.cloud.url';
  static const _cloudUserKey = 'sync.cloud.username';
  static const _cloudRoleKey = 'sync.cloud.role';

  /// 同步空間的種類與帳密：只屬於這台手機，備份不帶、還原不寫
  /// （`BackupService.deviceOnlyKeys`）。別人分享的備份一還原，同步就送到
  /// 對方的伺服器；Legado 的備份會帶，夜讀刻意不帶。
  static const Set<String> spaceKeys = {
    _spaceKey,
    _urlKey,
    _userKey,
    _passwordKey,
    _googleAccountKey,
    _cloudUrlKey,
    _cloudUserKey,
    _cloudRoleKey,
  };

  /// 這台手機在同步裡的名字。只屬於這台：備份不帶（`BackupService`），
  /// 不然還原到另一台時兩台同名，閱讀統計會互相蓋掉。
  static const deviceIdKey = 'sync.device_id';

  SharedPreferences? _prefs;

  Future<SharedPreferences> _ensure() async =>
      _prefs ??= await SharedPreferences.getInstance();

  Future<SyncSpace> space() async {
    final prefs = await _ensure();
    return switch (prefs.getString(_spaceKey)) {
      'webdav' => SyncSpace.webdav,
      'google_drive' => SyncSpace.googleDrive,
      'cloud_server' => SyncSpace.cloudServer,
      _ => SyncSpace.none,
    };
  }

  Future<String?> cloudServerUrl() async =>
      (await _ensure()).getString(_cloudUrlKey);

  Future<void> setCloudServerUrl(String url) async {
    final normalized = CloudSyncClient.normalizeServerUrl(url);
    final prefs = await _ensure();
    final previous = prefs.getString(_cloudUrlKey);
    await prefs.setString(_cloudUrlKey, normalized);
    if (previous != null && previous != normalized) {
      await prefs.remove(_cloudUserKey);
      await prefs.remove(_cloudRoleKey);
      if (prefs.getString(_spaceKey) == 'cloud_server') {
        await prefs.setString(_spaceKey, 'none');
      }
    }
  }

  Future<CloudServerAccount?> cloudServerAccount() async {
    final prefs = await _ensure();
    final url = prefs.getString(_cloudUrlKey);
    final username = prefs.getString(_cloudUserKey);
    if (url == null || url.isEmpty || username == null || username.isEmpty) {
      return null;
    }
    final token = await CloudSyncClient.readStoredToken(url);
    if (token == null || token.isEmpty) return null;
    return (
      url: url,
      username: username,
      role: prefs.getString(_cloudRoleKey) ?? 'user',
      token: token,
    );
  }

  Future<void> useCloudServer(CloudServerAccount account) async {
    final normalized = CloudSyncClient.normalizeServerUrl(account.url);
    await CloudSyncClient.writeStoredToken(normalized, account.token);
    final prefs = await _ensure();
    await prefs.setString(_cloudUrlKey, normalized);
    await prefs.setString(_cloudUserKey, account.username);
    await prefs.setString(_cloudRoleKey, account.role);
    await prefs.setString(_spaceKey, 'cloud_server');
  }

  Future<void> clearCloudServerSession() async {
    final prefs = await _ensure();
    final url = prefs.getString(_cloudUrlKey);
    if (url != null && url.isNotEmpty) {
      await CloudSyncClient.deleteStoredToken(url);
    }
    await prefs.remove(_cloudUserKey);
    await prefs.remove(_cloudRoleKey);
    if (prefs.getString(_spaceKey) == 'cloud_server') {
      await prefs.setString(_spaceKey, 'none');
    }
  }

  Future<String?> googleAccount() async =>
      (await _ensure()).getString(_googleAccountKey);

  Future<void> useGoogleDrive(String account) async {
    final prefs = await _ensure();
    await prefs.setString(_googleAccountKey, account);
    await prefs.setString(_spaceKey, 'google_drive');
  }

  Future<WebDavAccount?> webDavAccount() async {
    final prefs = await _ensure();
    final url = prefs.getString(_urlKey);
    if (url == null || url.isEmpty) return null;
    return (
      url: url,
      user: prefs.getString(_userKey) ?? '',
      password: prefs.getString(_passwordKey) ?? '',
    );
  }

  /// 目前同步到哪裡（種類、網址、帳號）；沒有同步空間時是 null。上次同步
  /// 的紀錄屬於這個空間，換了（包括還原備份改掉設定）就作廢。
  Future<String?> identity() async {
    switch (await space()) {
      case SyncSpace.none:
        return null;
      case SyncSpace.webdav:
        final account = await webDavAccount();
        if (account == null) return null;
        return 'webdav\t${account.url.trim()}\t${account.user}';
      case SyncSpace.googleDrive:
        final account = await googleAccount();
        return account == null ? null : 'google_drive\t$account';
      case SyncSpace.cloudServer:
        final prefs = await _ensure();
        final url = prefs.getString(_cloudUrlKey);
        final user = prefs.getString(_cloudUserKey);
        if (url == null || user == null || url.isEmpty || user.isEmpty) {
          return null;
        }
        return 'cloud_server\t${url.trim()}\t$user';
    }
  }

  Future<void> useWebDav(WebDavAccount account) async {
    final prefs = await _ensure();
    await prefs.setString(_urlKey, account.url);
    await prefs.setString(_userKey, account.user);
    await prefs.setString(_passwordKey, account.password);
    await prefs.setString(_spaceKey, 'webdav');
  }

  /// 停用同步；WebDAV 的帳號留著，再打開時不用重填（Google 帳號由
  /// `SyncService.disable` 登出）。
  Future<void> disable() async {
    final prefs = await _ensure();
    await prefs.setString(_spaceKey, 'none');
    await _forgetLastSync(prefs);
  }

  /// 這台手機的名字，第一次用到時隨機產生。
  Future<String> deviceId() async {
    final prefs = await _ensure();
    final saved = prefs.getString(deviceIdKey);
    if (saved != null && saved.isNotEmpty) return saved;
    final random = Random.secure();
    final id = [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    await prefs.setString(deviceIdKey, id);
    return id;
  }

  /// 換了同步空間：上一個空間的時間不留（升級前存的沒記空間，靠這裡清）。
  Future<void> forgetLastSync() async => _forgetLastSync(await _ensure());

  static Future<void> _forgetLastSync(SharedPreferences prefs) async {
    await prefs.remove(lastSyncKey);
    await prefs.remove(lastSyncSpaceKey);
  }

  /// 現在這個同步空間上次全面同步做完的時間；沒做完過、或記的是別的空間
  /// 時是 null。沒記空間的（這個欄位之前存的）照舊算。
  Future<DateTime?> lastSyncAt() async {
    final prefs = await _ensure();
    final millis = prefs.getInt(lastSyncKey);
    if (millis == null) return null;
    final space = prefs.getString(lastSyncSpaceKey);
    if (space != null && space != await identity()) return null;
    return DateTime.fromMillisecondsSinceEpoch(millis);
  }

  Future<void> setLastSyncAt(DateTime time) async {
    final prefs = await _ensure();
    await prefs.setInt(lastSyncKey, time.millisecondsSinceEpoch);
    final space = await identity();
    if (space == null) {
      await prefs.remove(lastSyncSpaceKey);
    } else {
      await prefs.setString(lastSyncSpaceKey, space);
    }
  }
}
