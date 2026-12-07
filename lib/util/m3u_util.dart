import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:easy_tv_live/entity/play_channel_list_model.dart';
import 'package:easy_tv_live/util/date_util.dart';
import 'package:easy_tv_live/util/env_util.dart';
import 'package:easy_tv_live/util/http_util.dart';
import 'package:flutter/material.dart';
import 'package:flutter_easyloading_plus/flutter_easyloading_plus.dart';
import 'package:sp_util/sp_util.dart';

import '../entity/sub_scribe_model.dart';
import '../generated/l10n.dart';
import '../tv/tv_setting_page.dart';
import 'log_util.dart';
import 'source_cache.dart';
import 'tv_performance.dart';

class M3uUtil {
  M3uUtil._();

  static final Map<String, Channel> _serialNumMap = {};

  static Map<String, Channel> get serialNumMap => _serialNumMap;

  static String? currentPlayChannelLink = '';

  static const _disk = SourceCache('m3u-v1');
  static int _loadRequest = 0;
  static CancelToken? _networkRequest;

  static Future<PlayChannelListModel?> getDefaultM3uData({
    ValueChanged<PlayChannelListModel>? onRefresh,
  }) async {
    final request = ++_loadRequest;
    _networkRequest?.cancel();
    final network = _networkRequest = CancelToken();
    final models = await getLocalData();
    final selected = _selectedSource(models);
    if (models.isEmpty) await saveLocalData([selected]);
    final link = selected.link!;
    final url = link == 'default' ? EnvUtil.videoDefaultChannelHost() : link;

    PlayChannelListModel? playlist;
    if (selected.local == true) {
      final file = File(link);
      if (await file.exists()) {
        playlist = await _parsePlaylist(await file.readAsString(), url);
      } else {
        EasyLoading.showToast(S.current.noFile);
      }
    } else if (EnvUtil.isTV()) {
      final cached = await _disk.read(url);
      final raw = cached == null ? null : utf8.decode(cached.bytes, allowMalformed: true);
      if (raw != null) playlist = await _parsePlaylist(raw, url);
      if (playlist != null) {
        TvPerformance.cacheSource('playlist', fromDisk: true);
        unawaited(_refreshPlaylist(url, link, raw!, request, network, onRefresh));
      } else {
        playlist = (await _downloadPlaylist(url, network))?.playlist;
      }
    } else {
      final response = await HttpUtil().getRequest<String>(url);
      final raw = response ?? SpUtil.getString('m3u_cache', defValue: '')!;
      playlist = await _parsePlaylist(raw, url);
      if (playlist != null && response != null) {
        await SpUtil.putString('m3u_cache', raw);
      }
    }
    if (request != _loadRequest) return null;
    currentPlayChannelLink = link;
    activatePlaylist(playlist);
    return playlist;
  }

  static SubScribeModel _selectedSource(List<SubScribeModel> models) {
    if (models.isNotEmpty) {
      return models.firstWhere((model) => model.selected == true, orElse: () => models.first);
    }
    return SubScribeModel(
      time: DateUtil.formatDate(DateTime.now(), format: DateFormats.full),
      link: 'default',
      selected: true,
    );
  }

  static Future<({String raw, PlayChannelListModel playlist})?> _downloadPlaylist(String url, CancelToken request) async {
    try {
      final raw = await HttpUtil().getRequest<String>(url, isShowLoading: false, cancelToken: request);
      if (raw == null || request.isCancelled) return null;
      final playlist = await _parsePlaylist(raw, url);
      if (playlist == null || request.isCancelled) return null;
      await _disk.write(url, utf8.encode(raw));
      TvPerformance.cacheSource('playlist', fromDisk: false);
      return (raw: raw, playlist: playlist);
    } catch (error) {
      LogUtil.v('刷新播放列表失败: $error');
      return null;
    }
  }

  static Future<void> _refreshPlaylist(
    String url,
    String link,
    String previous,
    int request,
    CancelToken network,
    ValueChanged<PlayChannelListModel>? onRefresh,
  ) async {
    final update = await _downloadPlaylist(url, network);
    if (request != _loadRequest || update == null || onRefresh == null || previous == update.raw) return;
    final selected = _selectedSource(await getLocalData());
    if (request == _loadRequest && selected.link == link) onRefresh(update.playlist);
  }

  static Future<PlayChannelListModel?> _parsePlaylist(String raw, String url) async {
    try {
      final ua = Uri.tryParse(url)?.queryParameters['ua'] ?? '';
      final model = await _parseM3u(raw, ua);
      var serial = 1;
      final groups = model.playList!;
      for (var group = 0; group < groups.length; group++) {
        final channels = groups[group].channel ?? const [];
        for (var index = 0; index < channels.length; index++) {
          final channel = channels[index];
          channel.serialNum = serial++;
          channel.groupIndex = group;
          channel.channelIndex = index;
        }
      }
      return groups.any((group) => group.channel?.any((channel) => channel.urls?.isNotEmpty ?? false) ?? false)
          ? model
          : null;
    } catch (error) {
      LogUtil.v('解析播放列表失败: $error');
      return null;
    }
  }

  static void activatePlaylist(PlayChannelListModel? model) {
    _serialNumMap.clear();
    for (final group in model?.playList ?? const <PlayModel>[]) {
      for (final channel in group.channel ?? const <Channel>[]) {
        _serialNumMap[channel.serialNum.toString()] = channel;
      }
    }
  }

  static Future<bool> isChangeChannelLink() async {
    return currentPlayChannelLink != _selectedSource(await getLocalData()).link;
  }

  // 获取本地m3u数据
  static Future<List<SubScribeModel>> getLocalData() async {
    Completer completer = Completer();
    List<SubScribeModel> m3uList = SpUtil.getObjList('local_m3u', (v) => SubScribeModel.fromJson(v), defValue: <SubScribeModel>[])!;
    completer.complete(m3uList);
    final res = await completer.future;
    return res;
  }

  // 保存本地m3u数据
  static Future<bool> saveLocalData(List<SubScribeModel> models) async {
    final res = await SpUtil.putObjectList('local_m3u', models.map((e) => e.toJson()).toList());
    return res ?? false;
  }

  static bool isLiveLink(String link) {
    final tLink = link.toLowerCase();
    if (tLink.startsWith('http') || tLink.startsWith('r') || tLink.startsWith('p') || tLink.startsWith('s') || tLink.startsWith('w')) {
      return true;
    }
    return false;
  }

  // 解析m3u文件
  static Future<PlayChannelListModel> _parseM3u(String m3u, String ua) async {
    final lines = m3u.split('\n');
    PlayChannelListModel playListModel = PlayChannelListModel(type: PlayListType.txt, playList: [], uaHint: ua);
    if (m3u.startsWith('#EXTM3U') || m3u.startsWith('#EXTINF')) {
      playListModel.type = PlayListType.m3u;
      String tempGroupTitle = '';
      String tempChannelName = '';
      for (int i = 0; i < lines.length - 1; i++) {
        final line = lines[i];
        if (line.startsWith('#EXTM3U')) {
          List<String> params = line.replaceAll('"', '').split(' ');
          final tvgUrl = params.firstWhere((element) => element.startsWith('x-tvg-url'), orElse: () => '');
          if (tvgUrl.isNotEmpty) {
            playListModel.epgUrl = tvgUrl.split('=').last;
          }
        } else if (line.startsWith('#EXTINF:')) {
          final lineList = line.split(',');
          List<String> params = lineList.first.replaceAll('"', '').split(' ');
          final groupStr = params.firstWhere((element) => element.startsWith('group-title='), orElse: () => 'group-title=${S.current.defaultText}');
          String tvgLogo = params.firstWhere((element) => element.startsWith('tvg-logo='), orElse: () => '');
          String tvgId = params.firstWhere((element) => element.startsWith('tvg-name='), orElse: () => '');
          if (tvgId.isEmpty) {
            tvgId = params.firstWhere((element) => element.startsWith('tvg-id='), orElse: () => '');
          }
          if (tvgId.isNotEmpty) {
            tvgId = tvgId.split('=').last;
          }
          if (tvgLogo.isNotEmpty) {
            tvgLogo = tvgLogo.split('=').last;
          }
          if (groupStr.isNotEmpty) {
            tempGroupTitle = groupStr.split('=').last;
            tempChannelName = lineList.last;
            final playModel = playListModel.playList!.firstWhere(
              (model) => model.group == tempGroupTitle,
              orElse: () {
                final model = PlayModel(group: tempGroupTitle, channel: []);
                playListModel.playList!.add(model);
                return model;
              },
            );
            final channel = playModel.channel!.firstWhere(
              (element) => element.title == tempChannelName,
              orElse: () {
                final model = Channel(id: tvgId, logo: tvgLogo, title: tempChannelName, urls: []);
                playModel.channel!.add(model);
                return model;
              },
            );
            final lineNext = lines[i + 1];
            if (isLiveLink(lineNext)) {
              if (lineNext.contains('#')) {
                channel.urls!.addAll(lineNext.split('#'));
              } else {
                channel.urls!.add(lineNext);
              }
              i += 1;
            } else if (i + 2 < lines.length && isLiveLink(lines[i + 2])) {
              if (lines[i + 2].contains('#')) {
                channel.urls!.addAll(lines[i + 2].split('#'));
              } else {
                channel.urls!.add(lines[i + 2].toString());
              }
              i += 2;
            }
          }
        } else if (isLiveLink(line)) {
          playListModel.playList!
              .firstWhere((model) => model.group == tempGroupTitle)
              .channel!
              .firstWhere((element) => element.title == tempChannelName)
              .urls!
              .add(line);
        } else if (line.startsWith('#UA-Hint')) {
          if (ua.isEmpty) {
            playListModel.uaHint = line.split(' ').firstWhere((item) => item.contains('/'));
          }
        }
      }
    } else {
      String tempGroup = S.current.defaultText;
      for (int i = 0; i < lines.length - 1; i++) {
        final line = lines[i];
        final lineList = line.split(',');
        if (lineList.length >= 2) {
          final groupTitle = lineList[0];
          final channelLink = lineList[1];
          if (isLiveLink(channelLink)) {
            final playModel = playListModel.playList!.firstWhere(
              (model) => model.group == tempGroup,
              orElse: () {
                final model = PlayModel(group: tempGroup, channel: []);
                playListModel.playList!.add(model);
                return model;
              },
            );
            final channel = playModel.channel!.firstWhere(
              (element) => element.title == groupTitle,
              orElse: () {
                final model = Channel(id: groupTitle, title: groupTitle, urls: []);
                playModel.channel!.add(model);
                return model;
              },
            );
            if (channelLink.contains('#')) {
              channel.urls!.addAll(channelLink.split('#'));
            } else {
              channel.urls!.add(channelLink);
            }
          } else {
            tempGroup = groupTitle == '' ? '${S.current.defaultText}${i + 1}' : groupTitle;
            int index = playListModel.playList!.indexWhere((e) => e.group == tempGroup);
            if (index == -1) {
              playListModel.playList!.add(PlayModel(group: tempGroup, channel: []));
            }
          }
        }
      }
    }

    if (playListModel.playList!.isEmpty) {
      EasyLoading.showError(S.current.parseError);
    }
    if (playListModel.uaHint!.isNotEmpty) EasyLoading.showToast('User-Agent=${playListModel.uaHint}');
    return playListModel;
  }

  static Future<bool?> openAddSource(BuildContext context) async {
    return Navigator.push<bool>(
      context,
      PageRouteBuilder(
        opaque: !EnvUtil.isTV(),
        pageBuilder: (context, animation, secondaryAnimation) {
          return const TvSettingPage();
        },
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          final begin = EnvUtil.isTV() ? const Offset(-1, 0) : const Offset(0, -1);
          var end = Offset.zero;
          var curve = Curves.ease;

          var tween = Tween(begin: begin, end: end).chain(CurveTween(curve: curve));

          return SlideTransition(position: animation.drive(tween), child: child);
        },
      ),
    );
  }
}
