import 'package:flutter/foundation.dart';

import '../tv/sony_tv_playback.dart';

import 'env_util.dart';

class TvPerformance {
  static Stopwatch? _startup;

  static void startApp() {
    if (EnvUtil.isTV()) _startup = Stopwatch()..start();
  }

  static void playbackReady(
    Stopwatch elapsed, {
    required int channel,
    SonyTvFirstFrame? frame,
  }) {
    final signal = frame != null
        ? 'media3_rendered_frame'
        : 'position_advanced';
    final total = elapsed.elapsedMilliseconds;
    final stages = frame == null
        ? ''
        : ' source_set_ms=${frame.sourceSetMs} first_load_ms=${frame.firstLoadMs ?? 'na'}'
              ' decoder_init_ms=${frame.decoderInitMs ?? 'na'} ready_ms=${frame.readyMs ?? 'na'}'
              ' native_first_frame_ms=${frame.firstFrameMs} dispatch_ms=${frame.frameDispatchMs ?? total - frame.firstFrameMs}'
              ' player_reused=${frame.reusedPlayer} surface_reused=${frame.reusedSurface}';
    final startup = _startup;
    if (startup != null) {
      _startup = null;
      debugPrint(
        'TV_PERF startup ms=${startup.elapsedMilliseconds} channel=$channel signal=$signal$stages',
      );
    } else {
      debugPrint(
        'TV_PERF switch ms=$total channel=$channel signal=$signal$stages',
      );
    }
  }

  static void cacheSource(String kind, {required bool fromDisk}) {
    if (EnvUtil.isTV()) {
      debugPrint('TV_PERF $kind source=${fromDisk ? 'disk' : 'network'}');
    }
  }

  static void guideVisible(Stopwatch elapsed, {required int? channel}) {
    if (!EnvUtil.isTV()) return;
    debugPrint(
      'TV_PERF epg_visible ms=${elapsed.elapsedMilliseconds} channel=${channel ?? 0}',
    );
  }
}
