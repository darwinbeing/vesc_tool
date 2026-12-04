# Resource handling of the VESC Tool app, the CMake counterpart of two qmake
# features that upstream's build uses:
#
#   - CONFIG += resources_big (vesc_tool.pro): rcc compiles the resource data
#     straight into object files instead of a huge C++ source. Besides
#     matching upstream this keeps qrc_res.cpp (about 30 MB of data) out of
#     the compiler, which needed a lot of memory.
#   - CONFIG += qtquickcompiler (upstream's build_test_versions): the QML and
#     JavaScript files in the resources are compiled ahead of time with
#     qmlcachegen. This is a port of Qt's mkspecs/features/qtquickcompiler.prf;
#     Qt's CMake API only offers qmlcachegen for qt_add_qml_module.
#
# Directories register their .qrc files with vt_add_qrc(); the top-level
# CMakeLists.txt then calls vt_compile_resources() once, after all of them.

option(VT_QML_CACHEGEN
    "Compile the QML/JS files in the resources ahead of time with qmlcachegen (qmake: CONFIG += qtquickcompiler)"
    ON)

# vt_add_qrc(<file.qrc>...): register resource files of the app. Relative
# paths are relative to the calling directory.
function(vt_add_qrc)
    foreach(qrc IN LISTS ARGN)
        get_filename_component(abs "${qrc}" ABSOLUTE)
        set_property(GLOBAL APPEND PROPERTY VT_QRC_FILES "${abs}")
    endforeach()
endfunction()

# Name of a generated file, derived from its source path like qmake does:
# path relative to the source dir with '/', '-' and ':' replaced by '_'.
function(_vt_mangle_path out path)
    file(RELATIVE_PATH rel "${CMAKE_SOURCE_DIR}" "${path}")
    string(REGEX REPLACE "[/:-]" "_" rel "${rel}")
    string(REPLACE ".." "" rel "${rel}")
    set(${out} "${rel}" PARENT_SCOPE)
endfunction()

# vt_compile_resources(<target>): compile all registered resource files into
# <target>.
function(vt_compile_resources target)
    get_property(qrc_files GLOBAL PROPERTY VT_QRC_FILES)

    set(cache_dir "${CMAKE_CURRENT_BINARY_DIR}/qmlcache")
    set(rcc_inputs "")
    set(qml_qrcs "")
    set(qml_files "")
    set(filtered_qrcs "")
    set(mapping_args "")

    if(VT_QML_CACHEGEN)
        get_target_property(qmlcachegen ${QT_CMAKE_EXPORT_NAMESPACE}::qmlcachegen LOCATION)
        if(NOT qmlcachegen)
            message(FATAL_ERROR "qmlcachegen not found; configure with -DVT_QML_CACHEGEN=OFF to build without it.")
        endif()
        file(MAKE_DIRECTORY "${cache_dir}")
    endif()

    foreach(qrc IN LISTS qrc_files)
        # The .qrc files are read here, so editing one re-runs CMake.
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${qrc}")

        set(qrc_qml "")
        if(VT_QML_CACHEGEN)
            file(READ "${qrc}" content)
            get_filename_component(qrc_dir "${qrc}" DIRECTORY)
            string(REGEX MATCHALL "<file[^>]*>[^<]+</file>" entries "${content}")
            foreach(entry IN LISTS entries)
                string(REGEX REPLACE "<file[^>]*>([^<]+)</file>" "\\1" path "${entry}")
                string(STRIP "${path}" path)
                if(path MATCHES "\\.(qml|js|mjs)$")
                    get_filename_component(path "${path}" ABSOLUTE BASE_DIR "${qrc_dir}")
                    list(APPEND qrc_qml "${path}")
                endif()
            endforeach()
        endif()

        if(qrc_qml)
            # Like qtquickcompiler.prf: rcc compiles the filtered copy of the
            # resource file, and the generated loader provides the original
            # resource's init function, which also registers the compiled QML.
            _vt_mangle_path(name "${qrc}")
            string(REGEX REPLACE "\\.qrc$" "_qmlcache.qrc" name "${name}")
            set(filtered "${cache_dir}/${name}")
            execute_process(
                COMMAND "${qmlcachegen}" --filter-resource-file -o "${filtered}" "${qrc}"
                RESULT_VARIABLE result)
            if(NOT result EQUAL 0)
                message(FATAL_ERROR "qmlcachegen --filter-resource-file failed for ${qrc}")
            endif()
            list(APPEND rcc_inputs "${filtered}")
            list(APPEND filtered_qrcs "${filtered}")
            list(APPEND qml_qrcs "${qrc}")
            list(APPEND qml_files ${qrc_qml})
            list(APPEND mapping_args "--resource-file-mapping=${qrc}=${filtered}")
        else()
            list(APPEND rcc_inputs "${qrc}")
        endif()
    endforeach()

    if(qml_qrcs)
        set(resource_args "")
        foreach(qrc IN LISTS qml_qrcs)
            list(APPEND resource_args "--resource=${qrc}")
        endforeach()

        list(REMOVE_DUPLICATES qml_files)
        set(generated "")
        foreach(qml IN LISTS qml_files)
            _vt_mangle_path(name "${qml}")
            string(REGEX REPLACE "\\.(qml|js|mjs)$" "_\\1" name "${name}")
            set(out "${cache_dir}/${name}.cpp")
            add_custom_command(OUTPUT "${out}"
                COMMAND ${QT_CMAKE_EXPORT_NAMESPACE}::qmlcachegen ${resource_args} -o "${out}" "${qml}"
                DEPENDS "${qml}" ${qml_qrcs} ${QT_CMAKE_EXPORT_NAMESPACE}::qmlcachegen
                COMMENT "Compiling QML ${name}"
                VERBATIM)
            list(APPEND generated "${out}")
        endforeach()

        set(loader "${cache_dir}/qmlcache_loader.cpp")
        add_custom_command(OUTPUT "${loader}"
            COMMAND ${QT_CMAKE_EXPORT_NAMESPACE}::qmlcachegen ${mapping_args} -o "${loader}" ${qml_qrcs}
            DEPENDS ${qml_qrcs} ${filtered_qrcs} ${QT_CMAKE_EXPORT_NAMESPACE}::qmlcachegen
            COMMENT "Generating qmlcache_loader.cpp"
            VERBATIM)
        list(APPEND generated "${loader}")

        set_source_files_properties(${generated} PROPERTIES
            GENERATED TRUE SKIP_AUTOGEN ON SKIP_UNITY_BUILD_INCLUSION ON)
        target_sources(${target} PRIVATE ${generated})
        list(LENGTH qml_files n_qml)
        list(LENGTH qml_qrcs n_qrc)
        message(STATUS "qmlcachegen: ${n_qml} QML/JS files from ${n_qrc} resource files")
    endif()

    # The resource files are compiled here, not by AUTORCC.
    set_source_files_properties(${qrc_files} PROPERTIES SKIP_AUTORCC ON)
    if(IOS)
        # Qt cannot build big resources with the Xcode generator (QTBUG-103497).
        qt_add_resources(resource_sources ${rcc_inputs})
    else()
        qt_add_big_resources(resource_sources ${rcc_inputs})
    endif()
    target_sources(${target} PRIVATE ${resource_sources})
endfunction()
