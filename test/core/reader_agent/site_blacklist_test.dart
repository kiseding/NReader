import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:night_reader/core/reader_agent/site_blacklist.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Iterable<SiteBlacklistEntry> custom() =>
      SiteBlacklist.entries.where((e) => e.source != 'preset');
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SiteBlacklist.resetForTesting();
  });

  test('批量验证仅返回未屏蔽的域名，去重保序且本地保留同站不同页面', () async {
    final results = [
      'https://m.ac.qq.com/a',
      'https://manga.bilibili.com/b',
      'https://zhuanlan.zhihu.com/a',
      'https://tieba.baidu.com/p/1',
      'https://www.kuaikanmanhua.com/book',
      'https://www.read.example/one',
      'https://read.example/two',
      'https://read.example/two',
      'https://other.qq.com/a',
      'https://other.baidu.com/b',
      'https://notzhihu.com/c',
      'http://read.example/a',
      'https://127.0.0.1/a',
    ].map(Uri.parse);
    final batch = await SiteBlacklist.validateResults(results);
    expect(batch.hosts, [
      'read.example',
      'other.qq.com',
      'other.baidu.com',
      'notzhihu.com',
    ]);
    expect(batch.pages, hasLength(5));
    expect(SiteBlacklist.entries, hasLength(SiteBlacklist.presets.length));
    await SiteBlacklist.remove('manga.bilibili.com');
    await SiteBlacklist.edit('new.example', previous: 'ac.qq.com');
    SiteBlacklist.resetForTesting();
    final after = await SiteBlacklist.validateResults(results);
    expect(after.hosts.take(2), ['m.ac.qq.com', 'manga.bilibili.com']);
    expect(
      SiteBlacklist.contains(Uri.parse('https://new.example/book')),
      isTrue,
    );
    expect(
      SiteBlacklist.entries.where((e) => e.source == 'preset'),
      hasLength(SiteBlacklist.presets.length - 2),
    );
  });

  test('规范化域名并匹配所有子域名', () async {
    expect(
      SiteBlacklist.normalize('https://WWW.Example.com/paid?chapter=1'),
      'example.com',
    );
    expect(SiteBlacklist.normalize('example.com'), 'example.com');
    expect(SiteBlacklist.siteKey('m.xbiquge345.com'), 'xbiquge345.com');
    expect(SiteBlacklist.siteKey('wap.biqige.info'), 'biqige.info');
    expect(
      SiteBlacklist.sameSite(
        Uri.https('m.xbiquge345.com', '/shu/10002/'),
        Uri.https('www.xbiquge345.com', '/book/10002/'),
      ),
      isTrue,
    );
    expect(SiteBlacklist.siteKey('m.co.uk'), 'm.co.uk');
    expect(SiteBlacklist.normalize('http://127.0.0.1'), isNull);
    expect(SiteBlacklist.normalize('example.com/path with spaces'), isNull);

    expect(SiteBlacklist.normalize('co.uk'), isNull);
    expect(SiteBlacklist.normalize('github.io'), isNull);
    expect(SiteBlacklist.normalize('https://192.168.0.1/'), isNull);
    await SiteBlacklist.edit('www.example.com', reason: 'VIP');
    expect(SiteBlacklist.contains(Uri.parse('https://example.com/')), isTrue);
    expect(
      SiteBlacklist.contains(Uri.parse('https://m.book.example.com/chapter')),
      isTrue,
    );
    expect(SiteBlacklist.contains(Uri.parse('https://example.org/')), isFalse);
    expect(
      SiteBlacklist.contains(Uri.parse('https://notexample.com/')),
      isFalse,
    );
    expect(
      SiteBlacklist.contains(Uri.parse('https://m.example.com./')),
      isTrue,
    );
    await SiteBlacklist.edit('中文.example');
    expect(SiteBlacklist.contains(Uri.parse('https://书.中文.example/')), isTrue);
  });

  test('支持 JSON 和纯文本导入，重复域名只保留一条', () async {
    final json = SiteBlacklist.parse('''
      {"version":1,"sites":[
        {"host":"paid.example.com","reason":"正版付费"},
        {"url":"https://login.example.org/path"}
      ]}
    ''');
    expect(
      json.map((e) => e.host),
      containsAll(['paid.example.com', 'login.example.org']),
    );

    final count = await SiteBlacklist.importText('''
      # comment
      paid.example.com
      https://free.example.net/list
      paid.example.com
    ''');
    expect(count, 2);
    expect(custom(), hasLength(2));
    expect(SiteBlacklist.entries.first.reason, '');
  });

  test('保存后重新加载仍保留来源和原因', () async {
    final gate = {Uri.parse('https://login.example.com/paid?q=secret'): '需要登录'};
    await SiteBlacklist.addFromAi(gate, CancelToken());
    SiteBlacklist.resetForTesting();
    await SiteBlacklist.load();
    expect(custom().single.host, 'login.example.com');
    expect(custom().single.reason, '需要登录');
    expect(custom().single.source, 'ai');
    expect(SiteBlacklist.exportJson(), isNot(contains('secret')));
    await SiteBlacklist.remove('login.example.com');
    SiteBlacklist.resetForTesting();
    expect(await SiteBlacklist.addFromAi(gate, CancelToken()), 0);
    expect(custom(), isEmpty);
    expect(SiteBlacklist.exportJson(), isNot(contains('login.example.com')));
  });

  test('旧版本规则升级时补入预设，移除预设后重载不会恢复', () async {
    SharedPreferences.setMockInitialValues({
      SiteBlacklist.preference:
          '{"version":1,"sites":[{"host":"old.example","reason":"旧规则"}]}',
    });
    await SiteBlacklist.load();
    expect(custom().single.reason, '旧规则');
    expect(SiteBlacklist.contains(Uri.https('ac.qq.com', '/')), isTrue);
    await SiteBlacklist.remove('ac.qq.com');
    SiteBlacklist.resetForTesting();
    await SiteBlacklist.load();
    expect(SiteBlacklist.contains(Uri.https('old.example', '/')), isTrue);
    expect(SiteBlacklist.contains(Uri.https('ac.qq.com', '/')), isFalse);
    expect(
      SiteBlacklist.contains(Uri.https('manga.bilibili.com', '/')),
      isTrue,
    );
    expect(
      SiteBlacklist.entries.where((e) => e.source == 'preset'),
      hasLength(SiteBlacklist.presets.length - 1),
    );
  });

  test('升级时保留全部原有规则，预设不会挤占已使用的名额', () async {
    final hosts = List.generate(500, (i) => '"x$i.example"').join(',');
    SharedPreferences.setMockInitialValues({
      SiteBlacklist.preference: '{"version":1,"sites":[$hosts]}',
    });
    await SiteBlacklist.load();
    expect(SiteBlacklist.entries, hasLength(500));
    expect(custom(), hasLength(500));
    await SiteBlacklist.edit(
      'x1.example',
      previous: 'x1.example',
      reason: '更新',
    );
    await expectLater(
      SiteBlacklist.edit('extra.example'),
      throwsFormatException,
    );
    expect(SiteBlacklist.entries[1].reason, '更新');
  });

  test('文件导出再导入保留备注，错误或重复编辑不删除原记录', () async {
    final dir = await Directory.systemTemp.createTemp('nr-sites');
    addTearDown(() => dir.delete(recursive: true));
    await SiteBlacklist.edit('a.example', reason: '原备注');
    final file = await File('${dir.path}/sites.json')
        .writeAsString(SiteBlacklist.exportJson());
    await SiteBlacklist.remove('a.example');
    expect(await SiteBlacklist.importFile(file.path), 1);
    expect(await SiteBlacklist.importText('a.example\nb.example'), 1);
    await expectLater(
      SiteBlacklist.edit('b.example', previous: 'a.example'),
      throwsFormatException,
    );
    await expectLater(
      SiteBlacklist.importText('{broken'),
      throwsFormatException,
    );
    expect(SiteBlacklist.entries.first.reason, '原备注');
    expect(custom(), hasLength(2));
  });

  test('超量和内网链接不写入名单', () async {
    await expectLater(
      SiteBlacklist.importText(
        List.generate(501, (i) => 'x$i.example').join('\n'),
      ),
      throwsFormatException,
    );
    for (final url in [
      'http://list.example/a',
      'https://127.0.0.1/a',
      'https://a:b@list.example/a',
    ]) {
      await expectLater(
        SiteBlacklist.importUrl(url, CancelToken()),
        throwsFormatException,
      );
    }
    expect(custom(), isEmpty);
  });
}
