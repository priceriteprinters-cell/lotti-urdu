#!/usr/bin/env bash
# Runs both Lotti Urdu integration test files on the booted emulator.
# Called by .github/workflows/e2e-android.yml from inside
# reactivecircus/android-emulator-runner. Secrets arrive as env vars
# (NVIDIA_API_KEY, MATRIX_USER, MATRIX_PASSWORD) and are only ever passed as
# --dart-define values; nothing here echoes them (no `set -x`).
# No `set -e`: both test files must run even when the first fails; each exit
# code is captured and the script exits non-zero at the end if either failed.
set +e
set -uo pipefail

# Belt and braces for the debug keystore (see the workflow step "Make the
# Android user home writable"): fail loudly here rather than deep in Gradle.
for d in "$HOME/.android" "$HOME/.config/.android"; do
  mkdir -p "$d/cache" 2>/dev/null
  if [ ! -w "$d" ] || [ ! -w "$d/cache" ]; then
    echo "::warning::$d is not writable; trying sudo chown"
    sudo chown -R "$(id -u):$(id -g)" "$d" || true
  fi
done

PKG=com.designere.lottiurdu
DEVICE=emulator-5554
OUT=e2e-results
mkdir -p "$OUT"

adb -s "$DEVICE" wait-for-device

# --- device facts for the log -------------------------------------------
{
  echo "== build =="; adb -s "$DEVICE" shell getprop ro.build.fingerprint
  echo "== abi ==";   adb -s "$DEVICE" shell getprop ro.product.cpu.abi
  echo "== tts packages =="
  adb -s "$DEVICE" shell pm list packages | grep -i -E 'tts|speech' || true
} > "$OUT/android_device_info.txt" 2>&1

# Urdu voice: the google_apis_playstore image ships Google's TTS engine
# (com.google.android.tts). Make it the default engine when present. The
# ur-PK voice data itself cannot be installed headlessly; if the engine does
# not report ur-PK as available the TTS test prints E2E-SKIP with the reason.
if adb -s "$DEVICE" shell pm list packages | grep -q 'com.google.android.tts'; then
  adb -s "$DEVICE" shell settings put secure tts_default_synth com.google.android.tts || true
  echo "Default TTS engine set to com.google.android.tts" | tee -a "$OUT/android_device_info.txt"
else
  echo "Google TTS engine not on this image; Urdu TTS test will skip." | tee -a "$OUT/android_device_info.txt"
fi

# --- Emulator rendering ---------------------------------------------------
# The CI emulator has no GPU (swiftshader). Impeller/OpenGLES on it took the
# whole emulator down on the first rendered frame, so for the emulator only
# switch to the Skia renderer via the manifest flag. Real phones keep Impeller.
if ! grep -q 'io.flutter.embedding.android.EnableImpeller' android/app/src/main/AndroidManifest.xml; then
  perl -0pi -e 's/(<application\b[^>]*?>)/$1\n        <meta-data android:name="io.flutter.embedding.android.EnableImpeller" android:value="false" \/>/s unless /EnableImpeller/' android/app/src/main/AndroidManifest.xml
fi
grep -n 'EnableImpeller' android/app/src/main/AndroidManifest.xml || echo "WARN: Impeller flag not inserted"

# --- POST_NOTIFICATIONS ---------------------------------------------------
# `flutter test` installs the app fresh for every test file (and uninstalls
# it afterwards), so the permission cannot be granted once up front. A small
# background loop grants it within ~1 s of each install, before the app
# reaches its first scheduling call (the OS dialog would otherwise block).
(
  while true; do
    adb -s "$DEVICE" shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1
    sleep 1
  done
) &
GRANT_PID=$!

adb -s "$DEVICE" logcat -c || true
adb -s "$DEVICE" logcat -v time '*:W' 'flutter:V' > "$OUT/android_logcat.txt" 2>&1 &
LOGCAT_PID=$!

status=0
for t in urdu_ultra_e2e_test urdu_e2e_test; do
  echo "::group::flutter test integration_test/$t.dart"
  flutter test "integration_test/$t.dart" -d "$DEVICE" \
    --reporter expanded \
    --file-reporter "json:$OUT/${t}_android.json" \
    "--dart-define=NVIDIA_API_KEY=${NVIDIA_API_KEY:-}" \
    --dart-define=MATRIX_HOMESERVER=https://matrix.org \
    "--dart-define=MATRIX_USER=${MATRIX_USER:-}" \
    "--dart-define=MATRIX_PASSWORD=${MATRIX_PASSWORD:-}" \
    2>&1 | tee "$OUT/${t}_android.txt"
  rc=${PIPESTATUS[0]}
  echo "::endgroup::"
  echo "$t exit code: $rc"
  [ "$rc" -ne 0 ] && status=1
done

kill "$GRANT_PID" "$LOGCAT_PID" >/dev/null 2>&1 || true
grep -h 'E2E-SKIP' "$OUT"/*_android.txt > "$OUT/skips_android.txt" 2>/dev/null || true
exit "$status"
