# qmarkdowntextedit, the Markdown editor of the VESC Package page.
#
# In upstream's repository this file is the library's own CMake file (a
# separate library, an example program and install rules), which VESC Tool's
# qmake build does not use: vesc_tool.pro includes qmarkdowntextedit.pri,
# which compiles these files into the app, with the app's flags. This file
# does the same; keep the list in step with qmarkdowntextedit-headers.pri
# and qmarkdowntextedit-sources.pri.
target_sources(vesc_tool PRIVATE
    markdownhighlighter.cpp markdownhighlighter.h
    qmarkdowntextedit.cpp qmarkdowntextedit.h
    qownlanguagedata.cpp qownlanguagedata.h
    qplaintexteditsearchwidget.cpp qplaintexteditsearchwidget.h
    qplaintexteditsearchwidget.ui
    linenumberarea.h
)
target_include_directories(vesc_tool PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})

vt_add_qrc(media.qrc)
