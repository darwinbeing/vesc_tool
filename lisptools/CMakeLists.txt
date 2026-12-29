# Tools for LispBM code, for the editor and the Lisp assistant, see lisptools.pri.
target_sources(vesc_tool PRIVATE
    lispcheck.cpp lispcheck.h
    lispcli.cpp lispcli.h
    lispdefinition.cpp lispdefinition.h
    lispindex.cpp lispindex.h
    lisppart.cpp lisppart.h
    lispparser.cpp lispparser.h
    lispserver.cpp lispserver.h
    lisptrial.cpp lisptrial.h
)
target_include_directories(vesc_tool PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
