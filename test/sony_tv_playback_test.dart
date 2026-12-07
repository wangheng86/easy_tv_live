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
              MethodCall(method, arguments),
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
    },
  );
}
