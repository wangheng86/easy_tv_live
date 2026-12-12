import 'package:intl/intl.dart';

import '../entity/play_channel_list_model.dart';
import 'epg_util.dart';

class IptvCatchup {
  IptvCatchup._();

  static final _timestampFormat = DateFormat('yyyyMMddHHmmss', 'en_US');
  static final _placeholder = RegExp(r'\$?\{([^{}]+)\}');

  static final _startPlaceholder = RegExp(r'\$?\{(?:utc|start)(?::[^{}]+)?\}');

  static ({int sourceIndex, Uri uri, IptvCatchupTimeline? timeline})? forProgramme(
    Channel channel,
    EpgData programme,
    DateTime now, {
    int preferredSourceIndex = 0,
  }) {
    final urls = channel.urls;
    if (urls == null || urls.isEmpty || !programme.canReplayAt(now)) return null;

    final preferred = preferredSourceIndex.clamp(0, urls.length - 1);
    final indices = [preferred, for (var index = 0; index < urls.length; index++) if (index != preferred) index];
    for (final index in indices) {
      final url = urls[index];
      final source = channel.catchupSources?[url];
      final uri = playbackUri(url, programme, now, source: source);
      if (uri == null) continue;
      final timeline = source != null && _startPlaceholder.hasMatch(source.template)
          ? IptvCatchupTimeline._(url, source, programme.startAt!, _availableEnd(programme, now))
          : null;
      return (sourceIndex: index, uri: uri, timeline: timeline);
    }
    return null;
  }

  static bool supports(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty &&
        uri.pathSegments.contains('PLTV') &&
        uri.path.endsWith('.m3u8') &&
        !uri.queryParameters.containsKey('playseek');
  }

  static Uri? playbackUri(
    String liveUrl,
    EpgData programme,
    DateTime now, {
    M3uCatchupSource? source,
  }) {
    if (!programme.canReplayAt(now)) return null;

    final start = programme.startAt!;
    final end = _availableEnd(programme, now);
    if (source != null) {
      if (end.difference(start).inSeconds <= 0) return null;
      final days = source.days;
      if (days != null && days >= 0 && start.isBefore(now.subtract(Duration(days: days)))) return null;
      return _templateUri(source, liveUrl, start, end, now);
    }
    if (!supports(liveUrl)) return null;

    final startText = _formatInBeijing(start);
    final endText = _formatInBeijing(end);
    if (startText == endText) return null;

    // Keep the original query intact, including the operator's signed parameters.
    final live = liveUrl.split('#').first;
    final separator = live.contains('?') ? '&' : '?';
    return Uri.parse('$live${separator}playseek=$startText-$endText');
  }

  static DateTime _availableEnd(EpgData programme, DateTime now) {
    final end = programme.endAt!;
    return end.isAfter(now) ? now : end;
  }

  static Uri? _templateUri(M3uCatchupSource source, String liveUrl, DateTime start, DateTime end, DateTime now) {
    final duration = end.difference(start).inSeconds.toString();
    final expanded = source.template.replaceAllMapped(_placeholder, (match) {
      final parts = match[1]!.split(':');
      final key = parts.first;
      if (parts.length == 1 && key == 'duration') return duration;
      if (parts.length == 1 && key == 'timestamp') return (now.millisecondsSinceEpoch ~/ 1000).toString();
      final time = switch (key) {
        'utc' || 'start' => start.toUtc(),
        'utcend' || 'end' => end.toUtc(),
        'lutc' || 'now' || 'timestamp' => now.toUtc(),
        _ => null,
      };
      if (time == null) return match[0]!;
      if (parts.length == 1) return time.toIso8601String();
      if (parts.length == 2 && const {'YmdHMS', 'yyyyMMddHHmmss'}.contains(parts[1])) {
        return _timestampFormat.format(time);
      }
      return match[0]!;
    });
    if (expanded.contains('{') || expanded.contains('}')) return null;

    Uri? uri;
    if (source.append) {
      final live = liveUrl.split('#').first;
      final query = expanded.startsWith('?') || expanded.startsWith('&') ? expanded.substring(1) : expanded;
      uri = Uri.tryParse('$live${live.contains('?') ? '&' : '?'}$query');
    } else {
      uri = Uri.tryParse(expanded);
      if (uri != null && !uri.hasScheme) {
        uri = Uri.tryParse(source.playlistUrl ?? '')?.resolveUri(uri);
      }
    }
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty ? uri : null;
  }

  static String _formatInBeijing(DateTime time) {
    return _timestampFormat.format(time.toUtc().add(const Duration(hours: 8)));
  }
}

/// The programme-relative timeline for a source that accepts a start time.
class IptvCatchupTimeline {
  const IptvCatchupTimeline._(this._liveUrl, this._source, this._start, this._end);

  final String _liveUrl;
  final M3uCatchupSource _source;
  final DateTime _start;
  final DateTime _end;

  Duration get duration => _end.difference(_start);

  ({Uri uri, Duration position})? segmentAt(Duration target, DateTime now) {
    // The gateway's template uses whole seconds and requires start < end.
    final position = Duration(seconds: target.inSeconds.clamp(0, duration.inSeconds - 1));
    final uri = IptvCatchup._templateUri(_source, _liveUrl, _start.add(position), _end, now);
    return uri == null ? null : (uri: uri, position: position);
  }
}
