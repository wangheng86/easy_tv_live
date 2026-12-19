import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:easy_tv_live/entity/play_channel_list_model.dart';
import 'package:easy_tv_live/util/date_util.dart';
import 'package:easy_tv_live/util/http_util.dart';
import 'package:easy_tv_live/util/log_util.dart';
import 'package:xml/xml.dart';
import 'package:xml/xml_events.dart';

import 'source_cache.dart';
import 'tv_performance.dart';

part 'epg_index.dart';

class EpgUtil {
  EpgUtil._();

  static const _disk = SourceCache(
    'epg-index-v1',
    capacityBytes: 12 * 1024 * 1024,
    maxEntries: 8,
  );
  static const _rawDisk = SourceCache(
    'epg-v1',
    capacityBytes: 12 * 1024 * 1024,
    maxEntries: 8,
  );
  static const _freshFor = Duration(hours: 4);
  static final _epgCache = <String, EpgModel>{};
  static Future<EpgIndex?>? _xmlGuide;
  static EpgIndex? _readyGuide;
  static Future<EpgChannelLogos?>? _channelLogos;
  static CancelToken? _fallbackRequest;
  static CancelToken? _guideRequest;
  static CancelToken? _refreshingGuide;
  static String? _pendingGuideUrl;
  static String? _guideUrl;
  static DateTime? _lastGuideCheck;
  static DateTime? _lastRepairAttempt;

  static Future<EpgChannelLogos?>? get channelLogos {
    _startGuideLoad();
    return _channelLogos;
  }

  static EpgModel? cachedEpg(Channel channel) {
    _startGuideLoad();
    final rows = _readyGuide?._cachedProgrammesFor(channel);
    if (rows == null) return null;
    return EpgModel(channelName: channel.title, epgData: rows);
  }

  static Future<EpgModel?> getEpg(
    Channel? model, {
    Future<bool> Function()? beforeNetworkLookup,
  }) async {
    if (model == null) return null;

    _startGuideLoad();
    final request = _guideRequest;
    while (_xmlGuide != null) {
      final current = _xmlGuide;
      final guide = await current;
      if (request != _guideRequest) return null;
      if (current != _xmlGuide) continue;
      if (guide == null || !guide.hasProgrammes) break;

      final schedule = await guide.programmesFor(model);
      if (request != _guideRequest) return null;
      if (current != _xmlGuide) continue;
      if (guide._readFailed && request != null) {
        final now = DateTime.now();
        final lastRepair = _lastRepairAttempt;
        if (lastRepair == null ||
            now.difference(lastRepair) >= const Duration(minutes: 5)) {
          _lastRepairAttempt = now;
          unawaited(_refreshGuide(_links(_guideUrl!), request));
        }
      }
      return schedule.isEmpty
          ? null
          : EpgModel(channelName: model.title, epgData: schedule);
    }

    final channel = model.title?.replaceAll(' ', '').replaceAll('-', '') ?? '';
    if (channel.isEmpty) return null;
    final date = DateUtil.formatDate(DateTime.now(), format: 'yyyyMMdd');
    final key = '$date-$channel';
    final cached = _epgCache.remove(key);
    if (cached != null) return _epgCache[key] = cached;
    // Local XMLTV and cached daily schedules should never wait for the
    // remote-control debounce. Only throttle a new per-channel HTTP request.
    if (beforeNetworkLookup != null) {
      if (!await beforeNetworkLookup() || request != _guideRequest) return null;
      // A guide refresh or another lookup may have completed while waiting.
      return getEpg(model);
    }
    _fallbackRequest?.cancel();
    final cancel = CancelToken();
    _fallbackRequest = cancel;
    try {
      final result = await HttpUtil().getRequest<Map<String, dynamic>>(
        'https://epg.v1.mk/json',
        queryParameters: {'ch': channel, 'date': date},
        cancelToken: cancel,
        isShowLoading: false,
      );
      if (cancel.isCancelled || request != _guideRequest) return null;
      final name = result?['channel_name'];
      if (result != null && name is String && channel.contains(name)) {
        if (_epgCache.length >= 16) _epgCache.remove(_epgCache.keys.first);
        return _epgCache[key] = EpgModel.fromJson(result);
      }
    } catch (error) {
      LogUtil.v('加载备用节目单失败: $error');
    } finally {
      if (identical(_fallbackRequest, cancel)) _fallbackRequest = null;
    }
    return null;
  }

  static void loadEPGXML(String url, {bool defer = false}) {
    if (_guideUrl == url) return;
    resetEPGXML();
    _guideUrl = url;
    _pendingGuideUrl = url;
    if (!defer) _startGuideLoad();
  }

  static Future<bool> refreshEPGXML(String url) async {
    loadEPGXML(url, defer: true);
    _pendingGuideUrl = null;
    _guideRequest?.cancel();
    final request = _guideRequest = CancelToken();
    final refreshed = await _refreshGuide(
      _links(url),
      request,
      forceRefresh: true,
    );
    if (refreshed || request.isCancelled) return refreshed;

    final previous = await _xmlGuide;
    if (previous == null && !request.isCancelled) {
      final cached = _loadGuide(url, request, cacheOnly: true);
      _setGuide(cached);
      await cached;
    }
    return false;
  }

  static void _startGuideLoad() {
    final url = _pendingGuideUrl;
    if (url != null) {
      _pendingGuideUrl = null;
      final request = _guideRequest = CancelToken();
      _lastGuideCheck = DateTime.now();
      _setGuide(_loadGuide(url, request));
      return;
    }
    final lastCheck = _lastGuideCheck;
    final activeUrl = _guideUrl;
    final request = _guideRequest;
    if (activeUrl != null &&
        request != null &&
        lastCheck != null &&
        DateTime.now().difference(lastCheck) >= _freshFor) {
      unawaited(_refreshGuide(_links(activeUrl), request));
    }
  }

  static void _setGuide(Future<EpgIndex?> guide) {
    _closeGuide();
    _xmlGuide = guide;
    _channelLogos = guide.then((value) {
      if (identical(guide, _xmlGuide)) _readyGuide = value;
      return value?.logos;
    });
  }

  static List<String> _links(String url) => url
      .replaceAll(' ', '')
      .replaceAll('.xml/http', '.xml,http')
      .replaceAll('.gz/http', '.gz,http')
      .split(',')
      .where((link) => link.isNotEmpty)
      .toList();

  static Future<EpgIndex?> _loadGuide(
    String url,
    CancelToken request, {
    bool cacheOnly = false,
  }) async {
    final links = _links(url);
    for (final link in links) {
      final cached = await _readCachedIndex(link, request);
      if (request.isCancelled) {
        await cached?.index.close();
        return null;
      }
      if (cached == null) continue;
      TvPerformance.cacheSource('epg', fromDisk: true);
      if (cacheOnly) return cached.index;
      if (cached.index._displayNames == null) {
        // Refresh the old index before showing the guide, keeping it as an
        // offline fallback until the replacement has been downloaded.
        final updated = await _downloadGuide(links, request);
        if (request.isCancelled) {
          await cached.index.close();
          await updated?.close();
          return null;
        }
        if (updated != null && updated.hasProgrammes) {
          await cached.index.close();
          return updated;
        }
        await updated?.close();
        return cached.index;
      }
      final now = DateTime.now();
      if (now.difference(cached.savedAt) >= _freshFor ||
          !cached.index.covers(now)) {
        unawaited(_refreshGuide(links, request));
      }
      return cached.index;
    }
    return cacheOnly ? null : _downloadGuide(links, request);
  }

  static Future<({EpgIndex index, DateTime savedAt})?> _readCachedIndex(
    String link,
    CancelToken request,
  ) async {
    final saved = await _disk.open(link);
    if (saved != null) {
      try {
        if (request.isCancelled) {
          await saved.file.close();
          return null;
        }
        final index = await EpgIndex.open(saved.file);
        if (index != null) {
          if (index.hasProgrammes) {
            return (index: index, savedAt: saved.savedAt);
          }
          await index.close();
        } else {
          // Older releases stored JSON under the same cache key.
          final legacy = await _disk.read(link);
          if (legacy != null) {
            final snapshot = await Isolate.run(
              () => EpgIndex.decodeLegacy(legacy.bytes).encode(),
            );
            final migrated = await _saveIndex(
              link,
              snapshot,
              savedAt: legacy.savedAt,
            );
            if (migrated.hasProgrammes) {
              return (index: migrated, savedAt: legacy.savedAt);
            }
            await migrated.close();
          }
        }
      } catch (error) {
        LogUtil.v('读取节目单索引失败: $error');
      }
    }

    final raw = await _rawDisk.read(link);
    if (request.isCancelled || raw == null) return null;
    final parsed = await _parseGuide(raw.bytes, link);
    if (request.isCancelled || parsed == null) return null;
    final index = await _saveIndex(link, parsed, savedAt: raw.savedAt);
    if (!index.hasProgrammes) {
      await index.close();
      return null;
    }
    return (index: index, savedAt: raw.savedAt);
  }

  static Future<bool> _refreshGuide(
    List<String> links,
    CancelToken request, {
    bool forceRefresh = false,
  }) async {
    if (identical(_refreshingGuide, request)) return false;
    _refreshingGuide = request;
    _lastGuideCheck = DateTime.now();
    try {
      final updated = await _downloadGuide(
        links,
        request,
        forceRefresh: forceRefresh,
      );
      if (!request.isCancelled && updated != null && updated.hasProgrammes) {
        _setGuide(Future.value(updated));
        return true;
      }
      await updated?.close();
      return false;
    } finally {
      if (identical(_refreshingGuide, request)) _refreshingGuide = null;
    }
  }

  static Future<EpgIndex?> _downloadGuide(
    List<String> links,
    CancelToken request, {
    bool forceRefresh = false,
  }) async {
    EpgIndex? logoOnly;
    for (final link in links) {
      try {
        final response = await HttpUtil().getRequest<List<int>>(
          link,
          isShowLoading: false,
          options: Options(
            responseType: ResponseType.bytes,
            headers: forceRefresh
                ? {HttpHeaders.cacheControlHeader: 'no-cache'}
                : null,
          ),
          cancelToken: request,
        );
        if (request.isCancelled) return null;
        if (response == null) continue;
        final bytes = response is Uint8List
            ? response
            : Uint8List.fromList(response);
        final parsed = await _parseGuide(bytes, link);
        if (request.isCancelled) return null;
        if (parsed == null) continue;
        final index = EpgIndex.decode(parsed);
        if (index.hasProgrammes) {
          final saved = await _saveIndex(link, parsed);
          if (request.isCancelled) {
            await saved.close();
            return null;
          }
          TvPerformance.cacheSource('epg', fromDisk: false);
          return saved;
        }
        logoOnly ??= index;
      } catch (error) {
        LogUtil.v('加载节目单失败: $error');
      }
    }
    return logoOnly;
  }

  static Future<Uint8List?> _parseGuide(Uint8List bytes, String link) async {
    try {
      return await Isolate.run(() async {
        final index = await EpgIndex.parse(bytes, Uri.parse(link));
        return index.encode();
      });
    } catch (error) {
      LogUtil.v('解析节目单失败: $error');
      return null;
    }
  }

  static Future<EpgIndex> _saveIndex(
    String link,
    Uint8List snapshot, {
    DateTime? savedAt,
  }) async {
    final memory = EpgIndex.decode(snapshot);
    if (!memory.hasProgrammes) return memory;
    try {
      if (await _disk.write(link, snapshot, savedAt: savedAt)) {
        final entry = await _disk.open(link);
        if (entry != null) {
          final index = await EpgIndex.open(entry.file);
          if (index != null) {
            if (index._displayNames != null) unawaited(_rawDisk.remove(link));
            return index;
          }
        }
      }
    } catch (error) {
      LogUtil.v('无法保存节目单索引: $error');
    }
    return memory;
  }

  static void _closeGuide() {
    _readyGuide = null;
    final previous = _xmlGuide;
    if (previous != null) {
      unawaited(previous.then((guide) async => await guide?.close()));
    }
  }

  static void resetEPGXML() {
    _guideUrl = null;
    _lastGuideCheck = null;
    _lastRepairAttempt = null;
    _pendingGuideUrl = null;
    _closeGuide();
    _xmlGuide = null;
    _channelLogos = null;
    _epgCache.clear();
    _fallbackRequest?.cancel();
    _fallbackRequest = null;
    _guideRequest?.cancel();
    _guideRequest = null;
  }
}

class EpgChannelLogos {
  final _byId = <String, Uri>{};
  final _byName = <String, Uri>{};

  Uri? forChannel(Channel channel) =>
      _byId[channel.id] ??
      _byId[channel.tvgName] ??
      _byId[channel.title] ??
      _byName[channel.id?.trim().toLowerCase()] ??
      _byName[channel.tvgName?.trim().toLowerCase()] ??
      _byName[channel.title?.trim().toLowerCase()];

  void readXml(XmlDocument guide, Uri source) {
    for (final channel in guide.rootElement.findElements('channel')) {
      _readChannel(channel, source);
    }
  }

  void _readChannel(XmlElement channel, Uri source) {
    for (final icon in channel.findElements('icon')) {
      final src = icon.getAttribute('src')?.trim();
      final reference = src == null || src.isEmpty ? null : Uri.tryParse(src);
      if (reference == null) continue;
      final uri = source.resolveUri(reference);
      if ((!uri.isScheme('https') && !uri.isScheme('http')) ||
          uri.host.isEmpty) {
        continue;
      }

      final id = channel.getAttribute('id')?.trim();
      if (id != null && id.isNotEmpty) _byId.putIfAbsent(id, () => uri);
      for (final name in channel.findElements('display-name')) {
        final key = name.innerText.trim().toLowerCase();
        if (key.isNotEmpty) _byName.putIfAbsent(key, () => uri);
      }
      break;
    }
  }
}

class EpgModel {
  EpgModel({this.channelName, this.date, this.epgData});

  EpgModel.fromJson(dynamic json) {
    channelName = json['channel_name'];
    date = json['date'];
    if (json['epg_data'] != null) {
      epgData = [];
      json['epg_data'].forEach((v) {
        epgData!.add(EpgData.fromJson(v));
      });
    }
  }

  String? channelName;
  String? date;
  List<EpgData>? epgData;

  int preferredProgrammeIndex(DateTime now, {DateTime? replayStart}) {
    final programmes = epgData;
    if (programmes == null || programmes.isEmpty) return 0;
    if (replayStart != null) {
      final replay = programmes.indexWhere(
        (programme) => programme.startAt == replayStart,
      );
      if (replay >= 0) return replay;
    }
    final onAir = programmes.indexWhere(
      (programme) => programme.isOnAirAt(now),
    );
    if (onAir >= 0) return onAir;

    final localTime = DateUtil.formatDate(now, format: 'HH:mm');
    final next = programmes.indexWhere((programme) {
      final startAt = programme.startAt;
      if (startAt != null) return startAt.isAfter(now);
      return (programme.start?.compareTo(localTime) ?? 0) > 0;
    });
    return next >= 0 ? next : programmes.length - 1;
  }

  EpgModel copyWith({
    String? channelName,
    String? date,
    List<EpgData>? epgData,
  }) => EpgModel(
    channelName: channelName ?? this.channelName,
    date: date ?? this.date,
    epgData: epgData ?? this.epgData,
  );

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};
    map['channel_name'] = channelName;
    map['date'] = date;
    if (epgData != null) {
      map['epg_data'] = epgData?.map((v) => v.toJson()).toList();
    }
    return map;
  }
}

/// desc : ""
/// end : "01:34"
/// start : "01:06"
/// title : "今日说法-2024-214"

class EpgData {
  EpgData({
    this.desc,
    String? end,
    String? start,
    this.title,
    this.startAt,
    this.endAt,
  }) : _start = start,
       _end = end;

  static final _xmlTimePattern = RegExp(
    r'^(\d{8})(\d{6})(?:\s*(Z|[+-]\d{4}))?$',
  );

  static EpgData? fromXml(XmlElement element) {
    final startAt = _parseXmlTime(element.getAttribute('start'));
    final endAt = _parseXmlTime(element.getAttribute('stop'));
    final title = element.getElement('title')?.innerText;
    if (startAt == null ||
        endAt == null ||
        !endAt.isAfter(startAt) ||
        title == null) {
      return null;
    }
    return EpgData(title: title, startAt: startAt, endAt: endAt);
  }

  static DateTime? _parseXmlTime(String? value) {
    final parts = _xmlTimePattern.firstMatch(value?.trim() ?? '');
    if (parts == null) return null;
    return DateTime.tryParse('${parts[1]}T${parts[2]}${parts[3] ?? 'Z'}');
  }

  EpgData.fromJson(dynamic json) {
    desc = json['desc'];
    _end = json['end'];
    _start = json['start'];
    title = json['title'];
  }

  String? desc;
  String? _end;
  String? _start;
  String? title;
  DateTime? startAt;
  DateTime? endAt;

  String? get start => _start ??= _localTime(startAt);
  String? get end => _end ??= _localTime(endAt);

  static String? _localTime(DateTime? time) {
    if (time == null) return null;
    final local = time.toLocal();
    return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  }

  bool canReplayAt(DateTime now) {
    final begin = startAt;
    final finish = endAt;
    return begin != null &&
        finish != null &&
        finish.isAfter(begin) &&
        begin.isBefore(now);
  }

  bool isOnAirAt(DateTime now) {
    final begin = startAt;
    final finish = endAt;
    if (begin != null && finish != null) {
      return !now.isBefore(begin) && now.isBefore(finish);
    }
    final startTime = start;
    final endTime = end;
    if (startTime == null || endTime == null) return false;
    final time = DateUtil.formatDate(now, format: 'HH:mm');
    return startTime.compareTo(endTime) <= 0
        ? time.compareTo(startTime) >= 0 && time.compareTo(endTime) < 0
        : time.compareTo(startTime) >= 0 || time.compareTo(endTime) < 0;
  }

  double? liveProgressAt(DateTime now) {
    final begin = startAt;
    final finish = endAt;
    if (begin != null && finish != null) {
      return _fraction(now.difference(begin), finish.difference(begin));
    }

    final startMinutes = _minutesOfDay(start);
    final endMinutes = _minutesOfDay(end);
    if (startMinutes == null ||
        endMinutes == null ||
        startMinutes == endMinutes) {
      return null;
    }
    final time = now.toLocal();
    const secondsPerDay = 24 * 60 * 60;
    final length = ((endMinutes - startMinutes) * 60) % secondsPerDay;
    final elapsed =
        (time.hour * 3600 +
            time.minute * 60 +
            time.second -
            startMinutes * 60) %
        secondsPerDay;
    return elapsed <= length ? elapsed / length : null;
  }

  double? replayProgressAt(Duration position) {
    final begin = startAt;
    final finish = endAt;
    return begin != null && finish != null
        ? _fraction(position, finish.difference(begin))
        : null;
  }

  static double? _fraction(Duration elapsed, Duration total) =>
      total > Duration.zero
      ? (elapsed.inMicroseconds / total.inMicroseconds).clamp(0.0, 1.0)
      : null;

  static int? _minutesOfDay(String? time) {
    final parts = time?.split(':');
    if (parts == null || parts.length != 2) return null;
    final hour = int.tryParse(parts[0]);
    final minute = int.tryParse(parts[1]);
    if (hour == null ||
        hour < 0 ||
        hour > 23 ||
        minute == null ||
        minute < 0 ||
        minute > 59) {
      return null;
    }
    return hour * 60 + minute;
  }

  EpgData copyWith({String? desc, String? end, String? start, String? title}) =>
      EpgData(
        desc: desc ?? this.desc,
        end: end ?? this.end,
        start: start ?? this.start,
        title: title ?? this.title,
        startAt: startAt,
        endAt: endAt,
      );

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};
    map['desc'] = desc;
    map['end'] = end;
    map['start'] = start;
    map['title'] = title;
    return map;
  }
}
