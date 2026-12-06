cmake_minimum_required(VERSION 3.14)

project(abyss_webview LANGUAGES CXX)
set(PLUGIN_NAME "abyss_webview_plugin")

add_library(${PLUGIN_NAME} SHARED
  "abyss_webview_plugin.cpp"
  "abyss_webview_plugin.h"
  "abyss_webview_plugin_c_api.cpp"
  "include/abyss_webview/abyss_web_view_plugin_c_api.h"
)
apply_standard_settings(${PLUGIN_NAME})
target_compile_options(${PLUGIN_NAME} PRIVATE /utf-8)
target_compile_definitions(${PLUGIN_NAME} PRIVATE
  FLUTTER_PLUGIN_IMPL
  NOMINMAX
  WIN32_LEAN_AND_MEAN
)

target_include_directories(${PLUGIN_NAME} INTERFACE
  "${CMAKE_CURRENT_SOURCE_DIR}/include"
)

# Reuse the runner's pinned and validated SDK in this build tree. The
# fallback is useful when building the plugin itself outside the app.
set(WEBVIEW2_VERSION "1.0.4191.47")
set(WEBVIEW2_SHA256 "f492bbf547d0da329553b6727435b677579b1e9f91cc9e4a1ad029366d5f23d0")
set(WEBVIEW2_DIR "${CMAKE_BINARY_DIR}/webview2-${WEBVIEW2_VERSION}")
if(CMAKE_GENERATOR_PLATFORM MATCHES "ARM64" OR CMAKE_SYSTEM_PROCESSOR MATCHES "ARM64|arm64|aarch64")
  set(WEBVIEW2_ARCH "arm64")
else()
  set(WEBVIEW2_ARCH "x64")
endif()
set(WEBVIEW2_HEADER "${WEBVIEW2_DIR}/build/native/include/WebView2.h")
set(WEBVIEW2_LOADER "${WEBVIEW2_DIR}/build/native/${WEBVIEW2_ARCH}/WebView2LoaderStatic.lib")
if(NOT EXISTS "${WEBVIEW2_HEADER}" OR NOT EXISTS "${WEBVIEW2_LOADER}")
  set(WEBVIEW2_PACKAGE "${WEBVIEW2_DIR}.nupkg")
  if(EXISTS "${WEBVIEW2_PACKAGE}")
    file(SHA256 "${WEBVIEW2_PACKAGE}" WEBVIEW2_CACHED_SHA256)
  endif()
  if(NOT WEBVIEW2_CACHED_SHA256 STREQUAL WEBVIEW2_SHA256)
    file(DOWNLOAD
      "https://www.nuget.org/api/v2/package/Microsoft.Web.WebView2/${WEBVIEW2_VERSION}"
      "${WEBVIEW2_PACKAGE}"
      EXPECTED_HASH SHA256=${WEBVIEW2_SHA256}
      TLS_VERIFY ON
      STATUS WEBVIEW2_DOWNLOAD_STATUS
    )
    list(GET WEBVIEW2_DOWNLOAD_STATUS 0 WEBVIEW2_DOWNLOAD_CODE)
    if(NOT WEBVIEW2_DOWNLOAD_CODE EQUAL 0)
      message(FATAL_ERROR "Unable to download Microsoft.Web.WebView2: ${WEBVIEW2_DOWNLOAD_STATUS}")
    endif()
  endif()
  file(MAKE_DIRECTORY "${WEBVIEW2_DIR}")
  execute_process(
    COMMAND "${CMAKE_COMMAND}" -E tar xf "${WEBVIEW2_PACKAGE}"
    WORKING_DIRECTORY "${WEBVIEW2_DIR}"
    RESULT_VARIABLE WEBVIEW2_EXTRACT_RESULT
  )
  if(NOT WEBVIEW2_EXTRACT_RESULT EQUAL 0 OR NOT EXISTS "${WEBVIEW2_HEADER}" OR NOT EXISTS "${WEBVIEW2_LOADER}")
    message(FATAL_ERROR "Unable to extract Microsoft.Web.WebView2")
  endif()
endif()

target_include_directories(${PLUGIN_NAME} PRIVATE "${WEBVIEW2_DIR}/build/native/include")
target_link_libraries(${PLUGIN_NAME} PRIVATE
  flutter
  flutter_wrapper_plugin
  "${WEBVIEW2_LOADER}"
  gdi32
  ole32
  oleaut32
  shell32
  shlwapi
  user32
  version
)
