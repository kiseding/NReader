import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:night_reader/core/sync/cloud_sync_client.dart';
import 'package:night_reader/core/sync/sync_store.dart';

/// 基于 `koyze-music` 风格账号同步服务器的 [SyncStore] 实现：
/// - 结构化同步文件走 `/api/sync/files/:name`（ETag + If-Match / If-None-Match 乐观锁）
/// - 本地书大文件走 `/api/sync/blobs/:name`（流式上传下载，带大小上限与取消支持）
class CloudSyncStore implements SyncStore {
  CloudSyncStore({
    required String baseUrl,
    required String token,
    Dio? dio,
  }) : _client = CloudSyncClient(baseUrl: baseUrl, token: token, dio: dio);

  final CloudSyncClient _client;

  Uri _fileUri(String name) =>
      _client.apiUri('/api/sync/files/${Uri.encodeComponent(name)}');

  Uri _blobUri(String name) =>
      _client.apiUri('/api/sync/blobs/${Uri.encodeComponent(name)}');

  @override
  Future<void> check() async {
    await _client.verify();
  }

  @override
  Future<SyncFile?> read(String name) async {
    try {
      final res = await _client.dio.getUri<String>(
        _fileUri(name),
        options: Options(
          responseType: ResponseType.plain,
          headers: _client.authHeaders({'Accept': 'application/json, text/plain'}),
          validateStatus: (s) => s == 200 || s == 404,
        ),
      );
      if (res.statusCode == 404) return null;
      final content = res.data ?? '';
      final version = res.headers.value('etag');
      return SyncFile(content, version: version);
    } on DioException catch (e) {
      throw _mapError(e, '读取同步数据');
    }
  }

  @override
  Future<String?> version(String name) async {
    try {
      final res = await _client.dio.headUri<void>(
        _fileUri(name),
        options: Options(
          headers: _client.authHeaders(),
          validateStatus: (s) => s == 200 || s == 404,
        ),
      );
      if (res.statusCode == 404) return null;
      return res.headers.value('etag');
    } on DioException catch (e) {
      throw _mapError(e, '检查远端版本');
    }
  }

  @override
  Future<void> write(
    String name,
    String content, {
    String? ifVersion,
    bool ifAbsent = false,
  }) async {
    final headers = _client.authHeaders({
      'Content-Type': 'application/json; charset=utf-8',
      if (ifAbsent)
        'If-None-Match': '*'
      else if (ifVersion != null && ifVersion.isNotEmpty)
        'If-Match': ifVersion,
    });
    try {
      final res = await _client.dio.putUri<dynamic>(
        _fileUri(name),
        data: utf8.encode(content),
        options: Options(
          headers: headers,
          validateStatus: (s) =>
              s == 200 || s == 201 || s == 204 || s == 412,
        ),
      );
      if (res.statusCode == 412) {
        throw const SyncConflict();
      }
    } on DioException catch (e) {
      if (e.response?.statusCode == 412) throw const SyncConflict();
      throw _mapError(e, '上传同步数据');
    }
  }

  @override
  Future<void> upload(String name, String path, {Future<void>? cancel}) async {
    final file = File(path);
    if (!await file.exists()) {
      throw const SyncStoreException.file('本地文件不存在');
    }
    final length = await file.length();
    final cancelToken = CancelToken();
    if (cancel != null) {
      unawaited(cancel.then((_) {
        if (!cancelToken.isCancelled) cancelToken.cancel('cancelled');
      }));
    }
    try {
      await _client.dio.putUri<dynamic>(
        _blobUri(name),
        data: file.openRead(),
        cancelToken: cancelToken,
        options: Options(
          sendTimeout: syncTransferResponseTimeout,
          receiveTimeout: syncTransferResponseTimeout,
          headers: _client.authHeaders({
            'Content-Type': 'application/octet-stream',
            'Content-Length': '$length',
          }),
        ),
      );
    } on DioException catch (e) {
      if (cancelToken.isCancelled || CancelToken.isCancel(e)) {
        throw const SyncCancelled();
      }
      throw _mapError(e, '上传本地书');
    }
  }

  @override
  Future<bool> download(
    String name,
    String path, {
    required int maxBytes,
    required String tooLarge,
    Future<void>? cancel,
  }) async {
    final cancelToken = CancelToken();
    if (cancel != null) {
      unawaited(cancel.then((_) {
        if (!cancelToken.isCancelled) cancelToken.cancel('cancelled');
      }));
    }
    final temp = File('$path.sync.tmp');
    IOSink? sink;
    try {
      final res = await _client.dio.getUri<ResponseBody>(
        _blobUri(name),
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          receiveTimeout: syncTransferResponseTimeout,
          headers: _client.authHeaders(),
          validateStatus: (s) => s == 200 || s == 404,
        ),
      );
      if (res.statusCode == 404) return false;
      final body = res.data;
      if (body == null) return false;
      await temp.parent.create(recursive: true);
      sink = temp.openWrite();
      var received = 0;
      await for (final chunk in body.stream) {
        if (cancelToken.isCancelled) throw const SyncCancelled();
        received += chunk.length;
        if (received > maxBytes) {
          cancelToken.cancel('too_large');
          throw SyncStoreException.file(tooLarge);
        }
        sink.add(chunk);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      await temp.rename(path);
      return true;
    } on SyncCancelled {
      rethrow;
    } on SyncStoreException {
      rethrow;
    } on DioException catch (e) {
      if (cancelToken.isCancelled || CancelToken.isCancel(e)) {
        throw const SyncCancelled();
      }
      throw _mapError(e, '下载本地书');
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
    }
  }

  @override
  Future<void> delete(String name) async {
    try {
      await _client.dio.deleteUri<dynamic>(
        _fileUri(name),
        options: Options(
          headers: _client.authHeaders(),
          validateStatus: (s) =>
              s == 200 || s == 204 || s == 404,
        ),
      );
    } on DioException catch (e) {
      throw _mapError(e, '删除远端文件');
    }
  }

  SyncStoreException _mapError(DioException e, String action) {
    final status = e.response?.statusCode;
    if (status == 401) {
      return const SyncStoreException('同步登录已过期，请前往「备份与同步」重新登录');
    }
    if (status == 403 || status == 413) {
      return SyncStoreException.file(
        status == 413 ? '同步文件超出服务器大小限制' : '$action被服务器拒绝（HTTP 403）',
      );
    }
    if (status != null) {
      return SyncStoreException('$action失败（HTTP $status）');
    }
    return SyncStoreException('$action失败，请检查网络连接');
  }
}
