#!/bin/bash
# Local macOS build of "VESC Tool.app" with CMake, done the way the macOS
# release workflow (mac-qt6.yml on the ci branch) does it: universal by
# default, with SDL3 built from source into its own prefix.
#
#   QT_PREFIX    Qt install (its macos directory); defaults to CMAKE_PREFIX_PATH
#   ARCHS        "x86_64;arm64" (default, universal like vesc_tool.pro),
#                "x86_64" or "arm64"
#   SDL3_PREFIX  SDL3 install to use. Default: build/sdl3-<version>-universal,
#                built here from source the first time, with the same version
#                and options as the release workflow. SDL3 is universal for
#                every ARCHS, like the Qt frameworks, which are universal too.
#   BUILD_DIR    build directory, default build/macos
set -e

SDL3_VER=3.2.10

QT_PREFIX="${QT_PREFIX:-$CMAKE_PREFIX_PATH}"
if [ ! -f "$QT_PREFIX/lib/cmake/Qt6/Qt6ConfigExtras.cmake" ]; then
    echo "Set QT_PREFIX or CMAKE_PREFIX_PATH to the Qt install (its macos directory)"
    exit 1
fi
ARCHS="${ARCHS:-x86_64;arm64}"
BUILD_DIR="${BUILD_DIR:-build/macos}"

# The architecture set by name: universal for x86_64 and arm64 together.
case "$(echo "$ARCHS" | tr ';' '\n' | sort -u | xargs)" in
    "arm64 x86_64") ARCH_NAME=universal ;;
    x86_64|arm64)   ARCH_NAME="$ARCHS" ;;
    *) echo "Unsupported ARCHS \"$ARCHS\": use x86_64;arm64 (universal), x86_64 or arm64"
       exit 1 ;;
esac

# Qt's minimum macOS; SDL3 and the app are built for it.
MACOS_MIN=$(sed -n 's/.*set(QT_SUPPORTED_MIN_MACOS_VERSION "\([0-9.]*\)").*/\1/p' \
    "$QT_PREFIX/lib/cmake/Qt6/Qt6ConfigExtras.cmake")
if [ -z "$MACOS_MIN" ]; then
    echo "Cannot read Qt's minimum macOS from $QT_PREFIX"
    exit 1
fi

GENERATOR=()
if command -v ninja >/dev/null; then
    GENERATOR=(-G Ninja)
fi

if [ -z "$SDL3_PREFIX" ]; then
    SDL3_PREFIX="$PWD/build/sdl3-$SDL3_VER-universal"
    if [ ! -f "$SDL3_PREFIX/lib/libSDL3.0.dylib" ]; then
        echo "Building SDL3 $SDL3_VER (universal, macOS $MACOS_MIN) into $SDL3_PREFIX"
        SDL3_SRC="build/sdl3-src"
        mkdir -p "$SDL3_SRC"
        if [ ! -d "$SDL3_SRC/SDL3-$SDL3_VER" ]; then
            curl -fLs -o "$SDL3_SRC/SDL3-$SDL3_VER.tar.gz" \
                "https://github.com/libsdl-org/SDL/releases/download/release-$SDL3_VER/SDL3-$SDL3_VER.tar.gz"
            tar -xzf "$SDL3_SRC/SDL3-$SDL3_VER.tar.gz" -C "$SDL3_SRC"
        fi
        rm -rf "$SDL3_PREFIX-build"
        cmake -S "$SDL3_SRC/SDL3-$SDL3_VER" -B "$SDL3_PREFIX-build" "${GENERATOR[@]}" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX="$SDL3_PREFIX" \
            -DCMAKE_INSTALL_LIBDIR=lib \
            -DCMAKE_OSX_ARCHITECTURES="x86_64;arm64" \
            -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN"
        cmake --build "$SDL3_PREFIX-build" --parallel
        cmake --install "$SDL3_PREFIX-build"
        rm -rf "$SDL3_PREFIX-build"
    fi
fi
if [ ! -f "$SDL3_PREFIX/lib/libSDL3.0.dylib" ]; then
    echo "No libSDL3.0.dylib in $SDL3_PREFIX/lib"
    exit 1
fi

cmake -S . -B "$BUILD_DIR" "${GENERATOR[@]}" \
    -DCMAKE_PREFIX_PATH="$QT_PREFIX;$SDL3_PREFIX" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="$ARCHS"
cmake --build "$BUILD_DIR" --parallel

# Bundle the SDL3 dylib, point the binary at the copy and drop the rpath to
# SDL3's directory, so the app does not depend on this machine's SDL3.
APP="$BUILD_DIR/VESC Tool.app"
BIN="$APP/Contents/MacOS/VESC Tool"
mkdir -p "$APP/Contents/Frameworks"
cp -L "$SDL3_PREFIX/lib/libSDL3.0.dylib" "$APP/Contents/Frameworks/libSDL3.0.dylib"
OLD_REF=$(otool -L "$BIN" | awk '/libSDL3/{print $1; exit}')
if [ -n "$OLD_REF" ]; then
    install_name_tool -change "$OLD_REF" "@executable_path/../Frameworks/libSDL3.0.dylib" "$BIN"
fi
if otool -l "$BIN" | grep -q "path $SDL3_PREFIX/lib "; then
    install_name_tool -delete_rpath "$SDL3_PREFIX/lib" "$BIN"
fi

echo "Built: $APP ($ARCH_NAME: $(lipo -archs "$BIN"), SDL3 $(lipo -archs "$APP/Contents/Frameworks/libSDL3.0.dylib") from $SDL3_PREFIX)"
