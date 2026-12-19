import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:night_reader/core/reader_agent/agent_services.dart';

import 'reader_agent.dart';

import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/models/book/book.dart';
import 'package:night_reader/core/source/public_book.dart';
import 'package:night_reader/features/bookshelf/ai_shelf.dart';
import 'package:night_reader/features/bookshelf/bookshelf_provider.dart';
import 'package:night_reader/features/reader/session/reader_open_target.dart';
import 'package:night_reader/shared/navigation/book_open_route.dart';
import 'package:provider/provider.dart';
import 'package:night_reader/core/models/search/search_book.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/features/about/external_url_launcher.dart';
import 'package:night_reader/features/book_detail/book_detail_page.dart';
import 'package:night_reader/features/search/search_page.dart';
import 'package:night_reader/features/settings/agent_settings_page.dart';
import 'package:night_reader/shared/layout/readable_width.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/glass/glass_menu.dart';
import 'package:night_reader/shared/widgets/popups/app_dialogs.dart';
import 'package:night_reader/shared/widgets/popups/app_notice.dart';

import 'chat_catalog.dart';
import 'chat_reply.dart';
import 'explore_page.dart';
import 'personal_library.dart';
import 'mobile_catalog.dart';

enum _Action { library, sources, settings }

class DiscoveryChat extends StatefulWidget {
  const DiscoveryChat({
    super.key,
    this.ask,
    this.initialQuery = '',
    this.lookup,
    this.launcher,
    this.shelfMode = false,
  });
  final bool shelfMode;
  final String initialQuery;
  final Future<String> Function(List<AgentMessage>, CancelToken)? ask;
  final CatalogLookup? lookup;
  final Future<bool> Function(Uri)? launcher;
  @override
  State<DiscoveryChat> createState() => _DiscoveryChatState();
}

class _DiscoveryChatState extends State<DiscoveryChat> {
  final _draft = TextEditingController();
  final _scroll = ScrollController();
  final _turns =
      <
        ({
          String question,
          String raw,
          ChatReply reply,
          ChatCatalog? catalog,
          String? notice,
        })
      >[];
  final _library = PersonalLibrary();
  CancelToken? _token;
  String? _pending, _error;
  String? _endpoint;
  String? _checking;
  String? _reading;
  List<Book> _books = const [];

  @override
  void initState() {
    super.initState();
    _draft.text = widget.initialQuery;
    if (widget.shelfMode) _reloadShelf();
  }

  Future<void> _reloadShelf() async {
    try {
      final books = await AiShelf(context.read<BookshelfProvider>()).books();
      if (mounted) setState(() => _books = books);
    } catch (_) {
      if (mounted) setState(() => _error = '無法讀取 AI 書架');
    }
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
      _reading = '正在讀取 AI 書架…';
    });
    _bottom();
    try {
      final books = await shelf.books();
      if (!mounted || token.isCancelled) return;
      _books = books;
      final matches = url == null
          ? await AiShelf.matches(books, title)
          : books.where((b) => b.bookUrl == url).toList();
      if (!mounted || token.isCancelled) return;
      if (matches.isEmpty) {
        _error = books.isEmpty
            ? 'AI 書架還沒有書。告訴我想看的作品，或在書架長按書籍加入。'
            : 'AI 書架中找不到這本書。';
        return;
      }
      Book? book = matches.first;
      if (matches.length > 1) {
        book = await showAppActionSheet<Book>(
          context: context,
          title: switchSource == null ? '要繼續讀哪一本？' : '要選哪一本？',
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
        final catalog = MobileCatalog(shelf, endpoint: _endpoint);
        if (selected.isLocal) {
          _error = '本地書沒有線上書源。';
          return;
        }
        if (switchSource) {
          setState(() => _reading = '正在找《${selected.name}》的其他來源…');
          final saved = await catalog.switchSource(
            selected,
            token,
            chapter: chapter,
          );
          if (!mounted || token.isCancelled) return;
          _error = '《${saved.name}》這一章已換至 ${saved.originName}，保留原閱讀位置。';
        } else {
          setState(() => _reading = '正在檢查《${selected.name}》的更新…');
          final result = PublicBook.owns(selected)
              ? await catalog.check(selected, token)
              : await provider.checkBookUpdate(selected);
          if (!mounted || token.isCancelled) return;
          _error = result.failed
              ? '暫時無法確認更新。'
              : result.hasUpdate
              ? '《${selected.name}》目錄新增 ${result.newChapterCount} 章。'
              : '《${selected.name}》目錄沒有新增章節。';
        }
        await _reloadShelf();
        return;
      }
      setState(
        () => _reading = book!.isLocal ? '正在開啟本地書…' : '正在用原書源檢查《${book.name}》…',
      );
      final index = chapterUrl == null
          ? null
          : await shelf.chapterIndex(selected, chapterUrl);
      if (chapterUrl != null && index == null) {
        _error = '章節已變更或無法免費閱讀，請重新查詢。';
        return;
      }
      final checking = CancelToken();
      final result = index != null
          ? (book: selected, notice: '開啟《${selected.name}》')
          : await shelf.resume(
              selected.bookUrl,
              token,
              check: PublicBook.owns(selected)
                  ? (b) => MobileCatalog(shelf).check(b, checking)
                  : null,
            );
      checking.cancel();
      if (!mounted ||
          token.isCancelled ||
          ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      if (result == null) {
        _error = '書籍或書源已變更，請重新選書。';
        return;
      }
      _error = result.notice;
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
            error is CatalogFailure ? error.message : '暫時找不到可核對的其他來源，保留原書源和進度。',
          false => '暫時無法確認更新，已保留原目錄。',
          null => '無法開啟這本書，請檢查書架與下載內容。',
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

  String _metadata(Book book) => [
    context.ui(book.bookKind == BookSourceKind.comic ? '漫畫' : '小說'),
    if (book.author.isNotEmpty) book.author,
    if (book.originName.isNotEmpty) book.originName,
  ].join(' · ');

  String _progress(Book book) => [
    if (book.durChapterTime > 0)
      context.ui(
        '讀至 ${book.durChapterTitle ?? '第 ${book.chapterIndex + 1} ${book.bookKind == BookSourceKind.comic ? '話' : '章'}'}',
      )
    else
      context.ui('未讀'),
    if (book.latestChapterTitle case final latest? when latest.isNotEmpty)
      context.ui(PublicBook.owns(book) ? '來源目錄至 $latest' : '更新至 $latest'),
  ].join(' · ');

  String _summary(Book book) => '${_metadata(book)}\n${_progress(book)}';

  @override
  void dispose() {
    _token?.cancel();
    _draft.dispose();
    _scroll.dispose();
    _library.close();
    super.dispose();
  }

  void _reset() {
    _token?.cancel();
    _draft.clear();
    setState(() {
      _turns.clear();
      _token = null;
      _pending = _error = _endpoint = _checking = _reading = null;
    });
  }

  Future<void> _page(Widget page) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  Future<void> _send([String? choice, ChatReply? explicit]) async {
    final text = choice ?? _draft.text.trim();
    if (text.isEmpty || _token != null) return;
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
    });
    if (choice == null) _draft.clear();
    FocusScope.of(context).unfocus();
    _bottom();
    AgentServices? services;
    ReaderAgent? agent;
    try {
      final messages = <AgentMessage>[
        (
          role: 'system',
          content: '''你是小說和漫畫閱讀助手。沿用最近對話的作品和類型，用讀者的語言回答。只給書名也表示想讀，直接呼叫 find_chapters，每次一部。辨識分冊、副標題、別名與系列歸屬，book.title 保留指定書名，知道作者就填 author。分冊或別名務必把最常見的系列名或正式書名另填在 searchTitle，供搜尋合集使用。沒有指定章號時從第一章或第一話開始，chapter=1，count=1。明確要求最新章或最近幾話才省略 chapter，使用 count。選擇來源和整理直連在下一階段完成。推薦作品呼叫 recommend_books。一般聊天或需要澄清時直接用文字。禁止自行提供網址、報更新數字、保證免費或宣稱已入架。書架與進度留在手機，不要求密碼或金鑰。''',
        ),
        for (final turn in _turns.skip(
          _turns.length > 6 ? _turns.length - 6 : 0,
        )) ...[
          (role: 'user', content: discoveryText(turn.question)),
          (role: 'assistant', content: discoveryText(turn.raw)),
        ],
        (role: 'user', content: discoveryText(text)),
      ];
      final String raw;
      if (explicit != null && widget.lookup != null) {
        raw = explicit.catalogHistory();
      } else if (widget.ask case final ask?) {
        raw = await ask(messages, token);
      } else {
        final config = await AgentConfig.load();
        if (!mounted || token.isCancelled) return;
        if (!config.configured) {
          _error = '請先設定 AI 服務，再送出訊息。';
          await _page(const AgentSettingsPage());
          return;
        }
        if (_endpoint != null && _endpoint != config.identity) {
          throw const AgentFailure('服務已變更，請開新對話。');
        }
        _endpoint = config.identity;
        services = AgentServices(config);
        agent = ReaderAgent(services);
        raw = explicit?.catalogHistory() ?? await agent.ask(messages, token);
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
        setState(() => _checking = book.title);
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
                        endpoint: _endpoint,
                        candidates: agent.candidates.toList(),
                        services: agent.services,
                      ).lookup,
                    if (!widget.shelfMode && _library.connected)
                      _library.catalog,
                    sourceCatalog,
                  ],
          );
          if (catalog == null) {
            status = reply.chapter == null ? 'missing' : 'chapter_missing';
            notice = widget.shelfMode
                ? '沒有找到可核對的免費章節。請檢查獨立搜尋服務或已啟用的書源。'
                : _library.connected
                ? '暫時找不到這些章節的免費來源。'
                : '目前找不到這些章節的免費來源，可檢查已啟用的書源或稍後重試。';
          } else {
            status = 'found';
            final count = catalog.entries.length;
            if ((widget.shelfMode ||
                    catalog.shelfCopy != null &&
                        PublicBook.owns(catalog.shelfCopy!.info)) &&
                mounted &&
                !token.isCancelled) {
              final copy = catalog.shelfCopy;
              if (copy != null) {
                try {
                  final shelf = AiShelf(context.read<BookshelfProvider>());
                  final existing = await MobileCatalog(shelf)
                      .existingCopy(catalog);
                  if (!mounted || token.isCancelled) return;
                  if (existing == null) {
                    await shelf.save(
                      copy.info,
                      copy.toc,
                      token: token,
                      checkedAgainst: catalog.checkedAgainst,
                      verifiedText: catalog.verifiedText,
                    );
                    notice = '已加入 AI 書架，點書名即可閱讀。';
                  } else {
                    catalog = existing;
                    notice = '這本書已在 AI 書架，點書名即可繼續閱讀。';
                  }
                  if (agent != null && !token.isCancelled) {
                    MobileCatalog(
                      shelf,
                      endpoint: _endpoint,
                    ).generateSource(catalog);
                  }
                  if (mounted) await _reloadShelf();
                } on FormatException {
                  status = 'error';
                  catalog = null;
                  notice = '目錄或圖片已變更，已保留原書架和進度。請重試查詢。';
                } catch (_) {
                  notice = '找到章節，但無法加入 AI 書架。請確認分組是否已滿。';
                }
              } else {
                notice = '只找到外部章節連結，尚未加入 AI 書架。';
              }
            }
            if (reply.chapter == null && count < reply.count) {
              notice = '${notice ?? ''}目前只找到 $count 個可免費閱讀的章節。';
            }
          }
        } on CatalogFailure catch (error) {
          status = 'error';
          notice = error.message;
        } on Exception {
          status = 'error';
          notice = widget.shelfMode
              ? '暫時無法核對免費章節。請檢查網路和搜尋服務。'
              : '暫時無法確認免費來源。請檢查連線或稍後重試。';
        }
      }
      if (!mounted || token.isCancelled) return;
      final history = reply.catalog
          ? reply.catalogHistory(status: status)
          : identical(parsed, reply)
          ? raw
          : reply.text;
      _turns.add((
        question: text,
        raw: history,
        reply: reply,
        catalog: catalog,
        notice: notice,
      ));
    } on AgentFailure catch (e) {
      if (mounted && !token.isCancelled) _error = e.message;
    } catch (_) {
      if (mounted && !token.isCancelled) _error = '沒有收到完整回覆，請檢查 AI 服務或再試一次。';
    } finally {
      services?.close();
      if (mounted && identical(_token, token)) {
        if ((_error != null || token.isCancelled) && _draft.text.isEmpty) {
          _draft.text = text;
        }
        setState(() {
          _pending = _checking = null;
          _token = null;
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

  Future<void> _open(Suggestion book) async {
    final action = await showAppActionSheet<String>(
      context: context,
      title: book.title,
      actions: [
        AppSheetAction(
          label: widget.shelfMode ? '找免費章節並加入 AI 書架' : '找免費章節',
          value: 'catalog',
          icon: Icons.list_alt,
        ),
        if (!widget.shelfMode)
          const AppSheetAction(
            label: '交給個人書庫找書並追更',
            value: 'subscribe',
            icon: Icons.cloud_outlined,
          ),
        const AppSheetAction(
          label: '搜尋已有書源',
          value: 'search',
          icon: Icons.search,
        ),
      ],
    );
    if (!mounted || action == null) return;
    if (action == 'catalog') {
      await _send(
        context.ui('找《${book.title}》最新免費章節'),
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
    return Scaffold(
      backgroundColor: bg,
      appBar: GlassNavHeader(
        title: widget.shelfMode ? 'AI 書架' : 'AI 找書',
        backgroundColor: bg,
        leading: widget.shelfMode
            ? null
            : GlassIconButton(
                icon: Icons.add_rounded,
                tooltip: '新對話',
                onPressed: _reset,
              ),
        actions: [
          if (widget.shelfMode)
            GlassIconButton(
              icon: Icons.add_rounded,
              tooltip: '新對話',
              onPressed: _reset,
            ),
          GlassMenuButton<_Action>(
            icon: Icons.more_horiz_rounded,
            tooltip: '更多',
            entriesBuilder: (_) => [
              if (!widget.shelfMode)
                const GlassMenuItem(
                  value: _Action.library,
                  label: '個人追更書庫',
                  icon: Icons.cloud_outlined,
                ),
              const GlassMenuItem(
                value: _Action.sources,
                label: '瀏覽書源',
                icon: Icons.explore_outlined,
              ),
              const GlassMenuItem(
                value: _Action.settings,
                label: 'AI 服務',
                icon: Icons.settings_outlined,
              ),
            ],
            onSelected: (action) => switch (action) {
              _Action.library => _library.open(context),
              _Action.sources => _page(const ExplorePage()),
              _Action.settings => _page(const AgentSettingsPage()),
            },
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: ReadableWidth.cardInsetOf(context),
          child: Column(
            children: [
              if (widget.shelfMode &&
                  _books.isNotEmpty &&
                  MediaQuery.viewInsetsOf(context).bottom == 0)
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: _books.length,
                    itemBuilder: (context, i) {
                      final book = _books[i];
                      return Card(
                        elevation: 0,
                        color: scheme.surface,
                        child: ListTile(
                          leading: Icon(
                            Icons.menu_book_outlined,
                            color: scheme.primary,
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
                          trailing: const Icon(Icons.chevron_right_rounded),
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
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  itemCount: _turns.length + 1,
                  itemBuilder: (context, index) {
                    if (index == 0) {
                      if (_reading case final status?) {
                        return _line(context.ui(status), false);
                      }
                      if (_pending case final question?) {
                        return Column(
                          children: [
                            _line(question, true),
                            _line(
                              context.ui(
                                _checking == null
                                    ? '正在想適合你的書…'
                                    : '正在找《$_checking》的免費章節…',
                              ),
                              false,
                            ),
                          ],
                        );
                      }
                      if (_error case final error?) {
                        return _line(context.ui(error), false);
                      }
                      if (empty) {
                        return _line(
                          context.ui(
                            widget.shelfMode
                                ? _books.isEmpty
                                      ? '告訴我想看的作品，找到可讀書源就會加入這裡。也可以在書架長按一本書，選「加入 AI 書架」。'
                                      : '說「繼續閱讀」，我會先用原書源檢查更新，再回到上次的位置。'
                                : '今天想看什麼？說說喜歡的故事、想找的書，或不想踩的雷。',
                          ),
                          false,
                        );
                      }
                      return const SizedBox.shrink();
                    }
                    final turn = _turns[_turns.length - index];
                    return Column(
                      children: [
                        _line(turn.question, true),
                        if (turn.reply.text.isNotEmpty)
                          _line(turn.reply.text, false),
                        if (turn.notice case final notice?)
                          _line(context.ui(notice), false),
                        for (final book in turn.reply.books)
                          Card(
                            margin: const EdgeInsets.only(bottom: 14),
                            elevation: 0,
                            color: scheme.surface,
                            clipBehavior: Clip.antiAlias,
                            child: Column(
                              children: [
                                ListTile(
                                  leading: Icon(
                                    Icons.menu_book_outlined,
                                    color: scheme.primary,
                                  ),
                                  title: Text(book.title),
                                  subtitle: Text(
                                    [
                                      context.ui(
                                        book.kind == 'comic' ? '漫畫' : '小說',
                                      ),
                                      if (book.author.isNotEmpty) book.author,
                                    ].join(' · '),
                                  ),
                                  trailing: const Icon(
                                    Icons.chevron_right_rounded,
                                  ),
                                  onTap: busy
                                      ? null
                                      : () {
                                          final url = turn
                                              .catalog
                                              ?.shelfCopy
                                              ?.info
                                              .bookUrl;
                                          if (url != null &&
                                              _books.any(
                                                (b) => b.bookUrl == url,
                                              )) {
                                            _resume('', url: url);
                                          } else {
                                            _open(book);
                                          }
                                        },
                                ),
                                if (turn.catalog case final catalog?)
                                  ..._rows(catalog, turn.reply),
                                if (turn.reply.catalog && turn.catalog == null)
                                  TextButton.icon(
                                    onPressed: busy
                                        ? null
                                        : () =>
                                              _send(turn.question, turn.reply),
                                    icon: const Icon(Icons.refresh),
                                    label: Text(context.ui('重試查詢')),
                                  ),
                              ],
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ),
              if (!busy && MediaQuery.sizeOf(context).height > 420)
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      if (widget.shelfMode && _books.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ActionChip(
                            label: Text(context.ui('繼續閱讀')),
                            onPressed: () => _resume(''),
                          ),
                        ),
                      for (final s
                          in empty
                              ? ['懸疑漫畫', '輕鬆的小說', '推薦一本完結作品']
                              : ['換一本', '類似作品', '找小說'])
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ActionChip(
                            label: Text(context.ui(s)),
                            onPressed: () => _send(context.ui(s)),
                          ),
                        ),
                    ],
                  ),
                ),
              Container(
                margin: const EdgeInsets.only(top: 8, bottom: 14),
                padding: const EdgeInsets.fromLTRB(18, 4, 5, 4),
                decoration: BoxDecoration(
                  color: scheme.surface,
                  borderRadius: BorderRadius.circular(28),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _draft,
                        minLines: 1,
                        maxLines: 3,
                        maxLength: 1200,
                        readOnly: busy,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => _send(),
                        decoration: InputDecoration.collapsed(
                          hintText: context.ui('接著聊，或說說想看什麼…'),
                        ).copyWith(counterText: ''),
                      ),
                    ),
                    IconButton.filled(
                      tooltip: context.ui(busy ? '停止' : '送出'),
                      onPressed: busy ? () => _token?.cancel() : () => _send(),
                      icon: Icon(
                        busy ? Icons.stop_rounded : Icons.arrow_upward_rounded,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _images(CatalogEntry row) async {
    final selected = await showAppActionSheet<int>(
      context: context,
      title: row.title,
      message: '${row.url!.host} · ${row.pages.length} 頁',
      actions: [
        const AppSheetAction(value: -1, label: '複製整話圖片連結', icon: Icons.copy),
        for (final (i, page) in row.pages.indexed)
          AppSheetAction(
            value: i,
            label: '第 ${i + 1} 頁',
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
        if (mounted) AppNotice.of(context).show('無法複製圖片連結');
        return;
      }
      if (mounted) AppNotice.of(context).show('已依頁序複製圖片連結');
      return;
    }
    await launchExternalUrlWithFeedback(
      context,
      row.pages[selected].toString(),
      launcher: widget.launcher,
    );
  }

  List<Widget> _rows(ChatCatalog catalog, ChatReply reply) {
    final local = catalog.local;
    final url = catalog.shelfCopy?.info.bookUrl;
    final saved = url != null && _books.any((b) => b.bookUrl == url);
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
      const Divider(height: 1),
      for (final row in catalog.select(reply))
        ListTile(
          dense: true,
          title: Text(row.title),
          subtitle: Text(
            [
              context.ui('免費'),
              if (row.date.isNotEmpty) row.date,
              if (row.pages.isNotEmpty)
                context.ui('${row.pages.length} 頁 · 圖片連結'),
            ].join(' · '),
          ),
          trailing: saved && row.pages.isNotEmpty
              ? IconButton(
                  tooltip: context.ui('圖片連結'),
                  onPressed: () => _images(row),
                  icon: const Icon(Icons.collections_outlined, size: 18),
                )
              : saved && row.chapterUrl != null
              ? const Icon(Icons.menu_book_outlined, size: 18)
              : row.pages.isNotEmpty
              ? const Icon(Icons.collections_outlined, size: 18)
              : row.url == null
              ? null
              : const Icon(Icons.open_in_new_rounded, size: 18),
          onTap: saved && row.chapterUrl != null
              ? () => _resume('', url: url, chapterUrl: row.chapterUrl)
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
          title: Text(context.ui('打開完整目錄')),
          subtitle: Text(catalog.source),
          onTap: openIndex,
        ),
    ];
  }

  Widget _line(String text, bool mine) {
    final scheme = Theme.of(context).colorScheme;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: EdgeInsets.only(
          bottom: 16,
          left: mine ? 24 : 0,
          right: mine ? 0 : 24,
        ),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: mine ? scheme.primaryContainer : scheme.surface,
          borderRadius: BorderRadius.circular(19),
        ),
        child: SelectableText(
          text,
          style: TextStyle(
            fontSize: 16,
            height: 1.55,
            color: mine ? scheme.onPrimaryContainer : scheme.onSurface,
          ),
        ),
      ),
    );
  }
}
