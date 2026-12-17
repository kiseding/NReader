import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:night_reader/core/ai_repair/ai_chat_client.dart';
import 'package:night_reader/core/ai_repair/ai_repair_settings.dart';
import 'package:night_reader/core/chinese/ui_language.dart';
import 'package:night_reader/core/models/search/search_book.dart';
import 'package:night_reader/core/models/source/book_source.dart';
import 'package:night_reader/features/about/external_url_launcher.dart';
import 'package:night_reader/features/book_detail/book_detail_page.dart';
import 'package:night_reader/features/search/ai_find/ai_find_page.dart';
import 'package:night_reader/features/search/search_page.dart';
import 'package:night_reader/features/source_manager/ai_repair/ai_repair_settings_page.dart';
import 'package:night_reader/shared/layout/readable_width.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/glass/glass_menu.dart';
import 'package:night_reader/shared/widgets/popups/app_dialogs.dart';

import 'chat_catalog.dart';
import 'chat_reply.dart';
import 'explore_page.dart';
import 'personal_library.dart';

enum _Action { library, sources, agent, settings }

class DiscoveryChat extends StatefulWidget {
  const DiscoveryChat({super.key, this.ask, this.lookup, this.launcher});
  final Future<String> Function(List<AiMessage>, CancelToken)? ask;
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
      _pending = _error = _endpoint = _checking = null;
    });
  }

  Future<void> _page(Widget page) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  Future<void> _send([String? choice, ChatReply? explicit]) async {
    final text = choice ?? _draft.text.trim();
    if (text.isEmpty || _token != null) return;
    final token = CancelToken();
    setState(() {
      _token = token;
      _pending = text;
      _error = null;
    });
    if (choice == null) _draft.clear();
    FocusScope.of(context).unfocus();
    _bottom();
    try {
      final messages = [
        discoveryPrompt(libraryConnected: _library.connected),
        for (final turn in _turns.skip(
          _turns.length > 6 ? _turns.length - 6 : 0,
        )) ...[AiMessage.user(turn.question), AiMessage.assistant(turn.raw)],
        AiMessage.user(text),
      ];
      final String raw;
      if (explicit != null) {
        raw = explicit.catalogHistory();
      } else if (widget.ask case final ask?) {
        raw = await ask(messages, token);
      } else {
        final service = await AiRepairSettings().findService();
        if (!mounted || token.isCancelled) return;
        if (service == null) {
          _error = '請先設定 AI 服務，再送出訊息。';
          await _page(const AiRepairSettingsPage());
          return;
        }
        if (_endpoint != null && _endpoint != service.baseUrl) {
          _error = 'AI 服務已變更，請開新對話。';
          return;
        }
        _endpoint = service.baseUrl;
        raw = (await AiChatClient(
          service,
        ).complete(messages, cancelToken: token)).content;
      }
      if (!mounted || token.isCancelled) return;
      final previous = _turns.reversed
          .take(6)
          .map((t) => t.reply.books)
          .where((b) => b.isNotEmpty)
          .firstOrNull;
      final parsed = ChatReply.parse(raw);
      final reply = explicit ?? parsed.resolve(text, previous ?? const []);
      ChatCatalog? catalog;
      String? notice;
      String? status;
      if (reply.catalog) {
        final book = reply.books.single;
        setState(() => _checking = book.title);
        try {
          catalog = await lookupCatalog(
            book,
            token,
            widget.lookup != null
                ? [widget.lookup!]
                : [
                    publicComic,
                    if (_library.connected) _library.catalog,
                    sourceCatalog,
                  ],
          );
          if (catalog == null) {
            status = 'missing';
            notice = _library.connected
                ? '沒有找到相符的公開目錄。可核對書名或作者後再試。'
                : '沒有找到相符的目錄。可從「更多」連上個人追更書庫，再查其他網站。';
          } else if (catalog.select(reply).isEmpty) {
            status = 'chapter_missing';
            notice = '這份目錄沒有標出指定的章號。';
          } else {
            status = 'found';
          }
        } on Exception {
          status = 'error';
          notice = '目錄查詢失敗，暫時無法確認更新。請檢查連線後再試。';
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
    } catch (_) {
      if (mounted && !token.isCancelled) _error = '沒有收到完整回覆，請檢查 AI 服務或再試一次。';
    } finally {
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
      actions: const [
        AppSheetAction(label: '查最新目錄', value: 'catalog', icon: Icons.list_alt),
        AppSheetAction(
          label: '交給個人書庫找書並追更',
          value: 'subscribe',
          icon: Icons.cloud_outlined,
        ),
        AppSheetAction(label: '搜尋已有書源', value: 'search', icon: Icons.search),
      ],
    );
    if (!mounted || action == null) return;
    if (action == 'catalog') {
      await _send(
        context.ui('查《${book.title}》最新目錄'),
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
        title: 'AI 找書',
        backgroundColor: bg,
        leading: GlassIconButton(
          icon: Icons.add_rounded,
          tooltip: '新對話',
          onPressed: _reset,
        ),
        actions: [
          GlassMenuButton<_Action>(
            icon: Icons.more_horiz_rounded,
            tooltip: '更多',
            entriesBuilder: (_) => const [
              GlassMenuItem(
                value: _Action.library,
                label: '個人追更書庫',
                icon: Icons.cloud_outlined,
              ),
              GlassMenuItem(
                value: _Action.sources,
                label: '瀏覽書源',
                icon: Icons.explore_outlined,
              ),
              GlassMenuItem(
                value: _Action.agent,
                label: '在書源中用 AI 找書',
                icon: Icons.manage_search,
              ),
              GlassMenuItem(
                value: _Action.settings,
                label: 'AI 服務',
                icon: Icons.settings_outlined,
              ),
            ],
            onSelected: (action) => switch (action) {
              _Action.library => _library.open(context),
              _Action.sources => _page(const ExplorePage()),
              _Action.agent => openAiFind(context),
              _Action.settings => _page(const AiRepairSettingsPage()),
            },
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: ReadableWidth.cardInsetOf(context),
          child: Column(
            children: [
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
                      if (_pending case final question?) {
                        return Column(
                          children: [
                            _line(question, true),
                            _line(
                              context.ui(
                                _checking == null
                                    ? '正在想適合你的書…'
                                    : '正在查《$_checking》的目錄…',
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
                          context.ui('今天想看什麼？說說喜歡的故事、想找的書，或不想踩的雷。'),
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
                                  onTap: busy ? null : () => _open(book),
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

  List<Widget> _rows(ChatCatalog catalog, ChatReply reply) {
    final local = catalog.local;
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
          subtitle: row.date.isEmpty && !row.locked
              ? null
              : Text(
                  [
                    if (row.date.isNotEmpty) row.date,
                    if (row.locked) context.ui('付費'),
                  ].join(' · '),
                ),
          trailing: row.url == null
              ? null
              : const Icon(Icons.open_in_new_rounded, size: 18),
          onTap: row.url == null
              ? null
              : () => launchExternalUrlWithFeedback(
                  context,
                  row.url.toString(),
                  launcher: widget.launcher,
                ),
        ),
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
