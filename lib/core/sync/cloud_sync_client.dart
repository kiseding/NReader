import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:night_reader/core/sync/sync_store.dart';

/// 参考 `kiseding/koyze-music` 的 CloudApiClient：
/// 对接自建 / Cloudflare Workers 同步服务，管理服务器地址、账号登录/注册、
/// Token 安全存储与连通性检查。
class CloudSyncClient {
  CloudSyncClient({
    required String baseUrl,
    String? token,
    Dio? dio,
  }) : baseUrl = normalizeServerUrl(baseUrl),
       _token = token,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 12),
               receiveTimeout: const Duration(seconds: 30),
               sendTimeout: const Duration(seconds: 30),
               headers: const {'Content-Type': 'application/json'},
             ),
           );

  final String baseUrl;
  String? _token;
  final Dio _dio;

  String? get token => _token;
  bool get isLoggedIn => _token != null && _token!.isNotEmpty;

  static const _secureStorage = FlutterSecureStorage();

  static String tokenStorageKey(String serverUrl) {
    final normalized = normalizeServerUrl(serverUrl);
    final hash = sha256.convert(utf8.encode(normalized)).toString();
    return 'cloud_sync.token.$hash';
  }

  static Future<String?> readStoredToken(String serverUrl) async {
    try {
      return await _secureStorage.read(key: tokenStorageKey(serverUrl));
    } catch (_) {
      return null;
    }
  }

  static Future<void> writeStoredToken(String serverUrl, String token) async {
    await _secureStorage.write(key: tokenStorageKey(serverUrl), value: token);
  }

  static Future<void> deleteStoredToken(String serverUrl) async {
    try {
      await _secureStorage.delete(key: tokenStorageKey(serverUrl));
    } catch (_) {}
  }

  /// 校验并规范化同步服务器地址（参考 koyze-music SyncServerField）。
  /// 支持 `https://`（公网/Workers）及 `http://`（局域网/Docker）。
  static String normalizeServerUrl(String input) {
    var trimmed = input.trim();
    if (trimmed.isEmpty) {
      throw const SyncStoreException('请填写同步服务器地址');
    }
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      trimmed = 'https://$trimmed';
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const SyncStoreException('服务器地址格式无效，请填写如 https://sync.example.com');
    }
    var path = uri.path.replaceFirst(RegExp(r'/+$'), '');
    if (path == '/api') path = '';
    return uri.replace(path: path).toString().replaceFirst(RegExp(r'/+$'), '');
  }

  Map<String, String> authHeaders([Map<String, String>? extra]) => {
    if (_token != null && _token!.isNotEmpty) 'Authorization': 'Bearer $_token',
    ...?extra,
  };

  Uri apiUri(String path, [Map<String, dynamic>? query]) {
    final full = '$baseUrl$path';
    final uri = Uri.parse(full);
    return query == null ? uri : uri.replace(queryParameters: query);
  }

  /// 健康检查（`/api/health` 回退 `/api/ping`）。
  Future<({Duration latency, String? version})> ping() async {
    final watch = Stopwatch()..start();
    try {
      final res = await _dio.getUri<dynamic>(
        apiUri('/api/health'),
        options: Options(validateStatus: (s) => s != null && s < 500),
      );
      watch.stop();
      if (res.statusCode == 200) {
        final data = res.data is Map ? res.data as Map : const {};
        return (
          latency: watch.elapsed,
          version: data['version']?.toString(),
        );
      }
      // 兼容仅提供 /api/ping 的部署
      final fallback = await _dio.getUri<dynamic>(apiUri('/api/ping'));
      if (fallback.statusCode == 200) {
        return (latency: watch.elapsed, version: null);
      }
      throw SyncStoreException('服务器返回 HTTP ${res.statusCode}');
    } on DioException catch (e) {
      throw _mapDioError(e, action: '连接服务器');
    }
  }

  /// 登录账号 -> 返回 `{token, username, role}`。
  Future<({String token, String username, String role})> login({
    required String username,
    required String password,
  }) async {
    final user = username.trim();
    if (user.isEmpty || password.isEmpty) {
      throw const SyncStoreException('请输入用户名和密码');
    }
    try {
      final res = await _dio.postUri<dynamic>(
        apiUri('/api/user/login'),
        data: {'username': user, 'password': password},
      );
      return _parseAuthResponse(res.data, fallbackUser: user);
    } on DioException catch (e) {
      throw _mapDioError(e, action: '登录');
    }
  }

  /// 注册账号 -> 返回 `{token, username, role}`（部分服务注册后需再登录，自动兼容）。
  Future<({String token, String username, String role})> register({
    required String username,
    required String password,
  }) async {
    final user = username.trim();
    if (user.length < 3) {
      throw const SyncStoreException('用户名至少需要 3 个字符');
    }
    if (password.length < 6) {
      throw const SyncStoreException('密码至少需要 6 个字符');
    }
    try {
      final res = await _dio.postUri<dynamic>(
        apiUri('/api/user/register'),
        data: {'username': user, 'password': password},
      );
      final data = res.data;
      if (data is Map &&
          data['token'] is String &&
          (data['token'] as String).isNotEmpty) {
        return _parseAuthResponse(data, fallbackUser: user);
      }
      return await login(username: user, password: password);
    } on DioException catch (e) {
      throw _mapDioError(e, action: '注册');
    }
  }

  /// 校验当前 Bearer Token 是否有效。
  Future<({String username, String role})> verify() async {
    if (!isLoggedIn) {
      throw const SyncStoreException('尚未登录同步账号');
    }
    try {
      final res = await _dio.getUri<dynamic>(
        apiUri('/api/user/auth/verify'),
        options: Options(headers: authHeaders()),
      );
      final data = res.data is Map ? res.data as Map : const {};
      return (
        username: data['username']?.toString() ?? '',
        role: data['role']?.toString() ?? 'user',
      );
    } on DioException catch (e) {
      throw _mapDioError(e, action: '校验登录状态');
    }
  }

  /// 修改当前账号密码。
  Future<void> changePassword({
    required String oldPassword,
    required String newPassword,
  }) async {
    if (newPassword.length < 6) {
      throw const SyncStoreException('新密码至少需要 6 个字符');
    }
    try {
      await _dio.postUri<dynamic>(
        apiUri('/api/user/password'),
        data: {'oldPassword': oldPassword, 'newPassword': newPassword},
        options: Options(headers: authHeaders()),
      );
    } on DioException catch (e) {
      throw _mapDioError(e, action: '修改密码');
    }
  }

  ({String token, String username, String role}) _parseAuthResponse(
    dynamic data, {
    required String fallbackUser,
  }) {
    if (data is! Map) {
      throw const SyncStoreException('服务器返回格式异常');
    }
    final token = data['token']?.toString() ?? '';
    if (token.isEmpty) {
      throw SyncStoreException(
        data['error']?.toString() ?? '未收到登录凭证，请检查服务器版本',
      );
    }
    _token = token;
    return (
      token: token,
      username: data['username']?.toString() ?? fallbackUser,
      role: data['role']?.toString() ?? 'user',
    );
  }

  Dio get dio => _dio;

  void close() => _dio.close(force: true);

  static SyncStoreException _mapDioError(
    DioException e, {
    required String action,
  }) {
    final status = e.response?.statusCode;
    final data = e.response?.data;
    final serverError = data is Map ? data['error']?.toString() : null;
    if (status == 401) {
      return SyncStoreException(serverError ?? '登录已失效或用户名/密码错误，请重新登录');
    }
    if (status == 403) {
      return SyncStoreException(serverError ?? '服务器未开放该操作或权限不足');
    }
    if (status == 404) {
      return SyncStoreException(serverError ?? '服务器接口不存在，请确认已部署 Night-Reader 同步服务');
    }
    if (status == 409) {
      return SyncStoreException(serverError ?? '该用户名已被占用');
    }
    if (status == 429) {
      return SyncStoreException(serverError ?? '请求过于频繁，请稍后再试');
    }
    if (serverError != null && serverError.isNotEmpty) {
      return SyncStoreException('$action失败：$serverError');
    }
    if (status != null) {
      return SyncStoreException('$action失败（HTTP $status）');
    }
    return SyncStoreException('$action失败，请检查网络连接与服务器地址');
  }
}
