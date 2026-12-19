import 'dart:convert';
import 'dart:io';

import 'package:easy_tv_live/entity/play_channel_list_model.dart';
import 'package:easy_tv_live/entity/sub_scribe_model.dart';
import 'package:easy_tv_live/generated/l10n.dart';
import 'package:easy_tv_live/provider/theme_provider.dart';
import 'package:easy_tv_live/tv/tv_channel_drawer_page.dart';
import 'package:easy_tv_live/util/epg_util.dart';
import 'package:easy_tv_live/util/m3u_util.dart';
import 'package:easy_tv_live/util/source_cache.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
// Used to install the test store for SpUtil, which provides the dependency.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sp_util/sp_util.dart';

class _LoopbackHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('programme selection follows live, replay and gaps across midnight', () {
    final yesterday = DateTime.utc(2026, 12, 7, 23, 30);
    final upcoming = DateTime.utc(2026, 12, 8, 1, 23);
    final schedule = EpgModel(
      epgData: [
        EpgData(
          startAt: yesterday.subtract(const Duration(hours: 1)),
          endAt: yesterday,
        ),
        EpgData(startAt: yesterday, endAt: DateTime.utc(2026, 12, 7, 23, 59)),
        EpgData(
          startAt: upcoming,
          endAt: upcoming.add(const Duration(hours: 1)),
        ),
      ],
    );

    final gap = DateTime.utc(2026, 12, 8, 0, 40);
    expect(schedule.preferredProgrammeIndex(gap), 2);
    expect(schedule.preferredProgrammeIndex(gap, replayStart: yesterday), 1);
    expect(schedule.preferredProgrammeIndex(gap, replayStart: gap), 2);
    expect(schedule.preferredProgrammeIndex(yesterday), 1);
    expect(schedule.preferredProgrammeIndex(DateTime.utc(2026, 12, 8, 5)), 2);
    expect(EpgModel().preferredProgrammeIndex(gap), 0);

    final legacy = EpgModel(
      epgData: [
        EpgData(start: '00:30', end: '01:00'),
        EpgData(start: '02:00', end: '03:00'),
      ],
    );
    expect(legacy.preferredProgrammeIndex(DateTime(2026, 12, 8, 1, 30)), 1);
  });

  Future<Directory> cacheDirectory() async {
    final directory = await Directory.systemTemp.createTemp(
      'easyiptv-cache-test-',
    );
    addTearDown(() => directory.delete(recursive: true));
    const platform = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(platform, (_) async => directory.path);
    addTearDown(() => messenger.setMockMethodCallHandler(platform, null));
    return directory;
  }

  test(
    'XMLTV streams into a sorted channel index with replay times and logos',
    () async {
      const xml = '''
      <tv>
        <channel id="a"><display-name>频道甲</display-name><icon src="logos/a.png"/></channel>
        <programme channel="a" start="20261207190000 +0800" stop="20261207200000 +0800"><title>第二档</title></programme>
        <programme channel="b" start="20261207170000 +0800" stop="20261207180000 +0800"><title>其他频道</title></programme>
        <programme channel="a" start="20261207180000 +0800" stop="20261207190000 +0800"><title>第一档</title></programme>
        <programme channel="a" start="invalid"><title>无效节目</title></programme>
      </tv>
    ''';
      final index = await EpgIndex.parse(
        Uint8List.fromList(gzip.encode(utf8.encode(xml))),
        Uri.parse('https://guide.example/guide.xml.gz'),
      );
      final channel = Channel(id: 'a', title: '频道甲');
      final schedule = await index.programmesFor(channel);
      expect(schedule.map((programme) => programme.title), ['第一档', '第二档']);
      expect(schedule.first.startAt, DateTime.utc(2026, 12, 7, 10));
      expect(await index.programmesFor(Channel(id: 'unknown')), isEmpty);
      expect(
        index.logos.forChannel(channel),
        Uri.parse('https://guide.example/logos/a.png'),
      );
      final restored = EpgIndex.decode(Uint8List.fromList(index.encode()));
      expect(
        (await restored.programmesFor(
          channel,
        )).map((programme) => programme.title),
        ['第一档', '第二档'],
      );
      expect(
        (await restored.programmesFor(channel)).first.startAt,
        schedule.first.startAt,
      );
      expect(
        restored.logos.forChannel(channel),
        index.logos.forChannel(channel),
      );
    },
  );

  test(
    'matches M3U IDs first and falls back to unique XMLTV display names',
    () async {
      final directory = await cacheDirectory();
      await S.load(const Locale('zh', 'CN'));
      SharedPreferences.setMockInitialValues({});
      await SpUtil.getInstance();
      final playlist = await File('${directory.path}/list.m3u').writeAsString(
        '''
#EXTM3U
#EXTINF:-1 tvg-name="Regional News, HD" tvg-id="main",主频道
https://video.example/main
#EXTINF:-1 tvg-id="missing" tvg-name="REGIONAL NEWS, HD",备用台
https://video.example/news
#EXTINF:-1 tvg-id="empty" tvg-name="Unknown",新闻直播
https://video.example/title
#EXTINF:-1 tvg-name="同名频道",同名频道
https://video.example/ambiguous
''',
      );
      await M3uUtil.saveLocalData([
        SubScribeModel(link: playlist.path, selected: true, local: true),
      ]);
      final parsed = (await M3uUtil.getDefaultM3uData())!;
      final channels = parsed.playList!.single.channel!;
      expect(channels.first.id, 'main');
      expect(channels.first.title, '主频道');
      expect(channels.first.tvgName, 'Regional News, HD');
      expect(
        Channel.fromJson(channels.first.copyWith().toJson()).tvgName,
        'Regional News, HD',
      );

      const xml = '''
<tv>
  <channel id="main"><display-name>主台</display-name></channel>
  <channel id="news"><display-name>Regional News, HD</display-name></channel>
  <channel id="news"><display-name>新闻直播</display-name><display-name>Regional News, HD</display-name></channel>
  <channel id="empty"><display-name>空节目单</display-name></channel>
  <channel id="a"><display-name>同名频道</display-name></channel>
  <channel id="b"><display-name>同名频道</display-name></channel>
  <programme channel="main" start="20261212120000 +0800" stop="20261212130000 +0800"><title>主台节目</title></programme>
  <programme channel="news" start="20261212120000 +0800" stop="20261212130000 +0800"><title>新闻节目</title></programme>
  <programme channel="a" start="20261212120000 +0800" stop="20261212130000 +0800"><title>甲节目</title></programme>
  <programme channel="b" start="20261212120000 +0800" stop="20261212130000 +0800"><title>乙节目</title></programme>
</tv>
''';
      final index = await EpgIndex.parse(
        Uint8List.fromList(utf8.encode(xml)),
        Uri.parse('https://guide.example/guide.xml'),
      );
      final file = await File(
        '${directory.path}/guide',
      ).writeAsBytes(index.encode());
      final restored = (await EpgIndex.open(await file.open()))!;
      addTearDown(restored.close);
      for (final guide in [index, restored]) {
        final schedules = await Future.wait(channels.map(guide.programmesFor));
        expect(
          schedules.map((schedule) => schedule.map((p) => p.title).toList()),
          [
            ['主台节目'],
            ['新闻节目'],
            ['新闻节目'],
            isEmpty,
          ],
        );
      }
    },
  );

  test(
    'first lookup refreshes a recent index that predates display names',
    () async {
      await cacheDirectory();
      addTearDown(EpgUtil.resetEPGXML);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final url = 'http://127.0.0.1:${server.port}/guide.xml';
      final now = DateTime.now().toUtc();
      final stop = now.add(const Duration(hours: 1));
      final stamps = DateFormat('yyyyMMddHHmmss', 'en_US');
      server.listen((request) async {
        request.response.write('''
<tv>
  <channel id="news"><display-name>新闻频道</display-name></channel>
  <programme channel="news" start="${stamps.format(now)} +0000"
    stop="${stamps.format(stop)} +0000"><title>新节目</title></programme>
</tv>''');
        await request.response.close();
      });
      final oldIndex = EpgIndex.decodeLegacy(
        Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'end': stop.millisecondsSinceEpoch,
              'logosById': <String, String>{},
              'logosByName': <String, String>{},
              'programmes': {
                'news': [
                  [
                    now.millisecondsSinceEpoch,
                    stop.millisecondsSinceEpoch,
                    '旧节目',
                  ],
                ],
              },
            }),
          ),
        ),
      );
      const disk = SourceCache('epg-index-v1');
      expect(await disk.write(url, oldIndex.encode()), isTrue);
      final guide = await HttpOverrides.runWithHttpOverrides(() async {
        EpgUtil.loadEPGXML(url);
        return EpgUtil.getEpg(Channel(tvgName: '新闻频道'));
      }, _LoopbackHttpOverrides());
      expect(guide?.epgData?.single.title, '新节目');
    },
  );

  testWidgets('TV drawer shows a cached schedule on the next frame', (
    tester,
  ) async {
    addTearDown(EpgUtil.resetEPGXML);
    final channels = [
      Channel(id: 'a', title: '频道甲', serialNum: 1),
      Channel(id: 'b', title: '频道乙', serialNum: 2),
    ];
    await tester.runAsync(() async {
      await cacheDirectory();
      const url = 'https://guide.example/test.xml';
      const xml = """
      <tv>
        <programme channel="a" start="20260101000000 +0000" stop="20990101000000 +0000"><title>甲节目</title></programme>
        <programme channel="b" start="20260101000000 +0000" stop="20990101000000 +0000"><title>乙节目</title></programme>
      </tv>""";
      final index = await EpgIndex.parse(
        Uint8List.fromList(utf8.encode(xml)),
        Uri.parse(url),
      );
      const disk = SourceCache('epg-index-v1');
      expect(await disk.write(url, index.encode()), isTrue);
      EpgUtil.loadEPGXML(url);
      for (final channel in channels) {
        expect(await EpgUtil.getEpg(channel), isNotNull);
      }
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ChangeNotifierProvider(
          create: (_) => ThemeProvider(),
          child: Scaffold(
            body: TVChannelDrawerPage(
              channelCursors: {},
              channelListModel: PlayChannelListModel(
                playList: [PlayModel(group: '分组', channel: channels)],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('甲节目'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.text('正在加载节目单'), findsNothing);
    expect(find.text('乙节目'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.text('甲节目'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('an abandoned channel never starts a fallback HTTP lookup', () async {
    EpgUtil.resetEPGXML();
    var checks = 0;
    final result = await EpgUtil.getEpg(
      Channel(title: '测试台'),
      beforeNetworkLookup: () async {
        checks++;
        return false;
      },
    );
    expect(checks, 1);
    expect(result, isNull);
  });

  test(
    'manual refresh downloads the same EPG URL again and retains the last valid guide',
    () async {
      await cacheDirectory();
      addTearDown(EpgUtil.resetEPGXML);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final url = 'http://127.0.0.1:${server.port}/guide.xml.gz?type=full';
      final now = DateTime.now().toUtc();
      final stop = now.add(const Duration(hours: 1));
      final stamps = DateFormat('yyyyMMddHHmmss', 'en_US');
      String xml(String title) => '''
<tv>
  <channel id="news"><display-name>新闻频道</display-name></channel>
  <programme channel="news" start="${stamps.format(now)} +0000"
    stop="${stamps.format(stop)} +0000"><title>$title</title></programme>
</tv>''';
      var response = xml('旧节目');
      final cacheControls = <String?>[];
      server.listen((request) async {
        cacheControls.add(request.headers.value(HttpHeaders.cacheControlHeader));
        request.response.add(gzip.encode(utf8.encode(response)));
        await request.response.close();
      });

      final channel = Channel(id: 'news');
      await HttpOverrides.runWithHttpOverrides(() async {
        EpgUtil.loadEPGXML(url);
        expect((await EpgUtil.getEpg(channel))?.epgData?.single.title, '旧节目');

        final cached = await EpgUtil.getEpg(
          Channel(id: 'news'),
          beforeNetworkLookup: () async => fail('cached guide waited for HTTP'),
        );
        expect(cached?.epgData?.single.title, '旧节目');
        expect(EpgUtil.cachedEpg(channel)?.epgData, same(cached?.epgData));

        response = xml('新节目');
        expect(await EpgUtil.refreshEPGXML(url), isTrue);
        expect(EpgUtil.cachedEpg(channel), isNull);
        expect((await EpgUtil.getEpg(channel))?.epgData?.single.title, '新节目');

        response = '<tv></tv>';
        expect(await EpgUtil.refreshEPGXML(url), isFalse);
        expect((await EpgUtil.getEpg(channel))?.epgData?.single.title, '新节目');

        EpgUtil.resetEPGXML();
        expect(EpgUtil.cachedEpg(channel), isNull);
        expect(await EpgUtil.refreshEPGXML(url), isFalse);
        expect((await EpgUtil.getEpg(channel))?.epgData?.single.title, '新节目');
        expect(cacheControls, [null, 'no-cache', 'no-cache', 'no-cache']);
      }, _LoopbackHttpOverrides());
    },
  );

  test(
    'manual M3U refresh fetches the selected source and keeps the last valid list on failure',
    () async {
      await cacheDirectory();
      await S.load(const Locale('zh', 'CN'));
      SharedPreferences.setMockInitialValues({});
      await SpUtil.getInstance();

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final url = 'http://127.0.0.1:${server.port}/playlist.m3u';
      const disk = SourceCache('m3u-v1');
      const previous = '#EXTM3U\n#EXTINF:-1,旧频道\nhttp://gateway/old';
      const guide = 'http://gateway/guide.xml.gz?type=full&site=tv';
      const latest = '#EXTM3U x-tvg-url="$guide"\n#EXTINF:-1,新频道\nhttp://gateway/new';
      await disk.write(url, utf8.encode(previous));
      await M3uUtil.saveLocalData([SubScribeModel(link: url, selected: true)]);

      final requests = <String?>[];
      var response = latest;
      server.listen((request) async {
        requests.add(request.headers.value(HttpHeaders.cacheControlHeader));
        request.response
          ..headers.contentType = ContentType.text
          ..write(response);
        await request.response.close();
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        final refreshed = await M3uUtil.getDefaultM3uData(forceRefresh: true);
        expect(refreshed?.playList?.single.channel?.single.title, '新频道');
        expect(refreshed?.epgUrl, guide);
        expect(M3uUtil.serialNumMap['1']?.title, '新频道');
        expect(utf8.decode((await disk.read(url))!.bytes), latest);

        response = '#EXTM3U\n#EXTINF:-1,缺少播放地址';
        expect(await M3uUtil.getDefaultM3uData(forceRefresh: true), isNull);
        expect(M3uUtil.serialNumMap['1']?.title, '新频道');
        expect(utf8.decode((await disk.read(url))!.bytes), latest);
        expect(requests, ['no-cache', 'no-cache']);
      }, _LoopbackHttpOverrides());
    },
  );

  test(
    'disk cache persists each source separately and atomically replaces entries',
    () async {
      await cacheDirectory();

      const cache = SourceCache('playlist');
      await cache.write('source-a', utf8.encode('old'));
      await cache.write('source-b', utf8.encode('other'));
      await cache.write('source-a', utf8.encode('new'));
      expect(utf8.decode((await cache.read('source-a'))!.bytes), 'new');
      expect(utf8.decode((await cache.read('source-b'))!.bytes), 'other');
      expect(await cache.read('never-saved'), isNull);
      expect(await const SourceCache('guide').read('source-a'), isNull);
    },
  );

  test(
    'evicts inactive entries by age and enforces byte and entry limits',
    () async {
      await cacheDirectory();
      const cache = SourceCache('playlist', capacityBytes: 9, maxEntries: 2);
      final old = DateTime.now().subtract(const Duration(days: 15));
      expect(await cache.write('active', [1, 2, 3], savedAt: old), isTrue);
      expect(
        (await cache.read('active'))!.savedAt.difference(old).abs(),
        lessThan(const Duration(seconds: 1)),
      );
      await cache.write('expired', [4], savedAt: old);
      expect(await cache.read('expired'), isNull);
      // Reading the selected source makes it the eviction exception.
      await cache.read('active');
      await cache.write('other', [5, 6, 7, 8]);
      await cache.write('newest', [9, 10, 11, 12, 13]);
      expect(await cache.read('other'), isNull);
      expect((await cache.read('active'))!.bytes, [1, 2, 3]);
      expect(await cache.write('newest', List.filled(10, 0)), isFalse);
      expect((await cache.read('newest'))!.bytes, [9, 10, 11, 12, 13]);
      final updatedAt = DateTime.now().subtract(const Duration(hours: 1));
      await cache.write('third', [14], savedAt: updatedAt);
      expect(await cache.read('active'), isNull);
      expect((await cache.read('third'))!.bytes, [14]);
    },
  );

  test(
    'migrates JSON and reads only the selected binary blocks from disk',
    () async {
      final directory = await cacheDirectory();
      final legacy = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'end': 2010,
            'logosById': {'a': 'https://guide.test/logo.png'},
            'logosByName': <String, String>{},
            'programmes': {
              'a': [
                [1001, 2002, '节目甲'],
              ],
              'b': [
                [2003, 2010, null],
              ],
            },
          }),
        ),
      );
      final encoded = EpgIndex.decodeLegacy(legacy).encode();
      final path = File('${directory.path}/epg');
      await path.writeAsBytes(encoded);
      final handle = await path.open();
      final guide = (await EpgIndex.open(handle))!;
      addTearDown(guide.close);
      final tableEnd = await handle.position();
      expect(tableEnd, lessThan(encoded.length));
      final channel = Channel(id: 'a', title: '频道甲');
      final selected = await guide.programmesFor(channel);
      expect(selected.single.startAt!.millisecondsSinceEpoch, 1001);
      expect(selected.single.title, '节目甲');
      expect(await handle.position(), greaterThan(tableEnd));
      expect(await handle.position(), lessThan(encoded.length));
      expect(
        guide.logos.forChannel(channel),
        Uri.parse('https://guide.test/logo.png'),
      );

      // An atomic replacement cannot change the image read through the old handle.
      final damaged = Uint8List.fromList(encoded);
      damaged[damaged.length - 1] ^= 0xff;
      final replacement = await File(
        '${directory.path}/replacement',
      ).writeAsBytes(damaged);
      await replacement.rename(path.path);
      final schedules = await Future.wait([
        guide.programmesFor(Channel(id: 'b')),
        guide.programmesFor(Channel(id: 'a', title: 'b')),
      ]);
      expect(schedules.first.single.endAt!.millisecondsSinceEpoch, 2010);
      expect(schedules.last.single.title, '节目甲');
      final current = (await EpgIndex.open(await path.open()))!;
      addTearDown(current.close);
      expect(await current.programmesFor(Channel(id: 'b')), isEmpty);
      expect((await current.programmesFor(channel)).single.title, '节目甲');
    },
  );
}
