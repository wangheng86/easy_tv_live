import 'package:intl/intl.dart';

import 'epg_util.dart';

class IptvCatchup {
  IptvCatchup._();

  static final _timestampFormat = DateFormat('yyyyMMddHHmmss', 'en_US');

  static bool supports(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty &&
        uri.pathSegments.contains('PLTV') &&
        uri.path.endsWith('.m3u8') &&
        !uri.queryParameters.containsKey('playseek');
  }

  static Uri? playbackUri(String liveUrl, EpgData programme, DateTime now) {
    if (!supports(liveUrl) || !programme.canReplayAt(now)) return null;

    final start = programme.startAt!;
    final scheduledEnd = programme.endAt!;
    final end = scheduledEnd.isAfter(now) ? now : scheduledEnd;
    final startText = _formatInBeijing(start);
    final endText = _formatInBeijing(end);
    if (startText == endText) return null;

    // Keep the original query intact, including the operator's signed parameters.
    final source = liveUrl.split('#').first;
    final separator = source.contains('?') ? '&' : '?';
    return Uri.parse('$source${separator}playseek=$startText-$endText');
  }

  static String _formatInBeijing(DateTime time) {
    return _timestampFormat.format(time.toUtc().add(const Duration(hours: 8)));
  }
}
