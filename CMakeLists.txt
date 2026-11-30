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

set(CMAKE_CXX_STANDARD 11)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTOUIC ON)
set(CMAKE_AUTORCC ON)
set(CMAKE_INCLUDE_CURRENT_DIR ON)

# CAN bus support (Qt SerialBus). All platforms, mirroring vesc_tool.pro.
# Kept behind an option because adding serialbus broke the serial port on
# static builds in the old qmake build; disable with -DVT_ENABLE_CANBUS=OFF.
option(VT_ENABLE_CANBUS "Enable CAN bus support (Qt SerialBus). May conflict with static builds." ON)

# --- Qt (version-agnostic: prefers Qt6 if present, falls back to Qt5) ---
find_package(QT NAMES Qt6 Qt5 REQUIRED COMPONENTS Core)
find_package(Qt${QT_VERSION_MAJOR} REQUIRED COMPONENTS
    Core Gui Widgets Network Qml Quick QuickControls2 QuickWidgets Svg
    Bluetooth Positioning Core5Compat)

# PrintSupport: desktop and Android (matches vesc_tool.pro !ios). Not on iOS.
if(NOT IOS)
    find_package(Qt${QT_VERSION_MAJOR} REQUIRED COMPONENTS PrintSupport)
endif()

# SerialPort: enabled wherever Qt ships the module — desktop and Android.
# Qt provides no qtserialport for iOS, so it stays off there.
if(NOT IOS)
    find_package(Qt${QT_VERSION_MAJOR} REQUIRED COMPONENTS SerialPort)
endif()

# Gamepad support via SDL3 — desktop only (matches original !android !ios).
if(NOT ANDROID AND NOT IOS)
    find_package(SDL3 CONFIG REQUIRED)
endif()

# CAN bus via Qt SerialBus — all platforms (matches original vesc_tool.pro).
if(VT_ENABLE_CANBUS)
    find_package(Qt${QT_VERSION_MAJOR} REQUIRED COMPONENTS SerialBus)
endif()

# Private module targets (Qt6::GuiPrivate, Qt6::CorePrivate) have their own
# packages since Qt 6.9/6.10 and must be requested explicitly there; older Qt 6
# versions create them with the public module, hence OPTIONAL_COMPONENTS.
find_package(Qt${QT_VERSION_MAJOR} OPTIONAL_COMPONENTS GuiPrivate CorePrivate)

# QOpenGLWidget moved to the OpenGLWidgets module in Qt6.
if(QT_VERSION_MAJOR EQUAL 6)
    find_package(Qt6 REQUIRED COMPONENTS OpenGL OpenGLWidgets)
endif()

# qt_add_executable was introduced in Qt6; provide a shim for Qt5 builds.
if(QT_VERSION_MAJOR EQUAL 5 AND NOT COMMAND qt_add_executable)
    macro(qt_add_executable name)
        add_executable(${name} ${ARGN})
    endmacro()
endif()

# --- Executable: root-level sources only for now; subdirs add the rest ---
qt_add_executable(vesc_tool
    main.cpp
    bleuartdummy.cpp
    codeloader.cpp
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
    setupwizardapp.cpp
    setupwizardmotor.cpp
    startupwizard.cpp
    utility.cpp
    tcpserversimple.cpp
    hexfile.cpp
    bleuart.cpp
    datatypes.cpp
    datatypes.h
    virtualvesc.cpp
    virtualvesc.h
    virtualvesclisp.cpp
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
    VER_NEUTRAL
)

# Serial port: enabled wherever Qt ships qtserialport — desktop and Android.
# Not available on iOS.
if(NOT IOS)
    target_compile_definitions(vesc_tool PRIVATE HAS_SERIALPORT)
endif()

# CAN bus support — all platforms (matches original vesc_tool.pro DEFINES).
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
    target_compile_definitions(vesc_tool PRIVATE _USE_MATH_DEFINES NOMINMAX)
    set_target_properties(vesc_tool PROPERTIES WIN32_EXECUTABLE ON)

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

# LispBM runs the Lisp code on the devices of the Virtual ESC. Off by default
# on iOS (matches vesc_tool.pro: ios: CONFIG += no_lispbm).
if(IOS)
    set(VT_LISPBM_DEFAULT OFF)
else()
    set(VT_LISPBM_DEFAULT ON)
endif()
option(VT_ENABLE_LISPBM "Run LispBM on the devices of the Virtual ESC" ${VT_LISPBM_DEFAULT})
if(VT_ENABLE_LISPBM)
    # LispBM uses GNU C extensions (__attribute__((cold, noinline)), ...) that
    # cl.exe cannot compile. Fail here rather than ship without it; upstream
    # builds Windows with clang, which is what clang-cl provides for CMake.
    if(CMAKE_C_COMPILER_ID STREQUAL "MSVC")
        message(FATAL_ERROR
            "LispBM cannot be compiled with cl.exe. Configure with clang-cl "
            "(-DCMAKE_C_COMPILER=clang-cl -DCMAKE_CXX_COMPILER=clang-cl, "
            "from the VS \"C++ Clang tools for Windows\" component or LLVM), "
            "or disable the Virtual ESC Lisp runtime with -DVT_ENABLE_LISPBM=OFF.")
    endif()
    target_compile_definitions(vesc_tool PRIVATE HAS_LISPBM)
    set(VT_LBM ${CMAKE_CURRENT_SOURCE_DIR}/lispBM/lispBM)
    target_sources(vesc_tool PRIVATE
        lispBM/vl_node0.c
        lispBM/vl_node1.c
        lispBM/vl_node2.c
        lispBM/vl_node3.c
        lispBM/vl_node4.c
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

    # Generate AndroidManifest.xml from the .in template.
    # The .in file uses @VAR@ CMake tokens for version substitution; %%...%% tokens
    # are androiddeployqt placeholders that configure_file leaves intact.
    # Matches vesc_tool.pro: VT_ANDROID_VERSION = VT_ANDROID_VERSION_ARM64.
    set(VT_ANDROID_VERSION 222)
    configure_file(
        ${CMAKE_CURRENT_SOURCE_DIR}/android/AndroidManifest.xml.in
        ${CMAKE_CURRENT_SOURCE_DIR}/android/AndroidManifest.xml
        @ONLY)

    set_target_properties(vesc_tool PROPERTIES
        QT_ANDROID_PACKAGE_SOURCE_DIR ${CMAKE_CURRENT_SOURCE_DIR}/android
        QT_ANDROID_VERSION_NAME ${VT_VERSION}
        QT_ANDROID_VERSION_CODE ${VT_ANDROID_VERSION}
        QT_ANDROID_TARGET_SDK_VERSION 36
        QT_ANDROID_MIN_SDK_VERSION 28)

    # Ride session bridge to RideService.java (matches vesc_tool.pro android:).
    target_sources(vesc_tool PRIVATE android/ridebridge.cpp)
    # QtCore private API (qandroidextras_p.h) — vesc_tool.pro: android: QT += core-private
    target_link_libraries(vesc_tool PRIVATE Qt${QT_VERSION_MAJOR}::CorePrivate)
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
    find_package(Qt${QT_VERSION_MAJOR} REQUIRED COMPONENTS Location)
    target_link_libraries(vesc_tool PRIVATE Qt${QT_VERSION_MAJOR}::Location)

    target_compile_definitions(vesc_tool PRIVATE USE_MOBILE QT_NO_PRINTER)

    set_target_properties(vesc_tool PROPERTIES
        MACOSX_BUNDLE ON
        OUTPUT_NAME "VESC Tool"
        MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/ios/Info.plist"
        XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
        QT_IOS_LAUNCH_SCREEN "${CMAKE_CURRENT_SOURCE_DIR}/ios/MyLaunchScreen.storyboard")

    # Asset catalog (app icon).
    target_sources(vesc_tool PRIVATE ios/Images.xcassets)
    set_source_files_properties(ios/Images.xcassets PROPERTIES
        MACOSX_PACKAGE_LOCATION Resources)
    # Without this the catalog is compiled but the app has no icon
    # (vesc_tool.pro: QMAKE_ASSET_CATALOGS_APP_ICON = "AppIcon").
    set_target_properties(vesc_tool PROPERTIES
        XCODE_ATTRIBUTE_ASSETCATALOG_COMPILER_APPICON_NAME AppIcon)
endif()

target_link_libraries(vesc_tool PRIVATE
    Qt${QT_VERSION_MAJOR}::Core
    Qt${QT_VERSION_MAJOR}::Gui
    Qt${QT_VERSION_MAJOR}::GuiPrivate
    Qt${QT_VERSION_MAJOR}::Widgets
    Qt${QT_VERSION_MAJOR}::Network
    Qt${QT_VERSION_MAJOR}::Quick
    Qt${QT_VERSION_MAJOR}::QuickControls2
    Qt${QT_VERSION_MAJOR}::QuickWidgets
    Qt${QT_VERSION_MAJOR}::Svg
    Qt${QT_VERSION_MAJOR}::Bluetooth
    Qt${QT_VERSION_MAJOR}::Positioning
    Qt${QT_VERSION_MAJOR}::Core5Compat
    Qt${QT_VERSION_MAJOR}::Qml
)

# PrintSupport: desktop and Android (matches vesc_tool.pro !ios). Not on iOS.
if(NOT IOS)
    target_link_libraries(vesc_tool PRIVATE Qt${QT_VERSION_MAJOR}::PrintSupport)
endif()

# SerialPort: desktop and Android (not iOS).
if(NOT IOS)
    target_link_libraries(vesc_tool PRIVATE Qt${QT_VERSION_MAJOR}::SerialPort)
endif()

# SDL3 gamepad is desktop-only.
if(NOT ANDROID AND NOT IOS)
    target_link_libraries(vesc_tool PRIVATE SDL3::SDL3)
endif()

# CAN bus via Qt SerialBus — all platforms.
if(VT_ENABLE_CANBUS)
    target_link_libraries(vesc_tool PRIVATE Qt${QT_VERSION_MAJOR}::SerialBus)
endif()

if(QT_VERSION_MAJOR EQUAL 6)
    target_link_libraries(vesc_tool PRIVATE
        Qt6::OpenGL
        Qt6::OpenGLWidgets
    )
endif()

# --- Resources ---
option(VT_EXCLUDE_FW "Exclude built-in firmwares" ON)

target_sources(vesc_tool PRIVATE
    res.qrc
    res_custom_module.qrc
    res_lisp.qrc
    res_qml.qrc
    res/config/res_config.qrc
    res/qml_compat/res_qml_compat.qrc
    res_fw_bms.qrc
    res_neutral.qrc
)

if(NOT VT_EXCLUDE_FW)
    target_sources(vesc_tool PRIVATE res/firmwares/res_fw.qrc)
endif()

# --- macOS app bundle configuration ---
if(APPLE AND NOT IOS)
    set(MACOSX_BUNDLE_ICON_FILE appIcon.icns)
    set(app_icon "${CMAKE_CURRENT_SOURCE_DIR}/macos/appIcon.icns")
    set_source_files_properties(${app_icon} PROPERTIES
        MACOSX_PACKAGE_LOCATION "Resources")
    target_sources(vesc_tool PRIVATE ${app_icon})

    set_target_properties(vesc_tool PROPERTIES
        MACOSX_BUNDLE ON
        OUTPUT_NAME "VESC Tool"
        MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/macos/Info.plist")
endif()

# Subdirectory source contributions (added in later tasks):
add_subdirectory(pages)
add_subdirectory(widgets)
add_subdirectory(mobile)
add_subdirectory(map)
add_subdirectory(lzokay)
add_subdirectory(heatshrink)
add_subdirectory(QCodeEditor)
add_subdirectory(esp32)
add_subdirectory(display_tool)
add_subdirectory(qmarkdowntextedit)
add_subdirectory(maddy)
add_subdirectory(minimp3)
