import 'dart:io';

import 'package:flutter/services.dart';
import 'package:sp_util/sp_util.dart';

class EnvUtil {
  static bool? _isMobile;
  static bool _usesNativeVideoSurface = false;

  static bool get usesNativeVideoSurface => _usesNativeVideoSurface;

  static Future<void> detectTvPlaybackCapabilities() async {
    if (!isTV() || !Platform.isAndroid) return;
    const channel = MethodChannel('easyiptv/playback');
    try {
      _usesNativeVideoSurface = await channel.invokeMethod<bool>('usesNativeVideoSurface') ?? false;
    } on PlatformException {
      _usesNativeVideoSurface = false;
    } on MissingPluginException {
      _usesNativeVideoSurface = false;
    }
  }
  static const List<String> proxyList = ['', 'https://easytv.suntengfei.top/', 'http://ghp.keleyaa.com/'];

  static bool isTV() {
    return const bool.fromEnvironment('isTV');
  }

  static int get _proxyIndex => SpUtil.getInt('dataValueProxy', defValue: 1)!;

  static bool get isMobile {
    if (_isMobile != null) return _isMobile!;
    _isMobile = Platform.isAndroid || Platform.isIOS;
    return _isMobile!;
  }

  static String sourceDownloadHost() {
    return '${proxyList[_proxyIndex]}https://github.com/aiyakuaile/easy_tv_live/releases/download';
  }

  static String sourceReleaseHost() {
    return 'https://github.com/aiyakuaile/easy_tv_live/releases';
  }

  static String sourceHomeHost() {
    return 'https://github.com/aiyakuaile/easy_tv_live';
  }

  static String videoDefaultChannelHost() {
    if (isTV()) {
      return 'http://192.168.10.1:5141/playlist.m3u';
    }
    return '${proxyList[_proxyIndex]}https://raw.githubusercontent.com/aiyakuaile/easy_tv_live/main/temp';
  }

  static String checkVersionHost() {
    return '${proxyList[_proxyIndex]}https://raw.githubusercontent.com/aiyakuaile/easy_tv_live/main/versions.json';
  }

  static String fontLink() {
    return '${proxyList[_proxyIndex]}https://raw.githubusercontent.com/aiyakuaile/easy_tv_font/main';
  }
}
