import 'package:easy_tv_live/tv/sony_tv_playback.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Sony playback accepts state and first-frame events only for the current channel',
    () async {
      const channel = MethodChannel('easyiptv/sony-tv-player');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final frames = <SonyTvFirstFrame>[];
      final playback = SonyTvPlayback(onFirstFrame: frames.add);
      addTearDown(playback.dispose);
      final uri = Uri.parse('https://example.test/playlist.m3u8');
      await playback.tune(1, uri, catchup: false);
      await playback.tune(2, uri, catchup: true);

      Future<void> receive(String method, Map<String, Object> arguments) =>
          messenger.handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall(method, {
                if (method == 'state') 'positionMs': 0,
                ...arguments,
              }),
            ),
            (_) {},
          );
      final frame = {
        'request': 1,
        'sourceSetMs': 15,
        'firstFrameMs': 500,
        'reusedPlayer': true,
        'reusedSurface': true,
      };
      await receive('firstFrame', frame);
      expect(frames, isEmpty);
      await receive('firstFrame', {...frame, 'request': 2});
      await receive('state', {
        'request': 2,
        'initialized': true,
        'playing': true,
        'positionMs': 750,
        'durationMs': 120000,
        'seekable': true,
        'width': 3840,
        'height': 2160,
      });
      expect(frames.single.reusedSurface, isTrue);
      expect(playback.value.position, const Duration(milliseconds: 750));
      expect(playback.value.duration, const Duration(minutes: 2));
      expect(playback.isSeekable, isTrue);
      expect(playback.value.aspectRatio, 16 / 9);
      expect(calls.map((call) => call.method), ['tune', 'tune']);
      expect((calls.last.arguments as Map)['catchup'], isTrue);
      await playback.seekTo(const Duration(seconds: 35));
      expect(calls.last.method, 'seekTo');
      expect(calls.last.arguments, {'request': 2, 'positionMs': 35000});
      await playback.tune(3, uri, catchup: false);
      expect(playback.isSeekable, isFalse);
      expect(playback.value.size.aspectRatio, 16 / 9);
      await receive('state', {
        'request': 3,
        'initialized': true,
        'width': 1536,
        'height': 1080,
      });
      await playback.tune(
        4,
        Uri.parse('https://example.test/other.m3u8'),
        catchup: false,
      );
      expect(playback.value.size.aspectRatio, 16 / 9);
      await playback.tune(5, uri, catchup: false);
      await receive('state', {
        'request': 5,
        'initialized': false,
        'width': 0,
        'height': 0,
      });
      expect(playback.value.isInitialized, isFalse);
      expect(playback.value.size.aspectRatio, 1536 / 1080);

      await playback.setAspectRatio(16 / 9);
      final sourceState = {
        'request': 5,
        'initialized': true,
        'width': 1536,
        'height': 1080,
      };
      await receive('state', sourceState);
      expect(playback.value.isInitialized, isFalse);
      await receive('state', {...sourceState, 'aspectRatio': 16 / 9});
      expect(playback.value.isInitialized, isTrue);
      expect(playback.value.size.aspectRatio, 16 / 9);
      await playback.setAspectRatio(4 / 3);
      await receive('state', {...sourceState, 'aspectRatio': 4 / 3});
      expect(playback.value.aspectRatio, 4 / 3);
      await playback.setAspectRatio(null);
      await receive('state', sourceState);
      expect(playback.value.aspectRatio, 1536 / 1080);
    },
  );
}
