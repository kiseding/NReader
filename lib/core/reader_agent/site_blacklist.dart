import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synchronized/synchronized.dart';

import '../source/public_pages.dart';
import '../utils/network_utils.dart';
import '../utils/public_suffix.dart';

class SiteBlacklistEntry {
  const SiteBlacklistEntry({
    required this.host,
    this.reason = '',
    this.source = 'user',
  });

  final String host, reason, source;

  Map<String, String> toJson() => {
    'host': host,
    if (reason.isNotEmpty) 'reason': reason,
    'source': source,
  };
}

/// Device-local search rules. User changes and concurrent tool calls commit
/// through the same lock, with a single preference write per operation.
abstract final class SiteBlacklist {
  // Fill unused slots on upgrade, respecting edits and explicit removals.
  static const presets = {
    'ac.qq.com': '腾讯动漫',
    'manga.bilibili.com': '哔哩哔哩漫画',
    'zhihu.com': '知乎',
    'tieba.baidu.com': '百度贴吧',
    'kuaikanmanhua.com': '快看漫画',
    'dongmanmanhua.cn': '咚漫漫画',
    'webtoons.com': 'WEBTOON',
    'bilibilicomics.com': 'Bilibili Comics',
    'kanman.com': '看漫画',
    'manhuatai.com': '漫画台',
    'mkzhan.com': '漫客栈',
    'zymk.cn': '知音漫客',
    'u17.com': '有妖气',
    'mangaplus.shueisha.co.jp': 'MANGA Plus',
    'shonenjumpplus.com': '少年 Jump+',
    'comic-walker.com': 'ComicWalker',
    'piccoma.com': 'Piccoma',
    'comic.naver.com': 'Naver Webtoon',
    'webtoon.kakao.com': 'Kakao Webtoon',
    'qidian.com': '起点中文网',
    'qdmm.com': '起点女生网',
    'jjwxc.net': '晋江文学城',
    'fanqienovel.com': '番茄小说',
    'fqnovel.com': '番茄小说',
    'qimao.com': '七猫免费小说',
    'tadu.com': '塔读文学',
    'zongheng.com': '纵横中文网',
    'faloo.com': '飞卢小说',
    '17k.com': '17K 小说',
    'hongxiu.com': '红袖添香',
    'readnovel.com': '小说阅读网',
    'xxsy.net': '潇湘书院',
    'xs8.cn': '言情小说吧',
    'ciweimao.com': '刺猬猫',
    'sfacg.com': '菠萝包轻小说',
    'weread.qq.com': '微信读书',
    'book.qq.com': 'QQ 阅读',
    'novel.qq.com': 'QQ 阅读',
    'reader.qq.com': 'QQ 阅读',
    'read.qq.com': 'QQ 阅读',
    'xiaoshuo.qq.com': 'QQ 阅读',
    'yunqi.qq.com': '云起书院',
    'chuangshi.qq.com': '创世中文网',
    'yuedu.163.com': '网易云阅读',
    'ireader.com.cn': '掌阅',
    'zhangyue.com': '掌阅',
    'shuqi.com': '书旗小说',
    'heiyan.com': '黑岩阅读',
    'motie.com': '磨铁文学',
    'baike.baidu.com': '百度百科',
    'dushu.baidu.com': '百度小说',
    'zhidao.baidu.com': '百度知道',
    'baijiahao.baidu.com': '百家号',
    'wenku.baidu.com': '百度文库',
    'docin.com': '豆丁网',
    'kongfz.com': '孔夫子旧书网',
    '360kan.com': '360 影视',
    'jingyan.baidu.com': '百度经验',
    'mbd.baidu.com': '百度资讯',
    'haokan.baidu.com': '好看视频',
    'baike.sogou.com': '搜狗百科',
    'wenwen.sogou.com': '搜狗问问',
    'baike.so.com': '360 百科',
    'wenda.so.com': '360 问答',
    'wikipedia.org': '维基百科',
    'moegirl.org.cn': '萌娘百科',
    'fandom.com': 'Fandom 百科',
    'gamersky.com': '游民星空',
    'taptap.cn': 'TapTap',
    'taptap.com': 'TapTap',
    'douban.com': '豆瓣',
    'weibo.com': '微博',
    'xiaohongshu.com': '小红书',
    'bilibili.com': '哔哩哔哩',
    'douyin.com': '抖音',
    'kuaishou.com': '快手',
    'toutiao.com': '今日头条',
    'sohu.com': '搜狐',
    '163.com': '网易',
    'sina.com.cn': '新浪',
    'sina.cn': '新浪',
    'cctv.com': '央视网',
    'news.qq.com': '腾讯新闻',
    'csdn.net': 'CSDN',
    'jianshu.com': '简书',
    'reddit.com': 'Reddit',
    'quora.com': 'Quora',
    'youtube.com': 'YouTube',
    'v.qq.com': '腾讯视频',
    'iqiyi.com': '爱奇艺',
    'youku.com': '优酷',
    'mgtv.com': '芒果 TV',
    'bgm.tv': 'Bangumi',
    'bangumi.tv': 'Bangumi',
    'myanimelist.net': 'MyAnimeList',
  };

  static const preference = 'reader_agent.site_blacklist';
  static const maxEntries = 500;
  static const maxReasonLength = 240;
  static const _maxBytes = 2 * 1024 * 1024;
  static final _lock = Lock();
  static Map<String, SiteBlacklistEntry> _sites = {};
  static Set<String> _removed = {};
  static bool _loaded = false;
  static List<SiteBlacklistEntry> get entries => List.unmodifiable([
    ..._sites.values.where((e) => e.source != 'preset'),
    ..._sites.values.where((e) => e.source == 'preset'),
  ]);

  static Future<void> load() async {
    if (_loaded) return;
    await _lock.synchronized(() async {
      if (_loaded) return;
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(preference);
      if (raw == null) {
        _sites = _presetEntries();
      } else {
        final data = jsonDecode(raw) as Map;
        _removed = data['removed'] is List
            ? (data['removed'] as List)
                  .whereType<String>()
                  .take(maxEntries)
                  .toSet()
            : {};
        _sites = _decode(
          data['sites'] is Iterable ? data['sites'] as Iterable : const [],
          null,
        );
        for (final entry in _presetEntries().entries) {
          if (_sites.length >= maxEntries) break;
          if (!_removed.contains(entry.key) && !_sites.containsKey(entry.key)) {
            _sites[entry.key] = entry.value;
          }
        }
      }
      _loaded = true;
    });
  }

  static String _host(Uri uri) {
    final host = uri.host.contains('%')
        ? Uri.tryParse(NetworkUtils.toAsciiHost(uri.toString()))?.host ?? ''
        : uri.host;
    return host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  }

  static Map<String, SiteBlacklistEntry> _presetEntries() => {
    for (final item in presets.entries)
      item.key: SiteBlacklistEntry(
        host: item.key,
        reason: item.value,
        source: 'preset',
      ),
  };

  static String? normalize(String input) {
    final value = input.trim();
    if (value.isEmpty ||
        value.length > 4096 ||
        value.contains(RegExp(r'[\s\\]'))) {
      return null;
    }
    final uri = Uri.tryParse(value.contains('://') ? value : 'https://$value');
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.userInfo.isNotEmpty ||
        uri.port != 443) {
      return null;
    }
    final host = _host(uri).replaceFirst(RegExp(r'^www\.'), '');
    if (host.length > 253 ||
        !host.contains('.') ||
        host
            .split('.')
            .any(
              (part) =>
                  !RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$')
                      .hasMatch(part),
            ) ||
        registrableDomain(host) == null ||
        !PublicPages.valid(Uri.https(host, '/'))) {
      return null;
    }
    return host;
  }

  /// Canonical site key that folds mobile/desktop mirrors (`m.`, `wap.`,
  /// `www.`) of the same site together for site-worker grouping and same-site
  /// catalog navigation (e.g. `m.example.com` -> `www.example.com`).
  static String? siteKey(String input) {
    final host = normalize(input);
    if (host == null) return null;
    final stripped = host.replaceFirst(RegExp(r'^(?:m|wap)\.'), '');
    if (stripped != host && normalize(stripped) != null) {
      return stripped;
    }
    return host;
  }

  static bool sameSite(Uri a, Uri b) {
    if (a.scheme != b.scheme || a.port != b.port) return false;
    final ka = siteKey(a.host);
    return ka != null && ka == siteKey(b.host);
  }

  static bool contains(Uri uri) {
    if (_sites.isEmpty) return false;
    var host = _host(uri);
    while (host.contains('.')) {
      if (_sites.containsKey(host)) return true;
      host = host.substring(host.indexOf('.') + 1);
    }
    return false;
  }

  static bool allows(Uri uri) => PublicPages.valid(uri) && !contains(uri);

  static Iterable<Uri> filter(Iterable<Uri> urls) => urls.where(allows);

  /// Batch boundary for search_web. Only the domain list goes to the model;
  /// keep distinct pages on one host for later chapter verification.
  static Future<({List<Uri> pages, List<String> hosts})> validateResults(
    Iterable<Uri> urls,
  ) async {
    await load();
    final pages = <Uri>{};
    final hosts = <String>{};
    for (final url in filter(urls)) {
      final host = normalize(url.host);
      if (host == null) continue;
      pages.add(url);
      hosts.add(host);
    }
    return (pages: pages.toList(), hosts: hosts.toList());
  }

  static String _reason(String text) => String.fromCharCodes(
    text.trim().replaceAll(RegExp(r'\s+'), ' ').runes.take(maxReasonLength),
  );

  static Map<String, SiteBlacklistEntry> _decode(
    Iterable rows,
    String? origin,
  ) {
    final result = <String, SiteBlacklistEntry>{};
    for (final row in rows) {
      final raw = row is Map ? row['host'] ?? row['domain'] ?? row['url'] : row;
      if (raw is! String || raw.trimLeft().startsWith('#')) continue;
      final host = normalize(raw);
      if (host == null) continue;
      final reason = row is Map ? row['reason'] : null;
      final source = row is Map ? row['source'] : null;
      result[host] = SiteBlacklistEntry(
        host: host,
        reason: reason is String ? _reason(reason) : '',
        source:
            origin ??
            (const {'ai', 'import', 'preset'}.contains(source)
                ? source as String
                : 'user'),
      );
      if (result.length > maxEntries) {
        throw const FormatException('网站过滤器最多支持 500 个站点。');
      }
    }
    return result;
  }

  static List<SiteBlacklistEntry> parse(String text) {
    if (text.length > _maxBytes || utf8.encode(text).length > _maxBytes) {
      throw const FormatException('过滤规则文件不能超过 2 MB。');
    }
    final value = text.trim();
    Object? rows;
    if (value.startsWith('[') || value.startsWith('{')) {
      try {
        final data = jsonDecode(value);
        rows = data is Map ? data['sites'] ?? data['hosts'] : data;
      } on FormatException {
        throw const FormatException('过滤规则的 JSON 格式有误。');
      }
    } else {
      rows = const LineSplitter().convert(value);
    }
    if (rows is! List) throw const FormatException('请提供域名列表或包含 sites 的 JSON。');
    final sites = _decode(rows, 'import');
    if (sites.isEmpty) throw const FormatException('没有找到有效的公开域名。');
    return sites.values.toList();
  }

  static Future<int> _change(
    void Function(Map<String, SiteBlacklistEntry>, Set<String>) edit,
  ) async {
    await load();
    return _lock.synchronized(() async {
      final next = {..._sites};
      final removed = {..._removed};
      edit(next, removed);
      if (next.length > maxEntries) {
        throw const FormatException('网站过滤器最多支持 500 个站点。');
      }
      while (removed.length > maxEntries) {
        removed.remove(
          removed.firstWhere((host) => !presets.containsKey(host)),
        );
      }
      final prefs = await SharedPreferences.getInstance();
      final saved = await prefs.setString(
        preference,
        jsonEncode({
          'version': 1,
          'sites': next.values.toList(),
          'removed': removed.toList(),
        }),
      );
      if (!saved) throw const FormatException('未能保存过滤规则，请重试。');
      final count = next.length - _sites.length;
      _sites = next;
      _removed = removed;
      return count;
    });
  }

  static Future<void> edit(
    String input, {
    String reason = '',
    String? previous,
  }) async {
    final host = normalize(input);
    if (host == null) throw const FormatException('请输入有效的公开域名或 HTTPS 网址。');
    await _change((next, removed) {
      if (host != previous && next.containsKey(host)) {
        throw const FormatException('站点已存在，请点击原条目编辑。');
      }
      if (previous != null && previous != host) {
        next.remove(previous);
        removed.add(previous);
      }
      removed.remove(host);
      next[host] = SiteBlacklistEntry(host: host, reason: _reason(reason));
    });
  }

  static Future<void> remove(String host) async {
    await _change((next, removed) {
      if (next.remove(host) != null) removed.add(host);
    });
  }

  static Future<int> addFromAi(Map<Uri, String> inspected, CancelToken token) =>
      _change((next, removed) {
        if (token.isCancelled) throw token.cancelError!;
        for (final entry in inspected.entries.take(12)) {
          final host = normalize(entry.key.host);
          if (host == null ||
              removed.contains(host) ||
              next.containsKey(host) ||
              next.length >= maxEntries) {
            continue;
          }
          next[host] = SiteBlacklistEntry(
            host: host,
            reason: _reason(entry.value),
            source: 'ai',
          );
        }
      });

  static Future<int> importText(String text) async {
    final entries = parse(text);
    return _change((next, removed) {
      for (final entry in entries) {
        next.putIfAbsent(entry.host, () => entry);
        removed.remove(entry.host);
      }
    });
  }

  static Future<int> importFile(String path) async {
    final file = File(path);
    if (await file.length() > _maxBytes) {
      throw const FormatException('过滤规则文件不能超过 2 MB。');
    }
    return importText(await file.readAsString());
  }

  static Future<int> importUrl(
    String input,
    CancelToken token, {
    Dio? client,
  }) async {
    final uri = Uri.tryParse(NetworkUtils.toRequestUrl(input));
    if (uri == null || !PublicPages.valid(uri)) {
      throw const FormatException('请输入指向公开文件的 HTTPS 链接。');
    }
    // PublicPages pins connections to public addresses, limits streamed bytes
    // and checks each redirect. Never reuse the model or search client.
    final pages = PublicPages(
      token,
      client: client,
      maxDocumentBytes: _maxBytes,
    );
    try {
      final body = await pages.read(uri);
      if (token.isCancelled) throw token.cancelError!;
      return await importText(body);
    } finally {
      pages.close();
    }
  }

  static String exportJson() =>
      const JsonEncoder.withIndent('  ')
          .convert({'version': 1, 'sites': entries});

  @visibleForTesting
  static void resetForTesting() {
    _sites = {};
    _removed = {};
    _loaded = false;
  }
}
