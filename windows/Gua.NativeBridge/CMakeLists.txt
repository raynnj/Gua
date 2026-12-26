cmake_minimum_required(VERSION 3.22)
project(GuaNativeBridge LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(THIRD_PARTY_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../third_party")
set(ARTC_DIR "${THIRD_PARTY_DIR}/artc")

add_library(Gua.NativeBridge SHARED
    src/artc_bridge.cpp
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

# Aliyun Windows ARTC SDK (x64)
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
