#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# VESC Tool macOS Universal Build & DMG
# GitHub Actions: macOS-qt6 (release) and Build-qt6 (check, with --tests)
# ==============================================================================
#
# Builds the Qt6 (CMake) source for Qt's own minimum macOS, by default as one
# universal app (x86_64 + arm64; the slice for the other architecture is
# cross-compiled). Qt's clang_64 package is universal, and SDL3 is built
# universal for the same minimum macOS whatever the app's architecture.
# macdeployqt bundles the Qt frameworks with every module of the QML trees
# upstream ships whole, so that QML loaded at run time can use any of them.
# The release asset is a drag-to-install DMG.
#
# Usage: build_macos.sh [--arch <archs>] [--tests] [--no-package]
#   Run from the VESC Tool source directory after setup-xcode and
#   install-qt-action (QT_ROOT_DIR).
#   --arch        CMAKE_OSX_ARCHITECTURES (default "x86_64;arm64")
#   --tests       also builds and runs the unit tests (where the runner can
#                 run the built architecture)
#   --no-package  stops after the build and its checks
# Output: VESC_Tool-mac-universal-Qt6.dmg (VESC_Tool-mac-<arch>-Qt6.dmg)
#
# Runs with macOS's bash 3.2 as well (no empty arrays under set -u).

ARCHS="x86_64;arm64"
RUN_TESTS=OFF
PACKAGE=ON
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) ARCHS="${2:?--arch needs a value}"; shift 2 ;;
    --tests) RUN_TESTS=ON; shift ;;
    --no-package) PACKAGE=OFF; shift ;;
    *) echo "Usage: $0 [--arch <archs>] [--tests] [--no-package]"; exit 2 ;;
  esac
done

REPO_DIR="$PWD"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_VERSION="$(sed -n 's/^set(VT_VERSION \([^)]*\)).*/\1/p' CMakeLists.txt)"
BUILD_DIR="$REPO_DIR/build"
APP="$BUILD_DIR/VESC Tool.app"
APP_BIN="$APP/Contents/MacOS/VESC Tool"
WANT_ARCHS="$(echo "$ARCHS" | tr ';' '\n' | sort | xargs)"
if [ "$WANT_ARCHS" = "arm64 x86_64" ]; then
  DMG="$REPO_DIR/VESC_Tool-mac-universal-Qt6.dmg"
else
  DMG="$REPO_DIR/VESC_Tool-mac-$WANT_ARCHS-Qt6.dmg"
fi
QT_DIR="${QT_ROOT_DIR:?QT_ROOT_DIR is not set: install Qt first}"
SDL3_VERSION="3.2.10"

WORK_DIR="$(mktemp -d)"
SDL3_PREFIX="$WORK_DIR/sdl3"
SDL3_LIB="$SDL3_PREFIX/lib/libSDL3.0.dylib"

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

# Helpers that read all of their input: an early exit would make otool fail
# with SIGPIPE under pipefail.
archs() { lipo -archs "$1" | tr ' ' '\n' | sort | xargs; }
minos() { otool -l "$1" | awk '/LC_BUILD_VERSION/ {f = 1} f && /minos/ && !v {v = $2} END {print v}'; }
rpaths() { otool -l "$@" | awk '/cmd LC_RPATH/ {f = 1} f && /path / {print $2; f = 0}' | sort -u; }

step "1. Checking the Toolchain"
echo "VESC Tool $APP_VERSION ($WANT_ARCHS), Qt: $QT_DIR, unit tests: $RUN_TESTS, package: $PACKAGE"
xcodebuild -version
command -v ninja > /dev/null || brew install ninja
echo "Ninja $(ninja --version)"
# Qt's own minimum macOS: CMakeLists.txt builds the app for it, SDL3 has to match.
MACOS_MIN=$(sed -n 's/.*set(QT_SUPPORTED_MIN_MACOS_VERSION "\([0-9.]*\)").*/\1/p' \
  "$QT_DIR/lib/cmake/Qt6/Qt6ConfigExtras.cmake")
[ -n "$MACOS_MIN" ] || { echo "::error::No QT_SUPPORTED_MIN_MACOS_VERSION in $QT_DIR"; exit 1; }
echo "Minimum macOS: $MACOS_MIN"

step "2. Building SDL3 $SDL3_VERSION (universal)"
curl -fLsS "https://github.com/libsdl-org/SDL/releases/download/release-$SDL3_VERSION/SDL3-$SDL3_VERSION.tar.gz" \
  | tar -xz -C "$WORK_DIR"
cmake -S "$WORK_DIR/SDL3-$SDL3_VERSION" -B "$WORK_DIR/sdl3-build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$SDL3_PREFIX" -DCMAKE_INSTALL_LIBDIR=lib \
  -DCMAKE_OSX_ARCHITECTURES="x86_64;arm64" -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN"
cmake --build "$WORK_DIR/sdl3-build"
cmake --install "$WORK_DIR/sdl3-build"
test -f "$SDL3_LIB"

step "3. Configuring & Building VESC Tool $APP_VERSION ($WANT_ARCHS)"
# The documentation, examples and packages, as upstream's build scripts get
# them. CMake builds them in when they are there; without them the app has to
# download them.
if [ -f "$REPO_DIR/update_documentation.sh" ]; then bash "$REPO_DIR/update_documentation.sh"; fi
if [ -f "$REPO_DIR/update_packages.sh" ]; then bash "$REPO_DIR/update_packages.sh"; fi
cmake -S "$REPO_DIR" -B "$BUILD_DIR" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH="$QT_DIR;$SDL3_PREFIX" -DCMAKE_OSX_ARCHITECTURES="$ARCHS" \
  -DVT_BUILD_TESTS="$RUN_TESTS"
cmake --build "$BUILD_DIR"

step "4. Unit Tests"
# Where the runner can execute the built code: natively, or x86_64 on Apple
# Silicon through Rosetta when it is installed.
host=$(uname -m)
if [ "$RUN_TESTS" != ON ]; then
  echo "Skipped (no --tests)"
elif [[ " $WANT_ARCHS " == *" $host "* ]] \
     || { [[ " $WANT_ARCHS " == *" x86_64 "* ]] && arch -x86_64 /usr/bin/true 2> /dev/null; }; then
  ctest --test-dir "$BUILD_DIR" --output-on-failure
else
  echo "::notice::Unit tests skipped: a $host runner cannot run $WANT_ARCHS code"
fi

step "5. Checking Architectures and Minimum macOS"
check_binary() {
  echo "$(basename "$1"): $(archs "$1"), minimum macOS $(minos "$1")"
  if [ "$(archs "$1")" != "$2" ] || [ "$(minos "$1")" != "$MACOS_MIN" ]; then
    echo "::error::$(basename "$1") has to be $2 for macOS $MACOS_MIN"
    exit 1
  fi
}
check_binary "$APP_BIN" "$WANT_ARCHS"
check_binary "$SDL3_LIB" "arm64 x86_64"

if [ "$PACKAGE" = OFF ]; then
  step ""
  echo "=== Done: $APP (no package) ==="
  exit 0
fi

step "6. Bundling SDL3 and Qt (macdeployqt)"
# SDL3 goes into the bundle and the binary is pointed at it before macdeployqt,
# which then relocates and signs the copy.
mkdir -p "$APP/Contents/Frameworks"
cp -L "$SDL3_LIB" "$APP/Contents/Frameworks/"
old_ref=$(otool -L "$APP_BIN" | awk '/libSDL3/ && !r {r = $1} END {print r}')
[ -z "$old_ref" ] || install_name_tool -change "$old_ref" "@executable_path/../Frameworks/libSDL3.0.dylib" "$APP_BIN"
# The build's run path to SDL3 on this machine goes. Qt's lib directory stays
# for now: macdeployqt finds the Qt frameworks through it, then replaces it.
sdl3_real=$(cd "$SDL3_PREFIX" && pwd -P)
for rp in $(rpaths "$APP_BIN"); do
  case "$rp" in
    "$SDL3_PREFIX"/*|"$sdl3_real"/*) install_name_tool -delete_rpath "$rp" "$APP_BIN" ;;
  esac
done
# The QML imports of the source tree (the desktop UI loads QML from mobile/ and
# res/) and of a generated file that imports every module of the trees
# upstream ships whole.
python3 "$SCRIPT_DIR/qml_import_all.py" "$QT_DIR/qml" "$BUILD_DIR/qml-deploy/AllQtModules.qml"
# macdeployqt copies all of qml/QtQuick, LocalStorage included, which pulls in
# QtSql and its SQL drivers. For the Mimer, ODBC and PostgreSQL drivers it
# prints "ERROR: no file at ..." because their client libraries (libmimerapi,
# libiodbc, libpq) are not installed. Harmless: VESC Tool uses no database, so
# those plugins are never loaded. Any other macdeployqt ERROR fails the build.
"$QT_DIR/bin/macdeployqt" "$APP" -qmldir="$REPO_DIR" 2>&1 | tee "$WORK_DIR/macdeployqt.log"
if grep ERROR "$WORK_DIR/macdeployqt.log" | grep -v -E 'libmimerapi|libiodbc|libpq'; then
  echo "::error::macdeployqt reported unexpected errors (see above)"
  exit 1
fi

step "7. Checking the App Bundle"
# The app may only look for libraries inside its bundle: no run path to a
# directory of the build machine, in any architecture.
for arch in $(lipo -archs "$APP_BIN"); do
  rp=$(rpaths -arch "$arch" "$APP_BIN" | xargs)
  echo "Run paths ($arch): $rp"
  [ "$rp" = "@executable_path/../Frameworks" ] || { echo "::error::Unexpected run paths ($arch): $rp"; exit 1; }
done
# Modules of the QML trees that VESC Tool's own QML does not import.
for m in QtQuick/Particles QtQuick/LocalStorage QtQml/XmlListModel Qt/labs/settings Qt3D/Animation; do
  [ -f "$APP/Contents/Resources/qml/$m/qmldir" ] || { echo "::error::The app lacks QML module $m"; exit 1; }
done
echo "The app bundle is complete"

step "8. Creating the DMG"
# Drag-to-install layout: the app and a link to /Applications.
mkdir -p "$WORK_DIR/dmgroot"
cp -R "$APP" "$WORK_DIR/dmgroot/"
ln -s /Applications "$WORK_DIR/dmgroot/Applications"
# hdiutil create fails now and then with "Resource busy" on the hosted runners
# (a background service holds the image): retry.
for attempt in 1 2 3 4 5; do
  hdiutil create -volname "VESC Tool" -srcfolder "$WORK_DIR/dmgroot" -ov -format UDZO -fs HFS+ \
    -o "$DMG" && break
  [ "$attempt" -lt 5 ] || { echo "::error::hdiutil create failed 5 times"; exit 1; }
  echo "hdiutil create failed (attempt $attempt), retrying in 15 s"
  sleep 15
done

step ""
echo "=== Done: $DMG ==="
