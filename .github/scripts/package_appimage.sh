#!/usr/bin/env bash
# Package the Linux build as an AppImage the way upstream does it
# (build_appimage/build_appimage: linuxdeployqt6.py and the appimagetool of
# the source tree, with vesc_tool.desktop and original_v.svg), plus what the
# Qt6 release adds:
#   - every module of the QML trees upstream ships whole (qml_import_all.py),
#     so that QML loaded at run time can use any of them;
#   - SQLite as the only SQL driver (QtQuick.LocalStorage); the other drivers
#     need database client libraries and are not shipped;
#   - SDL3 (gamepad);
#   - the xcb helper libraries of Qt's xcb platform plugin that desktops do
#     not always install (since Qt 6.5 it does not start without
#     libxcb-cursor0); upstream's deployment ships Qt's own libraries only;
#   - a PNG .DirIcon, from which appimagetool makes the AppImage's icon
#     (upstream's AppImage has no icon).
#
# Usage: package_appimage.sh <source dir> <executable> <Qt dir> <output AppImage> [libSDL3.so.0]
# Needs python3, patchelf, ldd, rsvg-convert. Leaves the Qt installation as it was.
set -euo pipefail

SRC=$(cd "$1" && pwd)
EXE=$(realpath "$2")
QT=$(cd "$3" && pwd)
OUT=$(realpath -m "$4")
SDL3=${5:-}
SCRIPTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
NAME=$(basename "$EXE")

WORK=$(mktemp -d)
APPDIR="$WORK/vesc_tool_appdir"
SQL_ASIDE="$WORK/sqldrivers-aside"
mkdir -p "$SQL_ASIDE" "$WORK/qmlscan"

# The SQL drivers other than SQLite are moved out of the Qt installation while
# deploying (the deployment copies whole plugin directories) and put back here.
cleanup() {
    if compgen -G "$SQL_ASIDE/*" > /dev/null; then
        mv "$SQL_ASIDE"/* "$QT/plugins/sqldrivers/"
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT
for d in "$QT"/plugins/sqldrivers/*; do
    [ "$(basename "$d")" = libqsqlite.so ] && continue
    echo "Not shipping SQL driver $(basename "$d")"
    mv "$d" "$SQL_ASIDE/"
done

# Upstream's deployment. It scans the source tree for QML imports, as upstream
# does (-qmlscandir ../ from build_appimage), and in addition the generated
# file that imports every module of the trees upstream ships whole.
# linuxdeployqt6.py runs with the build machine's own Python, as in upstream's
# Ubuntu 22.04 image (3.10), not with a newer one on the PATH (GitHub's
# runners have 3.15 from setup-python): from Python 3.15 on, argparse names
# its -h/-help option "help" and the script, which reads args.h, fails.
PY=/usr/bin/python3
[ -x "$PY" ] || PY=python3
"$PY" -c 'import sys; sys.exit(sys.version_info >= (3, 15))' || {
    echo "::error::upstream's linuxdeployqt6.py needs Python < 3.15 (args.h); $PY is $("$PY" -V 2>&1)"; exit 1; }
"$PY" "$SCRIPTS/qml_import_all.py" "$QT/qml" "$WORK/qmlscan/AllQtModules.qml"
"$PY" "$SRC/build_appimage/linuxdeployqt6.py/linuxdeployqt6.py" -force \
    -qtdir "$QT" -out-dir "$APPDIR" "$EXE" \
    -qmlscandir "$SRC" -qmlscandir "$WORK/qmlscan"

# Desktop entry, icon and AppRun as in upstream's build_appimage.
cp "$SRC/build_appimage/original_v.svg" "$SRC/build_appimage/vesc_tool.desktop" "$APPDIR/"
ln -s "$NAME" "$APPDIR/AppRun"
rsvg-convert -w 256 -h 256 "$SRC/build_appimage/original_v.svg" -o "$APPDIR/.DirIcon"

# Libraries the deployment leaves to the system: SDL3, and the xcb helper
# libraries that Qt's xcb plugin and its GL integrations need (all libxcb-*
# except libxcb.so.1 itself, and libxkbcommon-x11), with their own libxcb-*
# dependencies. Their run path is set to the AppImage's directory too.
extra=()
if [ -n "$SDL3" ]; then
    cp -L "$SDL3" "$APPDIR/"
    extra+=("$APPDIR/$(basename "$SDL3")")
fi
wanted() { [[ "$1" =~ ^(libxcb-.+|libxkbcommon-x11)\.so\.[0-9]+$ ]]; }
queue=("$APPDIR/libQt6XcbQpa.so.6" "$APPDIR"/platforms/libqxcb.so "$APPDIR"/xcbglintegrations/*.so)
while [ ${#queue[@]} -gt 0 ]; do
    f=${queue[0]}; queue=("${queue[@]:1}")
    while read -r lib path; do
        wanted "$lib" || continue
        [ -e "$APPDIR/$lib" ] && continue
        [ -n "$path" ] && [ -f "$path" ] || { echo "::error::$lib (needed by $f) not found on this machine"; exit 1; }
        cp -L "$path" "$APPDIR/$lib"
        extra+=("$APPDIR/$lib"); queue+=("$APPDIR/$lib")
    done < <(ldd "$f" | awk '$2 == "=>" {print $1, $3}')
done
for f in "${extra[@]}"; do
    patchelf --set-rpath '$ORIGIN' "$f"
    echo "Bundled $(basename "$f")"
done

# Checks of what the package must contain.
fail=0
need() { [ -e "$APPDIR/$1" ] || { echo "::error::AppImage lacks $1"; fail=1; }; }
for f in "$NAME" AppRun .DirIcon qt.conf vesc_tool.desktop original_v.svg \
         libicuuc.so.73 libxcb-cursor.so.0 \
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
    need "$f"
done
[ -n "$SDL3" ] && need "$(basename "$SDL3")"
drivers=$(cd "$APPDIR/sqldrivers" && ls | xargs)
[ "$drivers" = libqsqlite.so ] || { echo "::error::SQL drivers: $drivers (expected libqsqlite.so only)"; fail=1; }
# Every library a deployed file needs must be in the AppImage or come from the
# system (glibc, X11, GL, ...): nothing may point at the build machine.
rp=$(patchelf --print-rpath "$APPDIR/$NAME")
[ "$rp" = '$ORIGIN' ] || { echo "::error::run path of $NAME is '$rp', expected \$ORIGIN"; fail=1; }
[ $fail = 0 ] || exit 1

ARCH=x86_64 APPIMAGE_EXTRACT_AND_RUN=1 "$SRC/build_appimage/appimagetool-x86_64.AppImage" "$APPDIR" "$OUT"
echo "AppImage: $OUT"
