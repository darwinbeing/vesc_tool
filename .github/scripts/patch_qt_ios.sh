#!/usr/bin/env bash
# Apply upstream's Qt patches for the iOS platform plugin (vesc_tool's
# ios/qt/*.patch) to an installed Qt for iOS by rebuilding only the patched
# source file. Upstream builds its iOS app with a patched Qt plugin
# ("rebuild the Qt iOS plugin before linking VESC Tool"); the Qt from
# aqtinstall is unpatched.
#
# Only qiosscreen.mm is rebuilt (0002-ios-promotion.patch: high refresh rates
# on ProMotion displays when Info.plist sets CADisableMinimumFrameDurationOnPhone;
# 0001-ios-touch-timestamps.patch is already part of Qt 6.12.0 and is skipped
# when it no longer applies). The file is compiled from the qtbase sources of
# the installed Qt version with the flags of Qt's own build (C++17, no ARC,
# hidden symbols, stack protector, pattern-initialized locals, libc++
# hardening), for each architecture of libqios.a, and its object replaces
# qiosscreen.mm.o in libqios.a and libqios_debug.a. The new object has to
# define the same (strong) symbols as the old one, or nothing is changed.
#
# Usage: patch_qt_ios.sh <Qt iOS dir> <Qt host dir> <patch>...
# Run again on a patched Qt it does nothing.
set -euo pipefail

QT=$(cd "$1" && pwd)
HOST=$(cd "$2" && pwd)
shift 2
PATCHES=()
for p in "$@"; do PATCHES+=("$(cd "$(dirname "$p")" && pwd)/$(basename "$p")"); done
MARKER=CADisableMinimumFrameDurationOnPhone
# grep -c reads all of its input: with pipefail, grep -q could stop early and
# make strings fail with SIGPIPE on a big file.
has_marker() { strings -a "$1" | grep -c "$MARKER" > /dev/null; }

LIBS=()
for l in "$QT"/plugins/platforms/libqios.a "$QT"/plugins/platforms/libqios_debug.a; do
    [ -f "$l" ] && LIBS+=("$l")
done
[ ${#LIBS[@]} -gt 0 ] || { echo "::error::no libqios.a under $QT/plugins/platforms"; exit 1; }
TODO=()
for l in "${LIBS[@]}"; do
    if has_marker "$l"; then
        echo "$(basename "$l") is patched already"
    else
        TODO+=("$l")
    fi
done
[ ${#TODO[@]} -gt 0 ] || exit 0

VER=$(sed -n 's/^set(PACKAGE_VERSION "\([0-9.]*\)").*/\1/p' "$QT/lib/cmake/Qt6Core/Qt6CoreConfigVersionImpl.cmake")
[ -n "$VER" ] || { echo "::error::cannot read the Qt version of $QT"; exit 1; }
echo "Qt for iOS $VER"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# The plugin's sources at the installed version.
git -c advice.detachedHead=false clone -q --depth 1 --filter=blob:none --sparse --branch "v$VER" https://github.com/qt/qtbase.git "$WORK/qtbase"
git -C "$WORK/qtbase" sparse-checkout set src/plugins/platforms/ios
SRC="$WORK/qtbase/src/plugins/platforms/ios"
for p in "${PATCHES[@]}"; do
    if git -C "$WORK/qtbase" apply --check "$p" 2>/dev/null; then
        git -C "$WORK/qtbase" apply "$p"
        echo "Applied $(basename "$p")"
    elif git -C "$WORK/qtbase" apply --check --reverse "$p" 2>/dev/null; then
        echo "Skipped $(basename "$p"): already part of Qt $VER"
    else
        echo "::error::$(basename "$p") does not apply to Qt $VER"; exit 1
    fi
done
CHANGED=$(git -C "$WORK/qtbase" diff --name-only)
[ "$CHANGED" = src/plugins/platforms/ios/qiosscreen.mm ] || {
    echo "::error::the patches change '$CHANGED'; this script rebuilds qiosscreen.mm only"; exit 1; }

# Qt for iOS ships its modules as static frameworks.
INC=(-I"$SRC" -F"$QT/lib" -I"$QT/mkspecs/macx-ios-clang")
for m in QtCore QtGui; do
    h="$QT/lib/$m.framework/Headers"
    INC+=(-I"$h" -I"$h/$VER" -I"$h/$VER/$m")
done
DEFS=(-DQT_NO_DEBUG -DQT_PLUGIN -DQT_STATICPLUGIN -DQT_CORE_LIB -DQT_GUI_LIB
      -DQT_USE_QSTRINGBUILDER -DQT_NO_JAVA_STYLE_ITERATORS -DQT_NO_NARROWING_CONVERSIONS_IN_CONNECT)
"$HOST/libexec/moc" "${DEFS[@]}" "${INC[@]}" "$SRC/qiosscreen.h" -o "$SRC/moc_qiosscreen.cpp"

MIN=$(sed -n 's/^QMAKE_IOS_DEPLOYMENT_TARGET = *//p' "$QT/mkspecs/qconfig.pri")
FLAGS=(-x objective-c++ -std=c++17 -stdlib=libc++ -O2 -fno-objc-arc -fno-exceptions
       -fvisibility=hidden -fvisibility-inlines-hidden -fstack-protector-strong
       -ftrivial-auto-var-init=pattern -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_FAST
       -Wno-deprecated-declarations)

# The strong symbols an object defines; weak ones (inline functions, emitted
# at -O0, with the libc++ version of the SDK in their names) are merged by the
# linker anyway.
defined_symbols() { nm -gUm "$1" | grep -v ' weak ' | awk '{print $NF}' | sort; }

for lib in "${TODO[@]}"; do
    out="$WORK/$(basename "$lib")"
    thin=()
    for arch in $(lipo -archs "$lib"); do
        d="$WORK/$(basename "$lib" .a)-$arch"
        mkdir -p "$d"
        lipo -thin "$arch" "$lib" -output "$d/lib.a"
        (cd "$d" && ar -x lib.a qiosscreen.mm.o && mv qiosscreen.mm.o old.o)
        # iOS device (platform 2) or simulator (7), as Qt built that slice.
        platform=$(otool -l "$d/old.o" | awk '/LC_BUILD_VERSION/{f=1} f && /platform/{print $2; exit}')
        case "$platform" in
            2) sdk=iphoneos; target="$arch-apple-ios$MIN" ;;
            7) sdk=iphonesimulator; target="$arch-apple-ios$MIN-simulator" ;;
            *) echo "::error::unknown platform $platform in $lib ($arch)"; exit 1 ;;
        esac
        debug=()
        [[ "$lib" == *_debug.a ]] && debug=(-O0 -g -UQT_NO_DEBUG)
        clang++ -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
            "${FLAGS[@]}" ${debug[@]+"${debug[@]}"} "${DEFS[@]}" "${INC[@]}" \
            -c "$SRC/qiosscreen.mm" -o "$d/qiosscreen.mm.o"
        if ! diff <(defined_symbols "$d/old.o") <(defined_symbols "$d/qiosscreen.mm.o"); then
            echo "::error::the rebuilt qiosscreen.mm.o ($arch, $(basename "$lib")) defines other symbols than Qt's"; exit 1
        fi
        has_marker "$d/qiosscreen.mm.o" || { echo "::error::patch missing in the rebuilt object"; exit 1; }
        (cd "$d" && ar -r lib.a qiosscreen.mm.o 2>/dev/null && ranlib lib.a)
        thin+=("$d/lib.a")
        echo "Rebuilt qiosscreen.mm.o for $arch ($sdk) in $(basename "$lib")"
    done
    lipo -create "${thin[@]}" -output "$out"
    cp "$out" "$lib"
done
echo "libqios patched"
