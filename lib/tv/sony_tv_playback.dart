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
  final void Function(SonyTvFirstFrame frame) onFirstFrame;
  int? _request;
  bool _isSeekable = false;

  bool get isSeekable => _isSeekable;

  Future<void> tune(
    int request,
    Uri uri, {
    String? userAgent,
    required bool catchup,
  }) {
    _request = request;
    _isSeekable = false;
    value = const VideoPlayerValue.uninitialized();
    return _channel.invokeMethod<void>('tune', {
      'request': request,
      'uri': uri.toString(),
      'userAgent': userAgent,
      'catchup': catchup,
      'defaultBufferForBenchmark': const bool.fromEnvironment(
        'sonyPlaybackBaseline',
      ),
      'sampleBuffers': const bool.fromEnvironment('sonyPlaybackSamples'),
    });
  }

  Future<void> pause() => _channel.invokeMethod<void>('pause');
  Future<void> play() => _channel.invokeMethod<void>('play');

  Future<void> seekTo(Duration position) => _channel.invokeMethod<void>(
    'seekTo',
    {'request': _request, 'positionMs': position.inMilliseconds},
  );

  Future<void> stop() {
    _request = null;
    _isSeekable = false;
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
          reusedPlayer: event['reusedPlayer'] == true,
          reusedSurface: event['reusedSurface'] == true,
        ),
      );
    } else if (call.method == 'state') {
      _isSeekable = event['seekable'] == true;
      value = VideoPlayerValue(
        duration: Duration(milliseconds: event['durationMs'] as int? ?? 0),
        size: Size(
          (event['width'] as num).toDouble(),
          (event['height'] as num).toDouble(),
        ),
        position: Duration(milliseconds: event['positionMs'] as int),
        isInitialized: event['initialized'] == true,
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
    required this.reusedPlayer,
    required this.reusedSurface,
  });

  final int sourceSetMs;
  final int? readyMs;
  final int? firstLoadMs;
  final int? decoderInitMs;
  final int firstFrameMs;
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
