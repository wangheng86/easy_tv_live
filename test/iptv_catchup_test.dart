import 'package:easy_tv_live/util/epg_util.dart';
import 'package:easy_tv_live/util/iptv_catchup.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

EpgData? programme(String start, String stop) {
  final element = XmlDocument.parse(
    '<programme start="$start" stop="$stop"><title>节目</title></programme>',
  ).rootElement;
  return EpgData.fromXml(element);
}

void main() {
  const live =
      'http://iptv.example/PLTV/1/224/2/index.m3u8?fmt=1&accountinfo=a%2Bb%2Fc';

  test(
    'keeps the original parameters and sends Beijing times across midnight',
    () {
      final event = programme('20261207235500 +0800', '20261208001000 +0800')!;
      final now = DateTime.utc(2026, 12, 8);

      expect(event.startAt, DateTime.utc(2026, 12, 7, 15, 55));
      expect(event.endAt, DateTime.utc(2026, 12, 7, 16, 10));
      expect(
        IptvCatchup.playbackUri(live, event, now).toString(),
        '$live&playseek=20261207235500-20261208001000',
      );
      expect(event.isOnAirAt(DateTime.utc(2026, 12, 7, 16)), isTrue);
      expect(event.isOnAirAt(DateTime.utc(2026, 12, 8, 16)), isFalse);
    },
  );

  test(
    'uses the elapsed part of an on-air programme and rejects future programmes',
    () {
      final event = programme('20261207150000 +0000', '20261207153000 +0000')!;
      final now = DateTime.utc(2026, 12, 7, 15, 12);

      expect(
        IptvCatchup.playbackUri(live, event, now)?.queryParameters['playseek'],
        '20261207230000-20261207231200',
      );
      expect(
        IptvCatchup.playbackUri(live, event, DateTime.utc(2026, 12, 7, 14)),
        isNull,
      );
    },
  );

  test('requires a PLTV live URL and a valid programme date', () {
    final now = DateTime.utc(2026, 12, 8);
    final event = programme('20261207150000 +0800', '20261207153000 +0800')!;
    expect(
      IptvCatchup.playbackUri('http://iptv.example/live.m3u8', event, now),
      isNull,
    );
    expect(
      IptvCatchup.playbackUri('$live&playseek=existing', event, now),
      isNull,
    );
    expect(
      IptvCatchup.playbackUri(live, EpgData(start: '15:00', end: '15:30'), now),
      isNull,
    );
    expect(programme('invalid', '20261207153000 +0800'), isNull);
  });
}
