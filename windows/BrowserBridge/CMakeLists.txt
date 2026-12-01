cmake_minimum_required(VERSION 3.14)
project(browser_bridge LANGUAGES CXX)

# The native messaging host beside its app and generated manifest. A relative
# manifest "path" finds the host beside it; the edition's installer registers
# that manifest, never the other product's.
configure_file("identity.h.in" "generated_identity.h" @ONLY)
configure_file("manifest.json.in" "${APP_BROWSER_MANIFEST}" @ONLY)
set(BROWSER_BRIDGE_MANIFEST "${CMAKE_CURRENT_BINARY_DIR}/${APP_BROWSER_MANIFEST}"
  PARENT_SCOPE)

add_executable(${APP_BROWSER_HOST_TARGET} "host.cpp")
apply_standard_settings(${APP_BROWSER_HOST_TARGET})
target_compile_options(${APP_BROWSER_HOST_TARGET} PRIVATE /utf-8)
# _WIN32_WINNT 0x0600: QueryFullProcessImageNameW, which says which browser
# started this host (browser_path in host.cpp).
target_compile_definitions(${APP_BROWSER_HOST_TARGET} PRIVATE
  "NOMINMAX" "WIN32_LEAN_AND_MEAN" "_WIN32_WINNT=0x0600")
target_include_directories(${APP_BROWSER_HOST_TARGET} PRIVATE
  "${CMAKE_CURRENT_BINARY_DIR}")
# advapi32: the endpoint file's owner and DACL (abyss_endpoint_allowed).
# shell32, ole32: SHGetKnownFolderPath(FOLDERID_LocalAppData) and CoTaskMemFree.
target_link_libraries(${APP_BROWSER_HOST_TARGET} PRIVATE
  "ws2_32.lib" "advapi32.lib" "shell32.lib" "ole32.lib")
