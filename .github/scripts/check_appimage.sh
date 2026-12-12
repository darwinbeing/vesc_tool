#!/usr/bin/env bash
# Run-time check of the AppImage: the app has to start without a display
# (offscreen platform plugin) and find the map service of the log viewer
# (geoservices plugins) and the SQLite driver of QtQuick.LocalStorage.
# Usage: check_appimage.sh <AppImage>
set -euo pipefail

IMG=$(realpath "$1")
SCRIPTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WORK=$(mktemp -d)
pid=""
trap '[ -n "$pid" ] && kill "$pid" 2>/dev/null; rm -rf "$WORK"' EXIT

cd "$WORK"
"$IMG" --appimage-extract > /dev/null
mkdir -p "$WORK/home"
# Without the variables that point at the build machine's Qt (install-qt-action
# sets them), so that the app can only use what the AppImage contains.
env -u LD_LIBRARY_PATH -u QT_PLUGIN_PATH -u QML2_IMPORT_PATH -u QML_IMPORT_PATH \
    -u QT_QPA_PLATFORM_PLUGIN_PATH QT_QPA_PLATFORM=offscreen HOME="$WORK/home" \
    squashfs-root/AppRun --loadQml "$SCRIPTS/appimage_probe.qml" > probe.log 2>&1 &
pid=$!
for _ in $(seq 1 90); do
    grep -q 'PROBE done' probe.log && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
done
kill "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
pid=""

grep PROBE probe.log || true
ok=1
grep -q 'PROBE geoservices=.*osm' probe.log || { echo "::error::the map service (osm) is not available"; ok=0; }
grep -q 'PROBE localstorage=ok' probe.log || { echo "::error::QtQuick.LocalStorage does not work"; ok=0; }
if [ $ok = 0 ]; then
    cat probe.log
    exit 1
fi
echo "AppImage run-time check passed"
