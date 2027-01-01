cmake_minimum_required(VERSION 3.21)

# --- Version (mirrors vesc_tool.pro) ---
set(VT_VERSION 8.00)
set(VT_INTRO_VERSION 1)
set(VT_CONFIG_VERSION 4)
set(VT_IS_TEST_VERSION 1)
execute_process(
    COMMAND git rev-parse --short=8 HEAD
    WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
    OUTPUT_VARIABLE VT_GIT_COMMIT
    OUTPUT_STRIP_TRAILING_WHITESPACE)

project(vesc_tool VERSION 8.0 LANGUAGES C CXX)

# Qt 6 requires C++17; qmake builds vesc_tool.pro (CONFIG += c++11) with
# gnu++17 as well.
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTOUIC ON)
set(CMAKE_INCLUDE_CURRENT_DIR ON)

# Resource files are registered with vt_add_qrc() and compiled by
# vt_compile_resources() (big resources and qmlcachegen), not by AUTORCC.
include(cmake/VescToolResources.cmake)
include(cmake/VescToolAndroidOpenSSL.cmake)

# Windows needs clang-cl: upstream builds Windows with clang, and the C code
# (LispBM, esp32 flasher) uses GNU extensions such as __attribute__((packed))
# that cl.exe cannot compile.
if(CMAKE_C_COMPILER_ID STREQUAL "MSVC")
    message(FATAL_ERROR
        "cl.exe cannot compile VESC Tool's C code. Configure with clang-cl, "
        "e.g. cmake --preset windows-release, or -DCMAKE_C_COMPILER=clang-cl "
        "-DCMAKE_CXX_COMPILER=clang-cl (Visual Studio component \"C++ Clang "
        "tools for Windows\", or LLVM).")
endif()

# This build otherwise follows upstream's vesc_tool.pro. Deliberate
# differences, kept on purpose:
#   - CAN bus (HAS_CANBUS, Qt SerialBus) on all platforms. Upstream leaves it
#     off because adding serialbus broke the serial port on its static builds;
#     these builds are dynamic. Disable with -DVT_ENABLE_CANBUS=OFF.
#   - Serial port (HAS_SERIALPORT) on Android too; upstream: desktop only.
#   - Gamepad control (HAS_GAMEPAD) on desktop through SDL3. Upstream dropped
#     it with Qt 6, which no longer has QtGamepad.
#   - AndroidManifest.xml: extract_android_style "minimal" instead of
#     upstream's "full", replaced in the generated manifest (the template,
#     android/AndroidManifest.xml.in, stays upstream's). With Qt 6.12, "full"
#     makes the app crash on its first start: Qt's loader extracts the style
#     before it loads the native libraries, and the "full" extraction calls
#     into the platform plugin (UnsatisfiedLinkError in
#     ExtractStyle.extractNativeChunkInfo20).
#     "minimal" is what the manifest itself recommends for Qt Quick Controls 2.
#   - NDEBUG in release builds (CMake's Release default), so assert() is
#     compiled out, as usual for release builds. Upstream's qmake defines it on
#     Windows only (in its cross-build mkspec), so on Android, Linux and macOS
#     a failing assert() in the bundled C code (LispBM, esp32 flasher,
#     heatshrink) aborts upstream's builds.
#   - Android: the compiler and linker flags that the NDK's CMake toolchain
#     adds and qmake's android-clang mkspec does not: -D_FORTIFY_SOURCE=2
#     (checked libc calls), -ffunction-sections -fdata-sections with
#     -Wl,--gc-sections (unused code is dropped, the .qtversion tag too),
#     -Wl,--no-rosegment (for stack unwinding below API 30), -funwind-tables
#     and -g (the libraries in the APK are stripped). Target, CPU features,
#     -O level, -fPIC and -fstack-protector-strong are the same as upstream's.
#   - Android: versionCode 222 (VT_ANDROID_VERSION_ARM64) for the APK with
#     both ABIs, as vesc_tool.pro intends. Upstream's recipe runs qmake for
#     armeabi-v7a last, which rewrites the manifest, so its APK has 221.
#   - Windows: the defaults of CMake's clang-cl build that the mkspec in
#     upstream's build_win64.sh (clang in GNU mode) does not have: /GS (stack
#     protector), /Gy (function sections), /EHsc and Qt's
#     _ENABLE_EXTENDED_ALIGNED_STORAGE. -O level, exceptions, RTTI, the CRT
#     (/MD) and NDEBUG are the same as upstream's.
option(VT_ENABLE_CANBUS "Enable CAN bus support (Qt SerialBus). May conflict with static builds." ON)

# --- Qt 6 ---
# Linux: link libGL.so.1, as upstream's qmake build does (-lGL). Where the GLVND
# development files are installed, as on GitHub's runners, CMake's default
# makes Qt's OpenGL dependency libOpenGL.so.0 + libGLX.so.0 instead, and
# libOpenGL.so.0 (Debian/Ubuntu package libopengl0) is missing on many
# systems, so the app would not start there.
if(UNIX AND NOT APPLE AND NOT ANDROID)
    set(OpenGL_GL_PREFERENCE LEGACY)
endif()

# 6.12 is what upstream targets and what is tested; the mobile UI needs at least
# 6.11 (mobile/DoubleSpinBox.qml wraps the QtQuick.Controls DoubleSpinBox).
set(VT_QT_MIN_VERSION 6.12)
find_package(Qt6 ${VT_QT_MIN_VERSION} REQUIRED COMPONENTS
    Core Gui Widgets Network Qml Quick QuickControls2 QuickWidgets Svg
    Bluetooth Positioning Core5Compat OpenGL OpenGLWidgets
    # Private module targets have their own packages since Qt 6.10.
    GuiPrivate CorePrivate)

# macOS: build for Qt's own minimum macOS. Without a deployment target the
# compiler targets the build machine's macOS, so an app built on a macOS 26
# runner only starts on macOS 26 (LaunchServices error -10825). qt-cmake's
# toolchain sets this, a plain cmake build does not. An explicit
# -DCMAKE_OSX_DEPLOYMENT_TARGET or MACOSX_DEPLOYMENT_TARGET still wins.
if(APPLE AND NOT IOS AND NOT CMAKE_OSX_DEPLOYMENT_TARGET)
    set(CMAKE_OSX_DEPLOYMENT_TARGET "${QT_SUPPORTED_MIN_MACOS_VERSION}")
endif()
if(APPLE AND NOT IOS)
    message(STATUS "macOS deployment target: ${CMAKE_OSX_DEPLOYMENT_TARGET}")
endif()

# macOS: universal (x86_64 + arm64) by default, like vesc_tool.pro
# (macx: QMAKE_APPLE_DEVICE_ARCHS = x86_64 arm64). An explicit
# -DCMAKE_OSX_ARCHITECTURES (or the environment variable) still wins.
if(APPLE AND NOT IOS AND NOT CMAKE_OSX_ARCHITECTURES)
    set(CMAKE_OSX_ARCHITECTURES x86_64 arm64)
endif()
if(APPLE AND NOT IOS)
    message(STATUS "macOS architectures: ${CMAKE_OSX_ARCHITECTURES}")
endif()

# PrintSupport: desktop and Android (matches vesc_tool.pro !ios). Not on iOS.
if(NOT IOS)
    find_package(Qt6 REQUIRED COMPONENTS PrintSupport)
endif()

# SerialPort: wherever Qt ships the module — desktop and Android (upstream:
# desktop only). Qt provides no qtserialport for iOS.
if(NOT IOS)
    find_package(Qt6 REQUIRED COMPONENTS SerialPort)
endif()

# Gamepad support via SDL3 — desktop only, like the Qt 5 QtGamepad version.
if(NOT ANDROID AND NOT IOS)
    find_package(SDL3 CONFIG REQUIRED)
endif()

# On macOS SDL3 must contain every architecture of the build. A single-arch
# SDL3, such as Homebrew's, cannot link the universal default; say so here
# instead of failing at the link.
if(APPLE AND NOT IOS AND TARGET SDL3::SDL3-shared)
    get_target_property(VT_SDL3_LIB SDL3::SDL3-shared LOCATION)
    execute_process(COMMAND lipo -archs "${VT_SDL3_LIB}"
        OUTPUT_VARIABLE VT_SDL3_ARCHS OUTPUT_STRIP_TRAILING_WHITESPACE)
    separate_arguments(VT_SDL3_ARCHS)
    foreach(arch IN LISTS CMAKE_OSX_ARCHITECTURES)
        if(NOT arch IN_LIST VT_SDL3_ARCHS)
            message(FATAL_ERROR
                "SDL3 (${VT_SDL3_LIB}) has no ${arch} code, it is built for "
                "${VT_SDL3_ARCHS}; this build is for ${CMAKE_OSX_ARCHITECTURES}. "
                "Use a universal SDL3 (build it with -DCMAKE_OSX_ARCHITECTURES="
                "\"x86_64;arm64\"), or build only for this Mac: "
                "-DCMAKE_OSX_ARCHITECTURES=${CMAKE_HOST_SYSTEM_PROCESSOR}")
        endif()
    endforeach()
endif()

# CAN bus via Qt SerialBus — all platforms (upstream: off, see the top).
if(VT_ENABLE_CANBUS)
    find_package(Qt6 REQUIRED COMPONENTS SerialBus)
endif()

# --- Executable: root-level sources only for now; subdirs add the rest ---
qt_add_executable(vesc_tool
    main.cpp
    bleuartdummy.cpp
    codeloader.cpp
    lispbytecode.cpp
    lispbytecode.h
    ctolisp.cpp
    ctolisp.h
    mainwindow.cpp
    boardsetupwindow.cpp
    packet.cpp
    pollmanager.cpp
    preferences.cpp
    tcphub.cpp
    udpserversimple.cpp
    vbytearray.cpp
    commands.cpp
    configparams.cpp
    configparam.cpp
    vescinterface.cpp
    parametereditor.cpp
    digitalfiltering.cpp
    setupwizardmotor.cpp
    startupwizard.cpp
    devicefiles.cpp
    devicefiles.h
    docarchive.cpp
    docarchive.h
    fwarchive.cpp
    fwarchive.h
    urls.h
    utility.cpp
    tcpserversimple.cpp
    hexfile.cpp
    bleuart.cpp
    datatypes.cpp
    datatypes.h
    dbcfile.cpp
    dbcfile.h
    virtualvesc.cpp
    virtualvesc.h
    virtualvesclisp.cpp
    virtualvescdash.cpp
    virtualdisplay.cpp
    virtualdisplay.h
    virtualplant.cpp
    virtualplant.h
    phoneimu.cpp
    phoneimu.h
    mainwindow.ui
    boardsetupwindow.ui
    parametereditor.ui
    preferences.ui
)

# --- Build-feature macros (desktop; mirrors vesc_tool.pro DEFINES) ---
target_compile_definitions(vesc_tool PRIVATE
    VT_VERSION=${VT_VERSION}
    VT_INTRO_VERSION=${VT_INTRO_VERSION}
    VT_CONFIG_VERSION=${VT_CONFIG_VERSION}
    VT_IS_TEST_VERSION=${VT_IS_TEST_VERSION}
    VT_GIT_COMMIT=${VT_GIT_COMMIT}
    HAS_BLUETOOTH
)

# Edition: icon, logo and About text (vesc_tool.pro: CONFIG += build_original,
# build_platinum, ..., build_free; neutral when none is given).
set(VT_EDITIONS neutral original platinum gold silver bronze free)
list(JOIN VT_EDITIONS ", " VT_EDITIONS_TEXT)
set(VT_EDITION neutral CACHE STRING "VESC Tool edition: ${VT_EDITIONS_TEXT}")
set_property(CACHE VT_EDITION PROPERTY STRINGS ${VT_EDITIONS})
if(NOT VT_EDITION IN_LIST VT_EDITIONS)
    message(FATAL_ERROR "VT_EDITION must be one of: ${VT_EDITIONS_TEXT}")
endif()
string(TOUPPER "${VT_EDITION}" VT_EDITION_UPPER)
target_compile_definitions(vesc_tool PRIVATE VER_${VT_EDITION_UPPER})
message(STATUS "VESC Tool edition: ${VT_EDITION}")

# Serial port: enabled wherever Qt ships qtserialport — desktop and Android.
# Not available on iOS.
if(NOT IOS)
    target_compile_definitions(vesc_tool PRIVATE HAS_SERIALPORT)
endif()

# CAN bus support — all platforms (upstream: off, see the top).
if(VT_ENABLE_CANBUS)
    target_compile_definitions(vesc_tool PRIVATE HAS_CANBUS)
endif()

# Gamepad support is desktop-only.
if(NOT ANDROID AND NOT IOS)
    target_compile_definitions(vesc_tool PRIVATE HAS_GAMEPAD)
endif()

# Positioning: all platforms, Windows included (matches vesc_tool.pro).
target_compile_definitions(vesc_tool PRIVATE HAS_POS)

if(WIN32)
    target_compile_definitions(vesc_tool PRIVATE _USE_MATH_DEFINES)
    # Qt's CMake embeds an application manifest (Windows 10/11, long paths,
    # asInvoker); without this its identity would be the placeholder
    # com.yourcompany.vesc_tool. Same id as the iOS bundle.
    set_target_properties(vesc_tool PROPERTIES
        WIN32_EXECUTABLE ON
        QT_WINDOWS_APP_PROJECT_IDENTIFIER com.vesc-project.vesc-tool)

    # Touchpad paging on Windows (matches vesc_tool.pro win32).
    target_sources(vesc_tool PRIVATE wintouchpad.cpp wintouchpad.h)
    target_link_libraries(vesc_tool PRIVATE ole32 user32)

    # Executable icon and version info (Properties -> Details), the CMake
    # equivalent of qmake's RC_ICONS/VERSION/QMAKE_TARGET_* in vesc_tool.pro.
    set(VT_WIN_RC "${CMAKE_CURRENT_BINARY_DIR}/vesc_tool_win.rc")
    string(REPLACE "." "," VT_WIN_FILEVERSION "${VT_VERSION},0,0")
    file(WRITE "${VT_WIN_RC}"
"#include <windows.h>
IDI_ICON1 ICON \"${CMAKE_CURRENT_SOURCE_DIR}/res/vesc.ico\"
VS_VERSION_INFO VERSIONINFO
FILEVERSION ${VT_WIN_FILEVERSION}
PRODUCTVERSION ${VT_WIN_FILEVERSION}
BEGIN
  BLOCK \"StringFileInfo\"
  BEGIN
    BLOCK \"040904b0\"
    BEGIN
      VALUE \"FileDescription\", \"VESC Tool\\0\"
      VALUE \"FileVersion\", \"${VT_VERSION}\\0\"
      VALUE \"LegalCopyright\", \"Copyright (C) 2016 - 2026 Benjamin Vedder\\0\"
      VALUE \"ProductName\", \"VESC Tool\\0\"
      VALUE \"ProductVersion\", \"${VT_VERSION}\\0\"
    END
  END
  BLOCK \"VarFileInfo\"
  BEGIN
    VALUE \"Translation\", 0x409, 1200
  END
END
")
    target_sources(vesc_tool PRIVATE "${VT_WIN_RC}")
endif()

# LispBM runs the Lisp code on the devices of the Virtual VESC. Off by default
# on iOS (matches vesc_tool.pro: ios: CONFIG += no_lispbm).
if(IOS)
    set(VT_LISPBM_DEFAULT OFF)
else()
    set(VT_LISPBM_DEFAULT ON)
endif()
option(VT_ENABLE_LISPBM "Run LispBM on the devices of the Virtual VESC" ${VT_LISPBM_DEFAULT})
if(VT_ENABLE_LISPBM)
    target_compile_definitions(vesc_tool PRIVATE HAS_LISPBM)
    set(VT_LBM ${CMAKE_CURRENT_SOURCE_DIR}/lispBM/lispBM)
    target_sources(vesc_tool PRIVATE
        lispBM/vl_node0.c
        lispBM/vl_node1.c
        lispBM/vl_node2.c
        lispBM/vl_node3.c
        lispBM/vl_node4.c
        lispBM/vl_node5.c
        lispBM/vl_api.h
        ${VT_LBM}/platform/qt5/src/platform_mutex.cpp)
    # The LispBM include paths are for C only so that its headers do not shadow
    # others, except the platform headers that platform_mutex.cpp needs
    # (matches lispBM/lispbm.pri).
    target_include_directories(vesc_tool PRIVATE
        $<$<COMPILE_LANGUAGE:C>:${VT_LBM}/include>
        $<$<COMPILE_LANGUAGE:C>:${VT_LBM}/include/extensions>
        $<$<COMPILE_LANGUAGE:C>:${VT_LBM}/src/extensions>
        $<$<COMPILE_LANGUAGE:C>:${VT_LBM}/utils>
        $<$<COMPILE_LANGUAGE:C>:${VT_LBM}/repl>
        ${VT_LBM}/platform/qt5/include)
endif()

# The LispBM bytecode compiler that lispbytecode.cpp uses to compile the code
# on upload, built also without the Virtual VESC (matches lispBM/lbmc.pri,
# which vesc_tool.pro includes outside its lispbm block).
set(VT_LBMC ${CMAKE_CURRENT_SOURCE_DIR}/lispBM/lispBM/utils/lbmc)
set(VT_LBMC_SOURCES
    ${VT_LBMC}/lbmc.c
    ${VT_LBMC}/lbmc_builtins.c
    ${VT_LBMC}/lbmc_number.c
    ${VT_LBMC}/lbmc_disasm.c
    ${VT_LBMC}/lbmc_peephole.c
    ${VT_LBMC}/lbmc_rules.c)
target_sources(vesc_tool PRIVATE ${VT_LBMC_SOURCES})
# The include path is for these C files only (lbmc.pri: QMAKE_CFLAGS). It is set
# per source file, not with $<COMPILE_LANGUAGE:C>: the Xcode generator (iOS)
# cannot apply include directories per language and drops them.
set_source_files_properties(${VT_LBMC_SOURCES} PROPERTIES
    INCLUDE_DIRECTORIES ${CMAKE_CURRENT_SOURCE_DIR}/lispBM/lispBM/include)

if(ANDROID)
    # Mobile QML GUI. PrintSupport is available on Android (matches vesc_tool.pro
    # !ios), so QT_NO_PRINTER is NOT defined here — mapwidget.cpp's QPrinter code
    # (guarded by #ifndef QT_NO_PRINTER) stays compiled. Only iOS defines QT_NO_PRINTER.
    target_compile_definitions(vesc_tool PRIVATE USE_MOBILE)

    # Align segments to 16KB pages so the .so loads on Android 15+ / 16KB-page
    # devices (Google Play requirement). Matches vesc_tool.pro's android: QMAKE_LFLAGS.
    target_link_options(vesc_tool PRIVATE
        -Wl,-z,max-page-size=16384
        -Wl,-z,common-page-size=16384)

    # DT_SONAME lib<target>_<abi>.so, as qmake links the library. Qt's CMake
    # builds it as a MODULE, which gets none.
    target_link_options(vesc_tool PRIVATE "LINKER:-soname,$<TARGET_FILE_NAME:vesc_tool>")

    # A multi-ABI build configures this project once more for each extra ABI
    # and passes on only Qt's own settings; pass on the build options too.
    list(APPEND QT_ANDROID_MULTI_ABI_FORWARD_VARS
        VT_EDITION VT_ENABLE_CANBUS VT_ENABLE_LISPBM VT_QML_CACHEGEN)

    # Version code per ABI, as in vesc_tool.pro. A multi-ABI APK
    # (-DQT_ANDROID_ABIS="arm64-v8a;armeabi-v7a") takes the code of the
    # primary ABI, the one of the Qt kit it is configured with.
    set(VT_ANDROID_VERSION_ARMV7 221)
    set(VT_ANDROID_VERSION_ARM64 222)
    if(ANDROID_ABI STREQUAL "armeabi-v7a")
        set(VT_ANDROID_VERSION ${VT_ANDROID_VERSION_ARMV7})
    else()
        set(VT_ANDROID_VERSION ${VT_ANDROID_VERSION_ARM64})
    endif()

    # Generate AndroidManifest.xml from upstream's template, which is written
    # for qmake's QMAKE_SUBSTITUTES: $$VT_VERSION and $${VT_ANDROID_VERSION}
    # are replaced, and qmake's quoting '"..."' leaves "...". The result is
    # byte for byte what qmake generates, except for extract_android_style
    # (see the top of this file). %%...%% are androiddeployqt's placeholders.
    # The manifest goes into the source tree as qmake's does. The per-ABI
    # sub-builds of a multi-ABI build only compile the library, so they must
    # not overwrite it with their own version code.
    if(NOT QT_IS_ANDROID_MULTI_ABI_EXTERNAL_PROJECT)
        set(VT_MANIFEST_IN ${CMAKE_CURRENT_SOURCE_DIR}/android/AndroidManifest.xml.in)
        set(VT_MANIFEST ${CMAKE_CURRENT_SOURCE_DIR}/android/AndroidManifest.xml)
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${VT_MANIFEST_IN})
        file(READ ${VT_MANIFEST_IN} vt_manifest)
        foreach(var VT_ANDROID_VERSION VT_VERSION)
            string(REPLACE "$\${${var}}" "${${var}}" vt_manifest "${vt_manifest}")
            string(REPLACE "$$${var}" "${${var}}" vt_manifest "${vt_manifest}")
        endforeach()
        string(REPLACE "'\"" "\"" vt_manifest "${vt_manifest}")
        string(REPLACE "\"'" "\"" vt_manifest "${vt_manifest}")
        string(FIND "${vt_manifest}" "$$" vt_left)
        if(NOT vt_left EQUAL -1)
            string(SUBSTRING "${vt_manifest}" ${vt_left} 40 vt_var)
            message(FATAL_ERROR "android/AndroidManifest.xml.in uses a qmake variable "
                "that CMakeLists.txt does not provide: ${vt_var}")
        endif()
        # "minimal" instead of upstream's "full", which crashes the app on its
        # first start with Qt 6.12 (see the top of this file).
        set(vt_style_full "android:name=\"android.app.extract_android_style\" android:value=\"full\"")
        string(FIND "${vt_manifest}" "${vt_style_full}" vt_style)
        if(vt_style EQUAL -1)
            message(FATAL_ERROR "android/AndroidManifest.xml.in no longer sets "
                "extract_android_style to \"full\"; check the replacement here")
        endif()
        string(REPLACE "${vt_style_full}"
            "android:name=\"android.app.extract_android_style\" android:value=\"minimal\""
            vt_manifest "${vt_manifest}")
        set(vt_old "")
        if(EXISTS ${VT_MANIFEST})
            file(READ ${VT_MANIFEST} vt_old)
        endif()
        if(NOT vt_old STREQUAL vt_manifest)
            file(WRITE ${VT_MANIFEST} "${vt_manifest}")
        endif()
    endif()

    set_target_properties(vesc_tool PROPERTIES
        QT_ANDROID_PACKAGE_SOURCE_DIR ${CMAKE_CURRENT_SOURCE_DIR}/android
        QT_ANDROID_VERSION_NAME ${VT_VERSION}
        QT_ANDROID_VERSION_CODE ${VT_ANDROID_VERSION}
        QT_ANDROID_TARGET_SDK_VERSION 36
        QT_ANDROID_MIN_SDK_VERSION 28)

    # OpenSSL for the TLS backend, the same libraries as upstream's
    # update_android_openssl.sh gets. Disable with -DVT_ANDROID_OPENSSL=OFF.
    vt_android_openssl(vesc_tool)

    # Qt's CMake deploys only the plugins of modules the app links, while
    # qmake's androiddeployqt also deploys those of modules that only the QML
    # imports. Link the two that need plugins at run time: QtLocation (the
    # geoservices plugins: the "osm" map in mobile/LogAnalysis.qml) and Qt3D
    # (renderers, geometry loaders, scene parsers: mobile/Vesc3DView.qml).
    find_package(Qt6 REQUIRED COMPONENTS Location 3DRender)
    target_link_libraries(vesc_tool PRIVATE Qt6::Location Qt6::3DRender)

    # Of the linked modules Qt's CMake deploys only the default plugins, while
    # qmake's androiddeployqt deploys every plugin of their plugin types. Add
    # the two it leaves out: the minimal platform plugin and the certificate-
    # only TLS backend (Qt's fallback when OpenSSL does not load).
    qt_import_plugins(vesc_tool INCLUDE
        Qt6::QMinimalIntegrationPlugin Qt6::QTlsBackendCertOnlyPlugin)

    # Android platform to compile against. Empty: the newest one installed, as
    # androiddeployqt picks it; a build machine can have more than one, such as
    # an SDK extension platform (android-36-ext19), so builds that must match
    # name it (the release builds use android-36, like upstream's recipe).
    set(VT_ANDROID_COMPILE_SDK "" CACHE STRING
        "Android SDK platform to compile against, e.g. android-36 (empty: the newest installed)")
    if(VT_ANDROID_COMPILE_SDK)
        set_target_properties(vesc_tool PROPERTIES
            QT_ANDROID_COMPILE_SDK_VERSION ${VT_ANDROID_COMPILE_SDK})
    endif()

    # Ride session bridge to RideService.java (matches vesc_tool.pro android:).
    target_sources(vesc_tool PRIVATE android/ridebridge.cpp)
    # QtCore private API (qandroidextras_p.h) — vesc_tool.pro: android: QT += core-private
    target_link_libraries(vesc_tool PRIVATE Qt6::CorePrivate)
endif()

# systemcommandexecutor.h uses QProcess, which is unavailable on iOS.
# Matches the original vesc_tool.pro: unix: !ios: HEADERS += systemcommandexecutor.h
if(NOT IOS)
    target_sources(vesc_tool PRIVATE systemcommandexecutor.h)
endif()

# SDL3 Gamepad backend — desktop only.
if(NOT ANDROID AND NOT IOS)
    target_sources(vesc_tool PRIVATE gamepad.cpp gamepad.h)
endif()

if(IOS)
    # Objective-C++ source only compiled on iOS.
    target_sources(vesc_tool PRIVATE
        ios/src/setIosParameters.h
        ios/src/setIosParameters.mm
        ios/src/phoneImu.mm)
    target_link_libraries(vesc_tool PRIVATE "-framework CoreMotion")

    # Live Activity (ios/live_activity.pri): mobile/ridesession.cpp calls the
    # vesc_live_activity_* C functions implemented in Swift, and the
    # VESCRideActivity widget extension shows the activity.
    enable_language(Swift)
    target_sources(vesc_tool PRIVATE
        ios/LiveActivity/LiveActivityBridge.swift
        ios/LiveActivity/RideActivityAttributes.swift)
    set_target_properties(vesc_tool PROPERTIES
        XCODE_ATTRIBUTE_SWIFT_VERSION 5.0
        XCODE_ATTRIBUTE_CLANG_ENABLE_MODULES YES
        XCODE_ATTRIBUTE_ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES YES
        # With Swift as the linker language CMake adds the C++ implicit link
        # directories of the SDK it configured with (iphoneos, including
        # usr/lib/swift) to LIBRARY_SEARCH_PATHS, so an iphonesimulator build
        # finds the device Swift .tbd files first and fails to link. Xcode adds
        # the Swift runtime of the SDK being built itself.
        LINKER_LANGUAGE CXX)

    option(VT_IOS_LIVE_ACTIVITY_EXTENSION
        "Build the Live Activity widget extension and embed it into the app" ON)
    if(VT_IOS_LIVE_ACTIVITY_EXTENSION)
        # Builds the extension with xcodebuild and copies it into PlugIns/
        # before Xcode signs the app, like the QMAKE_POST_LINK step.
        add_custom_command(TARGET vesc_tool POST_BUILD
            COMMAND /bin/sh "${CMAKE_CURRENT_SOURCE_DIR}/ios/LiveActivity/build_extension.sh"
            COMMENT "Building and embedding the VESCRideActivity widget extension"
            VERBATIM)
    endif()

    # ios/Info.plist and the extension take the bundle id and versions from these
    # Xcode settings (vesc_tool.pro: QMAKE_TARGET_BUNDLE_PREFIX/QMAKE_BUNDLE and
    # MARKETING_VERSION/CURRENT_PROJECT_VERSION in ios/live_activity.pri).
    set_target_properties(vesc_tool PROPERTIES
        MACOSX_BUNDLE_GUI_IDENTIFIER com.vesc-project.vesc-tool
        XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER com.vesc-project.vesc-tool
        XCODE_ATTRIBUTE_MARKETING_VERSION ${VT_VERSION}
        XCODE_ATTRIBUTE_CURRENT_PROJECT_VERSION ${VT_VERSION})

    # Links the map plugin for the log viewer; static builds do not get it
    # from the QML import (matches vesc_tool.pro: ios: QT += location).
    find_package(Qt6 REQUIRED COMPONENTS Location)
    target_link_libraries(vesc_tool PRIVATE Qt6::Location)

    # The photo library support of the iOS file dialog, which qmake links into
    # every iOS app and Qt's CMake leaves out.
    qt_import_plugins(vesc_tool INCLUDE Qt6::QIosOptionalPlugin_NSPhotoLibraryPlugin)

    # -O2 as in upstream's qmake build. It has to be set here: with Swift in
    # the target, CMake's Xcode generator takes the optimization level from the
    # Swift flags ("-O") and gives the C, C++ and Objective-C code -O1. Symbols
    # are hidden by default, as in qmake's Xcode project.
    set_target_properties(vesc_tool PROPERTIES
        "XCODE_ATTRIBUTE_GCC_OPTIMIZATION_LEVEL[variant=Release]" 2
        "XCODE_ATTRIBUTE_GCC_OPTIMIZATION_LEVEL[variant=RelWithDebInfo]" 2
        XCODE_ATTRIBUTE_GCC_SYMBOLS_PRIVATE_EXTERN YES)

    target_compile_definitions(vesc_tool PRIVATE USE_MOBILE QT_NO_PRINTER)

    set_target_properties(vesc_tool PROPERTIES
        MACOSX_BUNDLE ON
        OUTPUT_NAME "VESC Tool"
        MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/ios/Info.plist"
        XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
        QT_IOS_LAUNCH_SCREEN "${CMAKE_CURRENT_SOURCE_DIR}/ios/MyLaunchScreen.storyboard")

    # Asset catalog (app icon) and the image of the launch screen, which
    # MyLaunchScreen.storyboard loads from the bundle (vesc_tool.pro:
    # QMAKE_BUNDLE_DATA app_launch_images). The .pro's iTunesArtwork*.png
    # pattern matches no file, so the iTunesArtwork files are not bundled.
    target_sources(vesc_tool PRIVATE ios/Images.xcassets ios/LaunchImage.png)
    set_source_files_properties(ios/Images.xcassets ios/LaunchImage.png PROPERTIES
        MACOSX_PACKAGE_LOCATION Resources)
    # Without this the catalog is compiled but the app has no icon
    # (vesc_tool.pro: QMAKE_ASSET_CATALOGS_APP_ICON = "AppIcon").
    set_target_properties(vesc_tool PROPERTIES
        XCODE_ATTRIBUTE_ASSETCATALOG_COMPILER_APPICON_NAME AppIcon)
endif()

target_link_libraries(vesc_tool PRIVATE
    Qt6::Core
    Qt6::Gui
    Qt6::GuiPrivate
    Qt6::Widgets
    Qt6::Network
    Qt6::Quick
    Qt6::QuickControls2
    Qt6::QuickWidgets
    Qt6::Svg
    Qt6::Bluetooth
    Qt6::Positioning
    Qt6::Core5Compat
    Qt6::Qml
)

# PrintSupport: desktop and Android (matches vesc_tool.pro !ios). Not on iOS.
if(NOT IOS)
    target_link_libraries(vesc_tool PRIVATE Qt6::PrintSupport)
endif()

# SerialPort: desktop and Android (not iOS).
if(NOT IOS)
    target_link_libraries(vesc_tool PRIVATE Qt6::SerialPort)
endif()

# SDL3 gamepad is desktop-only.
if(NOT ANDROID AND NOT IOS)
    target_link_libraries(vesc_tool PRIVATE SDL3::SDL3)
endif()

# CAN bus via Qt SerialBus — all platforms.
if(VT_ENABLE_CANBUS)
    target_link_libraries(vesc_tool PRIVATE Qt6::SerialBus)
endif()

target_link_libraries(vesc_tool PRIVATE
    Qt6::OpenGL
    Qt6::OpenGLWidgets
)

# --- Compiler flags (vesc_tool.pro) ---
# QMAKE_CXXFLAGS: -Wno-deprecated everywhere, -Wno-deprecated-copy except on
# Android. C++ only, like QMAKE_CXXFLAGS.
if(CMAKE_CXX_COMPILER_ID MATCHES "Clang|GNU")
    target_compile_options(vesc_tool PRIVATE $<$<COMPILE_LANGUAGE:CXX>:-Wno-deprecated>)
    if(NOT ANDROID)
        target_compile_options(vesc_tool PRIVATE $<$<COMPILE_LANGUAGE:CXX>:-Wno-deprecated-copy>)
    endif()
endif()

# Release optimization as in upstream's qmake builds: -O2 (CMake's Release
# uses -O3), on macOS -O2 -g (vesc_tool.pro: macx uses the
# RELEASE_WITH_DEBUGINFO flags), and on Android -O2 for arm64-v8a but -Oz for
# armeabi-v7a: qmake's android/default_pre.prf sets optimize_size (and -mthumb,
# which the NDK sets as well) for armeabi-v7a only. The android-clang mkspec's
# own -Oz does not reach the release flags, which gcc-base.conf has already
# expanded to -O2. The last -O option wins, so these override CMake's
# defaults. On Windows upstream's build_win64.sh compiles with clang's -O2 as
# well, but clang-cl turns CMake's /O2 into -O3; /clang:-O2 after it gives
# -O2 and keeps the rest of /O2, such as /Gy. iOS sets -O2 through the Xcode
# settings (see the iOS section above).
if(MSVC AND CMAKE_CXX_COMPILER_ID STREQUAL "Clang")
    target_compile_options(vesc_tool PRIVATE
        "$<$<AND:$<CONFIG:Release>,$<COMPILE_LANGUAGE:C,CXX>>:/clang:-O2>")
elseif(NOT MSVC AND NOT IOS)
    if(ANDROID AND ANDROID_ABI STREQUAL "armeabi-v7a")
        set(VT_RELEASE_OPT -Oz)
    else()
        set(VT_RELEASE_OPT -O2)
    endif()
    if(APPLE)
        list(APPEND VT_RELEASE_OPT -g)
    endif()
    target_compile_options(vesc_tool PRIVATE
        "$<$<AND:$<CONFIG:Release>,$<COMPILE_LANGUAGE:C,CXX,OBJC,OBJCXX>>:${VT_RELEASE_OPT}>")
endif()

# Linux and Windows executable name (vesc_tool.pro: TARGET = vesc_tool_$$VT_VERSION).
# Android keeps vesc_tool (android.app.lib_name), Apple uses "VESC Tool".
if(NOT APPLE AND NOT ANDROID)
    set_target_properties(vesc_tool PROPERTIES OUTPUT_NAME "vesc_tool_${VT_VERSION}")
endif()

# --- Resources ---
# Firmware is not built in: like upstream 8.00 the app downloads the firmware
# archives at run time (res_fw*.rcc from the VESC firmware archive).
vt_add_qrc(
    res.qrc
    res_custom_module.qrc
    res_licenses.qrc
    res_qml.qrc
    res/config/res_config.qrc
    res/qml_compat/res_qml_compat.qrc
    res_fw_bms.qrc
    res_${VT_EDITION}.qrc
)

# The documentation, examples, glossary and FAQ, which update_documentation.sh
# gets. Without them the app works too, and downloads them with Help > Update
# Documentation (matches vesc_tool.pro).
if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/res_documentation.qrc)
    vt_add_qrc(
        res_documentation.qrc
        res/knowledge_base/knowledge_base.qrc)
else()
    message(STATUS "Building without documentation and examples. "
        "Run ./update_documentation.sh first to include them.")
endif()

# The VESC Packages, which update_packages.sh gets. Without them the app works
# too, and downloads them with Update Archive (matches vesc_tool.pro).
if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/vesc_pkg_all.rcc)
    vt_add_qrc(res_packages.qrc)
else()
    message(STATUS "Building without VESC Packages. "
        "Run ./update_packages.sh first to include them.")
endif()

# The interface of the mobile builds does not check spelling, and has fewer
# libraries (vesc_tool.pro: !build_mobile).
if(NOT ANDROID AND NOT IOS)
    vt_add_qrc(
        res/spelling/spelling.qrc
        res_licenses_desktop.qrc)
endif()

# --- macOS app bundle configuration ---
if(APPLE AND NOT IOS)
    set(MACOSX_BUNDLE_ICON_FILE appIcon.icns)
    set(app_icon "${CMAKE_CURRENT_SOURCE_DIR}/macos/appIcon.icns")
    set_source_files_properties(${app_icon} PROPERTIES
        MACOSX_PACKAGE_LOCATION "Resources")
    target_sources(vesc_tool PRIVATE ${app_icon})

    # macos/Info.plist (shared with upstream's qmake build) sets
    # LSMinimumSystemVersion to ${MACOSX_DEPLOYMENT_TARGET}, which qmake fills
    # in; give the CMake build the same value.
    set(MACOSX_DEPLOYMENT_TARGET "${CMAKE_OSX_DEPLOYMENT_TARGET}")
    set_target_properties(vesc_tool PROPERTIES
        MACOSX_BUNDLE ON
        OUTPUT_NAME "VESC Tool"
        MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/macos/Info.plist")
endif()

# Sources of the subdirectories:
add_subdirectory(pages)
add_subdirectory(widgets)
add_subdirectory(mobile)
add_subdirectory(map)
add_subdirectory(lzokay)
add_subdirectory(heatshrink)
add_subdirectory(zstd)
if(VT_ENABLE_LISPBM)
    add_subdirectory(dashsim)
endif()
add_subdirectory(lisptools)
add_subdirectory(llm)
add_subdirectory(QCodeEditor)
add_subdirectory(esp32)
add_subdirectory(display_tool)
add_subdirectory(qmarkdowntextedit)
add_subdirectory(maddy)
add_subdirectory(minimp3)

# All resource files are registered now (vt_add_qrc), compile them.
vt_compile_resources(vesc_tool)

# Unit tests (tests/), not built by default.
option(VT_BUILD_TESTS "Build the unit tests (run them with ctest)" OFF)
if(VT_BUILD_TESTS)
    enable_testing()
    add_subdirectory(tests)
endif()
