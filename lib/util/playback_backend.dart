import 'dart:io';

import 'package:fvp/fvp.dart' as fvp;

import 'env_util.dart';

void registerPlaybackBackend() {
  final isAndroidTv = EnvUtil.isTV() && Platform.isAndroid;
  fvp.registerWith(
    options: {
      'platforms': [
        if (!EnvUtil.usesNativeVideoSurface) 'android',
        'ios',
        'windows',
        'linux',
        'macos',
      ],
      'video.decoders': isAndroidTv
          ? ['AMediaCodec', 'FFmpeg']
          : ['D3D11', 'NVDEC', 'FFmpeg'],
      'player': {'cc': '0', 'buffer': '3000+60000'},
      'global': {'logLevel': 'Error'},
    },
  );
}
