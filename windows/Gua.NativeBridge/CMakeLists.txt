cmake_minimum_required(VERSION 3.22)
project(GuaNativeBridge LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(THIRD_PARTY_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../third_party")
set(ARTC_DIR "${THIRD_PARTY_DIR}/artc")
set(RTS_DIR "${THIRD_PARTY_DIR}/rts")
set(FFMPEG_DIR "${THIRD_PARTY_DIR}/ffmpeg")

add_library(Gua.NativeBridge SHARED
    src/artc_bridge.cpp
    src/rts_player_bridge.cpp
)

target_include_directories(Gua.NativeBridge PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
)

target_compile_definitions(Gua.NativeBridge PRIVATE
    GUA_NATIVE_BRIDGE_EXPORTS
    NOMINMAX
    WIN32_LEAN_AND_MEAN
    UNICODE
    _UNICODE
)

if (MSVC)
    target_compile_options(Gua.NativeBridge PRIVATE /W3 /utf-8 /EHsc)
endif()

# 1. Aliyun Windows ARTC SDK (x64)
set(ARTC_LIB "")
if (EXISTS "${ARTC_DIR}/x64/Release/AliRTCSdk.lib")
    set(ARTC_LIB "${ARTC_DIR}/x64/Release/AliRTCSdk.lib")
elseif (EXISTS "${ARTC_DIR}/lib/AliRTCSdk.lib")
    set(ARTC_LIB "${ARTC_DIR}/lib/AliRTCSdk.lib")
endif()

if (EXISTS "${ARTC_DIR}/include/rtc/engine_interface.h" AND NOT "${ARTC_LIB}" STREQUAL "")
    message(STATUS "[Gua.NativeBridge] Found Aliyun Windows ARTC SDK at ${ARTC_DIR} (${ARTC_LIB})")
    target_compile_definitions(Gua.NativeBridge PRIVATE GUA_HAS_ARTC_SDK=1)
    target_include_directories(Gua.NativeBridge PRIVATE "${ARTC_DIR}/include")
    target_link_libraries(Gua.NativeBridge PRIVATE "${ARTC_LIB}")
else()
    message(WARNING "[Gua.NativeBridge] Aliyun Windows ARTC SDK not found in ${ARTC_DIR}; building with runtime stub.")
    target_compile_definitions(Gua.NativeBridge PRIVATE GUA_HAS_ARTC_SDK=0)
endif()

# 2. Aliyun Windows Native RTS SDK (RtsSDK.dll x64, loaded dynamically via LoadLibrary or linked)
if (EXISTS "${RTS_DIR}/include/rts_api.h")
    message(STATUS "[Gua.NativeBridge] Found Aliyun Native RTS SDK headers at ${RTS_DIR}")
    target_compile_definitions(Gua.NativeBridge PRIVATE GUA_HAS_RTS_SDK=1)
    target_include_directories(Gua.NativeBridge PRIVATE "${RTS_DIR}/include")
else()
    message(WARNING "[Gua.NativeBridge] Aliyun Native RTS SDK headers not found in ${RTS_DIR}; building with dynamic RtsSDK.dll ABI header.")
    target_compile_definitions(Gua.NativeBridge PRIVATE GUA_HAS_RTS_SDK=0)
endif()

# 3. FFmpeg shared libraries (avcodec + avutil + swscale + swresample only — no ffmpeg.exe needed)
if (EXISTS "${FFMPEG_DIR}/include/libavcodec/avcodec.h"
    AND EXISTS "${FFMPEG_DIR}/lib/avcodec.lib"
    AND EXISTS "${FFMPEG_DIR}/lib/avutil.lib"
    AND EXISTS "${FFMPEG_DIR}/lib/swscale.lib"
    AND EXISTS "${FFMPEG_DIR}/lib/swresample.lib")
    message(STATUS "[Gua.NativeBridge] Found FFmpeg shared SDK at ${FFMPEG_DIR}")
    target_compile_definitions(Gua.NativeBridge PRIVATE GUA_HAS_FFMPEG=1)
    target_include_directories(Gua.NativeBridge PRIVATE "${FFMPEG_DIR}/include")
    target_link_libraries(Gua.NativeBridge PRIVATE
        "${FFMPEG_DIR}/lib/avcodec.lib"
        "${FFMPEG_DIR}/lib/avutil.lib"
        "${FFMPEG_DIR}/lib/swscale.lib"
        "${FFMPEG_DIR}/lib/swresample.lib"
    )
else()
    message(WARNING "[Gua.NativeBridge] FFmpeg shared SDK not found in ${FFMPEG_DIR}; building RTS player without FFmpeg decode.")
    target_compile_definitions(Gua.NativeBridge PRIVATE GUA_HAS_FFMPEG=0)
endif()

if (WIN32)
    target_link_libraries(Gua.NativeBridge PRIVATE
        d3d11
        dxgi
        ole32
        mmdevapi
        avrt
        uuid
    )
endif()
