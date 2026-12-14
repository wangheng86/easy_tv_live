import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easy_tv_live/provider/download_provider.dart';
import 'package:easy_tv_live/provider/theme_provider.dart';
import 'package:easy_tv_live/util/latency_checker_util.dart';
import 'package:easy_tv_live/util/remote_util.dart';
import 'package:easy_tv_live/widget/focus_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_easyloading_plus/flutter_easyloading_plus.dart';
import 'package:provider/provider.dart';
import 'package:responsive_builder/responsive_builder.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'channel_drawer_page.dart';
import 'entity/play_channel_list_model.dart';
import 'entity/sub_scribe_model.dart';
import 'generated/l10n.dart';
import 'mobile_video_widget.dart';
import 'table_video_widget.dart';
import 'tv/tv_page.dart';
import 'tv/sony_tv_playback.dart';
import 'util/check_version_util.dart';
import 'util/env_util.dart';
import 'util/epg_util.dart';
import 'util/iptv_catchup.dart';
import 'util/log_util.dart';
import 'util/m3u_util.dart';
import 'util/tv_performance.dart';
import 'widget/empty_page.dart';

class LiveHomePage extends StatefulWidget {
  const LiveHomePage({super.key});

  @override
  State<LiveHomePage> createState() => _LiveHomePageState();
}

class _LiveHomePageState extends State<LiveHomePage> {
  String toastString = S.current.loading;

  PlayChannelListModel? _channelListModel;

  Channel? _currentChannel;

  int _sourceIndex = 0;

  VideoPlayerController? _playerController;
  SonyTvPlayback? _sonyPlayback;
  Timer? _nativeFrameTimeout;
  AppLifecycleListener? _nativeLifecycle;
  Future<void> _pendingPlayerRelease = Future<void>.value();
  Timer? _versionCheckTimer;
  bool _isStarting = true;

  bool isBuffering = false;

  bool isPlaying = false;
  double aspectRatio = 16/9;

  bool _drawerIsOpen = false;

  int _channelSerialNum = 1;

  int _playRequest = 0;
  int _playlistRequest = 0;
  Stopwatch? _pendingFirstFrame;
  ({EpgData programme, Uri uri, IptvCatchupTimeline? timeline, Duration position})? _catchup;
  bool _catchupCompleted = false;

  bool _isCurrentPlayback(int request) => mounted && _playRequest == request;

  Future<void> _playVideo(String reason) async {
    final channel = _currentChannel;
    final sources = channel?.urls;
    if (!mounted || channel == null || sources == null || sources.isEmpty) return;

    final request = ++_playRequest;
    _nativeFrameTimeout?.cancel();
    final elapsed = EnvUtil.isTV() ? (Stopwatch()..start()) : null;
    _pendingFirstFrame = elapsed;
    final preferences = context.read<ThemeProvider>();
    _channelSerialNum = channel.serialNum ?? 1;
    preferences.setPrePlaySerialNum(_channelSerialNum);
    final catchup = _catchup;
    final source = sources[_sourceIndex < sources.length ? _sourceIndex : 0];
    final previousController = _playerController;
    previousController?.removeListener(_videoListener);
    setState(() {
      _playerController = null;
      isPlaying = false;
      isBuffering = false;
      _catchupCompleted = false;
      toastString = catchup != null
          ? '正在加载回看'
          : EnvUtil.isTV()
              ? ''
              : S.current.lineToast(_sourceIndex + 1, channel.title ?? '');
    });

    try {
      final uri = catchup?.uri ?? Uri.parse(source);
      final ua = _channelListModel?.uaHint;
      final sony = _sonyPlayback;
      if (sony != null) {
        _startNativeFrameTimeout();
        await sony.tune(
          request,
          uri,
          userAgent: ua,
          catchup: catchup != null,
          catchupOffset: catchup?.position ?? Duration.zero,
          catchupDuration: catchup?.timeline?.duration,
          loadCatchupSegment: catchup?.timeline == null ? null : _seekCatchup,
          channelSerial: catchup == null && _sourceIndex == 0 ? _channelSerialNum : null,
          aspectRatio: preferences.channelAspectRatio(channel).ratio,
        );
        return;
      }

      await _releasePlayer(previousController);
      if (!_isCurrentPlayback(request)) return;
      if (catchup == null) {
        LogUtil.v('直播：${channel.title}（$reason）');
      } else {
        LogUtil.v('回看：${channel.title} · ${catchup.programme.title}（${catchup.programme.startAt}）');
      }
      final controller = VideoPlayerController.networkUrl(
        uri,
        videoPlayerOptions: VideoPlayerOptions(
          allowBackgroundPlayback: false,
          mixWithOthers: false,
          webOptions: const VideoPlayerWebOptions(controls: VideoPlayerWebOptionsControls.enabled()),
        ),
        httpHeaders: {if (ua != null && ua.isNotEmpty) 'User-Agent': ua},
      );
      _playerController = controller;
      await controller.initialize().timeout(Duration(seconds: preferences.timeoutSwitchLine));
      if (!_isCurrentPlayback(request)) return;
      controller.addListener(_videoListener);
      await controller.play();
      if (!_isCurrentPlayback(request)) return;
      setState(() {
        _isStarting = false;
        toastString = S.current.loading;
        if (!controller.value.size.isEmpty) aspectRatio = controller.value.aspectRatio;
      });
    } catch (error) {
      if (!_isCurrentPlayback(request)) return;
      LogUtil.v('播放失败：${channel.title}（${error.runtimeType}）');
      await _handlePlaybackError(request, sources.length);
    }
  }

  Future<void> _handlePlaybackError(int request, int sourceCount, {bool reconnect = false}) async {
    if (!_isCurrentPlayback(request)) return;
    final retryRequest = ++_playRequest;
    _pendingFirstFrame = null;
    _nativeFrameTimeout?.cancel();
    final failedController = _playerController;
    failedController?.removeListener(_videoListener);
    final isCatchup = _catchup != null;
    final hasNextLine = _sourceIndex + 1 < sourceCount;
    final retry = !isCatchup && (hasNextLine || reconnect);
    setState(() {
      _playerController = null;
      if (!retry) _isStarting = false;
      isPlaying = false;
      isBuffering = false;
      if (isCatchup) {
        toastString = '回看暂不可播放，可返回直播';
      } else if (hasNextLine) {
        _sourceIndex++;
        toastString = S.current.switchLine(_sourceIndex + 1);
      } else if (reconnect) {
        _sourceIndex = 0;
        toastString = S.current.playReconnect;
      } else {
        toastString = S.current.playError(_currentChannel?.title ?? '');
      }
    });
    final sony = _sonyPlayback;
    if (sony != null) {
      await sony.stop();
    } else {
      await _releasePlayer(failedController);
    }
    if (retry) {
      await Future<void>.delayed(const Duration(seconds: 2));
      if (_isCurrentPlayback(retryRequest)) unawaited(_playVideo('播放重试'));
    }
  }

  Future<void> _releasePlayer(VideoPlayerController? controller) {
    if (controller == null) return _pendingPlayerRelease;
    // Every selection waits for any earlier player to release its decoder.
    return _pendingPlayerRelease = _pendingPlayerRelease.then((_) async {
      try {
        await controller.dispose();
      } catch (error) {
        LogUtil.v('释放播放器失败：${error.runtimeType}');
      }
    });
  }

  void _reportFirstFrame(Stopwatch elapsed, {SonyTvFirstFrame? frame}) {
    if (!identical(_pendingFirstFrame, elapsed)) return;
    _pendingFirstFrame = null;
    TvPerformance.playbackReady(elapsed, channel: _channelSerialNum, frame: frame);
    if (Platform.isAndroid && _catchup == null) {
      unawaited(_saveLivePreview(_playRequest));
    }
  }

  // Publish only after a real first frame. EPG work stays off the tune path.
  Future<void> _saveLivePreview(int request) async {
    final channel = _currentChannel;
    final sources = channel?.urls;
    if (channel == null || sources == null || sources.isEmpty) return;
    final snapshot = <String, Object?>{
      'station': channel.title,
      'source': sources[_sourceIndex < sources.length ? _sourceIndex : 0],
      'agent': _channelListModel?.uaHint,
    };
    const bridge = MethodChannel('easyiptv/playback');
    try {
      await bridge.invokeMethod<void>('saveLivePreview', jsonEncode(snapshot));
      await Future<void>.delayed(const Duration(milliseconds: 700));
      if (!_isCurrentPlayback(request)) return;
      final rows = (await EpgUtil.getEpg(channel))?.epgData;
      if (!_isCurrentPlayback(request) || rows == null) return;
      final now = DateTime.now();
      DateTime? local(String? time) =>
          time == null ? null : DateTime.tryParse('${now.toIso8601String().substring(0, 10)}T$time');
      final guide = <List<Object>>[];
      for (final row in rows) {
        final start = row.startAt ?? local(row.start);
        var end = row.endAt ?? local(row.end);
        if (start == null || end == null || row.title == null) continue;
        if (end.isBefore(start)) end = end.add(const Duration(days: 1));
        if (end.isBefore(now.subtract(const Duration(hours: 12)))) continue;
        guide.add([start.millisecondsSinceEpoch, end.millisecondsSinceEpoch, row.title!]);
        if (guide.length >= 180) break;
      }
      snapshot['guide'] = guide;
      await bridge.invokeMethod<void>('saveLivePreview', jsonEncode(snapshot));
    } catch (error) {
      LogUtil.v('直播预览同步失败：${error.runtimeType}');
    }
  }

  void _onNativeFirstFrame(SonyTvFirstFrame frame) {
    final elapsed = _pendingFirstFrame;
    if (!mounted || elapsed == null) return;
    _nativeFrameTimeout?.cancel();
    _reportFirstFrame(elapsed, frame: frame);
    if (_isStarting) setState(() => _isStarting = false);
  }

  void _startNativeFrameTimeout() {
    _nativeFrameTimeout?.cancel();
    if (_pendingFirstFrame == null ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    final request = _playRequest;
    final timeout = context.read<ThemeProvider>().timeoutSwitchLine;
    _nativeFrameTimeout = Timer(Duration(seconds: timeout), () {
      if (_isCurrentPlayback(request)) {
        unawaited(_handlePlaybackError(request, _currentChannel?.urls?.length ?? 0));
      }
    });
  }

  void _videoListener() {
    final value = _sonyPlayback?.value ?? _playerController?.value;
    if (value == null || !mounted) return;
    if (value.hasError && !value.isCompleted) {
      unawaited(_handlePlaybackError(
        _playRequest,
        _currentChannel?.urls?.length ?? 0,
        reconnect: value.errorDescription == null,
      ));
      return;
    }

    final elapsed = _pendingFirstFrame;
    if (elapsed != null && _sonyPlayback == null && value.position > Duration.zero) {
      _reportFirstFrame(elapsed);
    }
    final completed = _catchup != null && value.isCompleted;
    final size = value.size;
    // The video_player getter returns 1.0 until the first frame is ready.
    final ratio = size.isEmpty ? aspectRatio : size.width / size.height;
    if (isBuffering != value.isBuffering || isPlaying != value.isPlaying ||
        _catchupCompleted != completed || aspectRatio != ratio) {
      setState(() {
        isBuffering = value.isBuffering;
        isPlaying = value.isPlaying;
        _catchupCompleted = completed;
        aspectRatio = ratio;
      });
    }
  }

  void _selectChannel(Channel? channel, {int sourceIndex = 0}) {
    _currentChannel = channel;
    _sourceIndex = sourceIndex;
    if (_channelListModel != null && channel != null) {
      _channelListModel!.playGroupIndex = channel.groupIndex;
      _channelListModel!.playChannelIndex = channel.channelIndex;
    }
  }

  void _onTapChannel(Channel? channel) {
    if (_catchup != null && identical(channel, _currentChannel)) {
      _returnToLive();
      return;
    }
    _catchup = null;
    _selectChannel(channel);
    unawaited(_playVideo('选台'));
  }

  bool _onPlayCatchup(Channel channel, EpgData programme) {
    final playback = IptvCatchup.forProgramme(
      channel,
      programme,
      DateTime.now(),
      preferredSourceIndex: identical(channel, _currentChannel) ? _sourceIndex : 0,
    );
    if (playback == null) return false;

    _selectChannel(channel, sourceIndex: playback.sourceIndex);
    _catchup = (
      programme: programme,
      uri: playback.uri,
      timeline: playback.timeline,
      position: Duration.zero,
    );
    unawaited(_playVideo('节目单'));
    return true;
  }

  Future<void> _seekCatchup(Duration target) async {
    final catchup = _catchup;
    if (catchup == null) return;
    final segment = catchup.timeline?.segmentAt(target, DateTime.now());
    if (segment == null) throw StateError('Cannot resolve catchup segment');

    _catchup = (
      programme: catchup.programme,
      uri: segment.uri,
      timeline: catchup.timeline,
      position: segment.position,
    );
    await _playVideo('回看跳转');
  }

  void _returnToLive() {
    if (_catchup == null) return;
    _catchup = null;
    unawaited(_playVideo('返回直播'));
  }

  @override
  void initState() {
    super.initState();
    if (EnvUtil.usesNativeVideoSurface) {
      _sonyPlayback = SonyTvPlayback(onFirstFrame: _onNativeFirstFrame)..addListener(_videoListener);
      _nativeLifecycle = AppLifecycleListener(
        onResume: _startNativeFrameTimeout,
        onHide: () => _nativeFrameTimeout?.cancel(),
      );
    }
    EasyLoading.instance
      ..loadingStyle = EasyLoadingStyle.custom
      ..indicatorColor = Colors.black
      ..textColor = Colors.black
      ..backgroundColor = Colors.white70;
    // if (!EnvUtil.isMobile) windowManager.setTitleBarStyle(TitleBarStyle.hidden);
    Future.delayed(Duration.zero, _loadData);
  }

  Future<void> _loadData() async {
    if (!mounted) return;
    if (context.read<ThemeProvider>().isOpenRemoteControl) {
      await RemoteUtil.getRemoteData(context, !EnvUtil.isTV());
    }
    if (!mounted) return;
    await _parseData(true);
    if (!mounted) return;
    if (EnvUtil.isTV()) {
      _versionCheckTimer = Timer(const Duration(seconds: 15), _checkForUpdates);
    } else {
      unawaited(_checkForUpdates());
    }
  }

  Future<void> _checkForUpdates() async {
    if (!mounted) return;
    final preferences = context.read<ThemeProvider>();
    if (preferences.useAutoUpdate && Platform.isAndroid) {
      final url = await CheckVersionUtil.checkVersionAndAutoUpdate();
      if (mounted && url != null) {
        EasyLoading.showToast('新版本开始下载，稍后为您自动安装', toastPosition: EasyLoadingToastPosition.top);
        context.read<DownloadProvider>().downloadApk(url);
      }
    } else if (preferences.useLightVersionCheck) {
      CheckVersionUtil.checkLightVersion();
    } else {
      CheckVersionUtil.checkVersion(context, false, false);
    }
  }

  @override
  void dispose() {
    _playRequest++;
    _versionCheckTimer?.cancel();
    _nativeFrameTimeout?.cancel();
    _nativeLifecycle?.dispose();
    final sony = _sonyPlayback;
    if (sony != null) {
      sony.removeListener(_videoListener);
      unawaited(sony.stop());
      sony.dispose();
    }
    WakelockPlus.disable();
    _playerController?.removeListener(_videoListener);
    unawaited(_releasePlayer(_playerController));
    super.dispose();
  }

  Future<void> _parseData([bool keepLastChannel = false]) async {
    final request = ++_playlistRequest;
    final model = await M3uUtil.getDefaultM3uData(
      onRefresh: (updated) {
        if (mounted && request == _playlistRequest) _applyRefreshedPlaylist(updated);
      },
    );
    if (!mounted || request != _playlistRequest) return;
    _channelListModel = model;
    _sourceIndex = 0;
    if (!keepLastChannel) context.read<ThemeProvider>().setPrePlaySerialNum(1);
    _loadProgrammeGuide(model);
    if (model != null) {
      final last = context.read<ThemeProvider>().prePlaySerialNum;
      _onTapChannel(M3uUtil.serialNumMap[last.toString()] ?? M3uUtil.serialNumMap['1']);
    } else {
      _playRequest++;
      _pendingFirstFrame = null;
      _nativeFrameTimeout?.cancel();
      setState(() {
        _currentChannel = null;
        _catchup = null;
        _playerController?.removeListener(_videoListener);
        unawaited(_releasePlayer(_playerController));
        _playerController = null;
        _isStarting = false;
        toastString = 'UNKNOWN';
      });
      unawaited(_sonyPlayback?.stop());
    }
  }

  String? _programmeGuideUrl(PlayChannelListModel? model) {
    final url = model?.epgUrl?.trim();
    return model?.type == PlayListType.m3u && url != null && url.isNotEmpty ? url : null;
  }

  void _loadProgrammeGuide(PlayChannelListModel? model) {
    final url = _programmeGuideUrl(model);
    if (url != null) {
      EpgUtil.loadEPGXML(url, defer: EnvUtil.isTV());
    } else {
      EpgUtil.resetEPGXML();
    }
  }

  Future<SubscriptionRefreshResult> _refreshSubscription() async {
    final request = ++_playlistRequest;
    final model = await M3uUtil.getDefaultM3uData(forceRefresh: true);
    if (!mounted || request != _playlistRequest || model == null) {
      return SubscriptionRefreshResult.failed;
    }
    _applyRefreshedPlaylist(model, allowRetune: true);
    final url = _programmeGuideUrl(model);
    if (url == null) return SubscriptionRefreshResult.playlistOnly;
    final refreshed = await EpgUtil.refreshEPGXML(url);
    return refreshed ? SubscriptionRefreshResult.refreshed : SubscriptionRefreshResult.guideFailed;
  }

  void _applyRefreshedPlaylist(PlayChannelListModel model, {bool allowRetune = false}) {
    final current = _currentChannel;
    final sources = current?.urls;
    final playingUrl = sources == null || sources.isEmpty ? null : sources[_sourceIndex < sources.length ? _sourceIndex : 0];
    final candidates = model.playList!.expand((group) => group.channel ?? const <Channel>[]);
    final matching = candidates.where((channel) => channel.urls?.contains(playingUrl) ?? false);
    final replacement = matching.where((channel) => channel.title == current?.title).firstOrNull ?? matching.firstOrNull;
    // Automatic updates leave an active stream alone if it has disappeared.
    if (replacement == null && !allowRetune) return;

    _loadProgrammeGuide(model);
    M3uUtil.activatePlaylist(model);
    if (playingUrl == null || replacement == null) {
      final playable = candidates.where((channel) => channel.urls?.isNotEmpty ?? false);
      _channelListModel = model;
      _onTapChannel(playable.where((channel) => channel.title == current?.title).firstOrNull ?? playable.first);
      return;
    }

    setState(() {
      _channelListModel = model;
      _selectChannel(replacement, sourceIndex: replacement.urls!.indexOf(playingUrl));
      _channelSerialNum = replacement.serialNum!;
    });
    final preferences = context.read<ThemeProvider>();
    if (preferences.prePlaySerialNum != _channelSerialNum) {
      preferences.setPrePlaySerialNum(_channelSerialNum);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (EnvUtil.isTV()) {
      return TvPage(
        channelSerialNum: _channelSerialNum,
        channelListModel: _channelListModel,
        onTapChannel: _onTapChannel,
        onPlayCatchup: _onPlayCatchup,
        onReturnToLive: _returnToLive,
        catchupProgramme: _catchup?.programme,
        catchupCompleted: _catchupCompleted,
        playbackRequest: _playRequest,
        channelDrawerIdleSeconds: context.select<ThemeProvider, int>((theme) => theme.channelDrawerIdleSeconds),
        toastString: toastString,
        controller: _playerController,
        sonyPlayback: _sonyPlayback,
        isStarting: _isStarting,
        isPlaying: isPlaying,
        aspectRatio: _sonyPlayback == null
            ? context.select<ThemeProvider, double?>(
                (theme) => theme.channelAspectRatio(_currentChannel).ratio,
              ) ?? aspectRatio
            : aspectRatio,
        onChangeSubSource: _parseData,
        onRefreshSubscription: _refreshSubscription,
      );
    }
    return Material(
      child: OrientationLayoutBuilder(
        portrait: (context) {
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
          return MobileVideoWidget(
            toastString: toastString,
            controller: _playerController,
            changeChannelSources: _changeChannelSources,
            isLandscape: false,
            isBuffering: isBuffering,
            isPlaying: isPlaying,
            aspectRatio: aspectRatio,
            onChangeSubSource: _parseData,
            drawChild: ChannelDrawerPage(channelListModel: _channelListModel, onTapChannel: _onTapChannel, isLandscape: false),
            onPreviousChannel: _previousChannel,
            onNextChannel: _nextChannel,
            onSwitchSource: _switchSource,
          );
        },
        landscape: (context) {
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
          return PopScope(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) {
                SystemChrome.setPreferredOrientations([
                  DeviceOrientation.portraitUp,
                  DeviceOrientation.landscapeLeft,
                  DeviceOrientation.landscapeRight,
                ]);
              }
            },
            child: Scaffold(
              drawer: ChannelDrawerPage(channelListModel: _channelListModel, onTapChannel: _onTapChannel, isLandscape: true),
              drawerEdgeDragWidth: MediaQuery.of(context).size.width * 0.3,
              drawerScrimColor: Colors.transparent,
              onDrawerChanged: (bool isOpened) {
                setState(() {
                  _drawerIsOpen = isOpened;
                });
              },
              body: Builder(
                builder: (context) {
                  return CallbackShortcuts(
                    bindings: <ShortcutActivator, VoidCallback>{
                      const SingleActivator(LogicalKeyboardKey.arrowUp): _previousChannel,
                      const SingleActivator(LogicalKeyboardKey.arrowDown): _nextChannel,
                      const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _pushChannelDrawer(context),
                      const SingleActivator(LogicalKeyboardKey.arrowRight): () => _switchSource(),
                      const SingleActivator(LogicalKeyboardKey.arrowRight, alt: true): () => _changeChannelSources(),
                      if (Platform.isMacOS) const SingleActivator(LogicalKeyboardKey.comma, meta: true): () => _pushSettingPage(context),
                      if (Platform.isWindows || Platform.isLinux)
                        const SingleActivator(LogicalKeyboardKey.comma, control: true): () => _pushSettingPage(context),
                    },
                    child: Focus(
                      autofocus: true,
                      child: toastString == 'UNKNOWN'
                          ? InkWell(
                              canRequestFocus: false,
                              onTap: _parseData,
                              // onHover: (bool isHover) {
                              //   if (isHover) {
                              //     windowManager.setTitleBarStyle(TitleBarStyle.hidden, windowButtonVisibility: true);
                              //   } else {
                              //     windowManager.setTitleBarStyle(TitleBarStyle.hidden, windowButtonVisibility: false);
                              //   }
                              // },
                              child: EmptyPage(
                                onRefresh: _parseData,
                                onEnterSetting: () async {
                                  await M3uUtil.openAddSource(context);
                                  _parseData();
                                },
                              ),
                            )
                          : TableVideoWidget(
                              toastString: toastString,
                              controller: _playerController,
                              isBuffering: isBuffering,
                              isPlaying: isPlaying,
                              aspectRatio: aspectRatio,
                              drawerIsOpen: _drawerIsOpen,
                              changeChannelSources: _changeChannelSources,
                              onChangeSubSource: _parseData,
                              isLandscape: true,
                              onPreviousChannel: _previousChannel,
                              onNextChannel: _nextChannel,
                              onSwitchSource: _switchSource,
                            ),
                    ),
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _changeChannelSources([FocusNode? videoNode]) async {
    final channel = _currentChannel;
    final sources = channel?.urls;
    if (sources == null || sources.isEmpty) return;
    videoNode?.unfocus();
    final selectedIndex = await showModalBottomSheet(
      context: context,
      useRootNavigator: true,
      barrierColor: Colors.transparent,
      backgroundColor: Colors.black87,
      builder: (BuildContext context) {
        return SingleChildScrollView(
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.only(left: 20, right: 20, top: 20, bottom: 40),
            color: Colors.transparent,
            child: Wrap(
              spacing: 10,
              runSpacing: 10,
              children: List.generate(sources.length, (index) {
                return Stack(
                  clipBehavior: Clip.none,
                  children: [
                    FocusButton(
                      autofocus: _sourceIndex == index,
                      onTap: _sourceIndex == index
                          ? null
                          : () {
                              Navigator.pop(context, index);
                            },
                      title: S.current.lineIndex(index + 1),
                      selected: _sourceIndex == index,
                    ),
                    Positioned(
                      top: -2,
                      right: 8,
                      child: FutureBuilder<Color>(
                        future: LatencyCheckerUtil.checkLatencies(sources[index]),
                        initialData: Colors.transparent,
                        builder: (BuildContext context, AsyncSnapshot<Color> snapshot) {
                          return Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(color: snapshot.data, borderRadius: BorderRadius.circular(4)),
                          );
                        },
                      ),
                    ),
                  ],
                );
              }),
            ),
          ),
        );
      },
    );
    if (!mounted) return;
    videoNode?.requestFocus();
    if (identical(channel, _currentChannel) && selectedIndex != null && _sourceIndex != selectedIndex) {
      _sourceIndex = selectedIndex;
      LogUtil.v('切换线路:====线路${_sourceIndex + 1}');
      _playVideo('changeChannelSources方法进入');
    }
  }

  Future<void> _nextChannel() async {
    if (toastString == 'UNKNOWN') return;
    final lastIndex = _channelSerialNum + 1;
    final channel = M3uUtil.serialNumMap[lastIndex.toString()];
    if (channel != null) {
      _channelListModel!.playChannelIndex = channel.channelIndex;
      _channelListModel!.playGroupIndex = channel.groupIndex;
      _onTapChannel.call(channel);
    } else {
      EasyLoading.showToast('已是最后一个节目');
    }
  }

  Future<void> _previousChannel() async {
    if (toastString == 'UNKNOWN') return;
    final lastIndex = _channelSerialNum - 1;
    final channel = M3uUtil.serialNumMap[lastIndex.toString()];
    if (channel != null) {
      _channelListModel!.playChannelIndex = channel.channelIndex;
      _channelListModel!.playGroupIndex = channel.groupIndex;
      _onTapChannel.call(channel);
    } else {
      EasyLoading.showToast('已是第一个节目');
    }
  }

  Future<void> _switchSource() async {
    if (toastString == 'UNKNOWN') return;
    _sourceIndex = (_sourceIndex + 1) % _currentChannel!.urls!.length;
    if (_currentChannel!.urls!.length == 1) {
      EasyLoading.showToast('🤣没有更多线路！');
    }
    _playVideo('switchSource点击屏幕切换线路方法进入');
  }

  Future<void> _pushSettingPage(BuildContext context) async {
    LogUtil.v('设置：：：：');
    _playerController?.pause();
    await M3uUtil.openAddSource(context);
    final isChange = await M3uUtil.isChangeChannelLink();
    if (isChange) {
      _parseData();
    } else {
      _playerController?.play();
    }
  }

  void _pushChannelDrawer(BuildContext context) {
    if (toastString == 'UNKNOWN') return;
    LogUtil.v('节目菜单：：：：');
    Scaffold.of(context).openDrawer();
  }
}
