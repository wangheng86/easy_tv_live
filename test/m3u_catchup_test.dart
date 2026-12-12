import 'dart:io';

import 'package:easy_tv_live/entity/play_channel_list_model.dart';
import 'package:easy_tv_live/entity/sub_scribe_model.dart';
import 'package:easy_tv_live/generated/l10n.dart';
import 'package:easy_tv_live/util/epg_util.dart';
import 'package:easy_tv_live/util/iptv_catchup.dart';
import 'package:easy_tv_live/util/m3u_util.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sp_util/sp_util.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final start = DateTime.parse('2026-12-11T21:30:00+08:00');
  final end = DateTime.parse('2026-12-11T22:01:00+08:00');
  final now = DateTime.parse('2026-12-12T08:18:00+08:00');
  final programme = EpgData(startAt: start, endAt: end);

  test('reads the gateway catchup template separately from the live URL', () async {
    await S.load(const Locale('zh', 'CN'));
    SharedPreferences.setMockInitialValues({});
    await SpUtil.getInstance();
    final directory = await Directory.systemTemp.createTemp('easy-tv-m3u-');
    addTearDown(() => directory.delete(recursive: true));
    final playlist = await File('${directory.path}/list.m3u').writeAsString('''#EXTM3U x-tvg-url="http://gateway/epg.xml.gz"
#EXTINF:-1 tvg-id="CCTV2" group-title="中央, 电视台",CCTV2
http://gateway/live-fallback
#EXTINF:-1 tvg-id="CCTV2" group-title="中央, 电视台" catchup="default" catchup-days="5" catchup-source="http://gateway/CCTV2/catchup?playseek={utc:YmdHMS}-{utcend:YmdHMS}&token=a%2Bb,c",CCTV2
#EXTVLCOPT:http-reconnect=true
http://gateway/live
#EXTINF:-1 tvg-id="CCTV3" group-title="中央, 电视台",CCTV3
http://gateway/live3''');
    await M3uUtil.saveLocalData([SubScribeModel(link: playlist.path, selected: true, local: true)]);

    final loaded = (await M3uUtil.getDefaultM3uData())!;
    final group = loaded.playList!.single;
    final channel = Channel.fromJson(group.channel!.first.toJson());
    expect(group.group, '中央, 电视台');
    expect(loaded.epgUrl, 'http://gateway/epg.xml.gz');
    expect(channel.urls, ['http://gateway/live-fallback', 'http://gateway/live']);
    final replay = IptvCatchup.forProgramme(channel, programme, now)!;
    expect(replay.sourceIndex, 1);
    expect(replay.uri.queryParameters['playseek'], '20261211133000-20261211140100');
    expect(replay.uri.queryParameters['token'], 'a+b,c');
    final timeline = replay.timeline!;
    final skipped = timeline.segmentAt(const Duration(seconds: 30, milliseconds: 800), now)!;
    expect(skipped.position, const Duration(seconds: 30));
    expect(skipped.uri.queryParameters['playseek'], '20261211133030-20261211140100');
    expect(skipped.uri.queryParameters['token'], 'a+b,c');
    expect(timeline.duration, const Duration(minutes: 31));
    final rewind = timeline.segmentAt(const Duration(seconds: -5), now)!;
    expect(rewind.position, Duration.zero);
    expect(rewind.uri, replay.uri);
    final last = timeline.segmentAt(timeline.duration, now)!;
    expect(last.position, const Duration(minutes: 30, seconds: 59));
    expect(last.uri.queryParameters['playseek'], '20261211140059-20261211140100');
    expect(IptvCatchup.forProgramme(channel, programme, now.add(const Duration(days: 6))), isNull);
    expect(IptvCatchup.forProgramme(group.channel!.last, programme, now), isNull);
    expect(group.channel!.last.urls, ['http://gateway/live3']);
  });

  test('resolves relative templates and appends query templates without changing the live query', () {
    const live = 'http://gateway/live?token=a%2Bb';
    const source = M3uCatchupSource('/replay?from={start:YmdHMS}&duration={duration}', playlistUrl: 'http://gateway/channels');
    const append = M3uCatchupSource('?from={utc:YmdHMS}&to={utcend:YmdHMS}', append: true);

    expect(IptvCatchup.playbackUri(live, programme, now, source: source).toString(),
        'http://gateway/replay?from=20261211133000&duration=1860');
    expect(IptvCatchup.playbackUri(live, programme, now, source: append).toString(),
        '$live&from=20261211133000&to=20261211140100');
    expect(IptvCatchup.playbackUri(live, programme, start.subtract(const Duration(minutes: 1)), source: source), isNull);
  });
}
