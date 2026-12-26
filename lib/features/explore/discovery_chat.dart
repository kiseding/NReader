import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/models/book/book.dart';
import 'package:night_reader/core/models/search/search_book.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/core/models/source/source_site.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';
import 'package:night_reader/core/reader_agent/generated_sources.dart';
import 'package:night_reader/core/reader_agent/night_reader_chat_model.dart';
import 'package:night_reader/core/reader_agent/source_inference.dart';
import 'package:night_reader/core/source/public_book.dart';
import 'package:night_reader/core/source/public_chapter_page.dart';
import 'package:night_reader/features/about/external_url_launcher.dart';
import 'package:night_reader/features/book_detail/book_detail_page.dart';
import 'package:night_reader/features/bookshelf/ai_shelf.dart';
import 'package:night_reader/features/bookshelf/bookshelf_provider.dart';
import 'package:night_reader/features/reader/session/reader_open_target.dart';
import 'package:night_reader/features/search/search_page.dart';
import 'package:night_reader/features/settings/agent_settings_page.dart';
import 'package:night_reader/features/settings/agent_model_picker.dart';
import 'package:night_reader/features/source_login/public_verification_page.dart';
import 'package:night_reader/shared/layout/readable_width.dart';
import 'package:night_reader/shared/navigation/book_open_route.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/theme/app_tokens.dart';
import 'package:night_reader/shared/widgets/book/book_cover_widget.dart';
import 'package:night_reader/shared/widgets/cards/app_badge.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/glass/glass_menu.dart';
import 'package:night_reader/shared/widgets/loading_spinner.dart';
import 'package:night_reader/shared/widgets/popups/app_dialogs.dart';
import 'package:night_reader/shared/widgets/popups/app_notice.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'chat_catalog.dart';
import 'chat_reply.dart';
import 'chat_session_store.dart';
import 'explore_page.dart';
import 'mobile_catalog.dart';
import 'personal_library.dart';
import 'reader_agent.dart';

enum _Action { library, sources, settings }

enum _ChatWorkKind {
  novel('小说', Icons.auto_stories_outlined, '输入小说名或想看的类型…'),
  comic('漫画', Icons.collections_outlined, '输入漫画名或想看的类型…'),
  audio('有声书', Icons.headphones_outlined, '输入有声书名或想听的类型…');

  const _ChatWorkKind(this.label, this.icon, this.hint);

  final String label;
  final IconData icon;
  final String hint;

  static _ChatWorkKind fromName(String? raw) =>
      values.where((v) => v.name == raw).firstOrNull ?? _ChatWorkKind.novel;
}

class DiscoveryChat extends StatefulWidget {
  const DiscoveryChat({
    super.key,
    this.ask,
    this.initialQuery = '',
    this.lookup,
    this.generateSource,
    this.launcher,
    this.shelfMode = false,
    this.createServices,
  });

  final bool shelfMode;
  final AgentServices Function(AgentConfig)? createServices;
  final String initialQuery;
  final Future<String> Function(List<AgentMessage>, CancelToken)? ask;
  final CatalogLookup? lookup;
  final Future<GeneratedSourceResult> Function(SourceSample, CancelToken)?
  generateSource;
  final Future<bool> Function(Uri)? launcher;

  @override
  State<DiscoveryChat> createState() => _DiscoveryChatState();
}

class _DiscoveryChatState extends State<DiscoveryChat> {
  static const _uuid = Uuid();
  static const _contextPresets = AgentConfig.contextLengthPresets;
  static const _preferredKindKey = 'reader_agent.preferred_kind';

  _ChatWorkKind _preferredKind = _ChatWorkKind.novel;

  final _draft = TextEditingController();
  final _scroll = ScrollController();
  final _library = PersonalLibrary();
  final _sessionStore = ChatSessionStore();

  List<AiChatSession> _sessions = [];
  bool _restoringSession = false;
  late AiChatSession _activeSession = _sessionStore.newSession();
  final List<AiChatTurn> _turns = [];

  /// 内存缓存已核对的 catalog（按 turnId），用于「加入书架」立即保存。
  final Map<String, ChatCatalog> _liveCatalogs = {};
  final _selectedSite = <String, String>{};

  /// 正在展开「思考与执行过程」的 turnId 集合。
  final Set<String> _expandedProcessTurns = {};

  /// 正在加入书架的 turnId 集合。
  final Set<String> _addingTurnIds = {};

  /// 正在生成并启用书源的站点键（host|kind）。
  final Map<String, CancelToken> _sourceRequests = {};

  void _cancelSourceRequests() {
    for (final request in _sourceRequests.values) {
      request.cancel();
    }
    _sourceRequests.clear();
    _sourceGenTicker?.cancel();
    _sourceGenTicker = null;
    _sourceGenWatches.clear();
    _sourceGenActivities.clear();
    _sourceGenElapsedMs.clear();
    _sourceGenFailed.clear();
    _expandedSourceGenKeys.clear();
  }

  /// 每个站点「加入源」过程中的 AI 工具调用/读写日志与计时（默认折叠）。
  final Map<String, List<AgentActivity>> _sourceGenActivities = {};
  final Map<String, int> _sourceGenElapsedMs = {};
  final Map<String, bool> _sourceGenFailed = {};
  final Set<String> _expandedSourceGenKeys = {};
  final Map<String, Stopwatch> _sourceGenWatches = {};
  Timer? _sourceGenTicker;

  /// 已在软件中启用的书源站点键（host|kind）。
  Set<String> _enabledSourceKeys = {};

  AgentProfiles _profiles = const AgentProfiles.empty();
  AgentConfig get _profileConfig =>
      _profiles.find(_activeSession.apiId) ?? const AgentConfig();
  AgentConfig get _config {
    final profile = _profileConfig;
    final model = _activeSession.apiModel;
    if (model == null) return profile;
    return profile.acceptsModelId(model)
        ? profile.copyWith(model: model)
        : const AgentConfig();
  }

  bool get _needsReselection =>
      _activeSession.modelChoice != null && !_config.configured;
  CancelToken? _token;
  String? _pending;
  String? _error;
  String? get _endpoint => _config.configured ? _config.identity : null;
  String? _reading;
  List<Book> _books = const [];

  /// 当前正在执行的实时活动时间线。
  final List<AgentActivity> _liveActivities = [];
  bool _liveProcessExpanded = false;
  Stopwatch? _activeWatch;
  Timer? _elapsedTicker;
  int _elapsedMs = 0;

  bool get _persistEnabled => widget.ask == null && widget.lookup == null;

  @override
  void initState() {
    super.initState();
    _draft.text = widget.initialQuery;
    unawaited(_initData());
  }

  Future<void> _initData() async {
    await Future.wait([
      _reloadConfig(),
      _loadPreferredKind(),
      _reloadShelf(),
      _reloadEnabledSources(),
      if (_persistEnabled) _loadSessions(),
    ]);
  }

  Future<void> _loadPreferredKind() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_preferredKindKey);
      final value = _ChatWorkKind.fromName(saved);
      if (mounted && value != _preferredKind) {
        setState(() => _preferredKind = value);
      }
    } catch (_) {}
  }

  Future<void> _selectPreferredKind(_ChatWorkKind next) async {
    if (next == _preferredKind) return;
    unawaited(HapticFeedback.selectionClick());
    setState(() => _preferredKind = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_preferredKindKey, next.name);
    } catch (_) {}
  }

  String _sourceKey(String host, BookSourceKind kind) => '$host|${kind.name}';

  Future<void> _reloadEnabledSources() async {
    try {
      final provider = context.read<BookshelfProvider>();
      final parts = await provider.sourceDao.getAllPart();
      final keys = <String>{
        for (final s in parts)
          if (s.enabled && !PublicBook.isPublicOrigin(s.bookSourceUrl))
            if (siteHost(s.bookSourceUrl) case final host? when host.isNotEmpty)
              _sourceKey(host, s.sourceKind),
      };
      if (mounted) setState(() => _enabledSourceKeys = keys);
    } catch (_) {}
  }

  Future<bool> _reloadConfig() async {
    try {
      final loaded = await AgentProfiles.load();
      if (mounted) setState(() => _profiles = loaded);
      return true;
    } catch (_) {
      if (mounted) setState(() => _profiles = const AgentProfiles.empty());
      return false;
    }
  }

  Future<void> _loadSessions() async {
    _restoringSession = true;
    final initialId = _activeSession.id;
    try {
      final list = await _sessionStore.loadAll();
      final activeId = await _sessionStore.getActiveSessionId();
      if (!mounted || _activeSession.id != initialId) return;
      _sessions = list;
      if (list.isNotEmpty) {
        final target = activeId == null
            ? list.first
            : list.where((s) => s.id == activeId).firstOrNull ?? list.first;
        _activeSession = target;
        _turns
          ..clear()
          ..addAll(target.turns);
      }
    } catch (_) {
      if (mounted) _error = '无法读取会话，请重新打开对话。';
    } finally {
      if (mounted) setState(() => _restoringSession = false);
    }
  }

  Future<void> _persistActiveSession() async {
    if (!_persistEnabled) return;
    final title = _turns.isNotEmpty && _activeSession.title == '新对话'
        ? ChatSessionStore.deriveTitle(_turns.first.question)
        : _activeSession.title;
    final updated = _activeSession.copyWith(
      title: title,
      turns: List.of(_turns),
      updatedAt: DateTime.now(),
    );
    _activeSession = updated;
    final list = await _sessionStore.saveSession(updated);
    if (_activeSession.id == updated.id) {
      await _sessionStore.setActiveSessionId(updated.id);
    }
    if (mounted) setState(() => _sessions = list);
  }

  Future<void> _reloadShelf() async {
    try {
      final provider = context.read<BookshelfProvider>();
      final aiBooks = await AiShelf(provider).books();
      final allBooks = provider.books;
      final merged = <String, Book>{
        for (final b in allBooks) b.bookUrl: b,
        for (final b in aiBooks) b.bookUrl: b,
      };
      if (mounted) setState(() => _books = merged.values.toList());
    } catch (_) {
      if (mounted && widget.shelfMode) {
        setState(() => _error = '无法读取 AI 书架');
      }
    }
  }

  Book? _findInShelf({String? bookUrl, String? title, String? kind}) {
    if (bookUrl != null && bookUrl.isNotEmpty) {
      final direct = _books.where((b) => b.bookUrl == bookUrl).firstOrNull;
      if (direct != null) return direct;
    }
    if (title != null && title.isNotEmpty) {
      final key = publicKey(title);
      return _books
          .where(
            (b) =>
                publicKey(b.name) == key &&
                (kind == null || b.bookKind.name == kind),
          )
          .firstOrNull;
    }
    return null;
  }

  void _recordActivity(AgentActivity activity) {
    if (!mounted) return;
    setState(() {
      if (activity.done && _liveActivities.isNotEmpty) {
        // 将同类型的上一条进行中步骤标记为完成或替换，保持列表简洁清晰。
        final idx = _liveActivities.lastIndexWhere(
          (a) => !a.done && a.kind == activity.kind,
        );
        if (idx >= 0) {
          _liveActivities[idx] = activity;
          return;
        }
      }
      // 将之前的普通思考中步骤自动收敛为完成态。
      for (var i = 0; i < _liveActivities.length; i++) {
        if (!_liveActivities[i].done &&
            _liveActivities[i].kind == AgentActivityKind.thinking &&
            activity.kind != AgentActivityKind.thinking) {
          _liveActivities[i] = _liveActivities[i].copyWith(done: true);
        }
      }
      _liveActivities.add(activity);
    });
    _bottom();
  }

  void _startTicker() {
    _activeWatch = Stopwatch()..start();
    _elapsedMs = 0;
    _elapsedTicker?.cancel();
    _elapsedTicker = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (!mounted || _activeWatch == null) return;
      setState(() => _elapsedMs = _activeWatch!.elapsedMilliseconds);
    });
  }

  int _stopTicker() {
    _elapsedTicker?.cancel();
    _elapsedTicker = null;
    final ms = _activeWatch?.elapsedMilliseconds ?? 0;
    _activeWatch?.stop();
    _activeWatch = null;
    return ms;
  }

  Future<void> _resume(
    String title, {
    String? url,
    String? chapterUrl,
    bool? switchSource,
    int? chapter,
  }) async {
    if (_token != null) return;
    final token = CancelToken();
    final provider = context.read<BookshelfProvider>();
    final shelf = AiShelf(provider);
    setState(() {
      _token = token;
      _error = null;
      _reading = '正在打开书籍…';
    });
    _bottom();
    try {
      final books = await shelf.books();
      if (!mounted || token.isCancelled) return;
      final all = <String, Book>{
        for (final b in provider.books) b.bookUrl: b,
        for (final b in books) b.bookUrl: b,
      };
      _books = all.values.toList();
      final matches = url == null
          ? await AiShelf.matches(books, title)
          : _books.where((b) => b.bookUrl == url).toList();
      if (!mounted || token.isCancelled) return;
      if (matches.isEmpty) {
        _error = books.isEmpty
            ? '书架中还没有相关书籍。找到书后点击「加入书架」即可开始阅读。'
            : '书架中找不到这本书。';
        return;
      }
      Book? book = matches.first;
      if (matches.length > 1) {
        book = await showAppActionSheet<Book>(
          context: context,
          title: switchSource == null ? '要继续读哪一本？' : '要选哪一本？',
          actions: [
            for (final choice in matches)
              AppSheetAction(
                value: choice,
                label: choice.name,
                subtitle: _summary(choice),
              ),
          ],
        );
      }
      if (!mounted || book == null || token.isCancelled) return;
      final selected = book;
      if (switchSource != null) {
        final catalog = MobileCatalog(
          shelf,
          endpoint: _endpoint,
          modelChoice: _activeSession.modelChoice,
        );
        if (selected.isLocal) {
          _error = '本地书没有在线书源。';
          return;
        }
        if (switchSource) {
          setState(() => _reading = '正在找《${selected.name}》的其他来源…');
          final saved = await catalog.switchSource(
            selected,
            token,
            chapter: chapter,
          );
          if (!mounted || token.isCancelled) return;
          _error = '《${saved.name}》这一章已换至 ${saved.originName}，保留原阅读位置。';
        } else {
          setState(() => _reading = '正在检查《${selected.name}》的更新…');
          final result = PublicBook.owns(selected)
              ? await catalog.check(selected, token)
              : await provider.checkBookUpdate(selected);
          if (!mounted || token.isCancelled) return;
          _error = result.failed
              ? '暂时无法确认更新。'
              : result.hasUpdate
              ? '《${selected.name}》目录新增 ${result.newChapterCount} 章。'
              : '《${selected.name}》目录没有新增章节。';
        }
        await _reloadShelf();
        return;
      }
      setState(
        () => _reading = book!.isLocal ? '正在打开本地书…' : '正在检查《${book.name}》最新章节…',
      );
      final index = chapterUrl == null
          ? null
          : await shelf.chapterIndex(selected, chapterUrl);
      if (chapterUrl != null && index == null) {
        _error = '章节已变更或无法免费阅读，请重新查询。';
        return;
      }
      final checking = CancelToken();
      final result = index != null
          ? (book: selected, notice: '打开《${selected.name}》')
          : await shelf.resume(
              selected.bookUrl,
              token,
              explicitSelection: url != null,
              check: PublicBook.owns(selected)
                  ? (b) => MobileCatalog(
                      shelf,
                      endpoint: _endpoint,
                      modelChoice: _activeSession.modelChoice,
                    ).check(b, checking)
                  : null,
            );
      checking.cancel();
      if (!mounted ||
          token.isCancelled ||
          ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      if (result == null) {
        _error = '书籍或书源已变更，请重新选书。';
        return;
      }
      _error = null;
      AppNotice.of(context).show(result.notice);
      await Navigator.of(context).push(
        BookOpenRoute(
          book: result.book,
          openTarget: index == null
              ? ReaderOpenTarget.resume(result.book)
              : ReaderOpenTarget.chapterStart(index),
        ),
      );
      if (mounted) await provider.loadBooks();
      if (mounted) await _reloadShelf();
    } catch (error) {
      if (mounted && !token.isCancelled) {
        _error = switch (switchSource) {
          true =>
            error is CatalogFailure ? error.message : '暂时找不到可核对的其他来源，保留原书源和进度。',
          false => error is CatalogFailure ? error.message : '暂时无法确认更新，已保留原目录。',
          null => '无法打开这本书，请检查书架与下载内容。',
        };
      }
    } finally {
      if (mounted && identical(token, _token)) {
        setState(() {
          _token = null;
          _reading = null;
        });
      }
    }
  }

  /// 直接打开阅读器预览/阅读，不自动将书加入书架。
  Future<void> _readWithoutAdding(
    AiChatTurn turn,
    ChatCatalog catalog, {
    String? chapterUrl,
  }) async {
    final copy = catalog.shelfCopy;
    if (copy == null) {
      final firstUri = catalog.entries.firstOrNull?.url ?? catalog.index;
      if (firstUri != null) {
        await launchExternalUrlWithFeedback(
          context,
          firstUri.toString(),
          launcher: widget.launcher,
        );
      } else {
        AppNotice.of(context).show('此结果暂不支持直接阅读。');
      }
      return;
    }

    // 若已在书架中，则按书架记录恢复阅读位置。
    final existing = _findInShelf(
      bookUrl: copy.info.bookUrl,
      title: copy.info.name,
      kind: copy.info.bookKind.name,
    );
    final otherSite =
        existing != null && _differentSite(turn, catalog, existing);
    if (existing != null && !otherSite) {
      await _resume('', url: existing.bookUrl, chapterUrl: chapterUrl);
      return;
    }

    try {
      final provider = context.read<BookshelfProvider>();
      if (PublicBook.owns(copy.info) &&
          await provider.sourceDao.getByUrl(copy.info.origin) == null) {
        await provider.sourceDao.upsert(PublicBook.source(copy.info));
      }
      if (!mounted) return;
      final previewUrl = otherSite
          ? '${copy.info.bookUrl}#preview-${Uri.encodeComponent(catalog.source)}'
          : copy.info.bookUrl;
      final toc = otherSite
          ? [for (final row in copy.toc) row.copyWith(bookUrl: previewUrl)]
          : copy.toc;
      final targetUrl = chapterUrl ?? catalog.entries.firstOrNull?.chapterUrl;
      var startIndex = targetUrl == null
          ? 0
          : toc.indexWhere((c) => c.url == targetUrl);
      if (startIndex < 0) startIndex = 0;

      final previewBook = copy.info.copyWith(
        bookUrl: previewUrl,
        isInBookshelf: false,
        group: 0,
        totalChapterNum: toc.length,
        latestChapterTitle: toc.isNotEmpty ? toc.last.title : null,
      );
      await Navigator.of(context).push(
        BookOpenRoute(
          book: previewBook,
          openTarget: ReaderOpenTarget.chapterStart(startIndex),
          initialChapters: toc,
        ),
      );
      if (mounted) await provider.loadBooks();
      if (mounted) await _reloadShelf();
    } catch (_) {
      if (mounted) {
        AppNotice.of(context).show('无法打开阅读，请稍后重试。');
      }
    }
  }

  /// 用户手动点击「加入书架」才将 AI 找到的书写入书架数据库（不再自动入架）。
  Future<Book?> _addToShelf(AiChatTurn turn, ChatCatalog catalog) async {
    final copy = catalog.shelfCopy;
    if (copy == null) {
      AppNotice.of(context).show('此结果仅有外部链接，无法直接加入书架。');
      return null;
    }
    if (_addingTurnIds.contains(turn.id)) return null;
    setState(() => _addingTurnIds.add(turn.id));
    final token = CancelToken();
    try {
      final provider = context.read<BookshelfProvider>();
      final shelf = AiShelf(provider);
      final existing = await MobileCatalog(shelf).existingCopy(catalog);
      Book savedBook;
      if (existing != null && existing.shelfCopy != null) {
        savedBook = existing.shelfCopy!.info;
        if (mounted) AppNotice.of(context).show('《${savedBook.name}》已在书架中');
      } else if (copy.info.bookKind == BookSourceKind.audio) {
        final audioBook = copy.info.copyWith(
          isInBookshelf: true,
          syncTime: DateTime.now().millisecondsSinceEpoch,
          totalChapterNum: copy.toc.length,
          latestChapterTitle: copy.toc.isNotEmpty ? copy.toc.last.title : null,
        );
        await provider.bookDao.saveJoinedShelf(audioBook);
        await provider.chapterDao.insertChapters(copy.toc);
        savedBook = audioBook;
        if (mounted) {
          AppNotice.of(context).show('已将《${savedBook.name}》加入书架');
        }
      } else {
        savedBook = await shelf.save(
          copy.info,
          copy.toc,
          token: token,
          checkedAgainst: catalog.checkedAgainst,
          verifiedText: catalog.verifiedText,
        );
        if (mounted) {
          AppNotice.of(context).show('已将《${savedBook.name}》加入书架');
        }
      }
      await provider.loadBooks();
      await _reloadShelf();
      return savedBook;
    } on FormatException {
      if (mounted) {
        AppNotice.of(context).show('目录或图片已变更，请重试查询后再加入书架。');
      }
      return null;
    } catch (_) {
      if (mounted) {
        AppNotice.of(context).show('无法加入书架，请确认书架分组未满。');
      }
      return null;
    } finally {
      if (mounted) setState(() => _addingTurnIds.remove(turn.id));
    }
  }

  void _recordSourceGenActivity(String key, AgentActivity activity) {
    if (!mounted) return;
    setState(() {
      final list = _sourceGenActivities.putIfAbsent(key, () => []);
      if (activity.done && list.isNotEmpty) {
        final idx = list.lastIndexWhere(
          (a) => !a.done && a.kind == activity.kind,
        );
        if (idx >= 0) {
          list[idx] = activity;
          return;
        }
      }
      for (var i = 0; i < list.length; i++) {
        if (!list[i].done &&
            list[i].kind == AgentActivityKind.thinking &&
            activity.kind != AgentActivityKind.thinking) {
          list[i] = list[i].copyWith(done: true);
        }
      }
      list.add(activity);
    });
  }

  void _ensureSourceGenTicker() {
    _sourceGenTicker ??= Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (!mounted) return;
      if (_sourceGenWatches.isEmpty) {
        _sourceGenTicker?.cancel();
        _sourceGenTicker = null;
        return;
      }
      setState(() {
        for (final entry in _sourceGenWatches.entries) {
          _sourceGenElapsedMs[entry.key] = entry.value.elapsedMilliseconds;
        }
      });
    });
  }

  /// 用户手动点击「加入源」：让 AI 分析当前网站并生成本软件支持的书源后启用。
  Future<void> _addSourceFromCatalog(
    AiChatTurn turn,
    ChatCatalog catalog, {
    bool allowVerifyPrompt = true,
  }) async {
    final sessionId = _activeSession.id;
    final request = CancelToken();
    // A deadline also cancels the token. Keep its failure on the original
    // card, but never show a dialog on a different page or in a new chat.
    bool ownsRequest(String key) =>
        mounted &&
        _activeSession.id == sessionId &&
        identical(_sourceRequests[key], request);
    bool current() =>
        mounted &&
        !request.isCancelled &&
        _activeSession.id == sessionId &&
        ModalRoute.of(context)?.isCurrent == true &&
        TickerMode.valuesOf(context).enabled;
    final sample = MobileCatalog.sourceSample(catalog);
    if (sample == null) {
      AppNotice.of(context).show('当前结果不支持自动生成书源。');
      return;
    }
    final key = _sourceKey(sample.detail.host, sample.kind);
    if (_sourceRequests.containsKey(key)) return;
    final watch = Stopwatch()..start();
    SourceVerificationRequired? verifyNeeded;
    setState(() {
      _sourceRequests[key] = request;
      _sourceGenActivities[key] = [
        AgentActivity(
          kind: AgentActivityKind.inspecting,
          title: '开始分析 ${sample.detail.host}…',
        ),
      ];
      _sourceGenElapsedMs[key] = 0;
      _sourceGenFailed[key] = false;
      _sourceGenWatches[key] = watch;
    });
    _ensureSourceGenTicker();
    try {
      final generate = widget.generateSource;
      final result = generate != null
          ? await generate(sample, request)
          : await GeneratedSources(context.read<BookshelfProvider>().sourceDao)
                .generateAndEnable(
                  sample,
                  endpoint: _endpoint,
                  modelChoice: _activeSession.modelChoice,
                  cancelToken: request,
                  preloadedPages: catalog.inspectedPages,
                  onActivity: (a) {
                    if (ownsRequest(key)) {
                      _recordSourceGenActivity(key, a);
                    }
                  },
                );
      if (!mounted) return;
      await _reloadEnabledSources();
      if (!mounted || !current()) return;
      final name = result.source.bookSourceName;
      final msg = switch (result.status) {
        GeneratedSourceStatus.created => '已生成并启用书源「$name」',
        GeneratedSourceStatus.enabledExisting => '已启用书源「$name」',
        GeneratedSourceStatus.alreadyEnabled => '书源「$name」已存在并启用',
      };
      AppNotice.of(context).show(msg);
    } on SourceVerificationRequired catch (e) {
      verifyNeeded = e;
      if (ownsRequest(key)) _sourceGenFailed[key] = true;
      if (!allowVerifyPrompt && mounted && current()) {
        AppNotice.of(context).show(e.message);
      }
    } on AgentFailure catch (e) {
      if (ownsRequest(key)) _sourceGenFailed[key] = true;
      if (mounted && current()) {
        AppNotice.of(context).show(e.message);
      }
    } catch (_) {
      if (ownsRequest(key)) _sourceGenFailed[key] = true;
      if (mounted && current()) {
        AppNotice.of(context).show('生成书源失败，请确认 AI 服务可用且目标网站可公开访问。');
      }
    } finally {
      watch.stop();
      // An old session may finish after the new one started the same site.
      if (ownsRequest(key)) {
        _sourceGenWatches.remove(key);
        if (_sourceGenWatches.isEmpty) {
          _sourceGenTicker?.cancel();
          _sourceGenTicker = null;
        }
        setState(() {
          _sourceGenElapsedMs[key] = watch.elapsedMilliseconds;
          final list = _sourceGenActivities[key];
          if (list != null) {
            for (var i = 0; i < list.length; i++) {
              if (!list[i].done) list[i] = list[i].copyWith(done: true);
            }
          }
          _sourceRequests.remove(key);
        });
      }
    }

    if (verifyNeeded != null && allowVerifyPrompt && current()) {
      final blocked = verifyNeeded;
      final openWebView = await showAppConfirm(
        context: context,
        title: '需要人机验证',
        message:
            '${blocked.uri.host} 要求验证。要在应用内浏览器中手动完成吗？\n验证后点右上角的勾，应用会重试一次公开访问。无需登录，网站若只允许当前浏览器访问，仍可能失败。',
        confirmLabel: '去验证',
      );
      if (!openWebView || !mounted || !current()) return;
      final route = MaterialPageRoute<bool>(
        builder: (_) => PublicVerificationPage(uri: blocked.uri),
      );
      final retry = await Navigator.of(context).push(route);
      // An opaque route can keep the chat's ticker muted until its exit ends.
      await route.completed;
      if (retry == true && current()) {
        await _addSourceFromCatalog(turn, catalog, allowVerifyPrompt: false);
      }
    }
  }

  String _metadata(Book book) => [
    context.ui(book.bookKind == BookSourceKind.comic ? '漫画' : '小说'),
    if (book.author.isNotEmpty) book.author,
    if (book.originName.isNotEmpty) book.originName,
  ].join(' · ');

  String _progress(Book book) => [
    if (book.durChapterTime > 0)
      context.ui(
        '读至 ${book.durChapterTitle ?? '第 ${book.chapterIndex + 1} ${book.bookKind == BookSourceKind.comic ? '话' : '章'}'}',
      )
    else
      context.ui('未读'),
    if (book.latestChapterTitle case final latest? when latest.isNotEmpty)
      context.ui(PublicBook.owns(book) ? '来源目录至 $latest' : '更新至 $latest'),
  ].join(' · ');

  String _summary(Book book) => '${_metadata(book)}\n${_progress(book)}';

  @override
  void dispose() {
    _token?.cancel();
    _cancelSourceRequests();
    _elapsedTicker?.cancel();
    _draft.dispose();
    _scroll.dispose();
    _library.close();
    super.dispose();
  }

  void _newSession() {
    _token?.cancel();
    _cancelSourceRequests();
    _stopTicker();
    _draft.clear();
    setState(() {
      _activeSession = _sessionStore.newSession();
      _turns.clear();
      _liveCatalogs.clear();
      _selectedSite.clear();
      _liveActivities.clear();
      _expandedProcessTurns.clear();
      _token = null;
      _pending = _error = _reading = null;
    });
    if (_persistEnabled) {
      unawaited(_sessionStore.setActiveSessionId(null));
    }
  }

  void _switchToSession(AiChatSession session) {
    _token?.cancel();
    _cancelSourceRequests();
    _stopTicker();
    setState(() {
      _activeSession = session;
      _turns
        ..clear()
        ..addAll(session.turns);
      _liveActivities.clear();
      _token = null;
      _pending = _error = _reading = null;
    });
    if (_persistEnabled) {
      unawaited(_sessionStore.setActiveSessionId(session.id));
    }
    _bottom();
  }

  Future<void> _page(Widget page) async {
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => page));
    if (mounted) {
      await Future.wait([_reloadConfig(), _reloadEnabledSources()]);
    }
  }

  Future<void> _openAgentSettings() =>
      _page(AgentSettingsPage(createServices: widget.createServices));

  Future<void> _quickPickApi() async {
    final sessionId = _activeSession.id;
    bool canChange() =>
        _activeSession.id == sessionId &&
        _token == null &&
        _sourceRequests.isEmpty;
    try {
      final profiles = await AgentProfiles.load();
      if (!mounted || !canChange()) return;
      setState(() => _profiles = profiles);
      if (profiles.entries.every((profile) => !profile.configured)) {
        await _openAgentSettings();
        return;
      }
      final selected = await pickAgentApi(
        context,
        profiles,
        sessionApiId: _activeSession.apiId,
      );
      if (!mounted || selected == null || !canChange()) return;
      final current = await AgentProfiles.load();
      if (!mounted || !canChange()) return;
      setState(() => _profiles = current);
      if (selected.isEmpty) {
        if (_activeSession.modelChoice == null) {
          return;
        }
        setState(() {
          _error = null;
          _activeSession = _activeSession.copyWith(useDefaultModel: true);
        });
        await _persistActiveSession();
        return;
      }
      final config = current.find(selected);
      if (config == null || !config.configured) {
        AppNotice.of(context).show('API 已更改或尚未配置，请重新选择。');
        return;
      }
      final selectedModel = await pickAgentModel(
        context,
        config,
        sessionModel: _activeSession.apiId == selected
            ? _activeSession.apiModel
            : null,
        sessionSelection: true,
        createServices: widget.createServices,
      );
      if (!mounted || selectedModel == null || !canChange()) return;
      final latest = await AgentProfiles.load();
      if (!mounted || !canChange()) return;
      setState(() => _profiles = latest);
      final latestConfig = latest.find(selected);
      if (latestConfig == null ||
          latestConfig.identity != config.identity ||
          selectedModel.isNotEmpty &&
              !latestConfig.acceptsModelId(selectedModel)) {
        AppNotice.of(context).show('所选 API 已更改，请重新选择 API 和模型。');
        return;
      }
      final next = (
        serviceId: selected,
        model: selectedModel.isEmpty ? null : selectedModel,
      );
      if (_activeSession.modelChoice == next) return;
      setState(() {
        _error = null;
        _activeSession = _activeSession.copyWith(modelChoice: next);
      });
      await _persistActiveSession();
    } catch (_) {
      if (mounted && canChange()) {
        AppNotice.of(context).show('无法读取 API 设置，请重试。');
      }
    }
  }

  Future<void> _quickPickReasoning() async {
    final profile = _profileConfig;
    final selected = await showAppActionSheet<ReasoningEffort>(
      context: context,
      title: '思考等级',
      message: '控制当前模型推理深度',
      actions: [
        for (final level in ReasoningEffort.values)
          AppSheetAction(
            value: level,
            label: level.label,
            subtitle: level.description,
            selected: level == _config.reasoningEffort,
          ),
      ],
    );
    if (!mounted || selected == null || selected == _config.reasoningEffort) {
      return;
    }
    await _saveProfile(profile, profile.copyWith(reasoningEffort: selected));
  }

  Future<void> _quickPickContextLength() async {
    final profile = _profileConfig;
    final selected = await showAppActionSheet<int>(
      context: context,
      title: '上下文长度',
      message: '按 Token（K）限制每次携带的历史上下文上限',
      actions: [
        for (final k in _contextPresets)
          AppSheetAction(
            value: k,
            label: AgentConfig.contextLengthLabel(k),
            selected: k == _config.contextLengthK,
          ),
      ],
    );
    if (!mounted || selected == null || selected == _config.contextLengthK) {
      return;
    }
    await _saveProfile(profile, profile.copyWith(contextLengthK: selected));
  }

  Future<void> _saveProfile(AgentConfig original, AgentConfig next) async {
    try {
      await next.save(replacing: original);
    } catch (e) {
      if (mounted) {
        AppNotice.of(context)
            .show(e is AgentFailure ? e.message : '无法保存 API 设置，请重试。');
      }
    }
    if (mounted) await _reloadConfig();
  }

  Future<void> _openSessionsSheet() async {
    if (_persistEnabled) {
      final list = await _sessionStore.loadAll();
      if (mounted) setState(() => _sessions = list);
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(borderRadius: AppRadius.topSheetXl),
      builder: (sheetContext) => _SessionsManagerSheet(
        sessions: _sessions,
        activeId: _activeSession.id,
        onSelect: (session) {
          Navigator.of(sheetContext).pop();
          _switchToSession(session);
        },
        onNew: () {
          Navigator.of(sheetContext).pop();
          _newSession();
        },
        onTogglePin: (session) async {
          final updated = session.copyWith(isPinned: !session.isPinned);
          final list = await _sessionStore.saveSession(updated);
          if (mounted) {
            setState(() {
              _sessions = list;
              if (_activeSession.id == updated.id) _activeSession = updated;
            });
          }
          return list;
        },
        onRename: (session) async {
          final ctrl = TextEditingController(text: session.title);
          final confirmed = await showAppAlert<bool>(
            context: sheetContext,
            title: '重命名会话',
            content: Padding(
              padding: const EdgeInsets.only(top: AppSpacing.sm),
              child: TextField(
                controller: ctrl,
                autofocus: true,
                maxLength: 40,
                decoration: const InputDecoration(
                  hintText: '输入新的会话标题',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            actions: const [
              AppAlertAction(label: '取消', value: false),
              AppAlertAction(label: '保存', value: true),
            ],
          );
          final nextTitle = ctrl.text.trim();
          ctrl.dispose();
          if (confirmed != true || nextTitle.isEmpty) return null;
          final updated = session.copyWith(title: nextTitle);
          final list = await _sessionStore.saveSession(updated);
          if (mounted) {
            setState(() {
              _sessions = list;
              if (_activeSession.id == updated.id) _activeSession = updated;
            });
          }
          return list;
        },
        onDelete: (session) async {
          final list = await _sessionStore.deleteSession(session.id);
          if (mounted) {
            setState(() {
              _sessions = list;
            });
            if (_activeSession.id == session.id) _newSession();
          }
          return list;
        },
        onClearUnpinned: () async {
          final confirmed = await showAppConfirm(
            context: sheetContext,
            title: '清空非置顶会话？',
            message: '已置顶的会话将会保留。',
            confirmLabel: '清空',
          );
          if (!confirmed) return null;
          final list = await _sessionStore.clearUnpinned();
          if (mounted) {
            setState(() {
              _sessions = list;
            });
            if (!_activeSession.isPinned) _newSession();
          }
          return list;
        },
      ),
    );
  }

  /// 当会话上下文接近或超出预算上限时，将早期溢出轮次自动压缩为精炼的滚动摘要。
  /// 优先调用当前配置的模型做语义浓缩；若处于离线/测试环境或模型调用失败，自动降级为本地关键信息摘要。
  Future<String> _compressContextTurns({
    required String existingSummary,
    required List<AiChatTurn> overflow,
    required AgentServices? services,
    required CancelToken token,
  }) async {
    _recordActivity(
      AgentActivity(
        kind: AgentActivityKind.arranging,
        title: '上下文接近上限，正在自动压缩早期对话…',
        detail: '压缩 ${overflow.length} 轮历史',
      ),
    );
    final localFallback = _localCompactSummary(existingSummary, overflow);
    if (services == null || token.isCancelled) {
      _recordActivity(
        AgentActivity(
          kind: AgentActivityKind.arranging,
          title: '已自动压缩 ${overflow.length} 轮早期对话',
          done: true,
        ),
      );
      return localFallback;
    }

    final transcript = StringBuffer();
    if (existingSummary.isNotEmpty) {
      transcript.writeln('【已有摘要】\n$existingSummary\n');
    }
    transcript.writeln('【新增待压缩对话】');
    for (final turn in overflow) {
      final q = discoveryText(turn.question).trim();
      final books = turn.reply.books
          .map((b) => '《${b.title}》(${b.kind})')
          .join('、');
      final ans = turn.reply.text.trim();
      final briefAns = ans.length > 160 ? '${ans.substring(0, 160)}…' : ans;
      transcript.writeln('用户：$q');
      transcript.writeln(
        '助手：${books.isNotEmpty ? '涉及作品：$books；' : ''}$briefAns',
      );
    }

    try {
      final summary = await summarizeConversation(
        services,
        token,
        '你是对话上下文压缩助手。请将已有摘要和新增对话合并浓缩为一段简洁的简体中文备忘（不超过 350 字），务必保留：讨论过的书名/作者/作品类型（小说/漫画/有声书）、用户的阅读偏好与筛选条件、已找到或已排除的来源与章节进度。只输出摘要正文，不要额外寒暄。',
        transcript.toString(),
      );
      final result = summary.isNotEmpty ? summary : localFallback;
      _recordActivity(
        AgentActivity(
          kind: AgentActivityKind.arranging,
          title: '已自动压缩 ${overflow.length} 轮早期对话',
          detail: '摘要 ${result.length} 字',
          done: true,
        ),
      );
      return result;
    } catch (_) {
      _recordActivity(
        AgentActivity(
          kind: AgentActivityKind.arranging,
          title: '已本地自动压缩 ${overflow.length} 轮早期对话',
          done: true,
        ),
      );
      return localFallback;
    }
  }

  static String _localCompactSummary(
    String existingSummary,
    List<AiChatTurn> overflow,
  ) {
    final lines = <String>[
      if (existingSummary.isNotEmpty) existingSummary.trim(),
    ];
    for (final turn in overflow) {
      final q = discoveryText(turn.question)
          .trim()
          .replaceAll(RegExp(r'\s+'), ' ');
      final shortQ = q.length > 48 ? '${q.substring(0, 48)}…' : q;
      final books = turn.reply.books.map((b) => '《${b.title}》').join('、');
      lines.add(books.isNotEmpty ? '- 问：$shortQ → $books' : '- 问：$shortQ');
    }
    final joined = lines.join('\n');
    return joined.length > 900 ? joined.substring(joined.length - 900) : joined;
  }

  /// 仅当用户输入纯粹书名（无推荐/提问/章号/对话词）时，直接跳过首轮模型意图识别，
  /// 结合左侧已选类型（小说/漫画/有声书）直接进入找书核对，省去 1~2 轮大模型往返。
  static ChatReply? _directTitleReply(
    String rawText,
    _ChatWorkKind preferredKind,
  ) {
    final trimmed = rawText.trim();
    if (trimmed.isEmpty || trimmed.contains('\n')) return null;
    if (trimmed.contains('http://') ||
        trimmed.contains('https://') ||
        trimmed.contains('://')) {
      return null;
    }
    final stripped = trimmed
        .replaceFirst(RegExp(r'^[《「『“"]'), '')
        .replaceFirst(RegExp(r'[》」』”"]$'), '')
        .trim();
    if (stripped.isEmpty || stripped.length > 24) return null;
    if (RegExp(
      r'[？?！!，,。；;：:]|推荐|推薦|类似|類似|好看|什么|什麼|怎么|怎麼|帮我|幫我|换一|換一|哪本|求推|找几|找幾|有哪些|有没有|有沒有|最新|更新|更到|第\s*\d|作者|简介|簡介|评价|評價|聊聊|介绍|介紹|为什么|為什麼|谁|誰|吗$|嗎$|呢$|吧$',
    ).hasMatch(stripped)) {
      return null;
    }
    return ChatReply('', [
      (title: stripped, author: '', kind: preferredKind.name),
    ], catalog: true);
  }

  Future<void> _send([String? choice, ChatReply? explicit]) async {
    final text = choice ?? _draft.text.trim();
    if (text.isEmpty || _token != null || _restoringSession) return;
    if (widget.shelfMode && explicit == null) {
      final command = AiShelf.maintenance(text);
      if (command != null) {
        if (choice == null) _draft.clear();
        FocusScope.of(context).unfocus();
        final recent = _turns.lastOrNull?.catalog?.shelfCopy?.info;
        final focus =
            command.title.isEmpty &&
            recent != null &&
            _books.any((b) => b.bookUrl == recent.bookUrl);
        await _resume(
          command.title,
          url: focus ? recent.bookUrl : null,
          switchSource: command.switchSource,
          chapter:
              command.chapter ??
              (focus && command.switchSource
                  ? _turns.last.reply.chapter
                  : null),
        );
        return;
      }
      final title = AiShelf.resumeTitle(text);
      if (title != null) {
        if (choice == null) _draft.clear();
        FocusScope.of(context).unfocus();
        await _resume(title);
        return;
      }
    }
    final token = CancelToken();
    setState(() {
      _token = token;
      _pending = text;
      _error = null;
      _liveActivities.clear();
      _liveProcessExpanded = false;
    });
    _startTicker();
    if (choice == null) _draft.clear();
    FocusScope.of(context).unfocus();
    _bottom();
    AgentServices? services;
    ReaderAgent? agent;
    try {
      final preferredKindHint = switch (_preferredKind) {
        _ChatWorkKind.novel => '当前读者在输入框选择了「小说」模式：除非读者在消息里明确要求漫画或有声书，否则找书和推荐默认优先按小说（kind="novel"）处理。',
        _ChatWorkKind.comic => '当前读者在输入框选择了「漫画」模式：除非读者在消息里明确要求小说或有声书，否则找书和推荐默认优先按漫画（kind="comic"）处理。',
        _ChatWorkKind.audio => '当前读者在输入框选择了「有声书」模式：除非读者在消息里明确要求小说或漫画，否则找书和推荐默认优先按有声书（kind="audio"）处理。',
      };
      final systemPrompt =
          '''你是小说、漫画与有声书阅读助手。$preferredKindHint沿用最近对话的作品和类型，用读者的语言（默认简体中文）回答。只给书名也表示想读，直接呼叫 find_chapters，每次一部。辨识分册、副标题、别名与系列归属，book.title 保留指定书名，知道作者就填 author。分册或别名务必把最常见的系列名或正式书名另填在 searchTitle，供搜索合集使用。没有指定章号时从第一章或第一话开始，chapter=1，count=1。明确要求最新章或最近几话才省略 chapter，使用 count。选择来源和整理直连在下一阶段完成。推荐作品呼叫 recommend_books。一般聊天或需要澄清时直接用文字。禁止自行提供网址、报更新数字、保证免费或宣称已入架。书架与进度留在手机，不要求密码或密钥。''';
      final userText = discoveryText(text);

      // 提前加载 AI 配置，便于在上下文超限时调用模型自动压缩早期对话。
      if (widget.ask == null && !(explicit != null && widget.lookup != null)) {
        final loaded = await _reloadConfig();
        if (!mounted || token.isCancelled) return;
        if (!loaded) {
          _error = '无法读取 API 设置，请检查安全存储后重试。';
          return;
        }
        final config = _profiles.resolve(_activeSession.modelChoice);
        if (!config.configured) {
          _error = '请先配置 AI 服务，再发送消息。';
          await _openAgentSettings();
          return;
        }
        services = (widget.createServices ?? AgentServices.new)(config);
        agent = ReaderAgent(services);
      }

      final directReply =
          explicit == null &&
              widget.ask == null &&
              _config.engine != SearchEngine.disabled &&
              _preferredKind != _ChatWorkKind.audio
          ? _directTitleReply(text, _preferredKind)
          : null;
      // Direct catalog lookups never send this transcript. Leave history intact
      // and summarize it only when a later conversation actually needs it.
      final budgetTokens = _config.contextTokenBudget;
      final List<AiChatTurn> contextTurns;
      var activeSummary = _activeSession.contextSummary;
      if (directReply != null || (explicit != null && widget.ask == null)) {
        contextTurns = const [];
      } else if (budgetTokens <= 0) {
        contextTurns = _turns;
      } else {
        final startIdx = _activeSession.summarizedTurnCount.clamp(
          0,
          _turns.length,
        );
        final unsummarized = _turns.sublist(startIdx);
        final baseTokens =
            AgentConfig.estimateTokens(systemPrompt) +
            AgentConfig.estimateTokens(userText) +
            (activeSummary.isEmpty
                ? 0
                : AgentConfig.estimateTokens(activeSummary) + 16);
        final unsummarizedTokens = [
          for (final t in unsummarized)
            AgentConfig.estimateTokens(discoveryText(t.question)) +
                AgentConfig.estimateTokens(discoveryText(t.raw)),
        ];
        final totalUnsummarized = unsummarizedTokens.fold<int>(
          0,
          (a, b) => a + b,
        );
        final compressThreshold = (budgetTokens * 0.85).floor();

        var remaining = unsummarized;
        if (unsummarized.length >= 2 &&
            baseTokens + totalUnsummarized > compressThreshold) {
          // 保留近期约占 50% 预算的对话，将更早的溢出轮次自动浓缩进滚动摘要。
          final keepBudget = (budgetTokens * 0.5).floor();
          var keptTokens = 0;
          var keepCount = 0;
          for (var i = unsummarized.length - 1; i >= 1; i--) {
            final tTokens = unsummarizedTokens[i];
            if (keepCount > 0 && keptTokens + tTokens > keepBudget) break;
            keptTokens += tTokens;
            keepCount++;
          }
          final overflowCount = unsummarized.length - keepCount;
          if (overflowCount > 0) {
            final overflow = unsummarized.sublist(0, overflowCount);
            activeSummary = await _compressContextTurns(
              existingSummary: activeSummary,
              overflow: overflow,
              services: services,
              token: token,
            );
            if (!mounted || token.isCancelled) return;
            _activeSession = _activeSession.copyWith(
              contextSummary: activeSummary,
              summarizedTurnCount: startIdx + overflowCount,
            );
            remaining = unsummarized.sublist(overflowCount);
          }
        }

        // 最终兜底：确保剩余未压缩轮次仍严格控制在预算以内。
        var usedTokens =
            AgentConfig.estimateTokens(systemPrompt) +
            AgentConfig.estimateTokens(userText) +
            (activeSummary.isEmpty
                ? 0
                : AgentConfig.estimateTokens(activeSummary) + 16);
        final selected = <AiChatTurn>[];
        for (var i = remaining.length - 1; i >= 0; i--) {
          final turn = remaining[i];
          final turnTokens =
              AgentConfig.estimateTokens(discoveryText(turn.question)) +
              AgentConfig.estimateTokens(discoveryText(turn.raw));
          if (usedTokens + turnTokens > budgetTokens) break;
          usedTokens += turnTokens;
          selected.add(turn);
        }
        contextTurns = selected.reversed.toList(growable: false);
      }

      final effectiveSystemPrompt = activeSummary.isEmpty
          ? systemPrompt
          : '$systemPrompt\n\n【早期对话自动压缩摘要】\n$activeSummary';

      final messages = <AgentMessage>[
        (role: 'system', content: effectiveSystemPrompt),
        for (final turn in contextTurns) ...[
          (role: 'user', content: discoveryText(turn.question)),
          (role: 'assistant', content: discoveryText(turn.raw)),
        ],
        (role: 'user', content: userText),
      ];
      final String raw;
      if (explicit != null && widget.lookup != null) {
        raw = explicit.catalogHistory();
      } else if (widget.ask case final ask?) {
        _recordActivity(
          AgentActivity(kind: AgentActivityKind.thinking, title: '正在请求模型回复…'),
        );
        raw = await ask(messages, token);
      } else if (directReply != null) {
        _recordActivity(
          AgentActivity(
            kind: AgentActivityKind.thinking,
            title:
                '已识别直接找书：${directReply.books.single.title}（${_preferredKind.label}）',
            done: true,
          ),
        );
        raw = directReply.catalogHistory();
      } else {
        raw =
            explicit?.catalogHistory() ??
            await agent!.ask(messages, token, onActivity: _recordActivity);
      }
      if (!mounted || token.isCancelled) return;
      final previous = _turns.reversed
          .take(6)
          .map((t) => t.reply)
          .where((reply) => reply.books.isNotEmpty)
          .firstOrNull;
      final parsed = ChatReply.parse(raw);
      var reply =
          explicit ??
          directReply ??
          parsed.resolve(
            text,
            previous?.books ?? const [],
            lastQuery: previous?.catalog == true ? previous : null,
          );
      if (agent != null &&
          agent.services.config.engine != SearchEngine.disabled &&
          explicit == null &&
          reply.catalog &&
          reply.chapter == null &&
          !RegExp(
            r'最新|最近|最後|最后|更新|更到|近.{0,3}[話话章回]|latest|last',
            caseSensitive: false,
          ).hasMatch(text)) {
        reply = ChatReply(
          '',
          reply.books,
          catalog: true,
          chapter: 1,
          count: 1,
          searchTitle: reply.searchTitle,
        );
      }
      ChatCatalog? catalog;
      String? notice;
      String? status;
      if (reply.catalog) {
        final book = reply.books.single;
        _recordActivity(
          AgentActivity(
            kind: AgentActivityKind.searching,
            title: '正在查找《${book.title}》的免费章节与封面…',
          ),
        );
        try {
          catalog = await lookupCatalog(
            reply,
            token,
            widget.lookup != null
                ? [widget.lookup!]
                : [
                    if (agent != null &&
                        agent.services.config.engine != SearchEngine.disabled)
                      MobileCatalog(
                        AiShelf(context.read<BookshelfProvider>()),
                        endpoint: agent.services.config.identity,
                        modelChoice: _activeSession.modelChoice,
                        candidates: agent.candidates.toList(),
                        services: agent.services,
                        onActivity: _recordActivity,
                        fastPath: true,
                      ).lookup,
                    if (!widget.shelfMode && _library.connected)
                      _library.catalog,
                    sourceCatalog,
                  ],
          );
          if (catalog == null) {
            status = reply.chapter == null ? 'missing' : 'chapter_missing';
            notice = widget.shelfMode
                ? '没有找到可核对的免费章节。请检查跨站搜索服务或已启用的书源。'
                : _library.connected
                ? '暂时找不到这些章节的免费来源。'
                : '目前找不到这些章节的免费来源，可检查已启用的书源或稍后重试。';
          } else {
            status = 'found';
            final count = catalog.entries.length;
            final copy = catalog.shelfCopy;
            // 不再自动写入 AI 书架！仅检查是否已在书架，并提示用户手动决定是否加入书架。
            if (copy != null && mounted && !token.isCancelled) {
              final shelf = AiShelf(context.read<BookshelfProvider>());
              final existing = await MobileCatalog(shelf).existingCopy(catalog);
              if (!mounted || token.isCancelled) return;
              if (existing != null) {
                catalog = existing;
                notice = '已核对免费章节，这本书已在书架中，点击即可继续阅读。';
              } else if (_findInShelf(bookUrl: copy.info.bookUrl) != null) {
                notice = '已核对免费章节，这本书已在书架中。';
              } else {
                notice = '已核对免费章节，可直接阅读、加入书架或生成书源。';
              }
              _recordActivity(
                AgentActivity(
                  kind: AgentActivityKind.verifying,
                  title:
                      '核对完成：${copy.info.originName.isNotEmpty ? copy.info.originName : catalog.source}（共 ${copy.toc.length} 章）',
                  done: true,
                ),
              );
            } else {
              notice = '只找到外部章节链接，暂不支持直接加入书架。';
            }
            if (catalog.alternatives.isNotEmpty) {
              notice =
                  '已核对 ${catalog.alternatives.length + 1} 个可用站点，点选站点可切换目录。';
            }
            if (reply.chapter == null && count < reply.count) {
              notice = '$notice 目前只找到 $count 个可免费阅读的章节。';
            }
          }
        } on CatalogFailure catch (error) {
          status = 'error';
          notice = error.message;
        } on Exception {
          status = 'error';
          notice = widget.shelfMode
              ? '暂时无法核对免费章节。请检查网络和搜索服务。'
              : '暂时无法确认免费来源。请检查连接或稍后重试。';
        }
      }
      if (!mounted || token.isCancelled) return;
      final durationMs = _stopTicker();
      final finalizedActivities = [
        for (final a in _liveActivities) a.copyWith(done: true),
      ];
      final history = reply.catalog
          ? reply.catalogHistory(status: status)
          : identical(parsed, reply)
          ? raw
          : reply.text;
      final turnId = _uuid.v4();
      final copyInfo = catalog?.shelfCopy?.info;
      final snapshot = copyInfo != null
          ? AiBookSnapshot(
              title: copyInfo.name,
              author: copyInfo.author,
              kind: copyInfo.bookKind.name,
              coverUrl: copyInfo.coverUrl,
              sourceName: copyInfo.originName.isNotEmpty
                  ? copyInfo.originName
                  : catalog?.source,
              bookUrl: copyInfo.bookUrl,
              chapterCount: catalog?.shelfCopy?.toc.length ?? 0,
              intro: copyInfo.intro,
            )
          : catalog?.local != null
          ? AiBookSnapshot(
              title: catalog!.local!.name,
              author: catalog.local!.author ?? '',
              kind: catalog.local!.bookKind.name,
              coverUrl: catalog.local!.coverUrl,
              sourceName: catalog.source,
              bookUrl: catalog.local!.bookUrl,
              intro: catalog.local!.intro,
            )
          : null;
      if (catalog != null) _liveCatalogs[turnId] = catalog;
      _turns.add(
        AiChatTurn(
          id: turnId,
          question: text,
          raw: history,
          reply: reply,
          catalog: catalog,
          notice: notice,
          activities: finalizedActivities,
          durationMs: durationMs,
          bookSnapshot: snapshot,
        ),
      );
      unawaited(_persistActiveSession());
    } on AgentFailure catch (e) {
      if (mounted && !token.isCancelled) _error = e.message;
    } catch (_) {
      if (mounted && !token.isCancelled) {
        _error = '没有收到完整回复，请检查 AI 服务配置或再试一次。';
      }
    } finally {
      services?.close();
      _stopTicker();
      if (mounted && identical(_token, token)) {
        if ((_error != null || token.isCancelled) && _draft.text.isEmpty) {
          _draft.text = text;
        }
        setState(() {
          _pending = null;
          _token = null;
          _liveActivities.clear();
        });
        _bottom();
      }
    }
  }

  void _bottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) _scroll.jumpTo(0);
    });
  }

  Future<void> _openSuggestion(Suggestion book) async {
    final action = await showAppActionSheet<String>(
      context: context,
      title: book.title,
      actions: const [
        AppSheetAction(label: '查找免费章节', value: 'catalog', icon: Icons.list_alt),
        AppSheetAction(label: '搜索已有书源', value: 'search', icon: Icons.search),
        AppSheetAction(
          label: '交给个人书库追更',
          value: 'subscribe',
          icon: Icons.cloud_outlined,
        ),
      ],
    );
    if (!mounted || action == null) return;
    if (action == 'catalog') {
      await _send(
        context.ui('找《${book.title}》免费章节'),
        ChatReply('', [book], catalog: true),
      );
    } else if (action == 'subscribe') {
      await _library.open(context, book: book);
    } else {
      await _page(
        SearchPage(
          initialQuery: book.title,
          initialKind: book.kind == 'comic'
              ? BookSourceKind.comic
              : BookSourceKind.novel,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = AppChrome.of(context).groupedBackground;
    final busy = _token != null;
    final empty = _turns.isEmpty;
    final headerTitle = _turns.isNotEmpty && _activeSession.title != '新对话'
        ? _activeSession.title
        : widget.shelfMode
        ? 'AI 书架'
        : 'AI 找书';

    return Scaffold(
      extendBodyBehindAppBar: true,
      extendBody: true,
      backgroundColor: bg,
      appBar: GlassNavHeader(
        title: headerTitle,
        backgroundColor: bg,
        leading: widget.shelfMode
            ? null
            : GlassIconButton(
                icon: Icons.forum_outlined,
                tooltip: '会话列表',
                onPressed: _openSessionsSheet,
              ),
        actions: [
          if (widget.shelfMode)
            GlassIconButton(
              icon: Icons.forum_outlined,
              tooltip: '会话列表',
              onPressed: _openSessionsSheet,
            ),
          GlassIconButton(
            icon: Icons.add_rounded,
            tooltip: '新对话',
            onPressed: _newSession,
          ),
          GlassMenuButton<_Action>(
            icon: Icons.more_horiz_rounded,
            tooltip: '更多',
            entriesBuilder: (_) => [
              if (!widget.shelfMode)
                const GlassMenuItem(
                  value: _Action.library,
                  label: '个人追更书库',
                  icon: Icons.cloud_outlined,
                ),
              const GlassMenuItem(
                value: _Action.sources,
                label: '浏览书源',
                icon: Icons.explore_outlined,
              ),
              const GlassMenuItem(
                value: _Action.settings,
                label: 'AI 服务',
                icon: Icons.settings_outlined,
              ),
            ],
            onSelected: (action) => switch (action) {
              _Action.library => _library.open(context),
              _Action.sources => _page(const ExplorePage()),
              _Action.settings => _openAgentSettings(),
            },
          ),
        ],
      ),
      body: Builder(
        builder: (bodyContext) {
          final safePadding = MediaQuery.paddingOf(bodyContext);
          final cardInset = ReadableWidth.cardInsetOf(bodyContext);
          final listBottomInset = safePadding.bottom + 124;
          return Stack(
            children: [
              Positioned.fill(
                child: Column(
                  children: [
                    if (widget.shelfMode &&
                        _books.isNotEmpty &&
                        MediaQuery.viewInsetsOf(bodyContext).bottom == 0)
                      Flexible(
                        child: ListView.builder(
                          shrinkWrap: true,
                          padding:
                              EdgeInsets.only(top: safePadding.top + 8) +
                              cardInset,
                          itemCount: _books.length,
                          itemBuilder: (context, i) {
                            final book = _books[i];
                            return Card(
                              elevation: 0,
                              color: scheme.surface,
                              child: ListTile(
                                leading: BookCoverWidget(
                                  coverUrl: book.getDisplayCover(),
                                  bookName: book.name,
                                  bookUrl: book.bookUrl,
                                  origin: book.origin,
                                  kind: book.bookKind,
                                  width: 40,
                                  height: 56,
                                ),
                                title: Text(
                                  book.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                isThreeLine: true,
                                subtitle: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    for (final line in [
                                      _metadata(book),
                                      _progress(book),
                                    ])
                                      Text(
                                        line,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                  ],
                                ),
                                trailing: const Icon(
                                  Icons.chevron_right_rounded,
                                ),
                                onTap: busy
                                    ? null
                                    : () => _resume('', url: book.bookUrl),
                              ),
                            );
                          },
                        ),
                      ),
                    Expanded(
                      child: ListView.builder(
                        controller: _scroll,
                        reverse: true,
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        padding:
                            EdgeInsets.only(
                              top:
                                  (widget.shelfMode && _books.isNotEmpty
                                      ? 0.0
                                      : safePadding.top) +
                                  14,
                              bottom: listBottomInset,
                            ) +
                            cardInset,
                        itemCount: _turns.length + 1,
                        itemBuilder: (context, index) {
                          if (index == 0) {
                            if (_reading case final status?) {
                              return _buildLiveStatusCard(status);
                            }
                            if (_pending case final question?) {
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _line(question, true),
                                  _buildLiveActivityPanel(),
                                ],
                              );
                            }
                            if (_error case final error?) {
                              return _buildErrorBanner(context.ui(error));
                            }
                            if (empty) {
                              return _buildEmptyHero(context);
                            }
                            return const SizedBox.shrink();
                          }
                          final turn = _turns[_turns.length - index];
                          return _buildTurn(turn, busy);
                        },
                      ),
                    ),
                  ],
                ),
              ),
              Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding:
                      EdgeInsets.only(bottom: safePadding.bottom) + cardInset,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildQuickControlBar(busy),
                      _buildComposerBar(busy),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildEmptyHero(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final chrome = AppChrome.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final suggestions = switch (_preferredKind) {
      _ChatWorkKind.comic => const [
        '高分完结国漫推荐',
        '热血冒险日漫推荐',
        '找《海贼王》免费漫画',
      ],
      _ChatWorkKind.audio => const [
        '热门悬疑有声书推荐',
        '经典科幻有声小说',
        '历史架空有声书',
      ],
      _ChatWorkKind.novel => const [
        '高分完结玄幻小说推荐',
        '口碑最好的科幻小说',
        '找《诡秘之主》免费来源',
      ],
    };
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 20),
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.alphaBlend(
              scheme.primary.withValues(alpha: isDark ? 0.12 : 0.06),
              scheme.surface,
            ),
            scheme.surface,
          ],
        ),
        borderRadius: AppRadius.cardXl,
        border: Border.all(
          color: chrome.separator.withValues(alpha: isDark ? 0.6 : 0.5),
          width: 0.8,
        ),
        boxShadow: isDark
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.04),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: scheme.primary.withValues(alpha: isDark ? 0.20 : 0.12),
                  borderRadius: AppRadius.cardLg,
                ),
                child: Icon(
                  Icons.auto_awesome_rounded,
                  color: scheme.primary,
                  size: 22,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.ui(widget.shelfMode ? 'AI 阅读助手' : '今天想看什么？'),
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.2,
                        color: scheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      context.ui('支持按书名直找免费站点，或按口味推荐作品'),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            context.ui('告诉我书名、类型或想看的故事方向，找到后由你决定阅读、加入书架或生成书源。'),
            style: TextStyle(
              fontSize: 14,
              height: 1.55,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final prompt in suggestions)
                Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: AppRadius.pillShape,
                    onTap: () {
                      final text = context.ui(prompt);
                      _draft.text = text;
                      _draft.selection = TextSelection.collapsed(
                        offset: text.length,
                      );
                      if (_config.configured && _token == null) {
                        unawaited(_send(text));
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(
                          alpha: isDark ? 0.14 : 0.07,
                        ),
                        borderRadius: AppRadius.pillShape,
                        border: Border.all(
                          color: scheme.primary.withValues(
                            alpha: isDark ? 0.28 : 0.16,
                          ),
                          width: 0.7,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.north_east_rounded,
                            size: 13,
                            color: scheme.primary,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            context.ui(prompt),
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: scheme.onSurface,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLiveStatusCard(String status) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: AppRadius.cardLg,
        border: Border.all(color: AppChrome.of(context).separator),
      ),
      child: Row(
        children: [
          const LoadingSpinner(size: 16, strokeWidth: 2),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              context.ui(status),
              style: TextStyle(fontSize: 14, color: scheme.onSurface),
            ),
          ),
        ],
      ),
    );
  }

  List<AgentActivity> _visibleActivities(List<AgentActivity> all) =>
      _config.showProcessDetails
      ? all
      : all.where((a) => a.isToolStep).toList(growable: false);

  String _conciseLiveStatus() {
    final visible = _visibleActivities(_liveActivities);
    if (visible.isNotEmpty) return visible.last.title;
    if (_liveActivities.isEmpty) return '正在思考…';
    final latest = _liveActivities.last;
    return switch (latest.kind) {
      AgentActivityKind.thinking || AgentActivityKind.reasoning => '正在思考…',
      AgentActivityKind.searching => '正在搜索作品来源…',
      AgentActivityKind.inspecting => '正在读取来源网页…',
      AgentActivityKind.arranging => '正在整理章节目录…',
      AgentActivityKind.verifying => '正在核对免费章节…',
      AgentActivityKind.error => '正在重试处理…',
    };
  }

  /// 实时展示 AI 调用工具与读写过程：默认折叠为单行，点击可展开查看实时明细。
  Widget _buildLiveActivityPanel() {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final elapsedSec = (_elapsedMs / 1000).toStringAsFixed(1);
    final items = _visibleActivities(_liveActivities);
    final canExpand = items.isNotEmpty;
    final expanded = canExpand && _liveProcessExpanded;

    return Container(
      margin: const EdgeInsets.only(bottom: 14, right: 20),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: AppRadius.cardLg,
        border: Border.all(
          color: scheme.primary.withValues(alpha: isDark ? 0.30 : 0.22),
          width: 0.8,
        ),
        boxShadow: isDark
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.03),
                  blurRadius: 12,
                  offset: const Offset(0, 3),
                ),
              ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: AppRadius.cardLg,
            onTap: canExpand
                ? () => setState(
                    () => _liveProcessExpanded = !_liveProcessExpanded,
                  )
                : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              child: Row(
                children: [
                  const LoadingSpinner(size: 14, strokeWidth: 2),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      context.ui(_conciseLiveStatus()),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(
                        alpha: isDark ? 0.16 : 0.08,
                      ),
                      borderRadius: AppRadius.pillShape,
                    ),
                    child: Text(
                      canExpand
                          ? '${items.length} 步 · ${elapsedSec}s'
                          : '${elapsedSec}s',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: scheme.primary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  if (canExpand) ...[
                    const SizedBox(width: 4),
                    Icon(
                      expanded
                          ? Icons.keyboard_arrow_up_rounded
                          : Icons.keyboard_arrow_down_rounded,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(height: 1, color: AppChrome.of(context).separator),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [for (final step in items) _buildActivityRow(step)],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 历史对话上的默认折叠「工具调用 / 读写过程」卡片（思考内容受 AI 设置开关控制）。
  Widget _buildCompletedProcessCard(AiChatTurn turn) {
    final items = _visibleActivities(turn.activities);
    if (items.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final expanded = _expandedProcessTurns.contains(turn.id);
    final sec = (turn.durationMs / 1000).toStringAsFixed(1);
    final hasReasoning =
        _config.showProcessDetails &&
        items.any((a) => a.kind == AgentActivityKind.reasoning);
    final label = hasReasoning
        ? '思考与工具调用 · ${items.length} 步 · ${sec}s'
        : '工具调用 · ${items.length} 步 · ${sec}s';

    return Container(
      margin: const EdgeInsets.only(bottom: 10, right: 20),
      decoration: BoxDecoration(
        color: scheme.surface.withValues(alpha: 0.72),
        borderRadius: AppRadius.cardMd,
        border: Border.all(color: AppChrome.of(context).separator),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: AppRadius.cardMd,
            onTap: () => setState(() {
              if (!_expandedProcessTurns.remove(turn.id)) {
                _expandedProcessTurns.add(turn.id);
              }
            }),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              child: Row(
                children: [
                  Icon(
                    hasReasoning
                        ? Icons.psychology_alt_outlined
                        : Icons.build_circle_outlined,
                    size: 16,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      context.ui(label),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Icon(
                    expanded
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(height: 1, color: AppChrome.of(context).separator),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [for (final step in items) _buildActivityRow(step)],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActivityRow(AgentActivity step) {
    final scheme = Theme.of(context).colorScheme;
    final iconData = switch (step.kind) {
      AgentActivityKind.thinking => Icons.auto_awesome_outlined,
      AgentActivityKind.reasoning => Icons.psychology_alt_outlined,
      AgentActivityKind.searching => Icons.travel_explore_rounded,
      AgentActivityKind.inspecting => Icons.language_rounded,
      AgentActivityKind.arranging => Icons.format_list_numbered_rounded,
      AgentActivityKind.verifying => Icons.verified_outlined,
      AgentActivityKind.error => Icons.error_outline_rounded,
    };

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: step.done
                ? Icon(
                    step.kind == AgentActivityKind.error
                        ? Icons.error_outline_rounded
                        : Icons.check_circle_outline_rounded,
                    size: 15,
                    color: step.kind == AgentActivityKind.error
                        ? scheme.error
                        : scheme.primary,
                  )
                : SizedBox(
                    width: 15,
                    height: 15,
                    child: Icon(iconData, size: 14, color: scheme.primary),
                  ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  context.ui(step.title),
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.35,
                    color: scheme.onSurface,
                  ),
                ),
                if (step.detail != null && step.detail!.trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(
                      step.detail!.trim(),
                      maxLines: step.kind == AgentActivityKind.reasoning
                          ? 12
                          : 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorBanner(String message) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 14, right: 16),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withValues(alpha: 0.55),
        borderRadius: AppRadius.cardLg,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline_rounded, size: 18, color: scheme.error),
          const SizedBox(width: 8),
          Expanded(
            child: SelectableText(
              message,
              style: TextStyle(
                fontSize: 14.5,
                height: 1.45,
                color: scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTurn(AiChatTurn turn, bool busy) {
    final liveCatalog = turn.catalog ?? _liveCatalogs[turn.id];
    final selected =
        liveCatalog?.alternatives
            .where((c) => c.source == _selectedSite[turn.id])
            .firstOrNull ??
        liveCatalog;
    return Column(
      key: ValueKey(turn.id),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _line(turn.question, true),
        _buildCompletedProcessCard(turn),
        if (turn.reply.text.isNotEmpty) _line(turn.reply.text, false),
        if (turn.notice case final notice?) _line(context.ui(notice), false),
        for (final book in turn.reply.books)
          _buildBookCard(turn, book, selected, busy),
      ],
    );
  }

  bool _differentSite(AiChatTurn turn, ChatCatalog catalog, Book saved) =>
      (turn.catalog ?? _liveCatalogs[turn.id])?.alternatives.isNotEmpty ==
          true &&
      (saved.bookUrl != catalog.shelfCopy?.info.bookUrl ||
          saved.originName != catalog.source);

  Widget _buildBookCard(
    AiChatTurn turn,
    Suggestion book,
    ChatCatalog? catalog,
    bool busy,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final copy = catalog?.shelfCopy;
    final root = turn.catalog ?? _liveCatalogs[turn.id];
    final multiple = root != null && root.alternatives.isNotEmpty;
    final snapshot = multiple ? null : turn.bookSnapshot;
    final bookUrl = copy?.info.bookUrl ?? snapshot?.bookUrl;
    final saved = _findInShelf(
      bookUrl: bookUrl,
      title: book.title,
      kind: book.kind,
    );
    final inShelfBook =
        saved != null && catalog != null && _differentSite(turn, catalog, saved)
        ? null
        : saved;
    final inShelf = inShelfBook != null;
    final copyMatches =
        copy != null && publicKey(copy.info.name) == publicKey(book.title);
    final snapshotMatches =
        snapshot != null && publicKey(snapshot.title) == publicKey(book.title);
    final coverUrl =
        inShelfBook?.getDisplayCover() ??
        (copyMatches ? copy.info.coverUrl : null) ??
        (snapshotMatches ? snapshot.coverUrl : null) ??
        (catalog?.local != null &&
                publicKey(catalog!.local!.name) == publicKey(book.title)
            ? catalog.local!.coverUrl
            : null);
    final origin = inShelfBook?.origin ?? copy?.info.origin;
    final kind = switch (book.kind) {
      'comic' => BookSourceKind.comic,
      'audio' => BookSourceKind.audio,
      _ => BookSourceKind.novel,
    };
    final kindLabel = switch (book.kind) {
      'comic' => '漫画',
      'audio' => '有声书',
      _ => '小说',
    };
    final sourceHost = multiple
        ? null
        : copy?.info.originName ?? snapshot?.sourceName ?? catalog?.source;
    final chapterCount = copy?.toc.length ?? snapshot?.chapterCount ?? 0;
    final intro = copy?.info.intro ?? snapshot?.intro;
    final isAdding = _addingTurnIds.contains(turn.id);
    final sourceSample = catalog == null
        ? null
        : MobileCatalog.sourceSample(catalog);
    final sourceKey = sourceSample == null
        ? null
        : _sourceKey(sourceSample.detail.host, sourceSample.kind);
    final isAddingSource =
        sourceKey != null && _sourceRequests.containsKey(sourceKey);
    final sourceEnabled =
        sourceKey != null && _enabledSourceKeys.contains(sourceKey);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final chrome = AppChrome.of(context);

    Widget cupertinoAction({
      required VoidCallback? onPressed,
      required Widget icon,
      required String label,
      bool primary = false,
      bool tonal = false,
    }) {
      final fg = primary
          ? scheme.onPrimary
          : tonal
          ? scheme.primary
          : scheme.onSurface;
      final content = Row(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          IconTheme.merge(
            data: IconThemeData(color: fg, size: 17),
            child: icon,
          ),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ),
        ],
      );
      if (primary) {
        return CupertinoButton.filled(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          minimumSize: const Size(0, 42),
          borderRadius: AppRadius.cardMd,
          onPressed: onPressed,
          child: content,
        );
      }
      if (tonal) {
        return CupertinoButton.tinted(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          minimumSize: const Size(0, 42),
          borderRadius: AppRadius.cardMd,
          onPressed: onPressed,
          child: content,
        );
      }
      return DecoratedBox(
        decoration: BoxDecoration(
          color: isDark
              ? Colors.white.withValues(alpha: 0.09)
              : Colors.black.withValues(alpha: 0.055),
          borderRadius: AppRadius.cardMd,
          border: Border.all(
            color: chrome.separator.withValues(alpha: isDark ? 0.7 : 0.65),
            width: 0.8,
          ),
        ),
        child: CupertinoButton(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          minimumSize: const Size(0, 42),
          borderRadius: AppRadius.cardMd,
          onPressed: onPressed,
          child: content,
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: AppGrouped.cardRadius,
        border: Border.all(
          color: chrome.separator.withValues(alpha: isDark ? 0.65 : 0.55),
          width: 0.7,
        ),
        boxShadow: isDark
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.04),
                  blurRadius: 16,
                  offset: const Offset(0, 4),
                ),
              ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: busy
                  ? null
                  : () {
                      if (inShelf) {
                        _resume('', url: inShelfBook.bookUrl);
                      } else if (catalog != null && copy != null) {
                        unawaited(_readWithoutAdding(turn, catalog));
                      } else {
                        _openSuggestion(book);
                      }
                    },
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: AppRadius.cardMd,
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(
                              alpha: isDark ? 0.28 : 0.12,
                            ),
                            blurRadius: 10,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: BookCoverWidget(
                        coverUrl: coverUrl,
                        bookName: book.title,
                        bookUrl: bookUrl,
                        origin: origin,
                        kind: kind,
                        author: book.author,
                        width: 64,
                        height: 88,
                        borderRadius: AppRadius.cardMd,
                      ),
                    ),
                    const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                book.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: scheme.onSurface,
                                ),
                              ),
                            ),
                            AppBadge(
                              label: context.ui(kindLabel),
                              compact: true,
                              tint: switch (book.kind) {
                                'comic' => AppTint.azurite,
                                'audio' => AppTint.moss,
                                _ => AppTint.gold,
                              },
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          [
                            if (book.author.isNotEmpty) book.author,
                            if (sourceHost != null && sourceHost.isNotEmpty)
                              sourceHost,
                            if (chapterCount > 0) '共 $chapterCount 章',
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        if (intro != null && intro.trim().isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Text(
                            intro.trim(),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.4,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (multiple) ...[
            Divider(height: 1, color: chrome.separator),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8, left: 2),
                    child: Text(
                      context.ui('已核对 ${1 + root.alternatives.length} 个可用站点，点选切换'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  for (final (i, site) in [root, ...root.alternatives].indexed) ...[
                    if (i > 0) const SizedBox(height: 6),
                    InkWell(
                      borderRadius: AppRadius.cardMd,
                      onTap: busy || isAdding || isAddingSource
                          ? null
                          : () => setState(
                              () => _selectedSite[turn.id] = site.source,
                            ),
                      child: AnimatedContainer(
                        duration: AppMotion.fade,
                        curve: AppMotion.fadeCurve,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 9,
                        ),
                        decoration: BoxDecoration(
                          color: site == catalog
                              ? scheme.primary.withValues(
                                  alpha: isDark ? 0.16 : 0.08,
                                )
                              : chrome.groupedBackground.withValues(
                                  alpha: isDark ? 0.55 : 0.65,
                                ),
                          borderRadius: AppRadius.cardMd,
                          border: Border.all(
                            color: site == catalog
                                ? scheme.primary.withValues(alpha: 0.45)
                                : chrome.separator.withValues(alpha: 0.45),
                            width: site == catalog ? 1.0 : 0.6,
                          ),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    site.source,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: site == catalog
                                          ? FontWeight.w600
                                          : FontWeight.w500,
                                      color: site == catalog
                                          ? scheme.primary
                                          : scheme.onSurface,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    site
                                        .select(turn.reply)
                                        .map((e) => e.title)
                                        .join(' · '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Icon(
                              site == catalog
                                  ? Icons.check_circle_rounded
                                  : Icons.radio_button_unchecked_rounded,
                              size: 19,
                              color: site == catalog
                                  ? scheme.primary
                                  : scheme.onSurfaceVariant.withValues(
                                      alpha: 0.55,
                                    ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
            child: Row(
              children: [
                if (inShelf) ...[
                  if (catalog != null && sourceSample != null) ...[
                    Expanded(
                      child: cupertinoAction(
                        onPressed: busy || isAddingSource || sourceEnabled
                            ? null
                            : () => unawaited(
                                _addSourceFromCatalog(turn, catalog),
                              ),
                        icon: isAddingSource
                            ? const LoadingSpinner(size: 15, strokeWidth: 2)
                            : Icon(
                                sourceEnabled
                                    ? Icons.check_circle_outline_rounded
                                    : Icons.extension_outlined,
                                size: 17,
                              ),
                        label: context.ui(
                          sourceEnabled
                              ? '已加入源'
                              : isAddingSource
                              ? '生成中…'
                              : '加入源',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: cupertinoAction(
                      onPressed: null,
                      icon: const Icon(Icons.check_rounded, size: 16),
                      label: context.ui('已在书架'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: cupertinoAction(
                      primary: true,
                      onPressed: busy
                          ? null
                          : () => _resume('', url: inShelfBook.bookUrl),
                      icon: const Icon(Icons.menu_book_rounded, size: 17),
                      label: context.ui('阅读'),
                    ),
                  ),
                ] else if (catalog != null && copy != null) ...[
                  if (sourceSample != null) ...[
                    Expanded(
                      child: cupertinoAction(
                        onPressed: busy || isAddingSource || sourceEnabled
                            ? null
                            : () => unawaited(
                                _addSourceFromCatalog(turn, catalog),
                              ),
                        icon: isAddingSource
                            ? const LoadingSpinner(size: 15, strokeWidth: 2)
                            : Icon(
                                sourceEnabled
                                    ? Icons.check_circle_outline_rounded
                                    : Icons.extension_outlined,
                                size: 17,
                              ),
                        label: context.ui(
                          sourceEnabled
                              ? '已加入源'
                              : isAddingSource
                              ? '生成中…'
                              : '加入源',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: cupertinoAction(
                      tonal: true,
                      onPressed: busy || isAdding || saved != null
                          ? null
                          : () => unawaited(_addToShelf(turn, catalog)),
                      icon: isAdding
                          ? const LoadingSpinner(size: 15, strokeWidth: 2)
                          : const Icon(Icons.bookmark_add_outlined, size: 17),
                      label: context.ui(
                        saved != null
                            ? '已在书架'
                            : isAdding
                            ? '加入中…'
                            : '加入书架',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: cupertinoAction(
                      primary: true,
                      onPressed: busy
                          ? null
                          : () => unawaited(_readWithoutAdding(turn, catalog)),
                      icon: const Icon(Icons.menu_book_rounded, size: 17),
                      label: context.ui('阅读'),
                    ),
                  ),
                ] else if (!turn.reply.catalog) ...[
                  Expanded(
                    child: cupertinoAction(
                      tonal: true,
                      onPressed: busy
                          ? null
                          : () => _send(
                              context.ui('找《${book.title}》免费章节'),
                              ChatReply('', [book], catalog: true),
                            ),
                      icon: const Icon(Icons.travel_explore_rounded, size: 18),
                      label: context.ui('查找免费来源'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  cupertinoAction(
                    onPressed: busy
                        ? null
                        : () => _page(
                            SearchPage(
                              initialQuery: book.title,
                              initialKind: kind,
                            ),
                          ),
                    icon: const Icon(Icons.search_rounded, size: 18),
                    label: context.ui('搜书源'),
                  ),
                ] else if (catalog == null) ...[
                  Expanded(
                    child: cupertinoAction(
                      onPressed: busy
                          ? null
                          : () => _send(turn.question, turn.reply),
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: context.ui('重试查询'),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (sourceKey != null)
            _buildSourceGenProcessCard(sourceKey, isAddingSource),
          if (catalog != null) ..._rows(turn, catalog, turn.reply, inShelfBook),
        ],
      ),
      ),
    );
  }

  /// 「加入源」AI 生成与校验过程卡片（默认折叠，点击展开实时/历史步骤）。
  Widget _buildSourceGenProcessCard(String sourceKey, bool running) {
    final all = _sourceGenActivities[sourceKey];
    if (all == null || all.isEmpty) return const SizedBox.shrink();
    final items = _visibleActivities(all);
    if (items.isEmpty) return const SizedBox.shrink();

    final scheme = Theme.of(context).colorScheme;
    final failed = _sourceGenFailed[sourceKey] == true;
    final expanded = _expandedSourceGenKeys.contains(sourceKey);
    final sec = ((_sourceGenElapsedMs[sourceKey] ?? 0) / 1000).toStringAsFixed(
      1,
    );
    final headline = running
        ? items.last.title
        : failed
        ? '生成书源失败 · ${items.length} 步 · ${sec}s'
        : '书源生成过程 · ${items.length} 步 · ${sec}s';

    return Container(
      margin: const EdgeInsets.fromLTRB(14, 0, 14, 12),
      decoration: BoxDecoration(
        color: AppChrome.of(context).groupedBackground.withValues(alpha: 0.7),
        borderRadius: AppRadius.cardMd,
        border: Border.all(
          color: running
              ? scheme.primary.withValues(alpha: 0.3)
              : failed
              ? scheme.error.withValues(alpha: 0.35)
              : AppChrome.of(context).separator,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: AppRadius.cardMd,
            onTap: () => setState(() {
              if (!_expandedSourceGenKeys.remove(sourceKey)) {
                _expandedSourceGenKeys.add(sourceKey);
              }
            }),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
              child: Row(
                children: [
                  if (running)
                    const LoadingSpinner(size: 14, strokeWidth: 2)
                  else
                    Icon(
                      failed
                          ? Icons.error_outline_rounded
                          : Icons.extension_outlined,
                      size: 16,
                      color: failed ? scheme.error : scheme.primary,
                    ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      context.ui(headline),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: failed
                            ? scheme.error
                            : running
                            ? scheme.onSurface
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (running) ...[
                    const SizedBox(width: 6),
                    Text(
                      '${items.length} 步 · ${sec}s',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  Icon(
                    expanded
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 17,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(height: 1, color: AppChrome.of(context).separator),
            Padding(
              padding: const EdgeInsets.fromLTRB(11, 8, 11, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [for (final step in items) _buildActivityRow(step)],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Kelivo 风格输入框上方快捷控制条：思考等级 / 上下文长度 / 模型状态。
  Widget _buildQuickControlBar(bool busy) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    Widget pill({
      required IconData icon,
      required String label,
      required String tooltip,
      required VoidCallback? onTap,
      bool highlighted = false,
      bool translate = true,
    }) {
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: Tooltip(
          message: context.ui(tooltip),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: AppRadius.pillShape,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.34 : 0.08),
                  blurRadius: 12,
                  offset: const Offset(0, 3),
                ),
              ],
            ),
            child: GlassSurface(
              borderRadius: AppRadius.pillShape,
              grouped: false,
              tint: highlighted
                  ? Color.alphaBlend(
                      scheme.primary.withValues(alpha: 0.16),
                      AppChrome.of(context).glassTint,
                    )
                  : null,
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  onTap: onTap,
                  borderRadius: AppRadius.pillShape,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          icon,
                          size: 14,
                          color: highlighted
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          translate ? context.ui(label) : label,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: highlighted
                                ? scheme.primary
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final apiLabel = _config.configured
        ? '${_config.label.isEmpty ? 'API' : _config.label} · ${_config.model}'
        : _needsReselection
        ? '重新选择 API'
        : '配置 API';

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          pill(
            icon: Icons.psychology_alt_outlined,
            label: _config.reasoningEffort.label,
            tooltip: '思考等级',
            highlighted: _config.reasoningEffort != ReasoningEffort.auto,
            onTap: busy || _restoringSession || !_config.configured
                ? null
                : _quickPickReasoning,
          ),
          pill(
            icon: Icons.forum_outlined,
            label: AgentConfig.contextLengthLabel(_config.contextLengthK),
            tooltip: '上下文长度',
            onTap: busy || _restoringSession || !_config.configured
                ? null
                : _quickPickContextLength,
          ),
          pill(
            icon: Icons.smart_toy_outlined,
            label: apiLabel,
            translate: !_config.configured,
            tooltip: _config.configured || _needsReselection
                ? '切换当前会话 API'
                : 'AI 服务设置',
            highlighted: !_config.configured || _activeSession.apiId != null,
            onTap: busy || _restoringSession || _sourceRequests.isNotEmpty
                ? null
                : _quickPickApi,
          ),
        ],
      ),
    );
  }

  Widget _buildComposerBar(bool busy) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final floatingShadow = [
      BoxShadow(
        color: Colors.black.withValues(alpha: isDark ? 0.38 : 0.10),
        blurRadius: 16,
        offset: const Offset(0, 4),
      ),
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          GlassMenuButton<_ChatWorkKind>(
            tooltip: '选择作品类型',
            enabled: !busy,
            style: GlassMenuStyle.standard.copyWith(width: 176),
            entriesBuilder: (_) => [
              for (final kind in _ChatWorkKind.values)
                GlassMenuItem(
                  value: kind,
                  label: kind.label,
                  icon: kind.icon,
                  checked: kind == _preferredKind,
                ),
            ],
            onSelected: (picked) => unawaited(_selectPreferredKind(picked)),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(25),
                boxShadow: floatingShadow,
              ),
              child: GlassSurface(
                borderRadius: BorderRadius.circular(25),
                grouped: false,
                child: SizedBox(
                  height: 50,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _preferredKind.icon,
                          size: 17,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          context.ui(_preferredKind.label),
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                        Icon(
                          Icons.arrow_drop_down_rounded,
                          size: 18,
                          color: scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(25),
                boxShadow: floatingShadow,
              ),
              child: GlassSurface(
                borderRadius: BorderRadius.circular(25),
                grouped: false,
                child: Container(
                  constraints: const BoxConstraints(minHeight: 50),
                  padding: const EdgeInsets.fromLTRB(16, 4, 4, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _draft,
                          minLines: 1,
                          maxLines: 4,
                          maxLength: 1200,
                          readOnly: busy,
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => _send(),
                          decoration: InputDecoration.collapsed(
                            hintText: context.ui(_preferredKind.hint),
                            hintMaxLines: 1,
                          ).copyWith(counterText: ''),
                        ),
                      ),
                      SizedBox.square(
                        dimension: 40,
                        child: IconButton.filled(
                          padding: EdgeInsets.zero,
                          iconSize: 20,
                          tooltip: context.ui(busy ? '停止' : '发送'),
                          onPressed: busy
                              ? () => _token?.cancel()
                              : _restoringSession
                              ? null
                              : () => _send(),
                          icon: Icon(
                            busy
                                ? Icons.stop_rounded
                                : Icons.arrow_upward_rounded,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _images(CatalogEntry row) async {
    final selected = await showAppActionSheet<int>(
      context: context,
      title: row.title,
      message: '${row.url!.host} · ${row.pages.length} 页',
      actions: [
        const AppSheetAction(value: -1, label: '复制整话图片链接', icon: Icons.copy),
        for (final (i, page) in row.pages.indexed)
          AppSheetAction(
            value: i,
            label: '第 ${i + 1} 页',
            subtitle: page.host,
            icon: Icons.open_in_new_rounded,
          ),
      ],
    );
    if (!mounted || selected == null) return;
    if (selected == -1) {
      try {
        await Clipboard.setData(ClipboardData(text: row.pages.join('\n')));
      } on PlatformException {
        if (mounted) AppNotice.of(context).show('无法复制图片链接');
        return;
      }
      if (mounted) AppNotice.of(context).show('已按页序复制图片链接');
      return;
    }
    await launchExternalUrlWithFeedback(
      context,
      row.pages[selected].toString(),
      launcher: widget.launcher,
    );
  }

  List<Widget> _rows(
    AiChatTurn turn,
    ChatCatalog catalog,
    ChatReply reply,
    Book? inShelfBook,
  ) {
    final local = catalog.local;
    final saved = inShelfBook != null;
    void openIndex() {
      if (local != null) {
        _page(
          BookDetailPage(
            searchBook: AggregatedSearchBook(
              book: local,
              sources: local.origins.toList(),
            ),
          ),
        );
      } else if (catalog.index case final uri?) {
        launchExternalUrlWithFeedback(
          context,
          uri.toString(),
          launcher: widget.launcher,
        );
      }
    }

    return [
      Divider(height: 1, color: AppChrome.of(context).separator),
      for (final row in catalog.select(reply))
        ListTile(
          dense: true,
          title: Text(row.title),
          subtitle: Text(
            [
              context.ui('免费'),
              if (row.date.isNotEmpty) row.date,
              if (row.pages.isNotEmpty)
                context.ui('${row.pages.length} 页 · 图片链接'),
            ].join(' · '),
          ),
          trailing: saved && row.pages.isNotEmpty
              ? IconButton(
                  tooltip: context.ui('图片链接'),
                  onPressed: () => _images(row),
                  icon: const Icon(Icons.collections_outlined, size: 18),
                )
              : saved && row.chapterUrl != null
              ? const Icon(Icons.menu_book_outlined, size: 18)
              : catalog.shelfCopy != null && row.chapterUrl != null
              ? const Icon(Icons.menu_book_outlined, size: 18)
              : row.pages.isNotEmpty
              ? const Icon(Icons.collections_outlined, size: 18)
              : row.url == null
              ? null
              : const Icon(Icons.open_in_new_rounded, size: 18),
          onTap: saved && row.chapterUrl != null
              ? () => _resume(
                  '',
                  url: inShelfBook.bookUrl,
                  chapterUrl: row.chapterUrl,
                )
              : catalog.shelfCopy != null && row.chapterUrl != null
              ? () => unawaited(
                  _readWithoutAdding(turn, catalog, chapterUrl: row.chapterUrl),
                )
              : row.pages.isNotEmpty
              ? () => _images(row)
              : row.url == null && local != null
              ? openIndex
              : row.url == null
              ? null
              : () => launchExternalUrlWithFeedback(
                  context,
                  row.url.toString(),
                  launcher: widget.launcher,
                ),
        ),
      if (catalog.index != null || local != null)
        ListTile(
          dense: true,
          leading: const Icon(Icons.list_alt),
          title: Text(context.ui('打开完整目录')),
          subtitle: Text(catalog.source),
          onTap: openIndex,
        ),
    ];
  }

  Widget _line(String text, bool mine) {
    final scheme = Theme.of(context).colorScheme;
    final chrome = AppChrome.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: EdgeInsets.only(
          bottom: 14,
          left: mine ? 32 : 0,
          right: mine ? 0 : 28,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: mine ? scheme.primaryContainer : scheme.surface,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(18),
            topRight: const Radius.circular(18),
            bottomLeft: Radius.circular(mine ? 18 : 6),
            bottomRight: Radius.circular(mine ? 6 : 18),
          ),
          border: mine
              ? null
              : Border.all(
                  color: chrome.separator.withValues(alpha: isDark ? 0.55 : 0.5),
                  width: 0.6,
                ),
          boxShadow: isDark
              ? null
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: mine ? 0.05 : 0.03),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
        ),
        child: SelectableText(
          text,
          style: TextStyle(
            fontSize: 15.5,
            height: 1.55,
            color: mine ? scheme.onPrimaryContainer : scheme.onSurface,
          ),
        ),
      ),
    );
  }
}

/// Kelivo 风格多会话管理面板（支持搜索、置顶、重命名、删除、新建与批量清空）。
class _SessionsManagerSheet extends StatefulWidget {
  const _SessionsManagerSheet({
    required this.sessions,
    required this.activeId,
    required this.onSelect,
    required this.onNew,
    required this.onTogglePin,
    required this.onRename,
    required this.onDelete,
    required this.onClearUnpinned,
  });

  final List<AiChatSession> sessions;
  final String activeId;
  final ValueChanged<AiChatSession> onSelect;
  final VoidCallback onNew;
  final Future<List<AiChatSession>> Function(AiChatSession) onTogglePin;
  final Future<List<AiChatSession>?> Function(AiChatSession) onRename;
  final Future<List<AiChatSession>> Function(AiChatSession) onDelete;
  final Future<List<AiChatSession>?> Function() onClearUnpinned;

  @override
  State<_SessionsManagerSheet> createState() => _SessionsManagerSheetState();
}

class _SessionsManagerSheetState extends State<_SessionsManagerSheet> {
  final _searchCtrl = TextEditingController();
  late List<AiChatSession> _list = List.of(widget.sessions);

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _formatTime(DateTime dt) {
    final diff = DateTime.now().difference(dt);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
    if (diff.inDays < 1) return '${diff.inHours} 小时前';
    if (diff.inDays < 7) return '${diff.inDays} 天前';
    return '${dt.month}/${dt.day}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final query = _searchCtrl.text.trim().toLowerCase();
    final filtered = query.isEmpty
        ? _list
        : _list
              .where(
                (s) =>
                    s.title.toLowerCase().contains(query) ||
                    s.turns.any(
                      (t) => t.question.toLowerCase().contains(query),
                    ),
              )
              .toList();
    final pinned = filtered.where((s) => s.isPinned).toList();
    final others = filtered.where((s) => !s.isPinned).toList();

    return DraggableScrollableSheet(
      initialChildSize: 0.72,
      minChildSize: 0.45,
      maxChildSize: 0.92,
      expand: false,
      builder: (context, scrollController) => Column(
        children: [
          const SizedBox(height: 10),
          Container(
            width: 38,
            height: 4,
            decoration: BoxDecoration(
              color: scheme.onSurfaceVariant.withValues(alpha: 0.3),
              borderRadius: AppRadius.pillShape,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 12, 10, 8),
            child: Row(
              children: [
                Text(
                  context.ui('历史会话（${_list.length}）'),
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  ),
                ),
                const Spacer(),
                if (_list.any((s) => !s.isPinned))
                  IconButton(
                    tooltip: context.ui('清空非置顶会话'),
                    icon: const Icon(Icons.delete_sweep_outlined),
                    onPressed: () async {
                      final next = await widget.onClearUnpinned();
                      if (mounted && next != null) setState(() => _list = next);
                    },
                  ),
                CupertinoButton.tinted(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 7,
                  ),
                  minimumSize: const Size(0, 36),
                  borderRadius: AppRadius.cardMd,
                  onPressed: widget.onNew,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.add_rounded, size: 18),
                      const SizedBox(width: 4),
                      Text(context.ui('新对话')),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
            child: TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: context.ui('搜索会话标题或内容…'),
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                isDense: true,
                filled: true,
                fillColor: AppChrome.of(context).groupedBackground,
                border: OutlineInputBorder(
                  borderRadius: AppRadius.cardLg,
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Text(
                      context.ui(_list.isEmpty ? '暂无历史会话' : '没有匹配的会话'),
                      style: TextStyle(
                        fontSize: 14,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                : ListView(
                    controller: scrollController,
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 24),
                    children: [
                      if (pinned.isNotEmpty) ...[
                        _sectionLabel(context, '置顶会话'),
                        for (final s in pinned) _buildSessionTile(s),
                        const SizedBox(height: 10),
                      ],
                      if (others.isNotEmpty) ...[
                        if (pinned.isNotEmpty) _sectionLabel(context, '最近会话'),
                        for (final s in others) _buildSessionTile(s),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _sectionLabel(BuildContext context, String title) => Padding(
    padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
    child: Text(
      context.ui(title),
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );

  Widget _buildSessionTile(AiChatSession session) {
    final scheme = Theme.of(context).colorScheme;
    final active = session.id == widget.activeId;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: active
            ? scheme.primary.withValues(alpha: 0.12)
            : AppChrome.of(context).groupedBackground,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.cardLg,
          side: active
              ? BorderSide(color: scheme.primary.withValues(alpha: 0.45))
              : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          contentPadding: const EdgeInsets.fromLTRB(14, 4, 6, 4),
          leading: Icon(
            session.isPinned
                ? Icons.push_pin_rounded
                : Icons.chat_bubble_outline,
            size: 20,
            color: active ? scheme.primary : scheme.onSurfaceVariant,
          ),
          title: Text(
            session.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 15,
              fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              color: scheme.onSurface,
            ),
          ),
          subtitle: Text(
            '${session.turns.length} 轮对话 · ${_formatTime(session.updatedAt)}',
            style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
          ),
          trailing: GlassMenuButton<String>(
            tooltip: '会话操作',
            child: const Padding(
              padding: EdgeInsets.all(8),
              child: Icon(Icons.more_vert_rounded, size: 20),
            ),
            entriesBuilder: (_) => [
              GlassMenuItem(
                value: 'pin',
                label: session.isPinned ? '取消置顶' : '置顶会话',
                icon: session.isPinned
                    ? Icons.push_pin_outlined
                    : Icons.push_pin_rounded,
              ),
              const GlassMenuItem(
                value: 'rename',
                label: '重命名',
                icon: Icons.edit_outlined,
              ),
              const GlassMenuDivider(),
              const GlassMenuItem(
                value: 'delete',
                label: '删除',
                icon: Icons.delete_outline_rounded,
                destructive: true,
              ),
            ],
            onSelected: (action) async {
              if (action == 'pin') {
                final next = await widget.onTogglePin(session);
                if (mounted) setState(() => _list = next);
              } else if (action == 'rename') {
                final next = await widget.onRename(session);
                if (mounted && next != null) setState(() => _list = next);
              } else if (action == 'delete') {
                final next = await widget.onDelete(session);
                if (mounted) setState(() => _list = next);
              }
            },
          ),
          onTap: () => widget.onSelect(session),
        ),
      ),
    );
  }
}
