import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:night_reader/core/database/dao/book_source_dao.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/core/models/source/source_site.dart';
import 'package:night_reader/core/source/public_pages.dart';
import 'package:night_reader/core/source/static_source.dart';

import 'agent_services.dart';
import 'source_inference.dart';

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
  }) async {
    final key = StaticSource.id(sample.detail, sample.kind);
    if (!_busy.add(key)) return;
    final token = CancelToken();
    final deadline = Timer(const Duration(minutes: 5), token.cancel);
    AgentServices? agent;
    PublicPages? web;
    try {
      final config = await AgentConfig.load();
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
          final current = await AgentConfig.load();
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
      if (inference.token.isCancelled) throw const FormatException();
      return saved;
    });
    if (result != null) applied.value++;
    return result;
  }
}
