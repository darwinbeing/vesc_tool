#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# VESC Tool Linux x86_64 Build & AppImage
# GitHub Actions: Linux-qt6 (release) and Build-qt6 (check, with --tests)
# ==============================================================================
#
# Builds the Qt6 (CMake) source and packages it as an AppImage the way
# upstream's build_appimage does (linuxdeployqt6.py and the appimagetool of the
# source tree, with vesc_tool.desktop and original_v.svg), plus what the
# release adds:
#   - every module of the QML trees upstream ships whole (qml_import_all.py),
#     so that QML loaded at run time can use any of them;
#   - SQLite as the only SQL driver (QtQuick.LocalStorage); the other drivers
#     need database client libraries and are not shipped;
#   - SDL3 (gamepad); Ubuntu 22.04 has no libsdl3 package, so it is built;
#   - the xcb helper libraries of Qt's xcb platform plugin that desktops do not
#     always install (since Qt 6.5 it does not start without libxcb-cursor0);
#     upstream's deployment ships Qt's own libraries only;
#   - a PNG .DirIcon, from which appimagetool makes the AppImage's icon.
# At the end the AppImage is started without a display (run-time check).
#
# Usage: build_linux.sh [--tests]
#   Run from the VESC Tool source directory after install-qt-action, which sets
#   QT_ROOT_DIR. --tests also builds and runs the unit tests.
# Output: VESC_Tool-linux-Qt6.AppImage

RUN_TESTS=OFF
for arg in "$@"; do
  case "$arg" in
    --tests) RUN_TESTS=ON ;;
    *) echo "Usage: $0 [--tests]"; exit 2 ;;
  esac
done

REPO_DIR="$PWD"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_VERSION="$(sed -n 's/^set(VT_VERSION \([^)]*\)).*/\1/p' CMakeLists.txt)"
APP_NAME="vesc_tool_$APP_VERSION"
BUILD_DIR="$REPO_DIR/build"
APPIMAGE="$REPO_DIR/VESC_Tool-linux-Qt6.AppImage"
QT_DIR="${QT_ROOT_DIR:?QT_ROOT_DIR is not set: install Qt first}"
SDL3_VERSION="3.2.10"

WORK_DIR="$(mktemp -d)"
SDL3_PREFIX="$WORK_DIR/sdl3"
APPDIR="$WORK_DIR/vesc_tool_appdir"
SQL_ASIDE="$WORK_DIR/sqldrivers-aside"
PROBE_PID=""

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
  [ -z "$PROBE_PID" ] || kill "$PROBE_PID" 2>/dev/null || true
  # The SQL drivers moved out of Qt for the deployment (step 5) go back.
  if compgen -G "$SQL_ASIDE/*" > /dev/null; then
    mv "$SQL_ASIDE"/* "$QT_DIR/plugins/sqldrivers/"
  fi
  rm -rf "$WORK_DIR"
  [ "$rc" -eq 0 ] || echo "::error::${STEP:-The build} failed (exit code $rc)"
  exit "$rc"
}
trap finish EXIT

step "1. Installing Build Dependencies"
echo "VESC Tool $APP_VERSION, Qt: $QT_DIR, unit tests: $RUN_TESTS"
SUDO=""
[ "$(id -u)" -eq 0 ] || SUDO=sudo
$SUDO apt-get update
$SUDO apt-get install -y build-essential ninja-build \
  libgl1-mesa-dev libglu1-mesa-dev libxkbcommon-dev libxkbcommon-x11-dev \
  libbluetooth-dev '^libxcb.*-dev' libx11-xcb-dev libxrender-dev libxi-dev \
  librsvg2-bin patchelf

step "2. Building SDL3 $SDL3_VERSION"
curl -fLsS "https://github.com/libsdl-org/SDL/releases/download/release-$SDL3_VERSION/SDL3-$SDL3_VERSION.tar.gz" \
  | tar -xz -C "$WORK_DIR"
cmake -S "$WORK_DIR/SDL3-$SDL3_VERSION" -B "$WORK_DIR/sdl3-build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$SDL3_PREFIX" -DCMAKE_INSTALL_LIBDIR=lib
cmake --build "$WORK_DIR/sdl3-build"
cmake --install "$WORK_DIR/sdl3-build"
test -f "$SDL3_PREFIX/lib/libSDL3.so.0"

step "3. Configuring & Building VESC Tool $APP_VERSION"
# The documentation, examples and packages, as upstream's build scripts get
# them. CMake builds them in when they are there; without them the app has to
# download them.
if [ -f "$REPO_DIR/update_documentation.sh" ]; then bash "$REPO_DIR/update_documentation.sh"; fi
if [ -f "$REPO_DIR/update_packages.sh" ]; then bash "$REPO_DIR/update_packages.sh"; fi
cmake -S "$REPO_DIR" -B "$BUILD_DIR" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH="$QT_DIR;$SDL3_PREFIX" -DVT_BUILD_TESTS="$RUN_TESTS"
cmake --build "$BUILD_DIR"

step "4. Unit Tests"
if [ "$RUN_TESTS" = ON ]; then
  ctest --test-dir "$BUILD_DIR" --output-on-failure
else
  echo "Skipped (no --tests)"
fi

step "5. Deploying Qt into the AppDir (linuxdeployqt6.py)"
# linuxdeployqt6.py copies whole plugin directories: the SQL drivers other than
# SQLite are moved out of Qt while it runs (finish puts them back).
mkdir -p "$SQL_ASIDE" "$WORK_DIR/qmlscan"
for d in "$QT_DIR"/plugins/sqldrivers/*; do
  [ "$(basename "$d")" = libqsqlite.so ] || mv -v "$d" "$SQL_ASIDE/"
done
# Upstream's script runs with the machine's own Python, as in upstream's Ubuntu
# 22.04 image (3.10), not with the newer one install-qt-action puts on the PATH
# (3.15): from Python 3.15 on, argparse names its -h/-help option "help" and
# the script, which reads args.h, fails.
PY=/usr/bin/python3
[ -x "$PY" ] || PY=python3
"$PY" -c 'import sys; sys.exit(sys.version_info >= (3, 15))' \
  || { echo "::error::linuxdeployqt6.py needs Python < 3.15; $PY is $("$PY" -V 2>&1)"; exit 1; }
# The QML imports of the source tree (upstream: -qmlscandir ../) and of a
# generated file that imports every module of the trees upstream ships whole.
"$PY" "$SCRIPT_DIR/qml_import_all.py" "$QT_DIR/qml" "$WORK_DIR/qmlscan/AllQtModules.qml"
"$PY" "$REPO_DIR/build_appimage/linuxdeployqt6.py/linuxdeployqt6.py" -force \
  -qtdir "$QT_DIR" -out-dir "$APPDIR" "$BUILD_DIR/$APP_NAME" \
  -qmlscandir "$REPO_DIR" -qmlscandir "$WORK_DIR/qmlscan"
# Desktop entry, icon and AppRun as in upstream's build_appimage, plus a PNG icon.
cp "$REPO_DIR/build_appimage/original_v.svg" "$REPO_DIR/build_appimage/vesc_tool.desktop" "$APPDIR/"
ln -s "$APP_NAME" "$APPDIR/AppRun"
rsvg-convert -w 256 -h 256 "$REPO_DIR/build_appimage/original_v.svg" -o "$APPDIR/.DirIcon"

step "6. Bundling SDL3, OpenSSL and the xcb Helper Libraries"
# The libraries the deployment leaves to the system: SDL3, and the xcb helper
# libraries that Qt's xcb plugin and its GL integrations need (all libxcb-*
# except libxcb.so.1 itself, and libxkbcommon-x11), with their own libxcb-*
# dependencies. Their run path is set to the AppImage's directory too.
cp -L "$SDL3_PREFIX/lib/libSDL3.so.0" "$APPDIR/"
extra=("$APPDIR/libSDL3.so.0")
is_xcb_helper() { [[ "$1" =~ ^(libxcb-.+|libxkbcommon-x11)\.so\.[0-9]+$ ]]; }
queue=("$APPDIR/libQt6XcbQpa.so.6" "$APPDIR"/platforms/libqxcb.so "$APPDIR"/xcbglintegrations/*.so)
while [ ${#queue[@]} -gt 0 ]; do
  f=${queue[0]}
  queue=("${queue[@]:1}")
  while read -r lib path; do
    is_xcb_helper "$lib" || continue
    [ -e "$APPDIR/$lib" ] && continue
    [ -f "$path" ] || { echo "::error::$lib (needed by $f) is not installed"; exit 1; }
    cp -L "$path" "$APPDIR/$lib"
    extra+=("$APPDIR/$lib")
    queue+=("$APPDIR/$lib")
  done < <(ldd "$f" | awk '$2 == "=>" {print $1, $3}')
done
# OpenSSL 3 for HTTPS, which not every distribution has, as in upstream's
# build_appimage. Qt opens it at run time, so ldd does not list it.
for lib in libssl.so.3 libcrypto.so.3; do
  path=$(ldconfig -p | awk -v lib="$lib" '$1 == lib && /x86-64/ && !p {p = $NF} END {print p}')
  [ -f "$path" ] || { echo "::error::$lib is not installed"; exit 1; }
  cp -L "$path" "$APPDIR/$lib"
  extra+=("$APPDIR/$lib")
done
for f in "${extra[@]}"; do
  # shellcheck disable=SC2016 # $ORIGIN is for the dynamic loader
  patchelf --set-rpath '$ORIGIN' "$f"
  echo "Bundled $(basename "$f")"
done

step "7. Checking the AppDir"
fail=0
for f in "$APP_NAME" AppRun .DirIcon qt.conf vesc_tool.desktop original_v.svg \
         libicuuc.so.73 libxcb-cursor.so.0 libSDL3.so.0 libssl.so.3 libcrypto.so.3 \
         platforms/libqxcb.so platforms/libqwayland.so platforms/libqoffscreen.so platforms/libqminimal.so \
         platformthemes/libqgtk3.so platforminputcontexts/libcomposeplatforminputcontextplugin.so \
         iconengines/libqsvgicon.so imageformats/libqsvg.so tls/libqopensslbackend.so \
         geoservices/libqtgeoservices_osm.so position/libqtposition_nmea.so \
         canbus/libqtsocketcanbus.so sqldrivers/libqsqlite.so \
         renderers/librhirenderer.so renderers/libopenglrenderer.so geometryloaders/libdefaultgeometryloader.so \
         QtQuick/qmldir QtQuick/Controls/Material/qmldir QtQuick/Layouts/qmldir QtQuick/Dialogs/qmldir \
         QtQuick/Shapes/qmldir QtQuick/Particles/qmldir QtQuick/LocalStorage/qmldir QtQuick/Scene3D/qmldir \
         QtQml/XmlListModel/qmldir Qt/labs/settings/qmldir Qt/labs/platform/qmldir \
         Qt5Compat/GraphicalEffects/qmldir QtCore/qmldir QtLocation/qmldir QtPositioning/qmldir \
         Qt3D/Core/qmldir Qt3D/Render/qmldir Qt3D/Animation/qmldir; do
  [ -e "$APPDIR/$f" ] || { echo "::error::The AppImage lacks $f"; fail=1; }
done
drivers=$(cd "$APPDIR/sqldrivers" && echo *)
[ "$drivers" = libqsqlite.so ] || { echo "::error::SQL drivers: $drivers (expected libqsqlite.so only)"; fail=1; }
# Nothing may point at the build machine: every library a deployed file needs
# is in the AppImage or comes from the system (glibc, X11, GL, ...).
rp=$(patchelf --print-rpath "$APPDIR/$APP_NAME")
# shellcheck disable=SC2016 # $ORIGIN is for the dynamic loader
[ "$rp" = '$ORIGIN' ] || { echo "::error::The run path of $APP_NAME is '$rp', expected \$ORIGIN"; fail=1; }
[ "$fail" -eq 0 ] || exit 1
echo "The AppDir is complete"

step "8. Creating the AppImage"
ARCH=x86_64 APPIMAGE_EXTRACT_AND_RUN=1 \
  "$REPO_DIR/build_appimage/appimagetool-x86_64.AppImage" "$APPDIR" "$APPIMAGE"

step "9. Run-time Check of the AppImage"
# The app has to start without a display (offscreen platform plugin) and find
# the map service of the log viewer (geoservices plugins) and the SQLite driver
# of QtQuick.LocalStorage. It runs without the variables that point at the
# runner's Qt (install-qt-action sets them), so that it can only use what the
# AppImage contains.
cd "$WORK_DIR"
"$APPIMAGE" --appimage-extract > /dev/null
mkdir -p "$WORK_DIR/home"
env -u LD_LIBRARY_PATH -u QT_PLUGIN_PATH -u QML2_IMPORT_PATH -u QML_IMPORT_PATH \
    -u QT_QPA_PLATFORM_PLUGIN_PATH QT_QPA_PLATFORM=offscreen HOME="$WORK_DIR/home" \
    squashfs-root/AppRun --loadQml "$SCRIPT_DIR/package_probe.qml" > probe.log 2>&1 &
PROBE_PID=$!
for _ in $(seq 90); do
  grep -q 'PROBE done' probe.log && break
  kill -0 "$PROBE_PID" 2>/dev/null || break
  sleep 1
done
kill "$PROBE_PID" 2>/dev/null || true
wait "$PROBE_PID" 2>/dev/null || true
PROBE_PID=""
grep PROBE probe.log || true
ok=1
grep -q 'PROBE geoservices=.*osm' probe.log || { echo "::error::The map service (osm) is not available"; ok=0; }
grep -q 'PROBE localstorage=ok' probe.log || { echo "::error::QtQuick.LocalStorage does not work"; ok=0; }
if [ "$ok" -eq 0 ]; then
  cat probe.log
  exit 1
fi
cd "$REPO_DIR"

step ""
echo "=== Done: $APPIMAGE ==="
