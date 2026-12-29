# The Lisp assistant, see lispassistant.pri. Only with the language model (llm/).
target_sources(vesc_tool PRIVATE
    lispaiconversation.cpp lispaiconversation.h
    lispaiedit.cpp lispaiedit.h
    lispaifix.cpp lispaifix.h
    lispaiprompt.cpp lispaiprompt.h
    lispairecipes.cpp lispairecipes.h
    lispaicli.cpp lispaicli.h
    lispassistant.cpp lispassistant.h
    lispaifix_c.cpp
)
target_include_directories(vesc_tool PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
vt_add_qrc(lispassistant.qrc)
