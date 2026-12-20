#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
flutter_bin="${FLUTTER_BIN:-flutter}"
work="$(mktemp -d "${TMPDIR:-/tmp}/easyiptv-x9500g.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT

# Resolve the TV-only Flutter plugin graph in an isolated checkout.
rsync -a --exclude=build --exclude=.gradle --exclude=.cxx --exclude=local.properties \
  --exclude=GeneratedPluginRegistrant.java \
  "$project_root/android" "$project_root/lib" "$project_root/assets" \
  "$project_root/pubspec.yaml" "$project_root/pubspec.lock" "$work/"
sed -e '/^  fvp:/d' -e '/^  mobile_scanner:/d' "$work/pubspec.yaml" > "$work/pubspec.lite.yaml"
mv "$work/pubspec.lite.yaml" "$work/pubspec.yaml"

cat > "$work/lib/util/playback_backend.dart" <<'DART'
void registerPlaybackBackend() {}
DART

# The TV route is compiled out. Keep the shared route constructor resolvable.
cat > "$work/lib/setting/qr_scan_page.dart" <<'DART'
import 'package:flutter/widgets.dart';

class QrScanPage extends StatelessWidget {
  const QrScanPage({super.key});

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
DART

cd "$work"
if [[ "${PUB_OFFLINE:-0}" == 1 ]]; then
  "$flutter_bin" pub get --offline
else
  "$flutter_bin" pub get
fi
mode="${X9500G_MODE:-profile}"
[[ "$mode" == profile || "$mode" == release ]] || exit 2
# Only for a private TV already signed with this workstation's local key.
if [[ "$mode" == release && "${X9500G_LOCAL_SIGNING:-false}" == true ]]; then
  sed 's/signingConfig = signingConfigs.release/signingConfig = signingConfigs.debug/' \
    android/app/build.gradle > android/app/build.gradle.local
  mv android/app/build.gradle.local android/app/build.gradle
fi
standard=build/app/outputs/flutter-apk/app-armeabi-v7a-$mode.apk
output="$project_root/build/app/outputs/flutter-apk/app-x9500g-lite-armeabi-v7a-$mode.apk"
baseline="${X9500G_BASELINE:-false}"
if [[ "$baseline" == true ]]; then
  output="$project_root/build/app/outputs/flutter-apk/app-x9500g-baseline-armeabi-v7a-$mode.apk"
fi
"$flutter_bin" build apk "--$mode" --no-pub --split-per-abi \
  --target-platform android-arm --dart-define=isTV=true \
  --dart-define="sonyPlaybackBaseline=$baseline" \
  --dart-define="sonyPlaybackSamples=${X9500G_SAMPLES:-$baseline}"

entries="$(unzip -Z1 "$standard")"
if grep -Eq 'lib(fvp_plugin|ffmpeg|mdk|ass|barhopper[^/]*)\.so$' <<< "$entries"; then
  echo "Unexpected playback or scanner library in the lite APK" >&2
  exit 1
fi
mkdir -p "$(dirname "$output")"
cp "$standard" "$output"
ls -lh "$output"
