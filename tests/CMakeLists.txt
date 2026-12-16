# Unit tests. Built with -DVT_BUILD_TESTS=ON, run with ctest. They are not part
# of the app and are not built by default.
find_package(Qt6 REQUIRED COMPONENTS Test)

# Gamepad backend (SDL3, desktop only). Uses SDL3's virtual joysticks, so no
# hardware is needed.
if(NOT ANDROID AND NOT IOS)
    qt_add_executable(tst_gamepad
        tst_gamepad.cpp
        ${PROJECT_SOURCE_DIR}/gamepad.cpp
        ${PROJECT_SOURCE_DIR}/gamepad.h)
    target_include_directories(tst_gamepad PRIVATE ${PROJECT_SOURCE_DIR})
    target_link_libraries(tst_gamepad PRIVATE Qt6::Core Qt6::Test SDL3::SDL3)
    set_target_properties(tst_gamepad PROPERTIES
        MACOSX_BUNDLE OFF
        WIN32_EXECUTABLE OFF)
    if(WIN32)
        # Windows finds DLLs next to the executable, not through an rpath.
        add_custom_command(TARGET tst_gamepad POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E copy_if_different
                $<TARGET_RUNTIME_DLLS:tst_gamepad> $<TARGET_FILE_DIR:tst_gamepad>
            COMMAND_EXPAND_LISTS)
    endif()
    add_test(NAME tst_gamepad COMMAND tst_gamepad)
endif()
