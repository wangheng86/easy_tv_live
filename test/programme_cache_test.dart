import 'dart:convert';
import 'dart:io';

import 'package:easy_tv_live/entity/play_channel_list_model.dart';
import 'package:easy_tv_live/util/epg_util.dart';
import 'package:easy_tv_live/util/source_cache.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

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
      expect(schedules.last.map((entry) => entry.title), ['节目甲', null]);
      final current = (await EpgIndex.open(await path.open()))!;
      addTearDown(current.close);
      expect(await current.programmesFor(Channel(id: 'b')), isEmpty);
      expect((await current.programmesFor(channel)).single.title, '节目甲');
    },
  );
}
