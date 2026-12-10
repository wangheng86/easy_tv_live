import 'package:easy_tv_live/entity/remote_model.dart';
import 'package:easy_tv_live/util/m3u_util.dart';
import 'package:flutter/foundation.dart';
import 'package:sp_util/sp_util.dart';

import '../util/font_util.dart';
import '../entity/play_channel_list_model.dart';

enum ChannelAspectRatio {
  original('原生', null),
  wide('强制 16:9', 16 / 9),
  standard('强制 4:3', 4 / 3);

  const ChannelAspectRatio(this.label, this.ratio);

  final String label;
  final double? ratio;
}

class ThemeProvider extends ChangeNotifier {
  static const defaultChannelDrawerIdleSeconds = 30;
  static const channelDrawerIdleOptions = [10, 15, 30, 60, 120];

  String _fontFamily = 'system';
  double _textScaleFactor = 1.0;
  String _fontUrl = '';
  bool _isBingBg = false;
  bool _useLightVersionCheck = true;
  int _useDataValueProxy = 1;
  bool _useAutoUpdate = false;
  bool _useLeftRightSelect = false;
  int _prePlaySerialNum = 1;
  int _timeoutSwitchLine = 15;
  int _channelDrawerIdleSeconds = defaultChannelDrawerIdleSeconds;
  String? _remoteControlLink = '';

  bool get useAutoUpdate => _useAutoUpdate;
  bool get useLightVersionCheck => _useLightVersionCheck;
  int get useDataValueProxy => _useDataValueProxy;
  String get fontFamily => _fontFamily;
  double get textScaleFactor => _textScaleFactor;
  String get fontUrl => _fontUrl;
  bool get isBingBg => _isBingBg;
  int get prePlaySerialNum => _prePlaySerialNum;
  int get timeoutSwitchLine => _timeoutSwitchLine;
  int get channelDrawerIdleSeconds => _channelDrawerIdleSeconds;

  ChannelAspectRatio channelAspectRatio(Channel? channel) {
    final title = _channelTitle(channel);
    if (title.isEmpty) return ChannelAspectRatio.original;
    final saved = SpUtil.getString('channelAspectRatio.$title');
    return ChannelAspectRatio.values.firstWhere(
      (mode) => mode.name == saved,
      orElse: () => title == '青海卫视'
          ? ChannelAspectRatio.wide
          : ChannelAspectRatio.original,
    );
  }

  void setChannelAspectRatio(Channel channel, ChannelAspectRatio mode) {
    final title = _channelTitle(channel);
    if (title.isEmpty || channelAspectRatio(channel) == mode) return;
    SpUtil.putString('channelAspectRatio.$title', mode.name);
    notifyListeners();
  }

  String _channelTitle(Channel? channel) => (channel?.title ?? '')
      .replaceAll(RegExp(r'\s+'), '')
      .replaceFirst(RegExp(r'(?:4K|FHD|HD)$', caseSensitive: false), '')
      .toLowerCase();
  bool get isOpenRemoteControl =>
      _remoteControlLink != null && _remoteControlLink!.isNotEmpty;
  String? get remoteControlLink => _remoteControlLink;

  ThemeProvider() {
    _useAutoUpdate = SpUtil.getBool('autoUpdate', defValue: false)!;
    _useLightVersionCheck = SpUtil.getBool(
      'lightVersionCheck',
      defValue: true,
    )!;
    _useDataValueProxy = SpUtil.getInt('dataValueProxy', defValue: 1)!;
    _fontFamily = SpUtil.getString('appFontFamily', defValue: 'system')!;
    _fontUrl = SpUtil.getString('appFontUrl', defValue: '')!;
    _textScaleFactor = SpUtil.getDouble('fontScale', defValue: 1.0)!;
    _isBingBg = SpUtil.getBool('bingBg', defValue: false)!;
    _prePlaySerialNum = SpUtil.getInt('prePlaySerialNum', defValue: 1)!;
    _timeoutSwitchLine = SpUtil.getInt('timeoutSwitchLine', defValue: 15)!;
    final drawerIdleSeconds = SpUtil.getInt('channelDrawerIdleSeconds');
    if (channelDrawerIdleOptions.contains(drawerIdleSeconds)) {
      _channelDrawerIdleSeconds = drawerIdleSeconds!;
    }
    _remoteControlLink = SpUtil.getString('remoteControlLink', defValue: '');
    if (_fontFamily != 'system') {
      FontUtil().loadFont(_fontUrl, _fontFamily);
    }
  }

  void setFontFamily(String fontFamilyName, [String fontFullUrl = '']) {
    SpUtil.putString('appFontFamily', fontFamilyName);
    SpUtil.putString('appFontUrl', fontFullUrl);
    _fontFamily = fontFamilyName;
    _fontUrl = fontFullUrl;
    notifyListeners();
  }

  void setTextScale(double textScaleFactor) {
    SpUtil.putDouble('fontScale', textScaleFactor);
    _textScaleFactor = textScaleFactor;
    notifyListeners();
  }

  void setBingBg(bool isOpen) {
    SpUtil.putBool('bingBg', isOpen);
    _isBingBg = isOpen;
    notifyListeners();
  }

  void setLightVersionCheck(bool isOpen) {
    SpUtil.putBool('lightVersionCheck', isOpen);
    _useLightVersionCheck = isOpen;
    notifyListeners();
  }

  void setDataValueProxy(int val) {
    SpUtil.putInt('dataValueProxy', val);
    _useDataValueProxy = val;
    notifyListeners();
  }

  void setAutoUpdate(bool isOpen) {
    SpUtil.putBool('autoUpdate', isOpen);
    _useAutoUpdate = isOpen;
    notifyListeners();
  }

  void setLeftRightSelect(bool isOpen) {
    SpUtil.putBool('leftRightSelect', isOpen);
    _useLeftRightSelect = isOpen;
    notifyListeners();
  }

  void setPrePlaySerialNum(int serialNum) {
    SpUtil.putInt('prePlaySerialNum', serialNum);
    _prePlaySerialNum = serialNum;
    notifyListeners();
  }

  void setTimeoutSwitchLine(int val) {
    SpUtil.putInt('timeoutSwitchLine', val);
    _timeoutSwitchLine = val;
    notifyListeners();
  }

  void setChannelDrawerIdleSeconds(int seconds) {
    if (!channelDrawerIdleOptions.contains(seconds) ||
        seconds == _channelDrawerIdleSeconds) {
      return;
    }
    SpUtil.putInt('channelDrawerIdleSeconds', seconds);
    _channelDrawerIdleSeconds = seconds;
    notifyListeners();
  }

  void setRemoteControlLink(String? link) {
    SpUtil.putString('remoteControlLink', link ?? '');
    _remoteControlLink = link;
    notifyListeners();
  }

  Future<void> setRemoteData(RemoteModel model) async {
    SpUtil.putInt('remoteDtaId', model.dtaId!);
    await M3uUtil.saveLocalData(model.channels ?? []);
    SpUtil.putInt('dataValueProxy', model.dataValueProxy!);
    _useDataValueProxy = model.dataValueProxy!;
    SpUtil.putInt('timeoutSwitchLine', model.timeoutSwitchLine!);
    _timeoutSwitchLine = model.timeoutSwitchLine!;
    SpUtil.putBool('leftRightSelect', model.leftRightSelect!);
    _useLeftRightSelect = model.leftRightSelect!;
    SpUtil.putDouble('fontScale', model.fontScale!);
    _textScaleFactor = model.fontScale!;
    SpUtil.putBool('bingBg', model.bingBg!);
    _isBingBg = model.bingBg!;
    SpUtil.putBool('autoUpdate', model.autoUpdate!);
    _useAutoUpdate = model.autoUpdate!;
    SpUtil.putBool('lightVersionCheck', model.lightVersionCheck!);
    _useLightVersionCheck = model.lightVersionCheck!;
    SpUtil.putString('appFontFamily', model.appFontFamily!);
    SpUtil.putString('appFontUrl', model.appFontUrl!);
    _fontFamily = model.appFontFamily!;
    _fontUrl = model.appFontUrl!;
    if (_fontFamily != 'system') {
      await FontUtil().loadFont(_fontUrl, _fontFamily);
    }
    notifyListeners();
  }
}
