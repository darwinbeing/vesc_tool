#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# VESC Tool iOS Build (unsigned arm64 device app, or simulator app)
# GitHub Actions: iOS-qt6 (release) and Build-qt6 (check)
# ==============================================================================
#
# Upstream builds its iOS app with Qt's iOS platform plugin patched by
# ios/qt/*.patch; the Qt from aqtinstall is unpatched. Step 2 rebuilds only the
# patched source file, qiosscreen.mm (0002-ios-promotion.patch: high refresh
# rates on ProMotion displays when Info.plist sets
# CADisableMinimumFrameDurationOnPhone; 0001-ios-touch-timestamps.patch is
# already part of Qt 6.12.0 and is skipped when it no longer applies). It is
# compiled from the qtbase sources of the installed Qt version with the flags
# of Qt's own build (C++17, no ARC, hidden symbols, stack protector,
# pattern-initialized locals, libc++ hardening), for each architecture of
# libqios.a, and its object replaces qiosscreen.mm.o in libqios.a and
# libqios_debug.a. The new object has to define the same (strong) symbols as
# the old one, or nothing is changed. A patched Qt is left as it is.
#
# Usage: build_ios.sh [--simulator]
#   Run from the VESC Tool source directory after setup-xcode and
#   install-qt-action for macOS (host tools) and then iOS (QT_ROOT_DIR).
#   QT_HOST_PATH defaults to the macOS Qt next to the iOS one.
#   --simulator  builds and checks the simulator app instead, without the zip
# Output: VESC_Tool-ios-Qt6.zip (the device app)
#
# Runs with macOS's bash 3.2 as well (no empty arrays under set -u).

SDK=iphoneos
case "${1:-}" in
  "") ;;
  --simulator) SDK=iphonesimulator ;;
  *) echo "Usage: $0 [--simulator]"; exit 2 ;;
esac

REPO_DIR="$PWD"
APP_VERSION="$(sed -n 's/^set(VT_VERSION \([^)]*\)).*/\1/p' CMakeLists.txt)"
BUILD_DIR="$REPO_DIR/build"
APP="$BUILD_DIR/Release-$SDK/VESC Tool.app"
ZIP="$REPO_DIR/VESC_Tool-ios-Qt6.zip"
QT_DIR="${QT_ROOT_DIR:?QT_ROOT_DIR is not set: install Qt for iOS first}"
QT_HOST_DIR="${QT_HOST_PATH:-$QT_DIR/../macos}"
# The code of the patched plugin reads this Info.plist key.
PATCH_MARKER="CADisableMinimumFrameDurationOnPhone"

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

# grep -c reads all of its input: with pipefail, grep -q could stop early and
# make strings fail with SIGPIPE on a big file.
has_patch_marker() { strings -a "$1" | grep -c "$PATCH_MARKER" > /dev/null; }

# The strong symbols an object defines; weak ones (inline functions, emitted at
# -O0, with the libc++ version of the SDK in their names) are merged by the
# linker anyway.
defined_symbols() { nm -gUm "$1" | grep -v ' weak ' | awk '{print $NF}' | sort; }

patch_qt_ios() {
  local libs=() l
  for l in "$QT_DIR"/plugins/platforms/libqios.a "$QT_DIR"/plugins/platforms/libqios_debug.a; do
    [ -f "$l" ] || continue
    if has_patch_marker "$l"; then
      echo "$(basename "$l") is patched already"
    else
      libs+=("$l")
    fi
  done
  [ ${#libs[@]} -gt 0 ] || return 0

  local ver
  ver=$(sed -n 's/^set(PACKAGE_VERSION "\([0-9.]*\)").*/\1/p' "$QT_DIR/lib/cmake/Qt6Core/Qt6CoreConfigVersionImpl.cmake")
  [ -n "$ver" ] || { echo "::error::Cannot read the Qt version of $QT_DIR"; return 1; }
  echo "Qt for iOS $ver"

  # The plugin's sources at the installed version, with the patches applied.
  local qtbase="$WORK_DIR/qtbase"
  local src="$qtbase/src/plugins/platforms/ios"
  git -c advice.detachedHead=false clone -q --depth 1 --filter=blob:none --sparse \
    --branch "v$ver" https://github.com/qt/qtbase.git "$qtbase"
  git -C "$qtbase" sparse-checkout set src/plugins/platforms/ios
  local p
  for p in "$REPO_DIR"/ios/qt/*.patch; do
    if git -C "$qtbase" apply --check "$p" 2> /dev/null; then
      git -C "$qtbase" apply "$p"
      echo "Applied $(basename "$p")"
    elif git -C "$qtbase" apply --check --reverse "$p" 2> /dev/null; then
      echo "Skipped $(basename "$p"): already part of Qt $ver"
    else
      echo "::error::$(basename "$p") does not apply to Qt $ver"
      return 1
    fi
  done
  local changed
  changed=$(git -C "$qtbase" diff --name-only)
  [ "$changed" = src/plugins/platforms/ios/qiosscreen.mm ] || {
    echo "::error::The patches change '$changed'; only qiosscreen.mm can be rebuilt"; return 1; }

  # Qt for iOS ships its modules as static frameworks.
  local inc=(-I"$src" -F"$QT_DIR/lib" -I"$QT_DIR/mkspecs/macx-ios-clang") m h
  for m in QtCore QtGui; do
    h="$QT_DIR/lib/$m.framework/Headers"
    inc+=(-I"$h" -I"$h/$ver" -I"$h/$ver/$m")
  done
  local defs=(-DQT_NO_DEBUG -DQT_PLUGIN -DQT_STATICPLUGIN -DQT_CORE_LIB -DQT_GUI_LIB
              -DQT_USE_QSTRINGBUILDER -DQT_NO_JAVA_STYLE_ITERATORS -DQT_NO_NARROWING_CONVERSIONS_IN_CONNECT)
  "$QT_HOST_DIR/libexec/moc" "${defs[@]}" "${inc[@]}" "$src/qiosscreen.h" -o "$src/moc_qiosscreen.cpp"

  local min flags
  min=$(sed -n 's/^QMAKE_IOS_DEPLOYMENT_TARGET = *//p' "$QT_DIR/mkspecs/qconfig.pri")
  flags=(-x objective-c++ -std=c++17 -stdlib=libc++ -O2 -fno-objc-arc -fno-exceptions
         -fvisibility=hidden -fvisibility-inlines-hidden -fstack-protector-strong
         -ftrivial-auto-var-init=pattern -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_FAST
         -Wno-deprecated-declarations)

  local lib arch d platform sdk target thin debug
  for lib in "${libs[@]}"; do
    thin=()
    for arch in $(lipo -archs "$lib"); do
      d="$WORK_DIR/$(basename "$lib" .a)-$arch"
      mkdir -p "$d"
      lipo -thin "$arch" "$lib" -output "$d/lib.a"
      (cd "$d" && ar -x lib.a qiosscreen.mm.o && mv qiosscreen.mm.o old.o)
      # iOS device (platform 2) or simulator (7), as Qt built that slice.
      platform=$(otool -l "$d/old.o" | awk '/LC_BUILD_VERSION/ {f = 1} f && /platform/ && !p {p = $2} END {print p}')
      case "$platform" in
        2) sdk=iphoneos; target="$arch-apple-ios$min" ;;
        7) sdk=iphonesimulator; target="$arch-apple-ios$min-simulator" ;;
        *) echo "::error::Unknown platform $platform in $lib ($arch)"; return 1 ;;
      esac
      debug=()
      [[ "$lib" == *_debug.a ]] && debug=(-O0 -g -UQT_NO_DEBUG)
      clang++ -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        "${flags[@]}" ${debug[@]+"${debug[@]}"} "${defs[@]}" "${inc[@]}" \
        -c "$src/qiosscreen.mm" -o "$d/qiosscreen.mm.o"
      if ! diff <(defined_symbols "$d/old.o") <(defined_symbols "$d/qiosscreen.mm.o"); then
        echo "::error::The rebuilt qiosscreen.mm.o ($arch, $(basename "$lib")) defines other symbols than Qt's"
        return 1
      fi
      has_patch_marker "$d/qiosscreen.mm.o" || { echo "::error::The patch is missing in the rebuilt object"; return 1; }
      (cd "$d" && ar -r lib.a qiosscreen.mm.o 2> /dev/null && ranlib lib.a)
      thin+=("$d/lib.a")
      echo "Rebuilt qiosscreen.mm.o for $arch ($sdk) in $(basename "$lib")"
    done
    lipo -create "${thin[@]}" -output "$WORK_DIR/$(basename "$lib")"
    cp "$WORK_DIR/$(basename "$lib")" "$lib"
  done
  echo "libqios patched"
}

step "1. Checking the Toolchain"
echo "VESC Tool $APP_VERSION, Qt for iOS: $QT_DIR, host Qt: $QT_HOST_DIR"
xcodebuild -version
[ -x "$QT_HOST_DIR/libexec/moc" ] || { echo "::error::No host Qt (macOS) at $QT_HOST_DIR"; exit 1; }
QT_HOST_DIR="$(cd "$QT_HOST_DIR" && pwd)"

step "2. Patching Qt's iOS Platform Plugin (ios/qt/*.patch)"
patch_qt_ios

step "3. Configuring (Xcode)"
# The documentation, examples and packages, as upstream's build scripts get
# them. CMake builds them in when they are there; without them the app has to
# download them.
if [ -f "$REPO_DIR/update_documentation.sh" ]; then bash "$REPO_DIR/update_documentation.sh"; fi
if [ -f "$REPO_DIR/update_packages.sh" ]; then bash "$REPO_DIR/update_packages.sh"; fi
cmake -S "$REPO_DIR" -B "$BUILD_DIR" -G Xcode \
  -DCMAKE_TOOLCHAIN_FILE="$QT_DIR/lib/cmake/Qt6/qt.toolchain.cmake" \
  -DQT_HOST_PATH="$QT_HOST_DIR" -DCMAKE_BUILD_TYPE=Release

if [ "$SDK" = iphoneos ]; then
  step "4. Building VESC Tool $APP_VERSION (unsigned arm64 device app)"
  cmake --build "$BUILD_DIR" --config Release -- \
    -sdk iphoneos -arch arm64 CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO
else
  step "4. Building VESC Tool $APP_VERSION (simulator app)"
  cmake --build "$BUILD_DIR" --config Release -- -sdk iphonesimulator CODE_SIGNING_ALLOWED=NO
fi

step "5. Checking the App"
[ -d "$APP" ] || { echo "::error::No app at $APP"; exit 1; }
# The launch screen's image (MyLaunchScreen.storyboard) and the patched plugin.
[ -f "$APP/LaunchImage.png" ] || { echo "::error::The app lacks LaunchImage.png"; exit 1; }
has_patch_marker "$APP/VESC Tool" || { echo "::error::The app lacks the patched Qt iOS plugin"; exit 1; }
echo "The app is complete"

if [ "$SDK" = iphonesimulator ]; then
  step ""
  echo "=== Done: $APP (simulator, no zip) ==="
  exit 0
fi

step "6. Creating the Zip Archive"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

step ""
echo "=== Done: $ZIP ==="
