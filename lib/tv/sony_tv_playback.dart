import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

class SonyTvPlayback extends ValueNotifier<VideoPlayerValue> {
  SonyTvPlayback({required this.onFirstFrame})
    : super(const VideoPlayerValue.uninitialized()) {
    _channel.setMethodCallHandler(_onNativeEvent);
  }

  static const _channel = MethodChannel('easyiptv/sony-tv-player');
  static const _hlsStartupSource = String.fromEnvironment(
    'sonyHlsStartupSource',
  );
  static const _hlsStartupCodecs = String.fromEnvironment(
    'sonyHlsStartupCodecs',
  );
  final void Function(SonyTvFirstFrame frame) onFirstFrame;
  final _liveVideoSizes = <Uri, Size>{};
  Uri? _liveUri;
  int? _request;
  bool _isSeekable = false;
  Duration _segmentOffset = Duration.zero;
  Duration _segmentDuration = Duration.zero;
  Duration? _catchupDuration;
  Future<void> Function(Duration)? _loadCatchupSegment;
  double? _aspectRatio;
  static const _defaultSize = Size(1920, 1080);
  Size _sourceSize = _defaultSize;

  bool keepVideoVisible = false;

  bool get isSeekable => _isSeekable || _loadCatchupSegment != null;

  Future<void> tune(
    int request,
    Uri uri, {
    String? userAgent,
    required bool catchup,
    Duration catchupOffset = Duration.zero,
    Duration? catchupDuration,
    Future<void> Function(Duration)? loadCatchupSegment,
    int? channelSerial,
    double? aspectRatio,
  }) {
    if (catchup || _liveUri == null) keepVideoVisible = false;
    _request = request;
    _isSeekable = false;
    _segmentOffset = catchupOffset;
    _segmentDuration = Duration.zero;
    _catchupDuration = catchupDuration;
    _loadCatchupSegment = loadCatchupSegment;
    _liveUri = catchup ? null : uri;
    _aspectRatio = aspectRatio;
    _sourceSize = _liveVideoSizes[_liveUri] ?? _defaultSize;
    value = const VideoPlayerValue.uninitialized().copyWith(
      size: _displaySize,
      position: _segmentOffset,
      duration: _catchupDuration ?? Duration.zero,
    );
    return _channel.invokeMethod<void>('tune', {
      'request': request,
      'uri': uri.toString(),
      'userAgent': userAgent,
      'catchup': catchup,
      if (channelSerial != null) 'channelSerial': channelSerial,
      if (aspectRatio != null) 'aspectRatio': aspectRatio,
      'defaultBufferForBenchmark': const bool.fromEnvironment(
        'sonyPlaybackBaseline',
      ),
      'sampleBuffers': const bool.fromEnvironment('sonyPlaybackSamples'),
      if (const bool.fromEnvironment('sonyStartupTrace')) 'traceStartup': true,
      if (_hlsStartupSource.isNotEmpty && _hlsStartupCodecs.isNotEmpty) ...{
        'hlsStartupSource': _hlsStartupSource,
        'hlsStartupCodecs': _hlsStartupCodecs,
      },
    });
  }

  bool? _channelKeysEnabled;

  void setChannelKeysEnabled(bool enabled) {
    if (_channelKeysEnabled == enabled) return;
    _channelKeysEnabled = enabled;
    _channel.invokeMethod<void>('channelKeys', enabled);
  }

  Future<void> previewChannel(int serial, String title) =>
      _channel.invokeMethod<void>('previewChannel', {'serial': serial, 'title': title});

  Future<void> pause() => _channel.invokeMethod<void>('pause');
  Future<void> play() => _channel.invokeMethod<void>('play');

  Size get _displaySize => _aspectRatio == null
      ? _sourceSize
      : Size(_sourceSize.height * _aspectRatio!, _sourceSize.height);

  Future<void> setAspectRatio(double? ratio) async {
    final request = _request;
    if (request == null || _aspectRatio == ratio) return;
    _aspectRatio = ratio;
    value = value.copyWith(size: _displaySize, isInitialized: false);
    await _channel.invokeMethod<void>('setAspectRatio', {
      'request': request,
      'aspectRatio': ratio,
    });
  }

  Future<void> seekTo(Duration position) async {
    final loadCatchupSegment = _loadCatchupSegment;
    final relative = position - _segmentOffset;
    if (loadCatchupSegment != null &&
        (!_isSeekable || relative.isNegative || relative >= _segmentDuration)) {
      await loadCatchupSegment(position);
      return;
    }
    await _channel.invokeMethod<void>('seekTo', {
      'request': _request,
      'positionMs': relative.inMilliseconds,
    });
  }

  Future<void> stop() {
    _request = null;
    keepVideoVisible = false;
    _liveUri = null;
    _isSeekable = false;
    _segmentOffset = Duration.zero;
    _segmentDuration = Duration.zero;
    _catchupDuration = null;
    _loadCatchupSegment = null;
    value = const VideoPlayerValue.uninitialized();
    return _channel.invokeMethod<void>('stop');
  }

  Future<void> _onNativeEvent(MethodCall call) async {
    final event = call.arguments;
    if (event is! Map || _request == null || event['request'] != _request) {
      return;
    }
    if (call.method == 'firstFrame') {
      onFirstFrame(
        SonyTvFirstFrame(
          sourceSetMs: event['sourceSetMs'] as int,
          readyMs: event['readyMs'] as int?,
          firstLoadMs: event['firstLoadMs'] as int?,
          decoderInitMs: event['decoderInitMs'] as int?,
          firstFrameMs: event['firstFrameMs'] as int,
          frameDispatchMs: event['frameDispatchMs'] as int?,
          reusedPlayer: event['reusedPlayer'] == true,
          reusedSurface: event['reusedSurface'] == true,
        ),
      );
    } else if (call.method == 'state') {
      keepVideoVisible = event['keepVideoVisible'] == true;
      _isSeekable = event['seekable'] == true;
      final size = Size(
        (event['width'] as num).toDouble(),
        (event['height'] as num).toDouble(),
      );
      if (!size.isEmpty) _sourceSize = size;
      final initialized = event['initialized'] == true &&
          event['aspectRatio'] == _aspectRatio;
      final uri = _liveUri;
      if (initialized &&
          uri != null &&
          !size.isEmpty &&
          _liveVideoSizes[uri] != size) {
        _liveVideoSizes[uri] = size;
        if (_liveVideoSizes.length > 128) {
          _liveVideoSizes.remove(_liveVideoSizes.keys.first);
        }
      }
      _segmentDuration = Duration(milliseconds: event['durationMs'] as int? ?? 0);
      final duration = _catchupDuration ?? _segmentDuration;
      final position = _segmentOffset + Duration(milliseconds: event['positionMs'] as int);
      value = VideoPlayerValue(
        duration: duration,
        size: _displaySize,
        position: _catchupDuration != null && position > duration ? duration : position,
        isInitialized: initialized,
        isPlaying: event['playing'] == true,
        isBuffering: event['buffering'] == true,
        isCompleted: event['completed'] == true,
        errorDescription: event['error'] as String?,
      );
    }
  }

  @override
  void dispose() {
    _request = null;
    _channel.setMethodCallHandler(null);
    super.dispose();
  }
}

class SonyTvFirstFrame {
  const SonyTvFirstFrame({
    required this.sourceSetMs,
    required this.readyMs,
    this.firstLoadMs,
    this.decoderInitMs,
    required this.firstFrameMs,
    this.frameDispatchMs,
    required this.reusedPlayer,
    required this.reusedSurface,
  });

  final int sourceSetMs;
  final int? readyMs;
  final int? firstLoadMs;
  final int? decoderInitMs;
  final int firstFrameMs;
  final int? frameDispatchMs;
  final bool reusedPlayer;
  final bool reusedSurface;
}

class SonyTvSurface extends StatelessWidget {
  const SonyTvSurface({super.key});

  @override
  Widget build(BuildContext context) {
    const viewType = 'easyiptv/sony-tv-surface';
    return IgnorePointer(
      child: PlatformViewLink(
        viewType: viewType,
        surfaceFactory: (context, controller) => AndroidViewSurface(
          controller: controller as AndroidViewController,
          gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
          hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        ),
        onCreatePlatformView: (params) =>
            PlatformViewsService.initSurfaceAndroidView(
                id: params.id,
                viewType: viewType,
                layoutDirection: Directionality.of(context),
                onFocus: () => params.onFocusChanged(true),
              )
              ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
              ..create(),
      ),
    );
  }
}
