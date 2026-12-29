# OpenSSL for Qt's TLS backend on Android.
#
# Qt for Android loads libssl_3.so and libcrypto_3.so from the app at run time
# but does not ship them, and Android has no OpenSSL for apps. Without them
# the app has no TLS at all. Qt's documentation points to KDAB's prebuilt
# libraries (https://github.com/KDAB/android_openssl), used here pinned to one
# commit and checked by hash. Only the two libraries of each ABI built are
# fetched (not the whole ~200 MB repository), and the app does not link them:
# Qt opens them itself.
#
# Upstream's update_android_openssl.sh gets the same libraries, from the same
# commit, for its qmake build.

option(VT_ANDROID_OPENSSL "Bundle OpenSSL 3 (KDAB android_openssl) for TLS on Android" ON)
set(VT_ANDROID_OPENSSL_DIR "" CACHE PATH
    "Directory with <abi>/libssl_3.so and <abi>/libcrypto_3.so, such as the ssl_3 directory of a KDAB android_openssl checkout. Empty: download the pinned build.")

# KDAB android_openssl b71f1470 (2026-01-26): OpenSSL 3.1.8.
set(VT_ANDROID_OPENSSL_COMMIT b71f1470962019bd89534a2919f5925f93bc5779)
set(VT_ANDROID_OPENSSL_SHA256_arm64-v8a_libssl_3.so     01d2bd0baac626efd3309f35f99c4b826dd9b885a7e4d14d5b12b3603d3a407f)
set(VT_ANDROID_OPENSSL_SHA256_arm64-v8a_libcrypto_3.so  1e6c12ae0c2dadfe9d178d7f80f0ab248a1877a234066098bf5594e5205e5740)
set(VT_ANDROID_OPENSSL_SHA256_armeabi-v7a_libssl_3.so   a1a9fda0b13d93a30cf103f993c080eafc6e1dee249e1a29d68cd7616dc052a4)
set(VT_ANDROID_OPENSSL_SHA256_armeabi-v7a_libcrypto_3.so a9d5352e52600e1c1c05d12e3112a479af7a2a3287760e3fcde432a423266b19)
set(VT_ANDROID_OPENSSL_SHA256_x86_libssl_3.so           5ed7b9c925755af7a0e163b244c535d283869270e55c77777d1cec7cfcfe88d3)
set(VT_ANDROID_OPENSSL_SHA256_x86_libcrypto_3.so        420507adf9896267252d93e6bbf5eae5d8555a7693c026019980babf51065f3d)
set(VT_ANDROID_OPENSSL_SHA256_x86_64_libssl_3.so        2af32571317adf90fb7a007756a17dd15cd2469da9ebbd4e973883f8753369c1)
set(VT_ANDROID_OPENSSL_SHA256_x86_64_libcrypto_3.so     bc4bdd31835659e639c2dc8f0a722342f51230074c23ee3dd6d1fa2353d72db1)

# vt_android_openssl(<target>): put OpenSSL for every ABI of the APK into
# <target>'s QT_ANDROID_EXTRA_LIBS. androiddeployqt copies each library into
# the libs/<abi> directory that matches its architecture.
function(vt_android_openssl target)
    # The per-ABI sub-builds of a multi-ABI build do not package anything.
    if(NOT VT_ANDROID_OPENSSL OR QT_IS_ANDROID_MULTI_ABI_EXTERNAL_PROJECT)
        return()
    endif()

    if(QT_ANDROID_BUILD_ALL_ABIS)
        set(abis arm64-v8a armeabi-v7a x86 x86_64)
    elseif(QT_ANDROID_ABIS)
        set(abis ${QT_ANDROID_ABIS})
    else()
        set(abis ${CMAKE_ANDROID_ARCH_ABI})
    endif()

    set(libs "")
    foreach(abi IN LISTS abis)
        foreach(lib libssl_3.so libcrypto_3.so)
            if(VT_ANDROID_OPENSSL_DIR)
                set(file "${VT_ANDROID_OPENSSL_DIR}/${abi}/${lib}")
                if(NOT EXISTS "${file}")
                    message(FATAL_ERROR "VT_ANDROID_OPENSSL_DIR has no ${abi}/${lib}")
                endif()
            else()
                set(hash "${VT_ANDROID_OPENSSL_SHA256_${abi}_${lib}}")
                if(NOT hash)
                    message(FATAL_ERROR "No OpenSSL build known for the Android ABI ${abi}")
                endif()
                set(file "${CMAKE_BINARY_DIR}/android_openssl/${abi}/${lib}")
                file(DOWNLOAD
                    "https://raw.githubusercontent.com/KDAB/android_openssl/${VT_ANDROID_OPENSSL_COMMIT}/ssl_3/${abi}/${lib}"
                    "${file}"
                    EXPECTED_HASH SHA256=${hash}
                    TLS_VERIFY ON
                    STATUS status)
                list(GET status 0 code)
                if(NOT code EQUAL 0)
                    list(GET status 1 msg)
                    message(FATAL_ERROR
                        "Downloading OpenSSL ${abi}/${lib} failed: ${msg}. Set "
                        "VT_ANDROID_OPENSSL_DIR to a local copy, or VT_ANDROID_OPENSSL=OFF.")
                endif()
            endif()
            list(APPEND libs "${file}")
        endforeach()
    endforeach()

    set_property(TARGET ${target} APPEND PROPERTY QT_ANDROID_EXTRA_LIBS ${libs})
    if(VT_ANDROID_OPENSSL_DIR)
        set(source "${VT_ANDROID_OPENSSL_DIR}")
    else()
        string(SUBSTRING "${VT_ANDROID_OPENSSL_COMMIT}" 0 8 short)
        set(source "KDAB android_openssl ${short}")
    endif()
    message(STATUS "Android OpenSSL (${abis}): ${source}")
endfunction()
