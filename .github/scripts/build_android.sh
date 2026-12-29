#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# VESC Tool Android Build (one APK with arm64-v8a and armeabi-v7a)
# GitHub Actions: Android-qt6 (release) and Build-qt6 (check)
# ==============================================================================
#
# Like upstream's build_test_versions the APK holds arm64-v8a and armeabi-v7a,
# compiled against android-36 with the NDK Qt 6.12 requires, and is signed
# with upstream's test key: vesc_not_play_key.keystore, whose alias and
# password are public in build_test_versions, which signs upstream's APKs
# outside Google Play with it (an unsigned APK cannot be installed).
#
# Usage: build_android.sh [--no-package]
#   Run from the VESC Tool source directory after setup-java (JDK 21, as
#   upstream's docker_build_android) and install-qt-action for Linux (host
#   tools), Android armv7 and then Android arm64 (QT_ROOT_DIR; Qt finds the
#   armv7 kit next to it). QT_HOST_PATH defaults to the Linux Qt next to them.
#   --no-package stops after the APK checks.
# Output: VESC_Tool-android-Qt6.zip (holding vesc_tool_mobile.apk)

PACKAGE=ON
case "${1:-}" in
  "") ;;
  --no-package) PACKAGE=OFF ;;
  *) echo "Usage: $0 [--no-package]"; exit 2 ;;
esac

REPO_DIR="$PWD"
APP_VERSION="$(sed -n 's/^set(VT_VERSION \([^)]*\)).*/\1/p' CMakeLists.txt)"
BUILD_DIR="$REPO_DIR/build"
APK="$BUILD_DIR/android-build/vesc_tool.apk"
ZIP="$REPO_DIR/VESC_Tool-android-Qt6.zip"
QT_DIR="${QT_ROOT_DIR:?QT_ROOT_DIR is not set: install Qt for Android first}"
QT_HOST_DIR="${QT_HOST_PATH:-$QT_DIR/../gcc_64}"
SDK_DIR="${ANDROID_SDK_ROOT:?ANDROID_SDK_ROOT is not set}"
NDK_VERSION="27.2.12479018"    # r27c, required by Qt 6.12
COMPILE_SDK="android-36"       # as upstream's recipe, not the runner's SDK extension platforms
BUILD_TOOLS="36.0.0"
MIN_PLATFORM="android-28"
ABIS="arm64-v8a;armeabi-v7a"

WORK_DIR="$(mktemp -d)"

# A log group per step ("step ''" closes the last one); on failure the step is
# named in an error annotation.
STEP=""
step() {
  [ -z "$STEP" ] || echo "::endgroup::"
  STEP="$1"
  [ -z "$STEP" ] || echo "::group::=== $STEP ==="
}

finish() {
  local rc=$?
  [ -z "$STEP" ] || echo "::endgroup::"
  rm -rf "$WORK_DIR"
  [ "$rc" -eq 0 ] || echo "::error::${STEP:-The build} failed (exit code $rc)"
  exit "$rc"
}
trap finish EXIT

step "1. Installing Ninja and the Android SDK Packages"
echo "VESC Tool $APP_VERSION, Qt for Android: $QT_DIR, host Qt: $QT_HOST_DIR"
[ -x "$QT_HOST_DIR/libexec/moc" ] || { echo "::error::No host Qt (Linux) at $QT_HOST_DIR"; exit 1; }
QT_HOST_DIR="$(cd "$QT_HOST_DIR" && pwd)"
java -version
# Ninja, not the default Unix Makefiles: with Makefiles an unbounded parallel
# build is make -j without a limit, which ran the runner out of memory, and Qt
# warns that multi-ABI builds need Ninja.
if ! command -v ninja > /dev/null; then
  sudo apt-get update
  sudo apt-get install -y ninja-build
fi
SDKMANAGER="$SDK_DIR/cmdline-tools/latest/bin/sdkmanager"
# yes ends with SIGPIPE when sdkmanager is done: no pipefail for this one.
(set +o pipefail; yes | "$SDKMANAGER" --licenses > /dev/null)
"$SDKMANAGER" "ndk;$NDK_VERSION" "platforms;$COMPILE_SDK" "build-tools;$BUILD_TOOLS"
NDK_DIR="$SDK_DIR/ndk/$NDK_VERSION"
# Qt's toolchain file takes the NDK from ANDROID_NDK_ROOT, which the runner
# presets to its default NDK; with another NDK than -DANDROID_NDK the build
# gets -isystem <sysroot>/usr/include ahead of libc++'s headers and fails.
export ANDROID_NDK_ROOT="$NDK_DIR"

step "2. Configuring VESC Tool $APP_VERSION ($ABIS)"
# The documentation, examples and packages, as upstream's build scripts get
# them. CMake builds them in when they are there; without them the app has to
# download them.
if [ -f "$REPO_DIR/update_documentation.sh" ]; then bash "$REPO_DIR/update_documentation.sh"; fi
if [ -f "$REPO_DIR/update_packages.sh" ]; then bash "$REPO_DIR/update_packages.sh"; fi
cmake -S "$REPO_DIR" -B "$BUILD_DIR" -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$QT_DIR/lib/cmake/Qt6/qt.toolchain.cmake" \
  -DQT_HOST_PATH="$QT_HOST_DIR" \
  -DCMAKE_BUILD_TYPE=Release \
  -DANDROID_ABI=arm64-v8a \
  -DQT_ANDROID_ABIS="$ABIS" \
  -DQT_ANDROID_SIGN_APK=ON \
  -DANDROID_PLATFORM="$MIN_PLATFORM" \
  -DANDROID_SDK_ROOT="$SDK_DIR" \
  -DANDROID_NDK="$NDK_DIR" \
  -DVT_ANDROID_COMPILE_SDK="$COMPILE_SDK" \
  -DQT_ANDROID_SDK_BUILD_TOOLS_REVISION="$BUILD_TOOLS"

step "3. Building the Signed APK"
export QT_ANDROID_KEYSTORE_PATH="$REPO_DIR/vesc_not_play_key.keystore"
export QT_ANDROID_KEYSTORE_ALIAS="vesc_key2"
export QT_ANDROID_KEYSTORE_STORE_PASS="abc123456"
export QT_ANDROID_KEYSTORE_KEY_PASS="abc123456"
cmake --build "$BUILD_DIR"

step "4. Checking the APK"
BT="$SDK_DIR/build-tools/$BUILD_TOOLS"
"$BT/apksigner" verify --print-certs "$APK"
badging=$("$BT/aapt2" dump badging "$APK")
grep -E "^package|sdkVersion|native-code" <<< "$badging"
# The multi-ABI APK carries the arm64 version code of the source.
want=$(sed -n 's/^ *set(VT_ANDROID_VERSION_ARM64 \([0-9][0-9]*\)).*/\1/p' CMakeLists.txt)
[ -n "$want" ] || { echo "::error::No VT_ANDROID_VERSION_ARM64 in CMakeLists.txt"; exit 1; }
grep -q "versionCode='$want'" <<< "$badging" || { echo "::error::The APK's versionCode is not $want"; exit 1; }
grep -q "native-code: 'arm64-v8a' 'armeabi-v7a'" <<< "$badging" || { echo "::error::The APK lacks an ABI"; exit 1; }
for abi in arm64-v8a armeabi-v7a; do
  # OpenSSL for Qt's TLS backend (cmake/VescToolAndroidOpenSSL.cmake).
  for lib in libssl_3.so libcrypto_3.so; do
    unzip -l "$APK" "lib/$abi/$lib" > /dev/null || { echo "::error::The APK lacks lib/$abi/$lib"; exit 1; }
  done
  # Plugins that qmake's androiddeployqt deploys as well (map service, minimal
  # platform, certificate-only TLS fallback).
  for p in geoservices_qtgeoservices_osm platforms_qminimal tls_qcertonlybackend; do
    unzip -l "$APK" "lib/$abi/libplugins_${p}_$abi.so" > /dev/null \
      || { echo "::error::The APK lacks the $p plugin for $abi"; exit 1; }
  done
done
grep -x "androidCompileSdkVersion=$COMPILE_SDK" "$BUILD_DIR/android-build/gradle.properties" \
  || { echo "::error::Not compiled against $COMPILE_SDK"; grep -i compileSdk "$BUILD_DIR/android-build/gradle.properties"; exit 1; }
echo "The APK is complete"

if [ "$PACKAGE" = OFF ]; then
  step ""
  echo "=== Done: $APK (no package) ==="
  exit 0
fi

step "5. Creating the Zip Archive"
# Android is mobile-only (USE_MOBILE): a single APK.
cp "$APK" "$WORK_DIR/vesc_tool_mobile.apk"
rm -f "$ZIP"
(cd "$WORK_DIR" && zip "$ZIP" vesc_tool_mobile.apk)

step ""
echo "=== Done: $ZIP ==="
