target_sources(vesc_tool PRIVATE
    logreader.cpp logreader.h
    logwriter.cpp logwriter.h
    qmlui.cpp qmlui.h
    fwhelper.cpp fwhelper.h
    vesc3ditem.cpp vesc3ditem.h
)

# Ride session (live activity / foreground notification) — mobile only.
if(ANDROID OR IOS)
    target_sources(vesc_tool PRIVATE ridesession.cpp ridesession.h ridebridge.h)
endif()
target_include_directories(vesc_tool PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})

target_sources(vesc_tool PRIVATE qml.qrc)
