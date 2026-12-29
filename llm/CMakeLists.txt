# The language model that answers questions about the help, writes LispBM code
# and checks spelling, see llm.pri. The mobile builds never have it, as their
# interface does not use it (vesc_tool.pro: build_mobile: CONFIG += no_llm).
target_sources(vesc_tool PRIVATE llm.h)
option(VT_ENABLE_LLM "Language model for the help, LispBM code and spelling (desktop only)" ON)
if(ANDROID OR IOS OR NOT VT_ENABLE_LLM)
    target_sources(vesc_tool PRIVATE llm_none.cpp)
else()
    target_sources(vesc_tool PRIVATE
        helpask.cpp helpask.h
        helpaskpanel.cpp helpaskpanel.h
        llmclient.cpp llmclient.h
        llmlocal.cpp llmlocal.h
        llmlog.cpp llmlog.h
        llmmodels.cpp llmmodels.h
        llmsettings.cpp llmsettings.h
        llmspelling.cpp llmspelling.h
        llm.cpp
    )
    add_subdirectory(../lispassistant lispassistant)
endif()
