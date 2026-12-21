import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/database/dao/book_source_dao.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/core/models/source/source_site.dart';
import 'package:night_reader/core/network/cloudflare.dart';
import 'package:night_reader/core/source/public_book.dart';
import 'package:night_reader/core/source/public_chapter_page.dart';
import 'package:night_reader/core/source/public_pages.dart';
import 'package:night_reader/core/source/static_source.dart';

import 'agent_services.dart';
import 'source_inference.dart';

enum GeneratedSourceStatus { created, enabledExisting, alreadyEnabled }

/// 只有明确的验证页才提示用户打开浏览器。
class SourceVerificationRequired extends AgentFailure {
  const SourceVerificationRequired({
    required this.uri,
    required this.statusCode,
  }) : super('目标网站需要人机验证（HTTP $statusCode）。仅支持可公开访问的静态网页。');

  final Uri uri;
  final int statusCode;
}

AgentFailure publicPageFailure(PublicPageHttpException error) {
  final code = error.statusCode;
  if (error.isChallenge && PublicPages.valid(error.uri)) {
    return SourceVerificationRequired(uri: error.uri, statusCode: code);
  }
  final host = error.uri.host;
  if (error.blocked == BlockedPage.blocked) {
    return AgentFailure('$host 已限制当前网络访问（HTTP $code）。请检查网站的访问限制。');
  }
  return AgentFailure(switch (code) {
    403 => '$host 拒绝访问（HTTP 403）。请确认该页面无需登录即可公开阅读。',
    429 => '$host 请求过于频繁（HTTP 429），请稍后重试。',
    503 => '$host 暂时不可用（HTTP 503），请稍后重试。',
    _ => '访问 $host 失败（HTTP $code）。',
  });
}

class GeneratedSourceResult {
  const GeneratedSourceResult({required this.source, required this.status});

  final BookSource source;
  final GeneratedSourceStatus status;
}

/// Generation outlives the chat request. Never borrow its HTTP clients or
/// hold a database transaction open while consulting the model or website.
class GeneratedSources {
  GeneratedSources(this.dao);
  final BookSourceDao dao;

  /// Refresh an open source manager only after a successful commit.
  static final applied = ValueNotifier<int>(0);
  static final _busy = <String>{};
  static final _retryAfter = <String, DateTime>{};

  static SourceSample? sampleOf(BookSource source) {
    if (!StaticSource.handles(source) || !source.enabled) return null;
    try {
      final title = source.ruleSearch?.checkKeyWord;
      if (title == null || title.isEmpty) return null;
      if (jsonDecode(source.ruleBookInfo?.init ?? '') case [
        final String index,
        final String chapter,
      ]) {
        final detail = Uri.parse(index);
        if (!PublicPages.valid(detail) ||
            StaticSource.id(detail, source.sourceKind) !=
                source.bookSourceUrl) {
          return null;
        }
        return (
          title: title,
          kind: source.sourceKind,
          detail: detail,
          chapter: Uri.parse(chapter),
        );
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  void failed(BookSource source) {
    final sample = sampleOf(source);
    if (sample == null) return;
    final key = source.bookSourceUrl;
    final now = DateTime.now();
    _retryAfter.removeWhere((_, until) => !until.isAfter(now));
    if (_retryAfter.containsKey(key) || _busy.contains(key)) return;
    _retryAfter[key] = now.add(const Duration(hours: 6));
    unawaited(schedule(sample, failedSource: source));
  }

  Future<void> schedule(
    SourceSample sample, {
    BookSource? failedSource,
    String? endpoint,
    SessionModel? modelChoice,
  }) async {
    final key = StaticSource.id(sample.detail, sample.kind);
    if (!_busy.add(key)) return;
    final token = CancelToken();
    final deadline = Timer(const Duration(minutes: 5), token.cancel);
    AgentServices? agent;
    PublicPages? web;
    try {
      final config = (await AgentConfig.load()).forSession(modelChoice);
      if (!config.configured ||
          config.engine == SearchEngine.disabled ||
          endpoint != null && config.identity != endpoint) {
        return;
      }
      agent = AgentServices(config);
      web = PublicPages(token);
      await ensure(
        sample,
        SourceInference(agent, web, token),
        failedSource: failedSource,
        stillConfigured: () async {
          final current = (await AgentConfig.load()).forSession(modelChoice);
          return current.identity == config.identity &&
              current.key == config.key &&
              current.searchKey == config.searchKey;
        },
      );
    } catch (_) {
      // Includes disposal, cancellation, unsupported sites and invalid replies.
      // Never log raw responses, request URLs or credentials.
    } finally {
      deadline.cancel();
      web?.close();
      agent?.close();
      _busy.remove(key);
    }
  }

  /// 用户在 AI 找书结果上主动点击「加入源」：让 AI 分析网站结构，生成并启用书源。
  /// 如果同域名同类型书源已存在：已启用则直接提示，未启用则启用之（若是失效 AI 源则重新生成）。
  Future<GeneratedSourceResult> generateAndEnable(
    SourceSample sample, {
    String? endpoint,
    SessionModel? modelChoice,
    CancelToken? cancelToken,
    AgentActivityCallback? onActivity,
    Map<Uri, PublicChapterPage>? preloadedPages,
  }) async {
    if (!PublicPages.valid(sample.detail) ||
        !PublicPages.valid(sample.chapter) ||
        sample.detail.origin != sample.chapter.origin ||
        sample.detail == sample.chapter ||
        sample.title.isEmpty ||
        sample.title.length > 120 ||
        ![BookSourceKind.novel, BookSourceKind.comic].contains(sample.kind)) {
      throw const AgentFailure('当前结果的网页链接无效，无法生成书源。');
    }

    final key = StaticSource.id(sample.detail, sample.kind);
    if (!_busy.add(key)) {
      throw const AgentFailure('正在为该站点生成书源，请稍候…');
    }

    final token = cancelToken ?? CancelToken();
    final deadline = Timer(const Duration(minutes: 4), token.cancel);
    AgentServices? agent;
    PublicPages? web;
    try {
      onActivity?.call(
        AgentActivity(
          kind: AgentActivityKind.inspecting,
          title: '检查本地是否已有该站点书源',
          detail: sample.detail.host,
        ),
      );
      final matches = (await dao.getAllPart())
          .where(
            (s) =>
                !PublicBook.isPublicOrigin(s.bookSourceUrl) &&
                siteHost(s.bookSourceUrl) == sample.detail.host &&
                s.sourceKind == sample.kind,
          )
          .toList();

      if (token.isCancelled) throw token.cancelError!;
      if (matches.isNotEmpty) {
        final enabledMatch = matches.where((s) => s.enabled).firstOrNull;
        if (enabledMatch != null) {
          final existing = await dao.getByUrl(enabledMatch.bookSourceUrl);
          if (existing != null &&
              (!StaticSource.handles(existing) ||
                  existing.runtimeHealth == SourceRuntimeHealth.healthy)) {
            onActivity?.call(
              AgentActivity(
                kind: AgentActivityKind.verifying,
                title: '已存在启用中的书源「${existing.bookSourceName}」',
                done: true,
              ),
            );
            return GeneratedSourceResult(
              source: existing,
              status: GeneratedSourceStatus.alreadyEnabled,
            );
          }
        } else {
          final existing = await dao.getByUrl(matches.first.bookSourceUrl);
          if (existing != null &&
              (!StaticSource.handles(existing) ||
                  existing.runtimeHealth == SourceRuntimeHealth.healthy)) {
            if (token.isCancelled) throw token.cancelError!;
            existing
              ..enabled = true
              ..lastUpdateTime = DateTime.now().millisecondsSinceEpoch;
            await dao.upsert(existing);
            applied.value++;
            onActivity?.call(
              AgentActivity(
                kind: AgentActivityKind.verifying,
                title: '已启用本地书源「${existing.bookSourceName}」',
                done: true,
              ),
            );
            return GeneratedSourceResult(
              source: existing,
              status: GeneratedSourceStatus.enabledExisting,
            );
          }
        }
      }
      onActivity?.call(
        AgentActivity(
          kind: AgentActivityKind.inspecting,
          title: '本地暂无可用书源，准备由 AI 生成',
          done: true,
        ),
      );

      final config = (await AgentConfig.load()).forSession(modelChoice);
      if (!config.configured) {
        throw const AgentFailure('请先在设置中配置 AI 服务后再生成书源。');
      }
      if (endpoint != null && config.identity != endpoint) {
        throw const AgentFailure('AI 服务配置已变更，请重新打开对话后再试。');
      }

      agent = AgentServices(config);
      web = PublicPages(token);
      final inference = SourceInference(
        agent,
        web,
        token,
        onActivity: onActivity,
      );
      final fresh = await inference.generate(
        sample,
        preloadedPages: preloadedPages,
      );
      fresh.enabled = true;

      onActivity?.call(
        AgentActivity(
          kind: AgentActivityKind.verifying,
          title: '写入书源数据库并启用',
          detail: fresh.bookSourceName,
        ),
      );
      final saved = await dao.transaction(() async {
        final current = await dao.getByUrl(fresh.bookSourceUrl);
        if (token.isCancelled) throw token.cancelError!;
        final target = current ?? fresh;
        target
          ..bookSourceName = current == null
              ? fresh.bookSourceName
              : current.bookSourceName
          ..searchUrl = fresh.searchUrl
          ..ruleSearch = fresh.ruleSearch
          ..ruleBookInfo = fresh.ruleBookInfo
          ..ruleToc = fresh.ruleToc
          ..ruleContent = fresh.ruleContent
          ..enabled = true
          ..removeInvalidGroups()
          ..removeErrorComment()
          ..lastUpdateTime = DateTime.now().millisecondsSinceEpoch;
        await dao.upsert(target);
        if (token.isCancelled) throw token.cancelError!;
        return target;
      });

      applied.value++;
      onActivity?.call(
        AgentActivity(
          kind: AgentActivityKind.verifying,
          title: '已写入并启用书源「${saved.bookSourceName}」',
          done: true,
        ),
      );
      return GeneratedSourceResult(
        source: saved,
        status: GeneratedSourceStatus.created,
      );
    } on AgentFailure catch (e) {
      onActivity?.call(
        AgentActivity(
          kind: AgentActivityKind.error,
          title: e.message,
          done: true,
        ),
      );
      rethrow;
    } on FormatException catch (e) {
      final msg = e.message.trim();
      final readable = msg.isEmpty
          ? '该站点结构暂不支持自动生成静态书源（可能缺少公开站内搜索或需要动态渲染）。'
          : '生成书源失败：${UiLanguageText.toSimplified(msg)}';
      onActivity?.call(
        AgentActivity(
          kind: AgentActivityKind.error,
          title: readable,
          done: true,
        ),
      );
      throw AgentFailure(readable);
    } on PublicPageHttpException catch (e) {
      final failure = publicPageFailure(e);
      onActivity?.call(
        AgentActivity(
          kind: AgentActivityKind.error,
          title: failure.message,
          detail: e.uri.host,
          done: true,
        ),
      );
      throw failure;
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      final readable = CancelToken.isCancel(e)
          ? '生成书源已取消或超时，请稍后重试。'
          : switch (code) {
              final c? => '访问目标网站失败（HTTP $c），请稍后重试。',
              null => '访问目标网站失败，请检查网络后重试。',
            };
      onActivity?.call(
        AgentActivity(
          kind: AgentActivityKind.error,
          title: readable,
          done: true,
        ),
      );
      throw AgentFailure(readable);
    } finally {
      deadline.cancel();
      web?.close();
      agent?.close();
      _busy.remove(key);
    }
  }

  Future<BookSource?> _existing(SourceSample sample) async {
    final matches = (await dao.getAllPart()).where(
      (s) =>
          siteHost(s.bookSourceUrl) == sample.detail.host &&
          s.sourceKind == sample.kind,
    );
    if (matches.isEmpty) return null;
    if (matches.length != 1) throw const FormatException('保留已有書源');
    final source = await dao.getByUrl(matches.single.bookSourceUrl);
    if (source == null) throw const FormatException();
    return source;
  }

  static bool _same(BookSource? a, BookSource? b) =>
      a?.lastCheckTime == b?.lastCheckTime &&
      jsonEncode(a?.toJson()) == jsonEncode(b?.toJson());

  Future<BookSource?> ensure(
    SourceSample sample,
    SourceInference inference, {
    BookSource? failedSource,
    Future<bool> Function()? stillConfigured,
  }) async {
    if (!PublicPages.valid(sample.detail) ||
        !PublicPages.valid(sample.chapter) ||
        sample.detail.origin != sample.chapter.origin ||
        sample.detail == sample.chapter ||
        sample.title.isEmpty ||
        sample.title.length > 120 ||
        ![BookSourceKind.novel, BookSourceKind.comic].contains(sample.kind)) {
      return null;
    }
    final before = await _existing(sample);
    if (failedSource != null && !_same(before, failedSource)) return null;
    if (before != null &&
        (!StaticSource.handles(before) ||
            !before.enabled ||
            failedSource == null &&
                before.runtimeHealth == SourceRuntimeHealth.healthy)) {
      return before;
    }
    final fresh = await inference.generate(sample);
    final result = await dao.transaction(() async {
      if (stillConfigured != null && !await stillConfigured()) return null;
      final current = await _existing(sample);
      if (!_same(current, before) || inference.token.isCancelled) return null;
      final id = fresh.bookSourceUrl;
      if (current == null && await dao.getByUrl(id) != null ||
          current != null && current.bookSourceUrl != id) {
        return null;
      }
      final saved = current ?? fresh;
      saved
        ..searchUrl = fresh.searchUrl
        ..ruleSearch = fresh.ruleSearch
        ..ruleBookInfo = fresh.ruleBookInfo
        ..ruleToc = fresh.ruleToc
        ..ruleContent = fresh.ruleContent
        ..removeInvalidGroups()
        ..removeErrorComment()
        ..lastUpdateTime = DateTime.now().millisecondsSinceEpoch;
      await dao.upsert(saved);
      if (inference.token.isCancelled) throw inference.token.cancelError!;
      return saved;
    });
    if (result != null) applied.value++;
    return result;
  }
}
