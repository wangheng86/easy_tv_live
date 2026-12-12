import 'dart:async';

import 'package:easy_tv_live/entity/play_channel_list_model.dart';
import 'package:easy_tv_live/entity/sub_scribe_model.dart';
import 'package:easy_tv_live/provider/theme_provider.dart';
import 'package:easy_tv_live/tv/tv_channel_drawer_page.dart';
import 'package:easy_tv_live/util/epg_util.dart';
import 'package:easy_tv_live/util/latency_checker_util.dart';
import 'package:easy_tv_live/util/m3u_util.dart';
import 'package:easy_tv_live/widget/empty_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_easyloading_plus/flutter_easyloading_plus.dart';
import 'package:video_player/video_player.dart';

import '../util/log_util.dart';
import 'sony_tv_playback.dart';

class TvPage extends StatefulWidget {
  final PlayChannelListModel? channelListModel;
  final Function(Channel? newChannel)? onTapChannel;
  final bool Function(Channel channel, EpgData programme)? onPlayCatchup;
  final VoidCallback? onReturnToLive;
  final EpgData? catchupProgramme;
  final bool catchupCompleted;
  final int playbackRequest;
  final int channelDrawerIdleSeconds;
  final int channelSerialNum;
  final VideoPlayerController? controller;
  final SonyTvPlayback? sonyPlayback;
  final bool isStarting;
  final GestureTapCallback? onChangeSubSource;
  final Future<SubscriptionRefreshResult> Function()? onRefreshSubscription;
  final String? toastString;
  final bool isLandscape;
  final bool isPlaying;
  final double aspectRatio;

  const TvPage({
    super.key,
    this.channelListModel,
    this.onTapChannel,
    this.onPlayCatchup,
    this.onReturnToLive,
    this.catchupProgramme,
    this.catchupCompleted = false,
    this.playbackRequest = 0,
    this.channelDrawerIdleSeconds =
        ThemeProvider.defaultChannelDrawerIdleSeconds,
    this.controller,
    this.sonyPlayback,
    this.isStarting = false,
    this.onChangeSubSource,
    this.onRefreshSubscription,
    this.toastString,
    this.isLandscape = false,
    this.isPlaying = false,
    this.aspectRatio = 16 / 9,
    required this.channelSerialNum,
  });

  @override
  State<TvPage> createState() => _TvPageState();
}

class _TvPageState extends State<TvPage> {
  static const _playbackStatusDuration = Duration(seconds: 4);
  static const _tapWindow = Duration(milliseconds: 280);
  static const _holdDelay = Duration(milliseconds: 350);
  static const _holdInterval = Duration(milliseconds: 120);
  static const _seekStepSeconds = 5;
  static const _doubleTapSeconds = 30;
  static final _channelDirections = <LogicalKeyboardKey, int>{
    LogicalKeyboardKey.arrowUp: -1,
    LogicalKeyboardKey.arrowDown: 1,
    LogicalKeyboardKey.channelUp: 1,
    LogicalKeyboardKey.channelDown: -1,
  };
  final _videoNode = FocusNode();
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _channelCursors = <int, int>{};

  bool _debounce = true;
  int? _pendingDirectionSerial;
  Timer? _timer;
  Timer? _digitTimer;
  Timer? _playbackStatusTimer;
  Timer? _drawerIdleTimer;
  Timer? _seekTimer;
  Timer? _holdTimer;
  LogicalKeyboardKey? _heldArrow;
  int _tapDirection = 0;
  int _tapCount = 0;
  int _scrubGeneration = 0;
  bool _isHoldingArrow = false;
  Duration? _scrubPosition;

  bool _settingsOpen = false;

  void _syncChannelKeys() {
    widget.sonyPlayback?.setChannelKeysEnabled(_videoNode.hasPrimaryFocus &&
        !_drawerIsOpen && !_settingsOpen && _digitSelValue.value.isEmpty &&
        widget.catchupProgramme == null && M3uUtil.serialNumMap.length >= 2);
  }

  bool _drawerIsOpen = false;
  bool _isPlaybackStatusVisible = false;
  ({int request, double? ratio})? _drawerAspectChange;

  final ValueNotifier<String> _digitSelValue = ValueNotifier('');

  bool _hasPlayback(TvPage page) =>
      !page.isStarting &&
      page.toastString != 'UNKNOWN' &&
      (page.channelListModel?.playList?.isNotEmpty ?? false);

  @override
  void initState() {
    super.initState();
    if (_hasPlayback(widget)) _showPlaybackStatus();
  }

  @override
  void didUpdateWidget(covariant TvPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncChannelKeys();
    if (oldWidget.playbackRequest != widget.playbackRequest) _pendingDirectionSerial = null;
    if (oldWidget.channelListModel != widget.channelListModel) {
      _channelCursors.clear();
    }
    if (oldWidget.channelDrawerIdleSeconds != widget.channelDrawerIdleSeconds) {
      _restartDrawerIdleTimer();
    }
    if (oldWidget.playbackRequest != widget.playbackRequest ||
        oldWidget.catchupProgramme != widget.catchupProgramme ||
        oldWidget.controller != widget.controller ||
        oldWidget.sonyPlayback != widget.sonyPlayback) {
      _resetScrub();
    }
    if (oldWidget.channelSerialNum != widget.channelSerialNum) {
      final group = widget.channelListModel?.playGroupIndex;
      final channel = widget.channelListModel?.playChannelIndex;
      if (group != null && channel != null) _channelCursors[group] = channel;
    }
    if (!_hasPlayback(widget)) {
      _playbackStatusTimer?.cancel();
      _isPlaybackStatusVisible = false;
    } else if (!_hasPlayback(oldWidget) ||
        oldWidget.catchupProgramme != widget.catchupProgramme ||
        (widget.catchupProgramme != null &&
            oldWidget.playbackRequest != widget.playbackRequest) ||
        oldWidget.catchupCompleted != widget.catchupCompleted) {
      _showPlaybackStatus();
    }
  }

  void _showPlaybackStatus() {
    _playbackStatusTimer?.cancel();
    _isPlaybackStatusVisible = true;
    _playbackStatusTimer = Timer(_playbackStatusDuration, () {
      setState(() => _isPlaybackStatusVisible = false);
    });
  }

  void _restartDrawerIdleTimer() {
    _drawerIdleTimer?.cancel();
    if (!_drawerIsOpen) return;
    _drawerIdleTimer = Timer(
      Duration(seconds: widget.channelDrawerIdleSeconds),
      () {
        _scaffoldKey.currentState?.closeDrawer();
      },
    );
  }

  ValueNotifier<VideoPlayerValue>? get _playback =>
      widget.sonyPlayback ?? widget.controller;

  Future<void>? _pausePlayback() =>
      widget.sonyPlayback?.pause() ?? widget.controller?.pause();

  Future<void>? _resumePlayback() =>
      widget.sonyPlayback?.play() ?? widget.controller?.play();

  bool get _canSeek {
    final value = _playback?.value;
    return widget.catchupProgramme != null &&
        value != null &&
        value.isInitialized &&
        !value.hasError &&
        value.duration > Duration.zero &&
        (widget.sonyPlayback?.isSeekable ?? true);
  }

  void _handleScrubKey(KeyEvent event) {
    final key = event.logicalKey;
    final direction = key == LogicalKeyboardKey.arrowLeft ? -1 : 1;
    if (event is KeyDownEvent && !event.synthesized) {
      if (_digitSelValue.value.isNotEmpty) return;
      if (!_canSeek) {
        setState(_showPlaybackStatus);
        return;
      }
      _scrubGeneration++;
      _seekTimer?.cancel();
      _holdTimer?.cancel();
      _heldArrow = key;
      _isHoldingArrow = false;
      _tapCount = _tapDirection == direction ? _tapCount + 1 : 1;
      _tapDirection = direction;
      _moveScrub(direction * _seekStepSeconds);
      _holdTimer = Timer(_holdDelay, () {
        _isHoldingArrow = true;
        _tapCount = 0;
        _moveScrub(direction * _seekStepSeconds);
        _holdTimer = Timer.periodic(
          _holdInterval,
          (_) => _moveScrub(direction * _seekStepSeconds),
        );
      });
    } else if (event is KeyUpEvent && _heldArrow == key) {
      _heldArrow = null;
      _holdTimer?.cancel();
      if (_isHoldingArrow) {
        unawaited(_commitScrub());
      } else {
        _seekTimer = Timer(_tapWindow, () => unawaited(_commitScrub()));
      }
    }
  }

  void _moveScrub(int seconds) {
    if (!_canSeek) return;
    final value = _playback!.value;
    final target =
        (_scrubPosition ?? value.position) + Duration(seconds: seconds);
    setState(() {
      _scrubPosition = Duration(
        milliseconds: target.inMilliseconds.clamp(
          0,
          value.duration.inMilliseconds,
        ),
      );
      _showPlaybackStatus();
    });
  }

  Future<void> _commitScrub() async {
    if (_tapCount == 2) {
      // Wait for the tap window to end so a third press keeps the small steps.
      _moveScrub(_tapDirection * (_doubleTapSeconds - 2 * _seekStepSeconds));
    }
    _tapCount = 0;
    _tapDirection = 0;
    final target = _scrubPosition;
    if (target == null) return;
    final generation = ++_scrubGeneration;
    try {
      if (!_canSeek) return;
      final sony = widget.sonyPlayback;
      if (sony != null) {
        await sony.seekTo(target);
      } else {
        await widget.controller!.seekTo(target);
      }
    } catch (error) {
      LogUtil.v('回看跳转失败：${error.runtimeType}');
    } finally {
      if (mounted && generation == _scrubGeneration) {
        setState(() => _scrubPosition = null);
      }
    }
  }

  void _resetScrub() {
    _scrubGeneration++;
    _seekTimer?.cancel();
    _holdTimer?.cancel();
    _heldArrow = null;
    _tapCount = 0;
    _tapDirection = 0;
    _isHoldingArrow = false;
    _scrubPosition = null;
  }

  void _returnToLive() {
    setState(_resetScrub);
    widget.onReturnToLive?.call();
  }

  Future<void> _openSettings(BuildContext context) async {
    setState(_resetScrub);
    _settingsOpen = true;
    _syncChannelKeys();
    _pausePlayback();
    await M3uUtil.openAddSource(context, onRefreshSubscription: widget.onRefreshSubscription);
    if (!mounted) return;
    _settingsOpen = false;
    _syncChannelKeys();
    final sourceChanged = await M3uUtil.isChangeChannelLink();
    if (!mounted) return;
    if (sourceChanged || widget.toastString == 'UNKNOWN') {
      widget.onChangeSubSource?.call();
    } else {
      _resumePlayback();
    }
  }

  void _applyDrawerAspectRatio() {
    if (!mounted || _drawerIsOpen) return;
    final change = _drawerAspectChange;
    _drawerAspectChange = null;
    if (change != null && change.request == widget.playbackRequest) {
      unawaited(widget.sonyPlayback?.setAspectRatio(change.ratio));
    }
  }

  Future<void> _focusControlEvent(BuildContext context, KeyEvent e) async {
    final direction = _channelDirections[e.logicalKey];
    final rapidZap = direction != null && widget.sonyPlayback?.keepVideoVisible == true;
    if (!rapidZap) {
      if (!_debounce) return;
      _debounce = false;
      _timer = Timer(const Duration(milliseconds: 500), () {
        _debounce = true;
        _timer = null;
      });
    }
    if (direction != null) {
      final channels = M3uUtil.serialNumMap;
      if (_drawerIsOpen ||
          _digitSelValue.value.isNotEmpty ||
          channels.length < 2) {
        return;
      }
      final serial =
          ((_pendingDirectionSerial ?? widget.channelSerialNum) - 1 + direction) % channels.length + 1;
      final channel = channels[serial.toString()];
      if (channel != null) {
        if (rapidZap) {
          _pendingDirectionSerial = serial;
          unawaited(widget.sonyPlayback?.previewChannel(serial, channel.title ?? ''));
        }
        _selectChannel(channel);
      }
      return;
    }
    switch (e.logicalKey) {
      case LogicalKeyboardKey.select:
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
        if (_digitSelValue.value.isNotEmpty) return;
        if (widget.toastString == 'UNKNOWN') {
          widget.onChangeSubSource?.call();
          return;
        }
        final value = _playback?.value;
        LogUtil.v('按了确认键:::isPlaying:${widget.isPlaying}:::video:value:$value');
        if (!widget.catchupCompleted &&
            value != null &&
            value.isInitialized &&
            !value.isPlaying &&
            !value.isBuffering) {
          _resumePlayback();
          return;
        }
        LogUtil.v('确认键:::打开频道列表');
        if (!Scaffold.of(context).isDrawerOpen) {
          LatencyCheckerUtil.latencies.clear();
          widget.sonyPlayback?.setChannelKeysEnabled(false);
          Scaffold.of(context).openDrawer();
        }
        break;
      case LogicalKeyboardKey.goBack:
        LogUtil.v('按了返回键');
        break;
      case LogicalKeyboardKey.audioVolumeUp:
        LogUtil.v('按了音量加键');
        break;
      case LogicalKeyboardKey.audioVolumeDown:
        LogUtil.v('按了音量减键');
        break;
      case LogicalKeyboardKey.f5:
        LogUtil.v('按了语音键');
        break;
    }
  }

  KeyEventResult _focusEventHandle(BuildContext context, KeyEvent e) {
    final key = e.logicalKey;
    if (key == LogicalKeyboardKey.contextMenu) {
      if (e is KeyUpEvent && !e.synthesized && _digitSelValue.value.isEmpty) {
        unawaited(_openSettings(context));
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      if (widget.catchupProgramme != null) _handleScrubKey(e);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape &&
        widget.catchupProgramme != null &&
        widget.onReturnToLive != null) {
      if (e is KeyUpEvent) _returnToLive();
      return KeyEventResult.handled;
    }
    final changesChannel = _channelDirections.containsKey(e.logicalKey);
    final repeatZap = e is KeyRepeatEvent && widget.sonyPlayback?.keepVideoVisible == true;
    if (changesChannel ? e is! KeyDownEvent && !repeatZap : e is! KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    LogUtil.v('e.logicalKey.keyLabel:::::${e.logicalKey.keyLabel}');
    if ([
      '0',
      '1',
      '2',
      '3',
      '4',
      '5',
      '6',
      '7',
      '8',
      '9',
    ].contains(e.logicalKey.keyLabel)) {
      _handleDigitInput(e.logicalKey.keyLabel);
    } else {
      _focusControlEvent(context, e);
    }
    return KeyEventResult.ignored;
  }

  void _selectChannel(Channel channel) {
    setState(_resetScrub);
    widget.channelListModel?.playChannelIndex = channel.channelIndex;
    widget.channelListModel?.playGroupIndex = channel.groupIndex;
    widget.onTapChannel?.call(channel);
  }

  void _handleDigitInput(String digitNum) {
    if (widget.channelListModel == null) return;
    if (digitNum == '0' && _digitSelValue.value.isEmpty) return;
    _digitTimer?.cancel();
    _digitSelValue.value += digitNum;
    _syncChannelKeys();
    _digitTimer = Timer(const Duration(milliseconds: 2000), () {
      _digitTimer = null;
      final channel = M3uUtil.serialNumMap[_digitSelValue.value];
      _digitSelValue.value = '';
      _syncChannelKeys();
      if (channel == null) {
        EasyLoading.showToast('无节目数据，请重新选台');
      } else {
        _selectChannel(channel);
      }
    });
  }

  @override
  void dispose() {
    _resetScrub();
    _drawerIdleTimer?.cancel();
    _playbackStatusTimer?.cancel();
    _timer?.cancel();
    _timer = null;
    _digitTimer?.cancel();
    _digitTimer = null;
    widget.sonyPlayback?.setChannelKeysEnabled(false);
    _videoNode.dispose();
    _digitSelValue.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final catchup = widget.catchupProgramme;
    final hasPlayback = _hasPlayback(widget);
    final returnToLive = widget.onReturnToLive;
    final page = Scaffold(
      key: _scaffoldKey,
      backgroundColor: Colors.black,
      drawer: TVChannelDrawerPage(
        channelListModel: widget.channelListModel,
        channelCursors: _channelCursors,
        onTapChannel: widget.onTapChannel,
        onPlayCatchup: widget.onPlayCatchup,
        onAspectRatioChanged: (channel, mode) {
          if (channel.serialNum == widget.channelSerialNum) {
            _drawerAspectChange = (
              request: widget.playbackRequest,
              ratio: mode.ratio,
            );
          }
        },
        onDismissed: _applyDrawerAspectRatio,
        catchupProgramme: catchup,
        playerController: _playback,
        isPlaying: widget.isPlaying,
        onInteraction: _restartDrawerIdleTimer,
      ),
      drawerEdgeDragWidth: MediaQuery.of(context).size.width * 0.3,
      drawerScrimColor: Colors.transparent,
      onDrawerChanged: (bool isOpen) {
        setState(() {
          _drawerIsOpen = isOpen;
        });
        _restartDrawerIdleTimer();
        if (!isOpen) _videoNode.requestFocus();
        _syncChannelKeys();
      },
      body: Builder(
        builder: (context) {
          return Focus(
            focusNode: _videoNode,
            autofocus: true,
            onFocusChange: (focused) {
              _syncChannelKeys();
              if (!focused && _scrubPosition != null) setState(_resetScrub);
            },
            onKeyEvent: (_, event) => _focusEventHandle(context, event),
            child: widget.toastString == 'UNKNOWN'
                ? EmptyPage(onRefresh: () => widget.onChangeSubSource?.call())
                : Container(
                    alignment: Alignment.center,
                    color: Colors.black,
                    child: Stack(
                      fit: StackFit.expand,
                      alignment: Alignment.center,
                      children: [
                        _buildVideoSurface(),
                        ValueListenableBuilder(
                          valueListenable: _digitSelValue,
                          builder:
                              (
                                BuildContext context,
                                String value,
                                Widget? child,
                              ) {
                                if (value.isNotEmpty) {
                                  return Positioned(
                                    top: MediaQuery.paddingOf(context).top + 20,
                                    right:
                                        MediaQuery.paddingOf(context).right +
                                        24,
                                    child: Container(
                                      padding: const EdgeInsets.all(10),
                                      decoration: BoxDecoration(
                                        color: Colors.black.withValues(
                                          alpha: 0.5,
                                        ),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Text(
                                        value,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 24,
                                        ),
                                      ),
                                    ),
                                  );
                                }
                                return SizedBox.shrink();
                              },
                        ),
                      ],
                    ),
                  ),
          );
        },
      ),
    );
    if (!hasPlayback) return page;

    final safeArea = MediaQuery.paddingOf(context);
    final showStatus = _drawerIsOpen || _isPlaybackStatusVisible;
    final playback = _playback;
    return PopScope(
      canPop: catchup == null || returnToLive == null || _drawerIsOpen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop &&
            !_drawerIsOpen &&
            catchup != null &&
            returnToLive != null) {
          _returnToLive();
        }
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          page,
          Positioned(
            top: safeArea.top + 20,
            right: safeArea.right + 24,
            child: ValueListenableBuilder<String>(
              valueListenable: _digitSelValue,
              builder: (_, digits, _) => digits.isEmpty
                  ? _playbackOverlay(showStatus ? _buildPlaybackStatus() : null)
                  : const SizedBox.shrink(),
            ),
          ),
          if (catchup != null && playback != null)
            Positioned(
              left: safeArea.left + 38,
              right: safeArea.right + 38,
              bottom: safeArea.bottom + 12,
              child: _playbackOverlay(
                showStatus && !_drawerIsOpen
                    ? _buildCatchupProgress(playback, catchup.title)
                    : null,
              ),
            ),
        ],
      ),
    );
  }

  Widget _playbackOverlay(Widget? content) {
    return IgnorePointer(
      child: ExcludeSemantics(
        excluding: content == null,
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 180),
          child: content == null
              ? const SizedBox.shrink()
              : Material(type: MaterialType.transparency, child: content),
        ),
      ),
    );
  }

  Widget _buildCatchupProgress(
    ValueNotifier<VideoPlayerValue> playback,
    String? title,
  ) {
    const textStyle = TextStyle(
      color: Colors.white,
      shadows: [
        Shadow(color: Colors.black87, blurRadius: 4, offset: Offset(0, 1)),
      ],
    );
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: playback,
      builder: (context, value, _) {
        if (!value.isInitialized || value.duration.inMilliseconds <= 0) {
          return const SizedBox.shrink();
        }
        final position = _scrubPosition ?? value.position;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (title != null && title.isNotEmpty) ...[
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textStyle.copyWith(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
            ],
            LinearProgressIndicator(
              value: (position.inMilliseconds / value.duration.inMilliseconds)
                  .clamp(0.0, 1.0),
              minHeight: 5,
              borderRadius: BorderRadius.circular(3),
              color: Colors.white,
              backgroundColor: Colors.white24,
            ),
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(_formatPosition(position), style: textStyle),
                Text(_formatPosition(value.duration), style: textStyle),
              ],
            ),
          ],
        );
      },
    );
  }

  String _formatPosition(Duration position) {
    final minutes = position.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = position.inSeconds.remainder(60).toString().padLeft(2, '0');
    return position.inHours == 0
        ? '$minutes:$seconds'
        : '${position.inHours}:$minutes:$seconds';
  }

  Widget _buildVideoSurface() {
    final sony = widget.sonyPlayback;
    if (sony != null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: AspectRatio(
              aspectRatio: widget.aspectRatio,
              child: const SonyTvSurface(),
            ),
          ),
          ValueListenableBuilder<VideoPlayerValue>(
            valueListenable: sony,
            // Android's launch theme owns the startup mark on this path.
            // Keep it out of frames that are composed with the video Surface.
            child: widget.isStarting ? null : _buildVideoPlaceholder(),
            builder: (context, value, child) => value.isInitialized || sony.keepVideoVisible
                ? const SizedBox.shrink()
                : ColoredBox(color: Colors.black, child: child),
          ),
        ],
      );
    }
    final controller = widget.controller;
    if (controller != null && controller.value.isInitialized) {
      return _buildVideoFrame(controller, widget.aspectRatio);
    }
    return _buildVideoPlaceholder();
  }

  Widget _buildVideoPlaceholder() {
    if (_drawerIsOpen) return const SizedBox.shrink();
    if (widget.isStarting) {
      return const Center(child: _StartupTvMark());
    }
    final message = widget.toastString;
    if (message == null || message.isEmpty) return const SizedBox.shrink();
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Text(
          message,
          textAlign: TextAlign.center,
          style: const TextStyle(color: Color(0xFFCBD5E1)),
        ),
      ),
    );
  }

  Widget _buildVideoFrame(VideoPlayerController controller, double ratio) {
    return Center(
      child: AspectRatio(aspectRatio: ratio, child: VideoPlayer(controller)),
    );
  }

  Widget _buildPlaybackStatus() {
    final isCatchup = widget.catchupProgramme != null;
    return DecoratedBox(
      key: const ValueKey('tv-playback-status'),
      decoration: BoxDecoration(
        color: const Color(0xB319222D),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0x24FFFFFF)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 34),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: isCatchup ? Colors.orange : const Color(0xFF4DDBB2),
                ),
                child: const SizedBox.square(dimension: 8),
              ),
              const SizedBox(width: 8),
              Text(
                isCatchup ? '回看' : '直播',
                style: const TextStyle(
                  color: Color(0xFFF1F5F9),
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StartupTvMark extends StatefulWidget {
  const _StartupTvMark();

  @override
  State<_StartupTvMark> createState() => _StartupTvMarkState();
}

class _StartupTvMarkState extends State<_StartupTvMark>
    with SingleTickerProviderStateMixin {
  late final _sheen = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _sheen.reset();
    } else if (!_sheen.isAnimating) {
      _sheen.repeat();
    }
  }

  @override
  void dispose() {
    _sheen.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: '「电视」正在启动',
    child: RepaintBoundary(
      child: CustomPaint(
        painter: _StartupTvPainter(_sheen),
        size: const Size.square(112),
      ),
    ),
  );
}

class _StartupTvPainter extends CustomPainter {
  _StartupTvPainter(this.sheen) : super(repaint: sheen);

  static final _lettering = Path()
    ..moveTo(30.5, 32.8125)
    ..lineTo(39, 32.8125)
    ..lineTo(39, 34.4125)
    ..lineTo(35.55, 34.4125)
    ..lineTo(35.55, 41.8125)
    ..lineTo(33.95, 41.8125)
    ..lineTo(33.95, 34.4125)
    ..lineTo(30.5, 34.4125)
    ..close()
    ..moveTo(40.75, 32.8125)
    ..lineTo(42.55, 32.8125)
    ..lineTo(45, 39.65)
    ..lineTo(47.45, 32.8125)
    ..lineTo(49.25, 32.8125)
    ..lineTo(45.9, 41.8125)
    ..lineTo(44.1, 41.8125)
    ..close();

  final Animation<double> sheen;

  @override
  void paint(Canvas canvas, Size size) {
    // Match the native launch mark at drawable/easyiptv_startup_mark.xml.
    final bezel = Paint()..color = const Color(0xFFE8EBEF);
    const frameBounds = Rect.fromLTWH(14, 20.8125, 52, 33);
    final screenBounds = frameBounds.deflate(2);
    final screen = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFF484848), Colors.black],
      ).createShader(screenBounds);
    canvas.save();
    canvas.scale(size.width / 80, size.height / 80);
    canvas.drawRect(const Rect.fromLTRB(29.5, 53.3125, 50.5, 56.3125), bezel);
    canvas.drawRRect(
      RRect.fromRectAndRadius(frameBounds, const Radius.circular(1.25)),
      bezel,
    );
    canvas.drawRect(screenBounds, screen);
    final sweep = (sheen.value - 0.12) / 0.66;
    if (sweep > 0 && sweep < 1) {
      final reflection = Rect.fromCenter(
        center: Offset(
          screenBounds.left - 20 + (screenBounds.width + 40) * sweep,
          screenBounds.center.dy,
        ),
        width: 23,
        height: 16,
      );
      final highlight = Paint()
        ..shader = const LinearGradient(
          begin: Alignment(-1, -0.6),
          end: Alignment(1, 0.6),
          colors: [
            Colors.transparent,
            Color(0x24FFFFFF),
            Color(0x60FFFFFF),
            Color(0x1CFFFFFF),
            Colors.transparent,
          ],
          stops: [0, 0.3, 0.49, 0.68, 1],
        ).createShader(reflection);
      canvas.drawRect(screenBounds, highlight);
    }
    canvas.drawPath(_lettering, bezel);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _StartupTvPainter oldDelegate) =>
      oldDelegate.sheen != sheen;
}
